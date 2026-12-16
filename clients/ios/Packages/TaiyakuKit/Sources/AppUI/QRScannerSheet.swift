#if canImport(UIKit) && canImport(AVFoundation)
import AVFoundation
import SwiftUI
import TaiyakuDesign
import UIKit

/// Camera sheet for scanning Taiyaku `taiyaku://connect` QR codes or bare `tyk_` API keys.
@MainActor
public struct QRScannerSheet: View {
    private enum ScannerState: Equatable {
        case checkingPermission
        case scanning
        case permissionDenied
        case cameraUnavailable
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.openURL) private var openURL

    private let onScanned: (String) -> Void

    @State private var scannerState: ScannerState = .checkingPermission
    @State private var didEmitScan = false
    @State private var isDismissed = false

    public init(onScanned: @escaping (String) -> Void) {
        self.onScanned = onScanned
    }

    public var body: some View {
        NavigationStack {
            Group {
                switch scannerState {
                case .checkingPermission:
                    ProgressView("Checking camera access…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                case .scanning:
                    ZStack {
                        QRCameraPreviewRepresentable(
                            onScanned: { payload in
                                handleScanned(payload)
                            },
                            onUnavailable: {
                                scannerState = .cameraUnavailable
                            }
                        )
                        .ignoresSafeArea()

                        scannerOverlay
                    }

                case .permissionDenied:
                    ContentUnavailableView {
                        Label("Camera Access Needed", systemImage: "camera.fill")
                    } description: {
                        Text("Allow camera access in Settings to scan QR codes from your Taiyaku server, or enter your server URL and API key manually.")
                    } actions: {
                        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                            Button("Open Settings") {
                                openURL(settingsURL)
                            }
                            .taiyakuGlassButtonStyle(prominent: true)
                        }
                        Button("Enter Manually") {
                            dismiss()
                        }
                        .taiyakuGlassButtonStyle(prominent: false)
                    }

                case .cameraUnavailable:
                    ContentUnavailableView {
                        Label("Camera Unavailable", systemImage: "video.slash.fill")
                    } description: {
                        Text("No camera is available on this device. Enter your server URL and API key manually instead.")
                    } actions: {
                        Button("Enter Manually") {
                            dismiss()
                        }
                        .taiyakuGlassButtonStyle(prominent: true)
                    }
                }
            }
            .navigationTitle("Scan QR Code")
            .navigationBarTitleDisplayMode(.inline)
            .modifier(ScannerNavigationBarChromeModifier(isScanning: scannerState == .scanning))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isDismissed = true
                        dismiss()
                    }
                }
            }
            .onDisappear {
                isDismissed = true
            }
            .task {
                await resolveCameraAuthorization()
            }
        }
    }

    private var scannerOverlay: some View {
        let isPadLayout = TaiyakuChromeMetrics.usesPadLayout(
            isRegularWidth: horizontalSizeClass == .regular,
            isRegularHeight: verticalSizeClass == .regular
        )

        return GeometryReader { proxy in
            let viewfinderSide = TaiyakuChromeMetrics.qrViewfinderSide(for: proxy.size)

            VStack(spacing: 12) {
                Spacer(minLength: 8)

                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(.white.opacity(0.9), lineWidth: 3)
                    .frame(width: viewfinderSide, height: viewfinderSide)
                    .shadow(color: .black.opacity(0.35), radius: 8)
                    .accessibilityHidden(true)

                Spacer(minLength: 8)

                Text("Point your camera at the QR code in Taiyaku → Account → API Keys.")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .shadow(color: .black.opacity(0.45), radius: 1.5, y: 0.5)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .taiyakuGlassSurface(
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous),
                        role: .mediaOverlay()
                    )
                    .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
                    .padding(.bottom, TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: isPadLayout))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func resolveCameraAuthorization() async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .denied, .restricted:
            scannerState = .permissionDenied
            return
        case .authorized:
            guard AVCaptureDevice.default(for: .video) != nil else {
                scannerState = .cameraUnavailable
                return
            }
            scannerState = .scanning
        case .notDetermined:
            guard AVCaptureDevice.default(for: .video) != nil else {
                scannerState = .cameraUnavailable
                return
            }
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            scannerState = granted ? .scanning : .permissionDenied
        @unknown default:
            scannerState = .permissionDenied
        }
    }

    private func handleScanned(_ payload: String) {
        guard !didEmitScan, !isDismissed else { return }
        didEmitScan = true
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        onScanned(payload)
        dismiss()
    }
}

