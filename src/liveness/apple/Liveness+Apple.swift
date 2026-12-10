#if os(iOS)
// iOS's liveness capture: the front camera at 640×480, turned upright and mirrored; Vision's face
// landmarks on every other frame; AVAssetWriter's fragmented MP4, a chunk a `chunkSeconds`; and a
// full-screen UIKit screen over the app (as OmniCamera's picker is), the picture in a 3:4 frame with
// the app's guide over it.

import AVFoundation
import CoreText
import Foundation
import UIKit
import UniformTypeIdentifiers
import Vision

let platformLiveCameraAvailable = true

@MainActor func openPlatformLiveCamera(_ options: LiveCameraOptions, overlay: LiveOverlay,
                                       onEvent: @escaping @MainActor (LiveCameraEvent) -> Void) -> (any LiveCameraSession)? {
    guard let host = LiveCameraController.topViewController() else { return nil }
    let screen = LiveCameraController(options: options, overlay: overlay, onEvent: onEvent)
    screen.modalPresentationStyle = .fullScreen
    host.present(screen, animated: true)
    return screen
}

@MainActor
final class LiveCameraController: UIViewController, LiveCameraSession {
    private let options: LiveCameraOptions
    private var onEvent: (@MainActor (LiveCameraEvent) -> Void)?
    private let capture: LiveCapture
    private var overlay: LiveOverlay
    private var ticker: CADisplayLink?
    private var wasIdleTimerDisabled = false
    private var started = false

    private let preview = AVCaptureVideoPreviewLayer()
    private let guide = CAShapeLayer()
    private let outline = CAShapeLayer()
    private let progress = CAShapeLayer()
    private let washView = UIView()
    private let wipeView = UIView()
    private let prompt = UILabel()
    private let closeButton = UIButton(type: .system)

    init(options: LiveCameraOptions, overlay: LiveOverlay, onEvent: @escaping @MainActor (LiveCameraEvent) -> Void) {
        self.options = options
        self.overlay = overlay
        self.onEvent = onEvent
        self.capture = LiveCapture(options: options)
        super.init(nibName: nil, bundle: nil)
        capture.onEvent = { [weak self] event in self?.emit(event) }
    }

    required init?(coder: NSCoder) { nil }

