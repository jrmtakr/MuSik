import Foundation

/// Ad-libs and background vocals are written in parentheses: "Money on my mind (money)". They're shown smaller and
/// greyer. A "(" or ")" without its partner is ordinary text.
enum AdLibs {
    static let sizeScale = 0.8
    static let opacityScale = 0.6

    private static let pattern = try? NSRegularExpression(pattern: #"\([^)]*\)"#)

    private static func ranges(in text: String) -> [NSRange] {
        guard text.contains("("), let pattern else { return [] }
        return pattern.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range)
    }

    /// The line split into ordinary text and ad-libs; joined together it's the same line again.
    static func pieces(_ text: String) -> [(text: String, isAdLib: Bool)] {
        let whole = text as NSString
        var pieces: [(text: String, isAdLib: Bool)] = []
        var position = 0
        for range in ranges(in: text) {
            if range.location > position {
                pieces.append((whole.substring(with: NSRange(location: position, length: range.location - position)), false))
            }
            pieces.append((whole.substring(with: range), true))
            position = range.location + range.length
        }
        if position < whole.length { pieces.append((whole.substring(from: position), false)) }
        return pieces
    }

    /// Which words of a line belong to an ad-lib, also when one covers several words.
    static func flags(_ words: [LyricWordTiming]) -> [Bool] {
        var joined = ""
        var spans: [NSRange] = []
        for word in words {
            spans.append(NSRange(location: (joined as NSString).length, length: (word.text as NSString).length))
            joined += word.text + (word.hasTrailingSpace ? " " : "")
        }
        let found = ranges(in: joined)
        return spans.map { span in found.contains { NSIntersectionRange($0, span).length > 0 } }
    }
}
