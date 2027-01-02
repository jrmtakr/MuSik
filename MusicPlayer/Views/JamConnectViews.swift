import AVFoundation
import CoreImage.CIFilterBuiltins
import MessageUI
import SwiftUI
import UIKit

enum JamQRCode {
    private static let context = CIContext()
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 8
        return cache
    }()

    static func image(for text: String) -> UIImage? {
        if let cached = cache.object(forKey: text as NSString) { return cached }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        // The link is long. Less spare detail means bigger squares, which scan more easily off a screen.
        filter.correctionLevel = "L"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cgImage = context.createCGImage(output, from: output.extent) else { return nil }
        let image = UIImage(cgImage: cgImage)
        cache.setObject(image, forKey: text as NSString)
        return image
    }
}

/// Opens Messages with the text filled in, without leaving MuseJRM. Leaving would pause the app and drop the link.
private struct JamMessageComposer: UIViewControllerRepresentable {
    let text: String
    let onDone: (_ sent: Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let controller = MFMessageComposeViewController()
        controller.body = text
        controller.messageComposeDelegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: MFMessageComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        let onDone: (Bool) -> Void
        init(onDone: @escaping (Bool) -> Void) { self.onDone = onDone }

        func messageComposeViewController(
            _ controller: MFMessageComposeViewController,
            didFinishWith result: MessageComposeResult
        ) {
            onDone(result == .sent)
        }
    }
}

