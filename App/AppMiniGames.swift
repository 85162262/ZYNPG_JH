import UIKit

/// 小游戏合集的渲染快照。引擎负责逻辑，宿主把它拷进 AppScreenState 后画到仪表。
struct MiniGameSnapshot {
    enum Kind: String, CaseIterable {
        case snake
        case tetris
        case game2048

        var title: String {
            switch self {
            case .snake: return "贪吃蛇"
            case .tetris: return "俄罗斯方块"
            case .game2048: return "2048"
            }
        }

        var subtitle: String {
            switch self {
            case .snake: return "↑ 左转 · ↓ 右转 · SET 暂停"
            case .tetris: return "↑↓ 左右移动 · SET 旋转"
            case .game2048: return "↑↓ 选方向 · SET 滑动"
            }
        }
    }

    enum Phase: Equatable { case menu, playing }

    var phase: Phase = .menu
    var menuIndex = 0
    var kind: Kind = .snake
    var cols = 0
    var rows = 0
    /// 摊平的格子；取值随游戏不同：贪吃蛇 1 蛇身 / 2 蛇头 / 3 食物，
    /// 俄罗斯方块 0 空 / 1...7 方块颜色，2048 直接是数字。
    var cells: [Int] = []
    var score = 0
    var best = 0
    var status = ""
    var over = false
    var paused = false
    /// 2048 的方向选择：0 上 / 1 右 / 2 下 / 3 左。
    var directionIndex = 0
    var nextPiece = 0
}

/// 三款双键可玩的小游戏。极核把件只有 ↑↓ / SET / BACK，没有左右键，
/// 所以贪吃蛇用相对转向、俄罗斯方块把 ↑↓ 当左右、2048 先选方向再确认。
final class MiniGameEngine {
    static let shared = MiniGameEngine()

    private(set) var snapshot = MiniGameSnapshot()

    private var cols = 0
    private var rows = 0
    private var cells: [Int] = []
    private var score = 0
    private var over = false
    private var paused = false

    // 贪吃蛇
    private var snake: [(col: Int, row: Int)] = []
    private var snakeDir = 0
    private var pendingTurn = 0
    private var food = (col: 0, row: 0)

    // 俄罗斯方块
    private var board: [Int] = []
    private var piece: [[Int]] = []
    private var pieceColor = 1
    private var pieceCol = 0
    private var pieceRow = 0
    private var nextPiece = 0
    private var dropCounter = 0

    // 2048
    private var grid: [Int] = []

    private init() {
        publishMenu()
    }

    // MARK: - 菜单

    func toMenu() {
        snapshot.phase = .menu
        publishMenu()
    }

    private func publishMenu() {
        snapshot.phase = .menu
        snapshot.cols = 0
        snapshot.rows = 0
        snapshot.cells = []
        snapshot.status = "↑↓ 选择 · SET 开始 · BACK 回市场"
    }

    func moveMenu(_ delta: Int) {
        let count = MiniGameSnapshot.Kind.allCases.count
        snapshot.menuIndex = max(0, min(count - 1, snapshot.menuIndex + delta))
    }

    func start(kind: MiniGameSnapshot.Kind) {
        snapshot.kind = kind
        snapshot.phase = .playing
        score = 0
        over = false
        paused = false
        switch kind {
        case .snake: startSnake()
        case .tetris: startTetris()
        case .game2048: start2048()
        }
        publish()
    }

    func restart() {
        start(kind: snapshot.kind)
    }

    // MARK: - 按键

    /// 返回 false 表示 BACK 已经退到菜单，宿主若在意可自行处理。
    @discardableResult
    func handle(_ control: CarPlayControl) -> Bool {
        if snapshot.phase == .menu {
            switch control {
            case .knobPrevious, .previous: moveMenu(-1)
            case .knobNext, .next: moveMenu(1)
            case .select: start(kind: MiniGameSnapshot.Kind.allCases[snapshot.menuIndex])
            case .back, .home: toMenu()
            default: break
            }
            return true
        }

        if control == .back || control == .home {
            toMenu()
            return false
        }

        if over {
            if control == .select { restart() }
            publish()
            return true
        }

        switch snapshot.kind {
        case .snake:
            switch control {
            case .knobPrevious, .previous: pendingTurn = -1
            case .knobNext, .next: pendingTurn = 1
            case .select: paused.toggle()
            default: break
            }
        case .tetris:
            switch control {
            case .knobPrevious, .previous:
                if pieceFits(piece, col: pieceCol - 1, row: pieceRow) { pieceCol -= 1 }
            case .knobNext, .next:
                if pieceFits(piece, col: pieceCol + 1, row: pieceRow) { pieceCol += 1 }
            case .select:
                let rotated = rotate(piece)
                if pieceFits(rotated, col: pieceCol, row: pieceRow) { piece = rotated }
            default: break
            }
        case .game2048:
            switch control {
            case .knobPrevious, .previous:
                snapshot.directionIndex = (snapshot.directionIndex + 3) % 4
            case .knobNext, .next:
                snapshot.directionIndex = (snapshot.directionIndex + 1) % 4
            case .select: slide2048(snapshot.directionIndex)
            default: break
            }
        }
        publish()
        return true
    }

