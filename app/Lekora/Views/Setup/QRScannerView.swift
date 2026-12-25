import SwiftUI
import AVFoundation
import AudioToolbox

/// Why the camera can't be used.
public enum ScannerProblem: Equatable {
    /// Camera access is off for Lekora.
    case accessOff
    /// No camera, or it can't be started.
    case noCamera
}

/// Scanning the pairing code: the camera with a frame to aim with, Paste Code always in reach, and a way on when
/// the camera can't be used.
struct PairingScannerPage: View {
    let onCode: (String) -> Void
    let onPaste: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var problem: ScannerProblem?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            QRScannerView(onCodeScanned: onCode, onProblem: { problem = $0 })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .accessibilityHidden(true)
            ScannerOverlay(problem: problem, close: { dismiss() }, paste: {
                dismiss()
                onPaste()
            })
        }
        // Over the camera, or black: always the dark look.
        .environment(\.colorScheme, .dark)
        .tint(LK.Palette.accent)
    }
}

/// What's drawn over the camera.
struct ScannerOverlay: View {
    let problem: ScannerProblem?
    let close: () -> Void
    let paste: () -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { space in
            let side = min(space.size.width - 96, space.size.height * 0.4, 280)
            ZStack {
                if problem == nil {
                    // Above the middle: the words and the button need the room under it.
                    ScannerFrame(side: side)
                        .position(x: space.size.width / 2, y: space.size.height * 0.4)
                }
                VStack(spacing: LK.Spacing.lg) {
                    HStack {
                        Spacer()
                        Button(action: close) {
                            Image(systemName: "xmark")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .accessibilityLabel("Close")
                    }
                    if let problem {
                        ScrollView {
                            problemCard(problem).padding(.top, LK.Spacing.xxl)
                                .padding(.bottom, typeSize.isAccessibilitySize ? LK.Spacing.xl : 0)
                        }
                        .lkFadedBottom(typeSize.isAccessibilitySize)
                        .scrollBounceBehavior(.basedOnSize)
                    } else {
                        Spacer()
                        // Clear glass over the camera, with dimming for legibility (per Apple's guidance).
                        Text("Point at the square code on the machine Hermes runs on")
                            .font(LK.Typography.callout.weight(.medium))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, LK.Spacing.lg)
                            .padding(.vertical, LK.Spacing.md)
                            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
                            .glassEffect(.clear, in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
                    }
                    if problem == .accessOff {
                        LKPrimaryButton("Open Settings", systemImage: "gear") {
                            #if os(iOS)
                            if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                            #endif
                        }
                    }
                    if problem == .noCamera {
                        LKPrimaryButton("Paste Code", systemImage: "doc.on.clipboard", action: paste)
                    } else {
                        LKSecondaryButton("Paste Code", systemImage: "doc.on.clipboard", action: paste)
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // clear of the frame
                .padding(LK.Spacing.lg)
            }
        }
    }

    private func problemCard(_ problem: ScannerProblem) -> some View {
        let words = ScannerWords.problem(problem)
        return LKEmpty(words.title, words.text, symbol: words.symbol, tint: LK.Palette.warning)
            .lkSoftCard(padding: 0)
    }
}

enum ScannerWords {
    static func problem(_ problem: ScannerProblem) -> (title: String, text: String, symbol: String) {
        switch problem {
        case .accessOff:
            return ("Camera Access Is Off", "To scan the code, turn on Camera for Lekora in Settings. Or copy the link shown under the code and tap Paste Code.", "camera.fill")
        case .noCamera:
            return ("The Camera Isn't Available", "You can pair without it: copy the link shown under the code, then tap Paste Code.", "camera.fill")
        }
    }
}

/// A clear square with round corners marked, the rest of the picture dimmed.
private struct ScannerFrame: View {
    let side: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 32, style: .continuous)
        ZStack {
            Rectangle()
                .fill(.black.opacity(0.5))
                .frame(width: 3000, height: 3000)
                .overlay { shape.frame(width: side, height: side).blendMode(.destinationOut) }
                .compositingGroup()
            // Only the corners: the middle of each side stays open.
            shape.stroke(.white, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .frame(width: side, height: side)
                .mask {
                    ZStack {
                        Rectangle().frame(width: side + 10, height: side + 10)
                        Rectangle().frame(width: side * 0.5, height: side + 20).blendMode(.destinationOut)
                        Rectangle().frame(width: side + 20, height: side * 0.5).blendMode(.destinationOut)
                    }
                    .compositingGroup()
                }
        }
        .frame(width: side, height: side)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

#if os(iOS)
public struct QRScannerView: UIViewControllerRepresentable {
    public var onCodeScanned: (String) -> Void
    /// The camera can't be used, and why (called on the main thread).
    public var onProblem: (ScannerProblem) -> Void
    @Environment(\.presentationMode) var presentationMode

    public init(onCodeScanned: @escaping (String) -> Void, onProblem: @escaping (ScannerProblem) -> Void) {
        self.onCodeScanned = onCodeScanned
        self.onProblem = onProblem
    }

    public func makeUIViewController(context: Context) -> ScannerViewController {
        let controller = ScannerViewController()
        controller.delegate = context.coordinator
        controller.onProblem = onProblem
        return controller
    }

    public func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {}

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let parent: QRScannerView
        private var hasScanned = false

        init(parent: QRScannerView) {
            self.parent = parent
        }

        public func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard !hasScanned else { return }
            if let metadataObject = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
               let stringValue = metadataObject.stringValue {
                hasScanned = true
                NSLog("LekoraCamera: QR code scanned")  // never the code itself: it pairs a phone
                AudioServicesPlaySystemSound(SystemSoundID(kSystemSoundID_Vibrate))
                DispatchQueue.main.async {
                    self.parent.onCodeScanned(stringValue)
                    self.parent.presentationMode.wrappedValue.dismiss()
                }
            }
        }
    }
}

final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }
    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }
}

