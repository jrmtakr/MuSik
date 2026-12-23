import AppIntents
import Foundation

/// For a Shortcuts automation that runs when a text with "MuseSong" comes in.
struct GetSongsFromTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Songs from a Text"
    static let description = IntentDescription("Gets the songs a friend just texted you about, without opening the app.")
    static let openAppWhenRun = false

    @Parameter(title: "Message", description: "The text that came in.")
    var message: String?

    @Parameter(title: "Songs", description: "Songs that came inside the text.", supportedTypeIdentifiers: ["public.data"])
    var files: [IntentFile]?

    static var parameterSummary: some ParameterSummary { Summary("Get songs from \(\.$message)") { \.$files } }

    func perform() async throws -> some IntentResult {
        var songs: [(url: URL, name: String)] = []
        for file in files ?? [] {
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try file.data.write(to: copy)
            songs.append((copy, file.filename))
        }
        await AppModel.shared.woken(.text, text: message, files: songs)
        songs.forEach { try? FileManager.default.removeItem(at: $0.url) }
        return .result()
    }
}

/// For Shortcuts automations at set times.
struct CheckForSongsIntent: AppIntent {
    static let title: LocalizedStringResource = "Check for New Songs"
    static let description = IntentDescription("Gets and sends new group songs, without opening the app.")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        await AppModel.shared.woken(.checkIn)
        return .result()
    }
}
