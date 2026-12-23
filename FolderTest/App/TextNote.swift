import MessageUI
import SwiftUI

/// The text that wakes a friend's app. The word in front is what their automation looks for.
struct TextNote: Identifiable {
    static let word = "MuseSong"

    let id = UUID()
    let songs: [GroupSong]
    let invite: String
    var files: [(song: GroupSong, url: URL)] = []

    var body: String {
        let titles = songs.prefix(3).map(\.title).joined(separator: ", ")
        let more = songs.count > 3 ? " and \(songs.count - 3) more" : ""
        return "\(Self.word): \(titles)\(more)\nmusetest://get/\(invite)"
    }

    static func invite(_ text: String) -> String? {
        guard let start = text.range(of: "musetest://get/") else { return nil }
        let code = text[start.upperBound...].prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        return code.isEmpty ? nil : String(code)
    }

}

/// Apple's own message screen. The person taps Send there, because no app may send a text by itself.
struct TextScreen: UIViewControllerRepresentable {
    let note: TextNote
    let numbers: [String]
    let done: (Bool) -> Void

    static var isAvailable: Bool { MFMessageComposeViewController.canSendText() }

    func makeCoordinator() -> Coordinator { Coordinator(done) }

    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let screen = MFMessageComposeViewController()
        screen.body = note.body
        if !numbers.isEmpty { screen.recipients = numbers }
        if MFMessageComposeViewController.canSendAttachments() {
            for file in note.files {
                screen.addAttachmentURL(file.url, withAlternateFilename: "\(file.song.title).\(file.song.fileExtension)")
            }
        }
        screen.messageComposeDelegate = context.coordinator
        return screen
    }

    func updateUIViewController(_ screen: MFMessageComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        let done: (Bool) -> Void
        init(_ done: @escaping (Bool) -> Void) { self.done = done }

        func messageComposeViewController(_ controller: MFMessageComposeViewController, didFinishWith result: MessageComposeResult) {
            done(result == .sent)
        }
    }
}