public class ScannerViewController: UIViewController {
    private let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "app.lekora.cameraQueue")
    private let previewView = CameraPreviewView()
    weak var delegate: AVCaptureMetadataOutputObjectsDelegate?
    var onProblem: ((ScannerProblem) -> Void)?

    public override func loadView() {
        self.view = previewView
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        previewView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        previewView.previewLayer.videoGravity = .resizeAspectFill

        NSLog("LekoraCamera: viewDidLoad, bounds=\(view.bounds)")
        checkPermissionsAndSetup()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let connection = previewView.previewLayer.connection {
            if connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90  // portrait
            }
            connection.isEnabled = true
        }
        NSLog("LekoraCamera: viewDidLayoutSubviews, bounds=\(view.bounds), isRunning=\(captureSession.isRunning), connection=\(String(describing: previewView.previewLayer.connection))")
    }

    private func checkPermissionsAndSetup() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        NSLog("LekoraCamera: camera authorization status = %ld", status.rawValue)
        switch status {
        case .authorized:
            setupSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                NSLog("LekoraCamera: requestAccess result = %d", granted)
                if granted {
                    self?.setupSession()
                } else {
                    DispatchQueue.main.async {
                        self?.onProblem?(.accessOff)
                    }
                }
            }
        default:
            // After this update, as it's called while the page is being made.
            DispatchQueue.main.async { [weak self] in self?.onProblem?(.accessOff) }
        }
    }

    private func setupSession() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            NSLog("LekoraCamera: setupSession running on background queue")
            self.captureSession.beginConfiguration()

            if self.captureSession.canSetSessionPreset(.high) {
                self.captureSession.sessionPreset = .high
            }

            // Prefer multi-lens cameras: they switch to the ultra-wide (macro) lens
            // when the code is close. The plain wide lens can't focus nearer than
            // ~20 cm on Pro iPhones, which forced people to hold the phone far away.
            // Devices come back in the order listed here.
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [
                    .builtInTripleCamera,
                    .builtInDualWideCamera,
                    .builtInDualCamera,
                    .builtInWideAngleCamera
                ],
                mediaType: .video,
                position: .back
            )

            guard let device = discovery.devices.first ?? AVCaptureDevice.default(for: .video) else {
                self.captureSession.commitConfiguration()
                NSLog("LekoraCamera: ERROR - No back camera found")
                DispatchQueue.main.async {
                    self.onProblem?(.noCamera)
                }
                return
            }
            NSLog("LekoraCamera: Selected camera: %@", device.localizedName)

            guard let input = try? AVCaptureDeviceInput(device: device), self.captureSession.canAddInput(input) else {
                self.captureSession.commitConfiguration()
                NSLog("LekoraCamera: ERROR - Cannot add camera input")
                DispatchQueue.main.async {
                    self.onProblem?(.noCamera)
                }
                return
            }
            self.captureSession.addInput(input)
            Self.configureForCloseScanning(device)

            let output = AVCaptureMetadataOutput()
            guard self.captureSession.canAddOutput(output) else {
                self.captureSession.commitConfiguration()
                NSLog("LekoraCamera: ERROR - Cannot add metadata output")
                DispatchQueue.main.async {
                    self.onProblem?(.noCamera)
                }
                return
            }
            self.captureSession.addOutput(output)
            output.setMetadataObjectsDelegate(self.delegate, queue: DispatchQueue.main)

            if output.availableMetadataObjectTypes.contains(.qr) {
                output.metadataObjectTypes = [.qr]
                NSLog("LekoraCamera: Metadata output configured for .qr")
            } else {
                NSLog("LekoraCamera: WARNING - .qr not in availableMetadataObjectTypes")
            }

            self.captureSession.commitConfiguration()
            NSLog("LekoraCamera: commitConfiguration finished")

            // Attach session to previewLayer AFTER inputs have been added
            DispatchQueue.main.async {
                self.previewView.previewLayer.session = self.captureSession
                if let connection = self.previewView.previewLayer.connection {
                    connection.isEnabled = true
                    if connection.isVideoRotationAngleSupported(90) {
                        connection.videoRotationAngle = 90  // portrait
                    }
                    NSLog("LekoraCamera: previewLayer attached with connection: isEnabled=%d", connection.isEnabled)
                } else {
                    NSLog("LekoraCamera: WARNING - previewLayer.connection is still nil after session assignment")
                }
                self.view.setNeedsLayout()
                self.view.layoutIfNeeded()
            }

            self.captureSession.startRunning()
            NSLog("LekoraCamera: captureSession.startRunning finished, isRunning=%d", self.captureSession.isRunning)

        }
    }


    /// Frames like the Camera app's "1x" and favours near focus, as Apple
    /// recommends for code scanning.
    private static func configureForCloseScanning(_ device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            // On multi-lens cameras zoom 1.0 is the ultra-wide view, which makes the
            // code tiny. Zooming to the first switch-over point gives normal framing
            // while still letting the system swap to the macro lens up close.
            if let mainLensZoom = device.virtualDeviceSwitchOverVideoZoomFactors.first {
                device.videoZoomFactor = min(CGFloat(truncating: mainLensZoom), device.activeFormat.videoMaxZoomFactor)
            }
            if device.isAutoFocusRangeRestrictionSupported {
                device.autoFocusRangeRestriction = .near
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            NSLog("LekoraCamera: using %@, zoom=%.2f, minFocus=%ldmm",
                  device.localizedName, device.videoZoomFactor, device.minimumFocusDistance)
        } catch {
            NSLog("LekoraCamera: could not configure focus: %@", error.localizedDescription)
        }
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        sessionQueue.async { [weak self] in
            if self?.captureSession.isRunning == false {
                self?.captureSession.startRunning()
                NSLog("LekoraCamera: viewWillAppear resumed captureSession")
            }
        }
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [weak self] in
            if self?.captureSession.isRunning == true {
                self?.captureSession.stopRunning()
                NSLog("LekoraCamera: viewWillDisappear stopped captureSession")
            }
        }
    }
}
#else
// Fallback for macOS previews or test targets
public struct QRScannerView: View {
    public var onCodeScanned: (String) -> Void
    public init(onCodeScanned: @escaping (String) -> Void, onProblem: @escaping (ScannerProblem) -> Void) {
        self.onCodeScanned = onCodeScanned
    }
    public var body: some View {
        Text("Camera QR Scanning available on iOS devices.")
            .padding()
    }
}
#endif