private struct ScannerNavigationBarChromeModifier: ViewModifier {
    let isScanning: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        let base = content
            .toolbarColorScheme(isScanning ? .dark : nil, for: .navigationBar)
        if #available(iOS 26.0, *) {
            base
        } else {
            base
                .toolbarBackground(isScanning ? .visible : .automatic, for: .navigationBar)
        }
    }
}

// MARK: - Camera Preview Representable

@MainActor
private struct QRCameraPreviewRepresentable: UIViewControllerRepresentable {
    let onScanned: @MainActor @Sendable (String) -> Void
    let onUnavailable: @MainActor @Sendable () -> Void

    func makeUIViewController(context: Context) -> QRCameraPreviewViewController {
        QRCameraPreviewViewController(
            onScanned: onScanned,
            onUnavailable: onUnavailable
        )
    }

    func updateUIViewController(_ uiViewController: QRCameraPreviewViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: QRCameraPreviewViewController, coordinator: ()) {
        uiViewController.stopScanning()
    }
}

/// Manages `AVCaptureSession` configuration and QR metadata capture on a dedicated serial queue.
private final class QRScannerSessionController: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "dev.taiyaku.qrscanner.session")
    private let onScanned: @MainActor @Sendable (String) -> Void
    private let onUnavailable: @MainActor @Sendable () -> Void
    private var isConfigured = false
    private var hasScanned = false

    init(
        onScanned: @escaping @MainActor @Sendable (String) -> Void,
        onUnavailable: @escaping @MainActor @Sendable () -> Void
    ) {
        self.onScanned = onScanned
        self.onUnavailable = onUnavailable
        super.init()
    }

    func start(onReady: @escaping @MainActor @Sendable () -> Void) {
        sessionQueue.async { [self] in
            guard !hasScanned else { return }

            if !isConfigured {
                guard configureSessionOnQueue() else {
                    let onUnavailable = self.onUnavailable
                    Task { @MainActor in
                        onUnavailable()
                    }
                    return
                }
                isConfigured = true
            }

            if !session.isRunning {
                session.startRunning()
            }

            Task { @MainActor in
                onReady()
            }
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    private func configureSessionOnQueue() -> Bool {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input)
        else {
            return false
        }
        session.addInput(input)

        let metadataOutput = AVCaptureMetadataOutput()
        guard session.canAddOutput(metadataOutput) else {
            return false
        }
        session.addOutput(metadataOutput)
        metadataOutput.setMetadataObjectsDelegate(self, queue: sessionQueue)

        guard metadataOutput.availableMetadataObjectTypes.contains(.qr) else {
            return false
        }
        metadataOutput.metadataObjectTypes = [.qr]
        return true
    }

    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !hasScanned else { return }
        for object in metadataObjects {
            guard let readable = object as? AVMetadataMachineReadableCodeObject,
                  readable.type == .qr,
                  let value = readable.stringValue,
                  !value.isEmpty
            else {
                continue
            }
            hasScanned = true
            if session.isRunning {
                session.stopRunning()
            }
            let onScanned = self.onScanned
            Task { @MainActor in
                onScanned(value)
            }
            break
        }
    }
}

@MainActor
private final class QRCameraPreviewViewController: UIViewController {
    private let controller: QRScannerSessionController
    private let previewLayer: AVCaptureVideoPreviewLayer

    init(
        onScanned: @escaping @MainActor @Sendable (String) -> Void,
        onUnavailable: @escaping @MainActor @Sendable () -> Void
    ) {
        let controller = QRScannerSessionController(
            onScanned: onScanned,
            onUnavailable: onUnavailable
        )
        self.controller = controller
        let previewLayer = AVCaptureVideoPreviewLayer(session: controller.session)
        previewLayer.videoGravity = .resizeAspectFill
        self.previewLayer = previewLayer
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.layer.addSublayer(previewLayer)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        controller.start { [weak self] in
            self?.updateVideoRotation()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateVideoRotation()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        controller.stop()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer.frame = view.bounds
        updateVideoRotation()
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: any UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate { _ in
            self.updateVideoRotation()
        } completion: { _ in
            self.updateVideoRotation()
        }
    }

    func stopScanning() {
        controller.stop()
    }

    private func updateVideoRotation() {
        guard let connection = previewLayer.connection,
              let orientation = view.window?.windowScene?.interfaceOrientation
        else {
            return
        }
        let angle: CGFloat
        switch orientation {
        case .portrait:
            angle = 90
        case .landscapeLeft:
            angle = 180
        case .landscapeRight:
            angle = 0
        case .portraitUpsideDown:
            angle = 270
        default:
            angle = 90
        }
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }
}
#endif
