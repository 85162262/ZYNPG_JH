import AVFoundation
import CoreImage
import PhotosUI
import UIKit

/// 极核仪表投屏二维码 / 标准 Wi-Fi 二维码扫描页（支持相机实时近焦扫码与相册图片识别）。
final class WiFiQRScannerViewController: UIViewController,
    AVCaptureMetadataOutputObjectsDelegate,
    UIGestureRecognizerDelegate,
    PHPickerViewControllerDelegate {

    var onScanned: ((ZeehoWiFiQRCode) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "local.zynpg.jh.qrSession")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var captureDevice: AVCaptureDevice?
    private var delivered = false
    private var cooldownUntil = Date.distantPast
    private var torchOn = false

    private static let defaultHint = "将极核仪表屏幕上的投屏二维码放入框内\n距离约 20–40 cm，也可从相册识别截图"

    private let dimLayer = CAShapeLayer()
    private let frameLayer = CAShapeLayer()
    private let cornerLayer = CAShapeLayer()
    private let focusLayer = CAShapeLayer()

    private let titleBanner = UILabel()
    private let hintLabel = UILabel()
    private let permissionButton = UIButton(type: .system)
    private let torchButton = UIButton(type: .system)
    private let albumButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)
    private let controlsStack = UIStackView()

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configureOverlay()
        configureCamera()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        updateReticle()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        delivered = false
        sessionQueue.async { [weak self] in
            guard let self, !self.session.inputs.isEmpty, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        setTorch(enabled: false)
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    // MARK: - Overlay UI

    private func configureOverlay() {
        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = UIColor.black.withAlphaComponent(0.56).cgColor
        view.layer.addSublayer(dimLayer)

        frameLayer.fillColor = UIColor.clear.cgColor
        frameLayer.strokeColor = UIColor.white.withAlphaComponent(0.32).cgColor
        frameLayer.lineWidth = 1
        view.layer.addSublayer(frameLayer)

        cornerLayer.fillColor = UIColor.clear.cgColor
        cornerLayer.strokeColor = UIColor.systemCyan.cgColor
        cornerLayer.lineWidth = 3.5
        cornerLayer.lineCap = .round
        view.layer.addSublayer(cornerLayer)

        focusLayer.fillColor = UIColor.clear.cgColor
        focusLayer.strokeColor = UIColor.systemYellow.cgColor
        focusLayer.lineWidth = 2
        focusLayer.cornerRadius = 6
        focusLayer.opacity = 0
        view.layer.addSublayer(focusLayer)

        titleBanner.text = "扫一扫绑定极核 Wi-Fi"
        titleBanner.textColor = .white
        titleBanner.font = .systemFont(ofSize: 18, weight: .bold)
        titleBanner.textAlignment = .center
        titleBanner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleBanner)

        hintLabel.text = Self.defaultHint
        hintLabel.textColor = UIColor.white.withAlphaComponent(0.92)
        hintLabel.font = .systemFont(ofSize: 14, weight: .medium)
        hintLabel.textAlignment = .center
        hintLabel.numberOfLines = 0
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hintLabel)

        var permConfig = UIButton.Configuration.filled()
        permConfig.title = "前往系统设置开启相机权限"
        permConfig.image = UIImage(systemName: "gearshape.fill")
        permConfig.imagePadding = 6
        permConfig.cornerStyle = .capsule
        permConfig.baseBackgroundColor = .systemBlue
        permissionButton.configuration = permConfig
        permissionButton.isHidden = true
        permissionButton.translatesAutoresizingMaskIntoConstraints = false
        permissionButton.addTarget(self, action: #selector(openAppSettings), for: .touchUpInside)
        view.addSubview(permissionButton)

        configureActionButton(torchButton, title: "手电筒", symbol: "flashlight.off.fill")
        torchButton.addTarget(self, action: #selector(torchTapped), for: .touchUpInside)
        torchButton.isEnabled = false
        torchButton.alpha = 0.45

        configureActionButton(albumButton, title: "相册识别", symbol: "photo.on.rectangle")
        albumButton.addTarget(self, action: #selector(albumTapped), for: .touchUpInside)

        configureActionButton(closeButton, title: "关闭", symbol: "xmark")
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)

        controlsStack.axis = .horizontal
        controlsStack.spacing = 12
        controlsStack.alignment = .fill
        controlsStack.distribution = .fillEqually
        controlsStack.translatesAutoresizingMaskIntoConstraints = false
        controlsStack.addArrangedSubview(torchButton)
        controlsStack.addArrangedSubview(albumButton)
        controlsStack.addArrangedSubview(closeButton)
        view.addSubview(controlsStack)

        let focusGesture = UITapGestureRecognizer(target: self, action: #selector(focusTapped(_:)))
        focusGesture.cancelsTouchesInView = false
        focusGesture.delegate = self
        view.addGestureRecognizer(focusGesture)

        NSLayoutConstraint.activate([
            titleBanner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 20),
            titleBanner.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            titleBanner.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),

            hintLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            hintLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            hintLabel.bottomAnchor.constraint(equalTo: controlsStack.topAnchor, constant: -28),

            permissionButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            permissionButton.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -16),

            controlsStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            controlsStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            controlsStack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -18),
            controlsStack.heightAnchor.constraint(equalToConstant: 48)
        ])
    }

    private func configureActionButton(_ button: UIButton, title: String, symbol: String) {
        var config = UIButton.Configuration.plain()
        config.title = title
        config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        config.imagePadding = 6
        config.baseForegroundColor = .white
        config.background.backgroundColor = UIColor.white.withAlphaComponent(0.16)
        config.background.cornerRadius = 12
        config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
        button.configuration = config
    }

    private func scanFrameRect(in bounds: CGRect) -> CGRect {
        let side = min(bounds.width, bounds.height) * 0.68
        return CGRect(
            x: (bounds.width - side) / 2,
            y: (bounds.height - side) / 2 - 22,
            width: side,
            height: side
        )
    }

    private func updateReticle() {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let hole = scanFrameRect(in: bounds)

        let maskPath = UIBezierPath(rect: bounds)
        maskPath.append(UIBezierPath(roundedRect: hole, cornerRadius: 14).reversing())
        dimLayer.path = maskPath.cgPath
        dimLayer.frame = bounds

        frameLayer.path = UIBezierPath(roundedRect: hole, cornerRadius: 14).cgPath
        frameLayer.frame = bounds

        cornerLayer.path = cornerBracketsPath(in: hole, radius: 14, length: 26).cgPath
        cornerLayer.frame = bounds
    }

    private func cornerBracketsPath(in r: CGRect, radius: CGFloat, length: CGFloat) -> UIBezierPath {
        let path = UIBezierPath()
        // 左上
        path.move(to: CGPoint(x: r.minX, y: r.minY + length))
        path.addLine(to: CGPoint(x: r.minX, y: r.minY + radius))
        path.addArc(withCenter: CGPoint(x: r.minX + radius, y: r.minY + radius), radius: radius, startAngle: .pi, endAngle: 1.5 * .pi, clockwise: true)
        path.addLine(to: CGPoint(x: r.minX + length, y: r.minY))
        // 右上
        path.move(to: CGPoint(x: r.maxX - length, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX - radius, y: r.minY))
        path.addArc(withCenter: CGPoint(x: r.maxX - radius, y: r.minY + radius), radius: radius, startAngle: 1.5 * .pi, endAngle: 2 * .pi, clockwise: true)
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY + length))
        // 左下
        path.move(to: CGPoint(x: r.minX, y: r.maxY - length))
        path.addLine(to: CGPoint(x: r.minX, y: r.maxY - radius))
        path.addArc(withCenter: CGPoint(x: r.minX + radius, y: r.maxY - radius), radius: radius, startAngle: .pi, endAngle: 0.5 * .pi, clockwise: false)
        path.addLine(to: CGPoint(x: r.minX + length, y: r.maxY))
        // 右下
        path.move(to: CGPoint(x: r.maxX - length, y: r.maxY))
        path.addLine(to: CGPoint(x: r.maxX - radius, y: r.maxY))
        path.addArc(withCenter: CGPoint(x: r.maxX - radius, y: r.maxY - radius), radius: radius, startAngle: 0.5 * .pi, endAngle: 0, clockwise: false)
        path.addLine(to: CGPoint(x: r.maxX, y: r.maxY - length))
        return path
    }

    private func flashHint(_ text: String) {
        hintLabel.text = text
        hintLabel.textColor = .systemYellow
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            guard let self, self.hintLabel.text == text else { return }
            self.hintLabel.text = Self.defaultHint
            self.hintLabel.textColor = UIColor.white.withAlphaComponent(0.92)
        }
    }

    // MARK: - Camera Setup

    private func configureCamera() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startCaptureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.startCaptureSession()
                    } else {
                        self.showCameraUnavailable(message: "未开启相机权限，可开启权限或直接点「相册识别」读取二维码图片", allowSettings: true)
                    }
                }
            }
        case .denied, .restricted:
            showCameraUnavailable(message: "相机权限已关闭，请前往系统设置开启，或点下方「相册识别」选图", allowSettings: true)
        @unknown default:
            showCameraUnavailable(message: "当前设备无法访问相机，可点下方「相册识别」读取二维码图片", allowSettings: false)
        }
    }

    private func showCameraUnavailable(message: String, allowSettings: Bool) {
        hintLabel.text = message
        permissionButton.isHidden = !allowSettings
    }

    private func startCaptureSession() {
        permissionButton.isHidden = true
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            if self.session.canSetSessionPreset(.hd1920x1080) {
                self.session.sessionPreset = .hd1920x1080
            } else {
                self.session.sessionPreset = .high
            }

            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input) else {
                self.session.commitConfiguration()
                DispatchQueue.main.async {
                    self.showCameraUnavailable(message: "当前环境无可用后置相机（如模拟器），请使用下方「相册识别」选图扫码", allowSettings: false)
                }
                return
            }

            if self.session.inputs.isEmpty {
                self.session.addInput(input)
            }
            self.captureDevice = device

            let output = AVCaptureMetadataOutput()
            if self.session.canAddOutput(output) {
                self.session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                if output.availableMetadataObjectTypes.contains(.qr) {
                    output.metadataObjectTypes = [.qr]
                }
            }

            self.session.commitConfiguration()

            do {
                try device.lockForConfiguration()
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                if device.isLowLightBoostSupported {
                    device.automaticallyEnablesLowLightBoostWhenAvailable = true
                }
                self.applyNearFocusZoom(device)
                device.unlockForConfiguration()
            } catch {}

            DispatchQueue.main.async {
                let preview = AVCaptureVideoPreviewLayer(session: self.session)
                preview.videoGravity = .resizeAspectFill
                preview.frame = self.view.bounds
                self.view.layer.insertSublayer(preview, at: 0)
                self.previewLayer = preview
                self.updateReticle()
                self.torchButton.isEnabled = device.hasTorch
                self.torchButton.alpha = device.hasTorch ? 1.0 : 0.45
            }

            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    /// 适配 Pro 机型较远最近对焦距离：自动适度放大，站在对焦距离外即可清晰拍满车机二维码。
    private func applyNearFocusZoom(_ device: AVCaptureDevice) {
        let minimumFocus = Float(device.minimumFocusDistance)
        guard minimumFocus > 0 else { return }
        let halfFOV = device.activeFormat.videoFieldOfView * .pi / 360
        guard halfFOV > 0 else { return }
        let codeDistance = (20 / 0.68) / tan(halfFOV)
        guard codeDistance > 0, codeDistance < minimumFocus else { return }
        let zoom = min(CGFloat(minimumFocus / codeDistance), device.activeFormat.videoMaxZoomFactor, 3.0)
        device.videoZoomFactor = max(1.0, zoom)
    }

    // MARK: - Actions & Focus

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var current: UIView? = touch.view
        while let view = current {
            if view is UIControl { return false }
            current = view.superview
        }
        return true
    }

    @objc private func focusTapped(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended,
              let previewLayer,
              previewLayer.bounds.width > 0,
              previewLayer.bounds.height > 0 else { return }
        let point = recognizer.location(in: view)
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
        showFocusIndicator(at: point)
        sessionQueue.async { [weak self] in
            guard let device = self?.captureDevice else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = point.x.isFinite ? devicePoint : CGPoint(x: 0.5, y: 0.5) }
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = devicePoint }
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            } catch {}
        }
    }

    private func showFocusIndicator(at point: CGPoint) {
        let size: CGFloat = 56
        focusLayer.removeAllAnimations()
        focusLayer.frame = CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
        focusLayer.path = UIBezierPath(roundedRect: focusLayer.bounds, cornerRadius: 6).cgPath
        focusLayer.opacity = 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
            self?.focusLayer.opacity = 0
        }
    }

    @objc private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    @objc private func closeTapped() {
        setTorch(enabled: false)
        dismiss(animated: true)
    }

    @objc private func torchTapped() {
        setTorch(enabled: !torchOn)
    }

    private func setTorch(enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.captureDevice, device.hasTorch else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if enabled, device.isTorchModeSupported(.on) {
                    try device.setTorchModeOn(level: 1.0)
                    self.torchOn = true
                } else {
                    device.torchMode = .off
                    self.torchOn = false
                }
            } catch {
                self.torchOn = false
            }
            let active = self.torchOn
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let symbol = active ? "flashlight.on.fill" : "flashlight.off.fill"
                self.torchButton.configuration?.image = UIImage(
                    systemName: symbol,
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
                )
                self.torchButton.configuration?.background.backgroundColor = active
                    ? UIColor.systemCyan.withAlphaComponent(0.85)
                    : UIColor.white.withAlphaComponent(0.16)
            }
        }
    }

    // MARK: - Album QR Recognition

    @objc private func albumTapped() {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider,
              provider.canLoadObject(ofClass: UIImage.self) else { return }
        provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            let messages = (object as? UIImage).map(Self.decodeQRMessages(in:)) ?? []
            DispatchQueue.main.async {
                guard let self else { return }
                guard !messages.isEmpty else {
                    self.flashHint("所选图片中未识别到二维码，请换一张清晰的二维码照片")
                    return
                }
                self.consumeCandidateMessages(messages)
            }
        }
    }

    private static func decodeQRMessages(in image: UIImage) -> [String] {
        guard let ciImage = CIImage(image: image) ?? image.cgImage.map({ CIImage(cgImage: $0) }) else { return [] }
        let detector = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        )
        let features = detector?.features(in: ciImage) as? [CIQRCodeFeature] ?? []
        return features.compactMap(\.messageString).filter { !$0.isEmpty }
    }

    // MARK: - Metadata Callback

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !delivered, Date() >= cooldownUntil else { return }
        let codes = metadataObjects
            .compactMap { $0 as? AVMetadataMachineReadableCodeObject }
            .filter { $0.type == .qr && !($0.stringValue ?? "").isEmpty }
        guard !codes.isEmpty else { return }

        let hole = scanFrameRect(in: view.bounds)
        let center = CGPoint(x: hole.midX, y: hole.midY)
        let sortedMessages = codes
            .sorted { distance(of: $0, to: center) < distance(of: $1, to: center) }
            .compactMap(\.stringValue)
        consumeCandidateMessages(sortedMessages)
    }

    private func distance(of code: AVMetadataMachineReadableCodeObject, to point: CGPoint) -> CGFloat {
        guard let previewLayer,
              let transformed = previewLayer.transformedMetadataObject(for: code) else {
            return .greatestFiniteMagnitude
        }
        return hypot(transformed.bounds.midX - point.x, transformed.bounds.midY - point.y)
    }

    private func consumeCandidateMessages(_ messages: [String]) {
        guard !delivered else { return }
        var firstError: Error?
        for raw in messages {
            do {
                let parsed = try ZeehoWiFiQRCode(raw: raw)
                delivered = true
                setTorch(enabled: false)
                sessionQueue.async { [weak self] in
                    self?.session.stopRunning()
                }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                dismiss(animated: true) { [onScanned] in
                    onScanned?(parsed)
                }
                return
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError {
            cooldownUntil = Date().addingTimeInterval(1.6)
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            flashHint(firstError.localizedDescription)
        }
    }
}