    // MARK: - 自动推进（由宿主的定时器按 ~6.7fps 调用）

    func tick() {
        guard snapshot.phase == .playing, !over, !paused else { return }
        switch snapshot.kind {
        case .snake: tickSnake()
        case .tetris:
            dropCounter += 1
            if dropCounter >= 3 {
                dropCounter = 0
                if pieceFits(piece, col: pieceCol, row: pieceRow + 1) {
                    pieceRow += 1
                } else {
                    lockPiece()
                }
            }
        case .game2048: break
        }
        publish()
    }

    // MARK: - 贪吃蛇

    private func startSnake() {
        cols = 20
        rows = 13
        let cy = rows / 2
        snake = [(6, cy), (5, cy), (4, cy)]
        snakeDir = 1
        pendingTurn = 0
        spawnFood()
    }

    private func spawnFood() {
        var empty: [(Int, Int)] = []
        for row in 0..<rows {
            for col in 0..<cols where !snake.contains(where: { $0.col == col && $0.row == row }) {
                empty.append((col, row))
            }
        }
        if empty.isEmpty {
            over = true
            return
        }
        food = empty.randomElement()!
    }

    private func tickSnake() {
        if pendingTurn != 0 {
            snakeDir = (snakeDir + pendingTurn + 4) % 4
            pendingTurn = 0
        }
        let deltas = [(0, -1), (1, 0), (0, 1), (-1, 0)]
        let delta = deltas[snakeDir]
        let head = (col: snake[0].col + delta.0, row: snake[0].row + delta.1)
        guard head.col >= 0, head.col < cols, head.row >= 0, head.row < rows,
              !snake.contains(where: { $0.col == head.col && $0.row == head.row }) else {
            over = true
            return
        }
        snake.insert(head, at: 0)
        if head.col == food.col && head.row == food.row {
            score += 10
            spawnFood()
        } else {
            snake.removeLast()
        }
    }

    // MARK: - 俄罗斯方块

    private static let tetrisShapes: [[[Int]]] = {
        let raw = [
            ["....", "1111", "....", "...."],
            ["..1.", "111.", "....", "...."],
            ["1...", "111.", "....", "...."],
            ["11..", "11..", "....", "...."],
            [".11.", "11..", "....", "...."],
            [".1..", "111.", "....", "...."],
            ["11..", ".11.", "....", "...."],
        ]
        return raw.map { lines in
            var matrix = Array(repeating: Array(repeating: 0, count: 4), count: 4)
            for (row, line) in lines.enumerated() {
                for (col, ch) in line.enumerated() where ch == "1" { matrix[row][col] = 1 }
            }
            return matrix
        }
    }()

    private func startTetris() {
        cols = 10
        rows = 18
        board = Array(repeating: 0, count: cols * rows)
        nextPiece = Int.random(in: 0..<Self.tetrisShapes.count)
        dropCounter = 0
        spawnPiece()
    }

    private func spawnPiece() {
        let index = nextPiece
        nextPiece = Int.random(in: 0..<Self.tetrisShapes.count)
        piece = Self.tetrisShapes[index]
        pieceColor = index + 1
        pieceCol = 3
        pieceRow = 0
        if !pieceFits(piece, col: pieceCol, row: pieceRow) { over = true }
    }

    private func rotate(_ matrix: [[Int]]) -> [[Int]] {
        var rotated = Array(repeating: Array(repeating: 0, count: 4), count: 4)
        for row in 0..<4 {
            for col in 0..<4 { rotated[col][3 - row] = matrix[row][col] }
        }
        return rotated
    }

    private func pieceFits(_ matrix: [[Int]], col: Int, row: Int) -> Bool {
        for r in 0..<4 {
            for c in 0..<4 where matrix[r][c] == 1 {
                let x = col + c
                let y = row + r
                if x < 0 || x >= cols || y < 0 || y >= rows { return false }
                if board[y * cols + x] != 0 { return false }
            }
        }
        return true
    }

