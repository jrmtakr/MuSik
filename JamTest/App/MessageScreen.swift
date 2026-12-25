import MessageUI
import SwiftUI

/// Apple's own message screen. The person taps Send there, because no app may send a text by itself.
struct MessageScreen: UIViewControllerRepresentable {
    let text: String
    let done: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done) }

    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let screen = MFMessageComposeViewController()
        screen.body = text
        screen.messageComposeDelegate = context.coordinator
        return screen
    }

    func updateUIViewController(_ screen: MFMessageComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        let done: () -> Void
        init(_ done: @escaping () -> Void) { self.done = done }

        func messageComposeViewController(_ controller: MFMessageComposeViewController, didFinishWith result: MessageComposeResult) {
            done()
        }
    }
}
