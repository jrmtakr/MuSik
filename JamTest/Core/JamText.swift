import Foundation

/// The texts that carry Jam links. Both links have `word` in them, and that's what the automation on each phone looks for.
enum JamText {
    static let word = "musejam"
    private static let link = "musejam://"

    static func invite(_ invite: JamInvite) -> String {
        "Join my Jam. Tap the link:\n\(link)join/\(invite.encoded)"
    }

    static func reply(_ reply: JamInvite) -> String {
        "On my way in. Tap this if nothing happens by itself:\n\(link)reply/\(reply.encoded)"
    }

    /// Goes back to the friend once their address is in. Without `word` in it, or the two phones would keep answering each other.
    static let ready = "You're all set. Tap my link and you're in."

    static func find(in text: String) -> JamInvite? {
        for path in ["join/", "reply/"] {
            guard let start = text.range(of: link + path, options: .caseInsensitive) else { continue }
            let code = text[start.upperBound...].prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
            if let invite = JamInvite(encoded: String(code)) { return invite }
        }
        return nil
    }
}
