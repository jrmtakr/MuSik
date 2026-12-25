import AppIntents

/// For the Shortcuts automation that runs when a text with a Jam link comes in.
struct AnswerJamText: AppIntent {
    static let title: LocalizedStringResource = "Answer a Jam Text"
    static let description = IntentDescription("Reads a Jam link from a text and gives back the answer to send.", resultValueName: "Jam Answer")
    static let openAppWhenRun = false

    @Parameter(title: "Text", description: "The text that came in.")
    var text: String

    static var parameterSummary: some ParameterSummary { Summary("Answer the Jam link in \(\.$text)") }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await JamRoom.shared.answer(text))
    }
}
