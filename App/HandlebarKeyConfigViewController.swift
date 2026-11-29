import UIKit

enum HandlebarPhysicalKey: String, CaseIterable {
    case customStar
    case up
    case down
    case back
    case set

    var title: String {
        switch self {
        case .customStar: "* 自定义键"
        case .up: "▲ 上键"
        case .down: "▼ 下键"
        case .back: "BACK 返回键"
        case .set: "SET 确认键"
        }
    }

    var positionHint: String {
        switch self {
        case .customStar: "SET 键上方 · 0x1030"
        case .up: "四向键上方 · 0x1050"
        case .down: "四向键下方 · 0x1051"
        case .back: "四向键左侧 · 0x0414"
        case .set: "四向键右侧 · 0x1070"
        }
    }

    var shortGlyph: String {
        switch self {
        case .customStar: "*"
        case .up: "▲"
        case .down: "▼"
        case .back: "BACK"
        case .set: "SET"
        }
    }
}

/// Interactive skeuomorphic recreation of the Zeeho left handlebar switch housing (rider perspective,
/// rubber grip on the left, `*` custom key positioned above `SET` on top-right).
final class ZeehoHandlebarDiagramView: UIView {
    var selectedKey: HandlebarPhysicalKey = .customStar {
        didSet { updateSelectionAppearance() }
    }
    var keyMap: ZeehoKeyMapConfig = .defaults {
        didSet { updateKeyLabels() }
    }
    var onSelectKey: ((HandlebarPhysicalKey) -> Void)?
    var onSelectHardwareKey: ((String) -> Void)?

    private let gripView = UIView()
    private var gripRibLayers: [CALayer] = []
    private let housingView = UIView()
    private let housingGradient = CAGradientLayer()
    private let centerPillView = UIView()
    private let centerPillGradient = CAGradientLayer()

    private var keyButtons: [HandlebarPhysicalKey: HandlebarKeycapButton] = [:]
    private let cruiseButton = HandlebarHardwareButton(symbol: "speedometer", title: nil)
    private let turnSignalCapsule = HandlebarTurnToggleView()
    private let hornButton = HandlebarHardwareButton(symbol: "speaker.wave.2.fill", title: nil, isHorn: true)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        buildHierarchy()
        updateKeyLabels()
        updateSelectionAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func buildHierarchy() {
        // Left handlebar rubber grip
        gripView.backgroundColor = UIColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 1)
        gripView.layer.cornerRadius = 14
        gripView.layer.cornerCurve = .continuous
        gripView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        gripView.layer.borderWidth = 1
        gripView.layer.borderColor = UIColor(white: 1, alpha: 0.08).cgColor
        addSubview(gripView)
        for _ in 0..<5 {
            let rib = CALayer()
            rib.backgroundColor = UIColor(white: 0, alpha: 0.42).cgColor
            gripView.layer.addSublayer(rib)
            gripRibLayers.append(rib)
        }

        // Matte graphite switch housing
        housingView.layer.cornerRadius = 26
        housingView.layer.cornerCurve = .continuous
        housingView.layer.borderWidth = 1.2
        housingView.layer.borderColor = UIColor(white: 1, alpha: 0.14).cgColor
        housingView.layer.shadowColor = UIColor.black.cgColor
        housingView.layer.shadowOpacity = 0.28
        housingView.layer.shadowRadius = 16
        housingView.layer.shadowOffset = CGSize(width: 0, height: 8)
        housingGradient.colors = [
            UIColor(red: 0.19, green: 0.20, blue: 0.23, alpha: 1).cgColor,
            UIColor(red: 0.12, green: 0.13, blue: 0.15, alpha: 1).cgColor
        ]
        housingGradient.startPoint = CGPoint(x: 0.2, y: 0)
        housingGradient.endPoint = CGPoint(x: 0.8, y: 1)
        housingGradient.cornerRadius = 26
        housingView.layer.insertSublayer(housingGradient, at: 0)
        addSubview(housingView)