    override var prefersStatusBarHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }

    override func viewDidLoad() {
        super.viewDidLoad()
        let style = options.style
        view.backgroundColor = Self.colour(style.background)
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        guide.fillColor = Self.colour(style.background).cgColor
        guide.fillRule = .evenOdd
        view.layer.addSublayer(guide)
        for (layer, colour) in [(outline, style.track), (progress, style.progress)] {
            layer.fillColor = nil
            layer.strokeColor = Self.colour(colour).cgColor
            layer.lineWidth = CGFloat(style.ringWidth)
            layer.lineCap = .round
            view.layer.addSublayer(layer)
        }
        washView.isUserInteractionEnabled = false
        washView.isHidden = true
        washView.addSubview(wipeView)
        view.addSubview(washView)
        prompt.font = Self.promptFont(style.fontFamily)
        prompt.adjustsFontForContentSizeCategory = true
        prompt.adjustsFontSizeToFitWidth = true
        prompt.minimumScaleFactor = 0.7
        prompt.textAlignment = .center
        prompt.numberOfLines = 2
        prompt.textColor = Self.colour(style.ink)
        prompt.accessibilityTraits = .updatesFrequently
        view.addSubview(prompt)
        closeButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)),
                             for: .normal)
        closeButton.tintColor = Self.colour(style.ink)
        closeButton.accessibilityLabel = options.closeLabel
        closeButton.addAction(UIAction { [weak self] _ in self?.emit(.cancelled) }, for: .touchUpInside)
        view.addSubview(closeButton)
        NotificationCenter.default.addObserver(self, selector: #selector(resigned),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        render()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        let ticker = CADisplayLink(target: self, selector: #selector(tick))
        ticker.add(to: .main, forMode: .common)
        self.ticker = ticker
        Task { await start() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let layout = self.layout
        // Without implicit animations: the picture's frame and the guide's path move together, or the
        // picture slides under a guide already in place.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.frame = Self.cg(layout.picture)
        CATransaction.commit()
        washView.frame = view.bounds
        closeButton.frame = Self.cg(layout.close)
        prompt.frame = Self.cg(layout.prompt)
        render()
    }

    /// The shared layout (Liveness.swift), for this screen.
    private var layout: LiveLayout {
        let size = view.bounds.size, safe = view.safeAreaInsets
        return LiveLayout(width: Double(size.width), height: Double(size.height), top: Double(safe.top),
                          bottom: Double(safe.bottom), aspect: Double(options.width) / Double(options.height))
    }

    private static func cg(_ r: LiveRect) -> CGRect { CGRect(x: r.left, y: r.top, width: r.width, height: r.height) }

    /// Semibold in the app's family when it's there (a variable font set by its weight axis), else the
    /// system's; following the reader's text size, as title 3.
    private static func promptFont(_ family: String?) -> UIFont {
        let size: CGFloat = 20
        var font = UIFont.systemFont(ofSize: size, weight: .semibold)
        if let family, !UIFont.fontNames(forFamilyName: family).isEmpty {
            let weightAxis = 0x7767_6874 // 'wght'
            let descriptor = UIFontDescriptor(fontAttributes: [
                .family: family,
                .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold.rawValue],
                UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): [weightAxis: 600],
            ])
            font = UIFont(descriptor: descriptor, size: size)
        }
        return UIFontMetrics(forTextStyle: .title3).scaledFont(for: font, maximumPointSize: 28)
    }

    private func start() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { return emit(.failed(.denied)) }
        default: return emit(.failed(.denied))
        }
        guard onEvent != nil else { return }
        guard let session = capture.configure() else { return emit(.failed(.unavailable)) }
        preview.session = session
        if let connection = preview.connection { LiveCapture.upright(connection) }
        capture.run()
    }

    // MARK: LiveCameraSession

    func update(_ overlay: LiveOverlay) {
        self.overlay = overlay
        render()
    }

    func startRecording() { capture.startRecording() }

    func finishRecording() { capture.finishRecording() }

    func close() {
        onEvent = nil
        ticker?.invalidate()
        ticker = nil
        if started { UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled }
        NotificationCenter.default.removeObserver(self)
        capture.stop()
        if presentingViewController != nil { dismiss(animated: true) }
    }

    // MARK: Showing

    private func emit(_ event: LiveCameraEvent) { onEvent?(event) }

    @objc private func tick() { emit(.tick) }

    @objc private func resigned() { emit(.interrupted) }

    private func render() {
        guard isViewLoaded else { return }
        prompt.text = overlay.prompt
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let oval = overlay.oval {
            // One oval for the hole and the ring. The ring is stroked on an oval half its width bigger,
            // so it lies wholly outside the hole: the picture's edge is the ring's inner edge.
            let rect = Self.cg(layout.onScreen(oval, recordingWidth: Double(options.width)))
            let path = UIBezierPath(rect: view.bounds)
            path.append(UIBezierPath(ovalIn: rect))
            guide.path = path.cgPath
            let half = CGFloat(options.style.ringWidth) / 2
            outline.path = Self.ovalFromTop(rect.insetBy(dx: -half, dy: -half))
            progress.path = outline.path
            let near = max(0, min(1, overlay.progress))
            progress.strokeEnd = near
            progress.isHidden = near == 0
        } else {
            guide.path = nil
            outline.path = nil
            progress.path = nil
        }
        CATransaction.commit()
        if let wash = overlay.wash, wash.count == 3 {
            let before = overlay.washBefore.flatMap { $0.count == 3 ? $0 : nil } ?? wash
            washView.isHidden = false
            washView.alpha = overlay.wipe < 1 ? 0.75 : 0.9
            washView.backgroundColor = Self.colour(before)
            wipeView.backgroundColor = Self.colour(wash)
            wipeView.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: view.bounds.height * max(0, min(1, overlay.wipe)))
        } else {
            washView.isHidden = true
        }
    }

    private static func colour(_ rgb: [Int]) -> UIColor {
        UIColor(red: CGFloat(rgb[0]) / 255, green: CGFloat(rgb[1]) / 255, blue: CGFloat(rgb[2]) / 255, alpha: 1)
    }

    private static func colour(_ hex: Int) -> UIColor {
        colour([(hex >> 16) & 0xFF, (hex >> 8) & 0xFF, hex & 0xFF])
    }

    /// An oval starting at its top and going clockwise, so the ring fills from the top.
    private static func ovalFromTop(_ rect: CGRect) -> CGPath {
        let circle = UIBezierPath(arcCenter: .zero, radius: 1, startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: true)
        circle.apply(CGAffineTransform(translationX: rect.midX, y: rect.midY).scaledBy(x: rect.width / 2, y: rect.height / 2))
        return circle.cgPath
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

/// The camera, its frames' faces, and the recording, on a queue of their own. What they find goes to
/// the main queue in the order found.
final class LiveCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVAssetWriterDelegate, @unchecked Sendable {
    @MainActor var onEvent: (LiveCameraEvent) -> Void = { _ in }

    private let options: LiveCameraOptions
    private let queue = DispatchQueue(label: "omni.liveness")
    private let session = AVCaptureSession()
    // Touched on `queue` alone, but for `header`, on the writer's.
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var recording = false
    private var firstTime: Double?
    private var header: Data?
    private var frameCount = 0

    init(options: LiveCameraOptions) {
        self.options = options
    }

    /// The front camera, upright and mirrored, and the writer started ahead (its first start takes most
    /// of a second, which would come off the recording's start).
    @MainActor func configure() -> AVCaptureSession? {
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let cameraInput = try? AVCaptureDeviceInput(device: camera) else { return nil }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(cameraInput) else { return nil }
        session.addInput(cameraInput)
        if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        guard session.canAddOutput(output) else { return nil }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: queue)
        if let connection = output.connection(with: .video) {
            Self.upright(connection)
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = true
            }
        }
        if (try? camera.lockForConfiguration()) != nil {
            let frame = CMTime(value: 1, timescale: CMTimeScale(options.framesPerSecond))
            camera.activeVideoMinFrameDuration = frame
            camera.activeVideoMaxFrameDuration = frame
            if camera.isExposureModeSupported(.continuousAutoExposure) { camera.exposureMode = .continuousAutoExposure }
            if camera.isFocusModeSupported(.continuousAutoFocus) { camera.focusMode = .continuousAutoFocus }
            if camera.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { camera.whiteBalanceMode = .continuousAutoWhiteBalance }
            camera.unlockForConfiguration()
        }
        queue.async { self.prepareWriter() }
        return session
    }

    /// Portrait: the sensor's landscape turned a quarter.
    static func upright(_ connection: AVCaptureConnection) {
        if #available(iOS 17, *) {
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
        } else if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
    }

    @MainActor func run() {
        queue.async {
            self.session.startRunning()
            let event: LiveCameraEvent = self.session.isRunning ? .started : .failed(.unavailable)
            self.emit(event)
        }
    }

    /// Waits for the writer, so what the app takes as the recording's start is its first frame's.
    @MainActor func startRecording() {
        queue.sync {
            guard let writer, writer.status == .writing, !recording else { return }
            writer.startSession(atSourceTime: .zero)
            firstTime = nil
            recording = true
        }
    }

    /// The writer hands over its last, partial chunk before it finishes: then `recordingFinished`.
    @MainActor func finishRecording() {
        queue.async {
            self.recording = false
            guard let writer = self.writer, writer.status == .writing else { return self.emit(.failed(.failed)) }
            self.input?.markAsFinished()
            writer.finishWriting { self.emit(writer.status == .completed ? .recordingFinished : .failed(.failed)) }
        }
    }

    @MainActor func stop() {
        queue.async {
            self.recording = false
            if self.writer?.status == .writing { self.writer?.cancelWriting() }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func emit(_ event: LiveCameraEvent) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.onEvent(event) } }
    }

    private func prepareWriter() {
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4CMAFCompliant
        writer.preferredOutputSegmentInterval = CMTime(seconds: Double(options.chunkSeconds), preferredTimescale: 1)
        writer.initialSegmentStartTime = .zero
        writer.delegate = self
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: options.width,
            AVVideoHeightKey: options.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: options.bitRate],
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { return }
        writer.add(input)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        self.input = input
        self.writer = writer
        writer.startWriting()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = sampleBuffer.imageBuffer else { return }
        if recording, let input, let adaptor, input.isReadyForMoreMediaData {
            let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
            let first = firstTime ?? time
            firstTime = first
            adaptor.append(pixels, withPresentationTime: CMTime(seconds: time - first, preferredTimescale: 600))
        }
        // Every other frame is enough to follow a face, and keeps the queue ahead of the camera.
        frameCount += 1
        guard frameCount % 2 == 0 else { return }
        emit(.faces(faces(in: pixels)))
    }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType: AVAssetSegmentType,
                     segmentReport: AVAssetSegmentReport?) {
        if segmentType == .initialization {
            header = segmentData
            return
        }
        guard let header else { return }
        emit(.chunk(header: header, segment: segmentData))
    }

    /// The frame's faces, by Vision, in the recording's pixels.
    private func faces(in pixels: CVPixelBuffer) -> LiveFaces {
        let request = VNDetectFaceLandmarksRequest()
        try? VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([request])
        let found = (request.results ?? []).filter { $0.confidence >= 0.5 }
        guard found.count == 1, let face = found.first else { return found.isEmpty ? .none : .several }
        guard let marks = face.landmarks else { return .none }
        let width = Double(options.width), height = Double(options.height)
        let size = CGSize(width: width, height: height)
        // Vision's origin is the bottom left; the recording's the top.
        func points(_ region: VNFaceLandmarkRegion2D?) -> [LivePoint] {
            (region?.pointsInImage(imageSize: size) ?? []).map { LivePoint(x: Double($0.x), y: height - Double($0.y)) }
        }
        func centre(_ points: [LivePoint]) -> LivePoint? {
            points.isEmpty ? nil : LivePoint(x: points.map(\.x).reduce(0, +) / Double(points.count),
                                             y: points.map(\.y).reduce(0, +) / Double(points.count))
        }
        guard let one = centre(points(marks.leftPupil)) ?? centre(points(marks.leftEye)),
              let other = centre(points(marks.rightPupil)) ?? centre(points(marks.rightEye)),
              let nose = centre(points(marks.nose)), let mouth = centre(points(marks.outerLips)) else { return .none }
        let b = face.boundingBox
        let box = LiveRect(left: b.minX * width, top: (1 - b.maxY) * height, width: b.width * width, height: b.height * height)
        let outline = points(marks.faceContour).map(\.x)
        return .one(LiveFace(box: box, leftEye: one.x <= other.x ? one : other, rightEye: one.x <= other.x ? other : one,
                             nose: nose, mouth: mouth, leftmost: outline.min() ?? box.left,
                             rightmost: outline.max() ?? box.left + box.width))
    }
}
#endif