private struct JamShareSheet: UIViewControllerRepresentable {
    let text: String
    let onDone: (_ completed: Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in
            DispatchQueue.main.async {
                onDone(completed)
            }
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct JamComposerDraft: Identifiable {
    enum Mode { case message, share }
    let id = UUID()
    let mode: Mode
    let text: String
}

/// A green button that sends a Jam link in Messages, with the share sheet for every other app.
struct JamSendLinkButton: View {
    let title: String
    let text: String?
    var onCompose: ((String) -> Void)? = nil
    var onShare: ((String) -> Void)? = nil
    var onSent: () -> Void = {}

    @State private var draft: JamComposerDraft?
    @State private var didSendDraft = false

    var body: some View {
        VStack(spacing: 12) {
            if MFMessageComposeViewController.canSendText() {
                Button {
                    if let text {
                        if let onCompose {
                            onCompose(text)
                        } else {
                            didSendDraft = false
                            draft = JamComposerDraft(mode: .message, text: text)
                        }
                    }
                } label: {
                    JamBigButton(title: title, systemImage: "message.fill")
                }
                .buttonStyle(.plain)
                shareButton { Text("Send another way").font(.subheadline.weight(.semibold)) }
                    .tint(.green)
            } else {
                shareButton { JamBigButton(title: title, systemImage: "square.and.arrow.up") }
                    .buttonStyle(.plain)
            }
        }
        .disabled(text == nil)
        .opacity(text == nil ? 0.5 : 1)
        .sheet(item: $draft, onDismiss: {
            if didSendDraft {
                didSendDraft = false
                onSent()
            }
        }) { draft in
            switch draft.mode {
            case .message:
                JamMessageComposer(text: draft.text) { sent in
                    didSendDraft = sent
                    self.draft = nil
                }
                .ignoresSafeArea()
            case .share:
                JamShareSheet(text: draft.text) { completed in
                    if completed {
                        didSendDraft = true
                    }
                    if self.draft == nil {
                        if didSendDraft {
                            didSendDraft = false
                            onSent()
                        }
                    } else {
                        self.draft = nil
                    }
                }
                .ignoresSafeArea()
            }
        }
    }

    private func shareButton<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        Button {
            guard let text else { return }
            if let onShare {
                onShare(text)
            } else {
                didSendDraft = false
                draft = JamComposerDraft(mode: .share, text: text)
            }
        } label: {
            label()
        }
    }
}

private struct JamCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct JamSteps: View {
    let steps: [String]
    var done = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(spacing: 12) {
                    Text("\(index + 1)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(index < done ? JamStyle.onGreen : .primary)
                        .frame(width: 24, height: 24)
                        .background(index < done ? Color.green : Color(.tertiarySystemFill), in: Circle())
                    Text(step)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

struct JamInviteSheet: View {
    @Environment(PartyQueueService.self) private var partyService
    @Environment(\.dismiss) private var dismiss

    let party: PartyQueueSession

    @State private var inviteLink: String?
    @State private var replyNote: String?

    private var message: String? {
        inviteLink.map {
            "Join my Jam \"\(party.name)\" in MuseJRM:\n\($0)\n\nIf the link doesn't open, copy this message, then in MuseJRM tap Join a Jam and paste it."
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    JamCard {
                        VStack(spacing: 14) {
                            Group {
                                if let qr = inviteLink.flatMap(JamQRCode.image) {
                                    Image(uiImage: qr)
                                        .interpolation(.none)
                                        .resizable()
                                        .accessibilityLabel("Invite code to scan")
                                } else {
                                    ProgressView()
                                        .tint(.black)
                                }
                            }
                            .frame(width: 210, height: 210)
                            .padding(12)
                            .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            Text("In the same room? In MuseJRM they tap Join a Jam → Scan QR, or use the code \(party.formattedCode.replacingOccurrences(of: "-", with: "\u{2011}")) on the same Wi-Fi.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                    }

                    JamCard {
                        Text("Somewhere else?")
                            .font(.headline)
                        Text("Send them a link. They tap it, then send one back for you to tap.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        JamSendLinkButton(title: "Invite in Messages", text: message)
                            .frame(maxWidth: .infinity)
                    }

                    JamCard {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Got a reply you can't tap?")
                                    .font(.subheadline.weight(.semibold))
                                Text(replyNote ?? "Copy their message, then paste it here.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            PasteButton(payloadType: String.self) { strings in
                                guard let text = strings.first else { return }
                                Task { @MainActor in
                                    let joined = await partyService.joinParty(input: text, opensScreen: false)
                                    replyNote = joined?.id == party.id
                                        ? "Got it. They'll be in within a few seconds."
                                        : partyService.lastSyncError ?? "That link is for another Jam."
                                }
                            }
                            .labelStyle(.titleOnly)
                            .tint(JamStyle.onGreen)
                        }
                    }

                    Text("Keep MuseJRM open or playing until they're in. Your friend's phone can see your internet address.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Invite to \(party.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(.green)
        .task(id: party.id) {
            // The link says where this phone is, so it changes with the network.
            while !Task.isCancelled {
                inviteLink = partyService.inviteLink(for: party.id)
                try? await Task.sleep(for: .seconds(inviteLink == nil ? 0.5 : 3))
            }
        }
    }
}

/// What a guest sees until their phone reaches the host's.
struct JamConnectView: View {
    @Environment(PartyQueueService.self) private var partyService

    let party: PartyQueueSession

    enum Step { case trying, reply, waiting, stuck }

    @Binding private var isComposerPresented: Bool
    @State private var step: Step
    @State private var sentAt: Date?
    @State private var replyLink: String?
    @State private var activeDraft: JamComposerDraft?
    @State private var didSendDraft = false

    init(
        party: PartyQueueSession,
        step: Step = .trying,
        isComposerPresented: Binding<Bool> = .constant(false)
    ) {
        self.party = party
        _step = State(initialValue: step)
        _isComposerPresented = isComposerPresented
    }

    private var host: String { party.hostName ?? "your friend" }
    private var hostAtStart: String { party.hostName ?? "Your friend" }

    private var reply: String? {
        replyLink.map {
            "Tap this to let me into \"\(party.name)\":\n\($0)\n\nIf it doesn't open, copy this message, then in your Jam tap Invite and paste it."
        }
    }

    private func presentMessageComposer(with text: String) {
        didSendDraft = false
        isComposerPresented = true
        activeDraft = JamComposerDraft(mode: .message, text: text)
    }

    private func presentShareSheet(with text: String) {
        didSendDraft = false
        isComposerPresented = true
        activeDraft = JamComposerDraft(mode: .share, text: text)
    }

    private func markReplySent() {
        sentAt = .now
        step = .waiting
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                JamCard {
                    VStack(spacing: 14) {
                        badge
                        Text(title)
                            .font(.title3.weight(.bold))
                            .multilineTextAlignment(.center)
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        if step == .reply {
                            JamSendLinkButton(
                                title: "Send reply to \(host)",
                                text: reply,
                                onCompose: presentMessageComposer,
                                onShare: presentShareSheet,
                                onSent: markReplySent
                            )
                            if reply == nil {
                                Text("Stay close with Bluetooth on — your phones can link directly without internet.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }

                if step == .stuck {
                    JamCard {
                        JamSteps(steps: [
                            "Ask \(host) if they tapped your reply",
                            "Turn off Wi-Fi and use mobile data",
                            "Turn off any VPN",
                            "Swap links with someone else already in the Jam"
                        ])
                        JamSendLinkButton(
                            title: "Send a new link",
                            text: reply,
                            onCompose: presentMessageComposer,
                            onShare: presentShareSheet,
                            onSent: markReplySent
                        )
                        .padding(.top, 6)
                        if reply == nil {
                            Text("Stay close with Bluetooth on — your phones can link directly without internet.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                } else {
                    JamCard {
                        JamSteps(
                            steps: ["Opened \(party.hostName.map { "\($0)'s" } ?? "the") link", "Send your reply", "\(hostAtStart) taps it, and you're in"],
                            done: step == .waiting ? 2 : 1
                        )
                    }
                    if step == .waiting {
                        Button("Send it again") { step = .reply }
                            .font(.subheadline.weight(.semibold))
                            .tint(.green)
                    }
                }

                Text("Keep MuseJRM open until you're in. \(hostAtStart) can see your phone's internet address.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .sheet(item: $activeDraft, onDismiss: {
            let sent = didSendDraft
            didSendDraft = false
            if sent {
                markReplySent()
            }
            isComposerPresented = false
        }) { draft in
            switch draft.mode {
            case .message:
                JamMessageComposer(text: draft.text) { sent in
                    didSendDraft = sent
                    activeDraft = nil
                }
                .ignoresSafeArea()
            case .share:
                JamShareSheet(text: draft.text) { completed in
                    if completed {
                        didSendDraft = true
                    }
                    if activeDraft == nil {
                        if didSendDraft {
                            didSendDraft = false
                            markReplySent()
                        }
                        isComposerPresented = false
                    } else {
                        activeDraft = nil
                    }
                }
                .ignoresSafeArea()
            }
        }
        .task(id: party.id) {
            let started = Date()
            var lastSnapshotAskAt: Date = .distantPast
            while !Task.isCancelled {
                replyLink = partyService.inviteLink(for: party.id, isReply: true)
                let liveParty = partyService.parties.first(where: { $0.id == party.id }) ?? party
                if partyService.reachedFriends(in: party.id) > 0,
                   partyService.isStillJoining(liveParty),
                   Date().timeIntervalSince(lastSnapshotAskAt) >= 3.5 {
                    lastSnapshotAskAt = Date()
                    partyService.askForSnapshot(party.id)
                }
                // Phones that can already reach each other link within a second or two and never see the reply step.
                if step == .trying, Date().timeIntervalSince(started) > 5 { step = .reply }
                if step == .waiting, let sentAt, Date().timeIntervalSince(sentAt) > 120 { step = .stuck }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var title: String {
        switch step {
        case .trying: "Connecting to \(host)..."
        case .reply: "One more tap"
        case .waiting: "Waiting for \(host)"
        case .stuck: "Your phones haven't connected yet"
        }
    }

    private var detail: String {
        switch step {
        case .trying: "This only takes a moment."
        case .reply: "\(hostAtStart)'s phone needs to know it's you. Send your reply and you'll be in as soon as they tap it."
        case .waiting: "You'll go in by yourself as soon as they tap your reply."
        case .stuck: "If \(host) tapped your reply, this Wi-Fi or mobile network is blocking the connection."
        }
    }

    private var badge: some View {
        let color: Color = step == .stuck ? .orange : .green
        return ZStack {
            Circle().stroke(color, lineWidth: 4)
            switch step {
            case .trying, .waiting: ProgressView().controlSize(.large)
            case .reply: Image(systemName: "arrow.right").font(.title.weight(.semibold)).foregroundStyle(color)
            case .stuck: Image(systemName: "exclamationmark").font(.title.weight(.semibold)).foregroundStyle(color)
            }
        }
        .frame(width: 76, height: 76)
        .accessibilityHidden(true)
    }
}

/// Offline in-app QR scanner so custom `musicplayer://` Jam invite links scan reliably on every iPhone
/// without relying on the system Camera app or any web redirector.
struct JamQRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onScanned: (String) -> Void

    @State private var authStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var unavailable = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if authStatus == .denied || authStatus == .restricted {
                    ContentUnavailableView {
                        Label("Camera Access Needed", systemImage: "camera.fill")
                    } description: {
                        Text("Allow camera access in Settings to scan a friend's Jam QR code.")
                    } actions: {
                        Button {
                            if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(settingsURL)
                            }
                        } label: {
                            Text("Open Settings")
                                .foregroundStyle(JamStyle.onGreen)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                    }
                    .foregroundStyle(.white)
                } else if authStatus == .notDetermined {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                        Text("Requesting camera access...")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                } else if unavailable {
                    ContentUnavailableView(
                        "Camera Unavailable",
                        systemImage: "qrcode.viewfinder",
                        description: Text("Paste your friend's Jam link or enter their code instead.")
                    )
                    .foregroundStyle(.white)
                } else if authStatus == .authorized {
                    JamQRCameraPreview(
                        onScanned: { code in
                            AppHaptics.success()
                            onScanned(code)
                            dismiss()
                        },
                        onUnavailable: { unavailable = true }
                    )
                    .ignoresSafeArea()

                    VStack {
                        Spacer()
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(Color.green, lineWidth: 3)
                            .frame(width: 240, height: 240)
                        Spacer()
                        Text("Point at your friend's Jam QR code")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.bottom, 32)
                    }
                }
            }
            .navigationTitle("Scan Jam QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            authStatus = status
            if status == .notDetermined {
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                await MainActor.run {
                    authStatus = granted ? .authorized : .denied
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            authStatus = AVCaptureDevice.authorizationStatus(for: .video)
        }
    }
}

private struct JamQRCameraPreview: UIViewControllerRepresentable {
    let onScanned: (String) -> Void
    let onUnavailable: () -> Void

    func makeUIViewController(context: Context) -> JamQRCameraViewController {
        JamQRCameraViewController(onScanned: onScanned, onUnavailable: onUnavailable)
    }

    func updateUIViewController(_ uiViewController: JamQRCameraViewController, context: Context) {}
}

private final class JamQRCameraViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let onScanned: (String) -> Void
    private let onUnavailable: () -> Void
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "musejrm.jam-qr-camera", qos: .userInitiated)
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didScan = false

    init(onScanned: @escaping (String) -> Void, onUnavailable: @escaping () -> Void) {
        self.onScanned = onScanned
        self.onUnavailable = onUnavailable
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input) else {
                DispatchQueue.main.async { self.onUnavailable() }
                return
            }
            self.session.beginConfiguration()
            self.session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard self.session.canAddOutput(output) else {
                self.session.commitConfiguration()
                DispatchQueue.main.async { self.onUnavailable() }
                return
            }
            self.session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            if output.availableMetadataObjectTypes.contains(.qr) {
                output.metadataObjectTypes = [.qr]
            }
            self.session.commitConfiguration()
            self.session.startRunning()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        updatePreviewOrientation()
    }

    private func updatePreviewOrientation() {
        guard let connection = previewLayer?.connection else { return }
        let angle: CGFloat
        switch view.window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: angle = 180
        case .landscapeRight: angle = 0
        case .portraitUpsideDown: angle = 270
        default: angle = 90
        }
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didScan,
              let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              obj.type == .qr,
              let value = obj.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return }
        didScan = true
        sessionQueue.async { [weak self] in self?.session.stopRunning() }
        onScanned(value)
    }
}