    private func lockPiece() {
        for r in 0..<4 {
            for c in 0..<4 where piece[r][c] == 1 {
                let x = pieceCol + c
                let y = pieceRow + r
                if y >= 0, y < rows, x >= 0, x < cols { board[y * cols + x] = pieceColor }
            }
        }
        var kept: [[Int]] = []
        for row in 0..<rows {
            let line = Array(board[row * cols..<(row + 1) * cols])
            if line.allSatisfy({ $0 != 0 }) {
                score += 100
            } else {
                kept.append(line)
            }
        }
        var filled: [Int] = []
        for _ in 0..<(rows - kept.count) { filled += Array(repeating: 0, count: cols) }
        board = filled + kept.flatMap { $0 }
        spawnPiece()
    }

    // MARK: - 2048

    private func start2048() {
        cols = 4
        rows = 4
        grid = Array(repeating: 0, count: 16)
        snapshot.directionIndex = 0
        spawn2048()
        spawn2048()
    }

    private func spawn2048() {
        let empty = grid.enumerated().filter { $0.element == 0 }.map(\.offset)
        guard let slot = empty.randomElement() else { return }
        grid[slot] = Int.random(in: 0..<10) == 0 ? 4 : 2
    }

    private func coordinate(line: Int, index: Int, direction: Int) -> (row: Int, col: Int) {
        switch direction {
        case 0: return (index, line)
        case 1: return (line, 3 - index)
        case 2: return (3 - index, line)
        default: return (line, index)
        }
    }

    private func slide2048(_ direction: Int) {
        var next = grid
        var gained = 0
        for line in 0..<4 {
            var values: [Int] = []
            for index in 0..<4 {
                let point = coordinate(line: line, index: index, direction: direction)
                let value = grid[point.row * 4 + point.col]
                if value != 0 { values.append(value) }
            }
            var merged: [Int] = []
            var i = 0
            while i < values.count {
                if i + 1 < values.count, values[i] == values[i + 1] {
                    let value = values[i] * 2
                    merged.append(value)
                    gained += value
                    i += 2
                } else {
                    merged.append(values[i])
                    i += 1
                }
            }
            while merged.count < 4 { merged.append(0) }
            for index in 0..<4 {
                let point = coordinate(line: line, index: index, direction: direction)
                next[point.row * 4 + point.col] = merged[index]
            }
        }
        guard next != grid else { return }
        grid = next
        score += gained
        spawn2048()
        let canMove = (0..<4).contains { line in
            (0..<4).contains { index in
                let a = coordinate(line: line, index: index, direction: 0)
                let b = coordinate(line: line, index: index, direction: 1)
                return grid[a.row * 4 + a.col] == 0 || grid[b.row * 4 + b.col] == 0 ||
                    grid[a.row * 4 + a.col] == grid[b.row * 4 + b.col]
            }
        }
        if !canMove { over = true }
    }

    // MARK: - 发布快照

    private func publish() {
        snapshot.cols = cols
        snapshot.rows = rows
        snapshot.score = score
        snapshot.best = max(snapshot.best, score)
        snapshot.over = over
        snapshot.paused = paused
        snapshot.nextPiece = nextPiece
        switch snapshot.kind {
        case .snake: publishSnake()
        case .tetris: publishTetris()
        case .game2048: publish2048()
        }
    }

    private func publishSnake() {
        var rendered = Array(repeating: 0, count: cols * rows)
        for (index, point) in snake.enumerated() {
            rendered[point.row * cols + point.col] = index == 0 ? 2 : 1
        }
        rendered[food.row * cols + food.col] = 3
        cells = rendered
        snapshot.status = over ? "撞到了 · SET 再来一局"
            : paused ? "已暂停 · SET 继续"
            : "↑ 左转 · ↓ 右转 · SET 暂停 · BACK 返回"
    }

    private func publishTetris() {
        var rendered = board
        for r in 0..<4 {
            for c in 0..<4 where piece[r][c] == 1 {
                let x = pieceCol + c
                let y = pieceRow + r
                if y >= 0, y < rows, x >= 0, x < cols { rendered[y * cols + x] = pieceColor }
            }
        }
        cells = rendered
        snapshot.status = over ? "堆满了 · SET 再来一局"
            : "↑↓ 左右移动 · SET 旋转 · BACK 返回"
    }

    private func publish2048() {
        cells = grid
        let arrows = ["↑", "→", "↓", "←"]
        snapshot.status = over ? "没有可走的方向 · SET 再来一局"
            : "↑↓ 选方向（\(arrows[snapshot.directionIndex])）· SET 滑动 · BACK 返回"
    }
}