        // Vertical brushed aluminum center accent pill inside the 4-way diamond
        centerPillView.layer.cornerRadius = 6
        centerPillView.layer.cornerCurve = .continuous
        centerPillView.layer.borderWidth = 0.8
        centerPillView.layer.borderColor = UIColor(white: 1, alpha: 0.45).cgColor
        centerPillGradient.colors = [
            UIColor(red: 0.86, green: 0.88, blue: 0.91, alpha: 1).cgColor,
            UIColor(red: 0.56, green: 0.59, blue: 0.64, alpha: 1).cgColor,
            UIColor(red: 0.76, green: 0.79, blue: 0.83, alpha: 1).cgColor
        ]
        centerPillGradient.startPoint = CGPoint(x: 0, y: 0)
        centerPillGradient.endPoint = CGPoint(x: 1, y: 1)
        centerPillGradient.cornerRadius = 6
        centerPillView.layer.insertSublayer(centerPillGradient, at: 0)
        housingView.addSubview(centerPillView)

        // Hardware-only buttons (Cruise top-left, Turn-signal & Horn bottom)
        cruiseButton.addTarget(self, action: #selector(hardwareTapped(_:)), for: .touchUpInside)
        cruiseButton.accessibilityLabel = "定速巡航（车辆原生键）"
        housingView.addSubview(cruiseButton)

        let turnTap = UITapGestureRecognizer(target: self, action: #selector(turnSignalTapped))
        turnSignalCapsule.addGestureRecognizer(turnTap)
        housingView.addSubview(turnSignalCapsule)

        hornButton.addTarget(self, action: #selector(hardwareTapped(_:)), for: .touchUpInside)
        hornButton.accessibilityLabel = "喇叭（车辆原生键）"
        housingView.addSubview(hornButton)

        // 5 configurable buttons
        for key in HandlebarPhysicalKey.allCases {
            let btn = HandlebarKeycapButton(key: key)
            btn.addTarget(self, action: #selector(configurableKeyTapped(_:)), for: .touchUpInside)
            housingView.addSubview(btn)
            keyButtons[key] = btn
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        let gripW: CGFloat = min(56, max(36, w * 0.14))
        let housingW = min(296, max(236, w - gripW - 8))
        let housingH = min(248, h - 12)
        let totalW = gripW + housingW
        let startX = (w - totalW) * 0.5
        let housingX = startX + gripW - 6
        let housingY = (h - housingH) * 0.5

        housingView.frame = CGRect(x: housingX, y: housingY, width: housingW, height: housingH)
        housingGradient.frame = housingView.bounds

        let gripH: CGFloat = 114
        gripView.frame = CGRect(x: startX, y: housingY + (housingH - gripH) * 0.48, width: gripW, height: gripH)
        let ribCount = gripRibLayers.count
        let ribStep = gripW / CGFloat(ribCount + 1)
        for (i, rib) in gripRibLayers.enumerated() {
            rib.frame = CGRect(x: ribStep * CGFloat(i + 1), y: 10, width: 2, height: gripH - 20)
        }

        let hw = housingView.bounds.width
        let hh = housingView.bounds.height

        // Top row: Cruise on top-left (above BACK), `*` Custom key on top-right (above SET)
        let topBtnW: CGFloat = 68
        let topBtnH: CGFloat = 44
        let topY: CGFloat = 14
        cruiseButton.frame = CGRect(x: 24, y: topY, width: topBtnW, height: topBtnH)
        keyButtons[.customStar]?.frame = CGRect(x: hw - topBtnW - 24, y: topY, width: topBtnW, height: topBtnH)

        // Center 4-way diamond around metallic pill
        let centerX = hw * 0.5
        let centerY = hh * 0.50 + 2
        centerPillView.frame = CGRect(x: centerX - 10, y: centerY - 22, width: 20, height: 44)
        centerPillGradient.frame = centerPillView.bounds

        let vKeyW: CGFloat = 66
        let vKeyH: CGFloat = 42
        let hKeyW: CGFloat = 72
        let hKeyH: CGFloat = 52
        keyButtons[.up]?.frame = CGRect(x: centerX - vKeyW * 0.5, y: centerY - 24 - vKeyH - 4, width: vKeyW, height: vKeyH)
        keyButtons[.down]?.frame = CGRect(x: centerX - vKeyW * 0.5, y: centerY + 24 + 4, width: vKeyW, height: vKeyH)
        keyButtons[.back]?.frame = CGRect(x: centerX - 16 - hKeyW, y: centerY - hKeyH * 0.5, width: hKeyW, height: hKeyH)
        keyButtons[.set]?.frame = CGRect(x: centerX + 16, y: centerY - hKeyH * 0.5, width: hKeyW, height: hKeyH)

        // Bottom hardware bar: Turn signal + Crimson horn paddle
        let bottomY = hh - 46
        turnSignalCapsule.frame = CGRect(x: 24, y: bottomY, width: hw - 102, height: 32)
        hornButton.frame = CGRect(x: hw - 70, y: bottomY - 2, width: 46, height: 36)
    }

    @objc private func configurableKeyTapped(_ sender: HandlebarKeycapButton) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        sender.animateTap()
        selectedKey = sender.physicalKey
        onSelectKey?(sender.physicalKey)
    }

    @objc private func hardwareTapped(_ sender: HandlebarHardwareButton) {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        sender.animateTap()
        let name = (sender === hornButton) ? "喇叭" : "定速巡航"
        onSelectHardwareKey?("\(name)键由极核车辆硬件直接控制，不支持软件重映射。")
    }

    @objc private func turnSignalTapped() {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        onSelectHardwareKey?("转向灯拨杆由极核车辆硬件直接控制，不支持软件重映射。")
    }

    private func updateSelectionAppearance() {
        for (key, button) in keyButtons {
            button.isKeySelected = (key == selectedKey)
        }
    }

    private func updateKeyLabels() {
        let doubleText = keyMap.customDouble == .none ? keyMap.customShort.shortLabel : "\(keyMap.customShort.shortLabel)/\(keyMap.customDouble.shortLabel)"
        keyButtons[.customStar]?.actionLabelText = doubleText
        keyButtons[.up]?.actionLabelText = keyMap.upAction.shortLabel
        keyButtons[.down]?.actionLabelText = keyMap.downAction.shortLabel
        keyButtons[.back]?.actionLabelText = keyMap.backAction.shortLabel
        keyButtons[.set]?.actionLabelText = keyMap.setAction.shortLabel
    }
}

private final class HandlebarKeycapButton: UIButton {
    let physicalKey: HandlebarPhysicalKey
    private let bgGradient = CAGradientLayer()
    private let glyphLabel = UILabel()
    private let actionLabel = UILabel()

    var actionLabelText: String? {
        didSet { actionLabel.text = actionLabelText }
    }

    var isKeySelected: Bool = false {
        didSet { refreshBorder() }
    }

    init(key: HandlebarPhysicalKey) {
        self.physicalKey = key
        super.init(frame: .zero)

        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 1.2
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowOffset = CGSize(width: 0, height: 3)
        layer.shadowRadius = 4

        bgGradient.colors = [
            UIColor(red: 0.24, green: 0.25, blue: 0.28, alpha: 1).cgColor,
            UIColor(red: 0.14, green: 0.15, blue: 0.17, alpha: 1).cgColor
        ]
        bgGradient.startPoint = CGPoint(x: 0.5, y: 0)
        bgGradient.endPoint = CGPoint(x: 0.5, y: 1)
        bgGradient.cornerRadius = 12
        layer.insertSublayer(bgGradient, at: 0)

        glyphLabel.text = key.shortGlyph
        glyphLabel.textColor = .white
        glyphLabel.textAlignment = .center
        glyphLabel.isUserInteractionEnabled = false
        switch key {
        case .customStar:
            glyphLabel.font = .systemFont(ofSize: 20, weight: .bold)
        case .up, .down:
            glyphLabel.font = .systemFont(ofSize: 13, weight: .bold)
        case .back, .set:
            glyphLabel.font = .systemFont(ofSize: 12, weight: .bold)
        }

        actionLabel.font = .systemFont(ofSize: 9.5, weight: .semibold)
        actionLabel.textColor = UIColor(red: 0.42, green: 0.78, blue: 1.0, alpha: 1)
        actionLabel.textAlignment = .center
        actionLabel.adjustsFontSizeToFitWidth = true
        actionLabel.minimumScaleFactor = 0.75
        actionLabel.isUserInteractionEnabled = false

        let stack = UIStackView(arrangedSubviews: [glyphLabel, actionLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 1
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4)
        ])
        refreshBorder()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        bgGradient.frame = bounds
    }

    func animateTap() {
        UIView.animate(withDuration: 0.08, animations: {
            self.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
        }, completion: { _ in
            UIView.animate(withDuration: 0.14) {
                self.transform = .identity
            }
        })
    }

    private func refreshBorder() {
        if isKeySelected {
            layer.borderWidth = 2.0
            layer.borderColor = UIColor.systemCyan.cgColor
            layer.shadowColor = UIColor.systemCyan.cgColor
            layer.shadowOpacity = 0.65
            layer.shadowRadius = 8
            layer.shadowOffset = .zero
            actionLabel.textColor = UIColor(red: 0.48, green: 0.88, blue: 1.0, alpha: 1)
        } else {
            layer.borderWidth = 1.0
            layer.borderColor = UIColor(white: 1, alpha: 0.14).cgColor
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = 0.35
            layer.shadowRadius = 4
            layer.shadowOffset = CGSize(width: 0, height: 3)
            actionLabel.textColor = UIColor(white: 1, alpha: 0.68)
        }
    }
}

private final class HandlebarHardwareButton: UIButton {
    private let bgColor: UIColor

    init(symbol: String, title: String?, isHorn: Bool = false) {
        self.bgColor = isHorn
            ? UIColor(red: 0.56, green: 0.16, blue: 0.18, alpha: 1)
            : UIColor(red: 0.17, green: 0.18, blue: 0.20, alpha: 1)
        super.init(frame: .zero)
        backgroundColor = bgColor
        layer.cornerRadius = isHorn ? 12 : 11
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = UIColor(white: 1, alpha: 0.12).cgColor
        let img = UIImageView(image: UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)))
        img.tintColor = isHorn ? UIColor(white: 1, alpha: 0.92) : UIColor(white: 1, alpha: 0.72)
        img.isUserInteractionEnabled = false
        img.translatesAutoresizingMaskIntoConstraints = false
        addSubview(img)
        NSLayoutConstraint.activate([
            img.centerXAnchor.constraint(equalTo: centerXAnchor),
            img.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func animateTap() {
        UIView.animate(withDuration: 0.08, animations: {
            self.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
        }, completion: { _ in
            UIView.animate(withDuration: 0.14) {
                self.transform = .identity
            }
        })
    }
}

private final class HandlebarTurnToggleView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.13, green: 0.14, blue: 0.16, alpha: 1)
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = UIColor(white: 1, alpha: 0.09).cgColor

        let leftArrow = UILabel()
        leftArrow.text = "⇦"
        leftArrow.font = .systemFont(ofSize: 13, weight: .semibold)
        leftArrow.textColor = UIColor(white: 1, alpha: 0.55)

        let offLabel = UILabel()
        offLabel.text = "OFF"
        offLabel.font = .systemFont(ofSize: 10.5, weight: .bold)
        offLabel.textColor = UIColor(white: 1, alpha: 0.85)
        offLabel.backgroundColor = UIColor(red: 0.22, green: 0.23, blue: 0.26, alpha: 1)
        offLabel.layer.cornerRadius = 6
        offLabel.layer.masksToBounds = true
        offLabel.textAlignment = .center
        offLabel.widthAnchor.constraint(equalToConstant: 36).isActive = true
        offLabel.heightAnchor.constraint(equalToConstant: 20).isActive = true

        let rightArrow = UILabel()
        rightArrow.text = "⇨"
        rightArrow.font = .systemFont(ofSize: 13, weight: .semibold)
        rightArrow.textColor = UIColor(white: 1, alpha: 0.55)

        let stack = UIStackView(arrangedSubviews: [leftArrow, offLabel, rightArrow])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.distribution = .equalSpacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

/// Skeuomorphic left handlebar configurator allowing riders to visually tap `*`, `▲`, `▼`, `BACK`, or `SET`
/// and customize each action live.
final class HandlebarKeyConfigViewController: UIViewController {
    private var keyMap: ZeehoKeyMapConfig
    var onKeyMapChanged: ((ZeehoKeyMapConfig) -> Void)?

    private let diagramView = ZeehoHandlebarDiagramView()
    private let diagramCard = UIView()
    private let diagramHintLabel = UILabel()

    private let inspectorCard = UIView()
    private let inspectorTitleLabel = UILabel()
    private let inspectorSubtitleLabel = UILabel()
    private let inspectorStack = UIStackView()

    private let overviewCard = UIView()
    private let overviewStack = UIStackView()

    private var activeMenus: [ChoiceMenu] = []
    private let actionCases = ZeehoButtonAction.allCases

    init(keyMap: ZeehoKeyMapConfig) {
        self.keyMap = keyMap
        super.init(nibName: nil, bundle: nil)
        self.title = "把件按键配置"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "恢复默认",
            style: .plain,
            target: self,
            action: #selector(confirmReset)
        )

        diagramView.keyMap = keyMap
        diagramView.selectedKey = .customStar
        diagramView.onSelectKey = { [weak self] key in
            self?.diagramHintLabel.text = "轻点手把按键即可自定义功能 · 修改实时生效"
            self?.diagramHintLabel.textColor = .secondaryLabel
            self?.rebuildInspector(for: key)
            self?.rebuildOverview()
        }
        diagramView.onSelectHardwareKey = { [weak self] message in
            self?.diagramHintLabel.text = message
            self?.diagramHintLabel.textColor = .systemOrange
        }

        buildLayout()
        rebuildInspector(for: diagramView.selectedKey)
        rebuildOverview()

        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in
                self.refreshCardBorders()
            }
        }
    }

    private func buildLayout() {
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = true
        view.addSubview(scroll)

        [diagramCard, inspectorCard, overviewCard].forEach { card in
            card.backgroundColor = .secondarySystemGroupedBackground
            card.layer.cornerRadius = 20
            card.layer.cornerCurve = .continuous
            card.layer.borderWidth = 1.0 / UIScreen.main.scale
        }
        refreshCardBorders()

        diagramView.translatesAutoresizingMaskIntoConstraints = false
        diagramView.heightAnchor.constraint(equalToConstant: 262).isActive = true

        diagramHintLabel.text = "轻点手把按键即可自定义功能 · 修改实时生效"
        diagramHintLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        diagramHintLabel.textColor = .secondaryLabel
        diagramHintLabel.textAlignment = .center
        diagramHintLabel.numberOfLines = 0

        let diagramStack = UIStackView(arrangedSubviews: [diagramView, diagramHintLabel])
        diagramStack.axis = .vertical
        diagramStack.spacing = 10
        diagramStack.translatesAutoresizingMaskIntoConstraints = false
        diagramCard.addSubview(diagramStack)
        NSLayoutConstraint.activate([
            diagramStack.topAnchor.constraint(equalTo: diagramCard.topAnchor, constant: 14),
            diagramStack.bottomAnchor.constraint(equalTo: diagramCard.bottomAnchor, constant: -14),
            diagramStack.leadingAnchor.constraint(equalTo: diagramCard.leadingAnchor, constant: 12),
            diagramStack.trailingAnchor.constraint(equalTo: diagramCard.trailingAnchor, constant: -12)
        ])

        inspectorTitleLabel.font = .systemFont(ofSize: 17, weight: .bold)
        inspectorSubtitleLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        inspectorSubtitleLabel.textColor = .secondaryLabel
        inspectorStack.axis = .vertical
        inspectorStack.spacing = 12
        inspectorStack.translatesAutoresizingMaskIntoConstraints = false
        inspectorCard.addSubview(inspectorStack)
        NSLayoutConstraint.activate([
            inspectorStack.topAnchor.constraint(equalTo: inspectorCard.topAnchor, constant: 16),
            inspectorStack.bottomAnchor.constraint(equalTo: inspectorCard.bottomAnchor, constant: -16),
            inspectorStack.leadingAnchor.constraint(equalTo: inspectorCard.leadingAnchor, constant: 16),
            inspectorStack.trailingAnchor.constraint(equalTo: inspectorCard.trailingAnchor, constant: -16)
        ])

        let overviewTitle = UILabel()
        overviewTitle.text = "全部按键映射"
        overviewTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        overviewTitle.textColor = .secondaryLabel

        overviewStack.axis = .vertical
        overviewStack.spacing = 8
        let overviewOuter = UIStackView(arrangedSubviews: [overviewTitle, overviewStack])
        overviewOuter.axis = .vertical
        overviewOuter.spacing = 10
        overviewOuter.translatesAutoresizingMaskIntoConstraints = false
        overviewCard.addSubview(overviewOuter)
        NSLayoutConstraint.activate([
            overviewOuter.topAnchor.constraint(equalTo: overviewCard.topAnchor, constant: 16),
            overviewOuter.bottomAnchor.constraint(equalTo: overviewCard.bottomAnchor, constant: -16),
            overviewOuter.leadingAnchor.constraint(equalTo: overviewCard.leadingAnchor, constant: 16),
            overviewOuter.trailingAnchor.constraint(equalTo: overviewCard.trailingAnchor, constant: -16)
        ])

        let rootStack = UIStackView(arrangedSubviews: [diagramCard, inspectorCard, overviewCard])
        rootStack.axis = .vertical
        rootStack.spacing = 16
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(rootStack)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            rootStack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            rootStack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 16),
            rootStack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -16)
        ])
    }

    private func refreshCardBorders() {
        let color = UIColor.separator.withAlphaComponent(0.35).cgColor
        [diagramCard, inspectorCard, overviewCard].forEach { $0.layer.borderColor = color }
    }

    private func rebuildInspector(for key: HandlebarPhysicalKey) {
        activeMenus.removeAll()
        inspectorStack.arrangedSubviews.forEach {
            inspectorStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        inspectorTitleLabel.text = key.title
        inspectorSubtitleLabel.text = key.positionHint
        let header = UIStackView(arrangedSubviews: [inspectorTitleLabel, inspectorSubtitleLabel])
        header.axis = .vertical
        header.spacing = 2
        inspectorStack.addArrangedSubview(header)
        inspectorStack.addArrangedSubview(makeHairline())

        switch key {
        case .customStar:
            addChoiceRow(title: "短按动作", current: keyMap.customShort) { [weak self] action in
                self?.applyUpdate { $0.customShort = action }
            }
            addChoiceRow(title: "双击动作", current: keyMap.customDouble) { [weak self] action in
                self?.applyUpdate { $0.customDouble = action }
            }
            addChoiceRow(title: "长按动作 (0.45s)", current: keyMap.customLong) { [weak self] action in
                self?.applyUpdate { $0.customLong = action }
            }
        case .up:
            addChoiceRow(title: "按下动作", current: keyMap.upAction) { [weak self] action in
                self?.applyUpdate { $0.upAction = action }
            }
            inspectorStack.addArrangedSubview(makeFootnote("融合地图/全屏仪表下自动接管为「上移选择」或「上一曲」。"))
        case .down:
            addChoiceRow(title: "按下动作", current: keyMap.downAction) { [weak self] action in
                self?.applyUpdate { $0.downAction = action }
            }
            inspectorStack.addArrangedSubview(makeFootnote("融合地图/全屏仪表下自动接管为「下移选择」或「下一曲」。"))
        case .back:
            addChoiceRow(title: "按下动作", current: keyMap.backAction) { [weak self] action in
                self?.applyUpdate { $0.backAction = action }
            }
            inspectorStack.addArrangedSubview(makeFootnote("融合地图/全屏仪表下自动优先用于关闭浮层或返回 CarPlay 主屏。"))
        case .set:
            addChoiceRow(title: "按下动作", current: keyMap.setAction) { [weak self] action in
                self?.applyUpdate { $0.setAction = action }
            }
            inspectorStack.addArrangedSubview(makeFootnote("融合地图/全屏仪表下按下呼出「快捷控制与音频通道」菜单。"))
        }
    }

    private func addChoiceRow(title: String, current: ZeehoButtonAction, onChange: @escaping (ZeehoButtonAction) -> Void) {
        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.setContentHuggingPriority(.required, for: .horizontal)

        let menu = ChoiceMenu(items: actionCases.map(\.title))
        menu.selectedSegmentIndex = actionCases.firstIndex(of: current) ?? 0
        menu.addAction(UIAction { [weak self, weak menu] _ in
            guard let self, let menu, self.actionCases.indices.contains(menu.selectedSegmentIndex) else { return }
            onChange(self.actionCases[menu.selectedSegmentIndex])
        }, for: .valueChanged)
        activeMenus.append(menu)

        let row = UIStackView(arrangedSubviews: [label, UIView(), menu])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true
        inspectorStack.addArrangedSubview(row)
    }

    private func rebuildOverview() {
        overviewStack.arrangedSubviews.forEach {
            overviewStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        let summaryPairs: [(HandlebarPhysicalKey, String)] = [
            (.customStar, "短按 \(keyMap.customShort.shortLabel) · 双击 \(keyMap.customDouble.shortLabel) · 长按 \(keyMap.customLong.shortLabel)"),
            (.up, keyMap.upAction.title),
            (.down, keyMap.downAction.title),
            (.back, keyMap.backAction.title),
            (.set, keyMap.setAction.title)
        ]

        for (index, pair) in summaryPairs.enumerated() {
            let (key, desc) = pair
            let btn = UIButton(type: .system)
            var config = UIButton.Configuration.plain()
            config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 4, bottom: 6, trailing: 4)
            btn.configuration = config
            btn.addAction(UIAction { [weak self] _ in
                self?.diagramView.selectedKey = key
                self?.rebuildInspector(for: key)
                self?.rebuildOverview()
            }, for: .touchUpInside)

            let nameLabel = UILabel()
            nameLabel.text = key.title
            nameLabel.font = .systemFont(ofSize: 14, weight: key == diagramView.selectedKey ? .bold : .medium)
            nameLabel.textColor = key == diagramView.selectedKey ? .systemBlue : .label
            nameLabel.isUserInteractionEnabled = false

            let valueLabel = UILabel()
            valueLabel.text = desc
            valueLabel.font = .systemFont(ofSize: 13, weight: .regular)
            valueLabel.textColor = .secondaryLabel
            valueLabel.textAlignment = .right
            valueLabel.lineBreakMode = .byTruncatingTail
            valueLabel.isUserInteractionEnabled = false

            let row = UIStackView(arrangedSubviews: [nameLabel, valueLabel])
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = 10
            row.isUserInteractionEnabled = false
            row.translatesAutoresizingMaskIntoConstraints = false
            btn.addSubview(row)
            NSLayoutConstraint.activate([
                row.topAnchor.constraint(equalTo: btn.topAnchor, constant: 6),
                row.bottomAnchor.constraint(equalTo: btn.bottomAnchor, constant: -6),
                row.leadingAnchor.constraint(equalTo: btn.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: btn.trailingAnchor)
            ])
            overviewStack.addArrangedSubview(btn)
            if index < summaryPairs.count - 1 {
                overviewStack.addArrangedSubview(makeHairline())
            }
        }
    }

    private func applyUpdate(_ mutate: (inout ZeehoKeyMapConfig) -> Void) {
        mutate(&keyMap)
        keyMap.save()
        diagramView.keyMap = keyMap
        rebuildOverview()
        onKeyMapChanged?(keyMap)
    }

    @objc private func confirmReset() {
        let alert = UIAlertController(title: "恢复默认按键映射？", message: "将把 `*`、上下方向键、SET 与 BACK 恢复为出厂推荐配置。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "恢复默认", style: .destructive) { [weak self] _ in
            guard let self else { return }
            self.keyMap = .defaults
            self.keyMap.save()
            self.diagramView.keyMap = self.keyMap
            self.rebuildInspector(for: self.diagramView.selectedKey)
            self.rebuildOverview()
            self.onKeyMapChanged?(self.keyMap)
        })
        present(alert, animated: true)
    }

    private func makeHairline() -> UIView {
        let line = UIView()
        line.backgroundColor = UIColor.separator.withAlphaComponent(0.35)
        line.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale).isActive = true
        return line
    }

    private func makeFootnote(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 12, weight: .regular)
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        return label
    }
}
