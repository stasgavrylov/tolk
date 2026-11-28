import Foundation
import Testing
import TolkTestSupport
@testable import TolkCore

@MainActor @Suite struct PunctuationCorrectorTests {
    private let model = ModelChoice(model: "punctuation-test", effort: "low")

    private func reply(_ text: String) throws -> String {
        String(decoding: try JSONEncoder().encode(["correctedText": text]), as: UTF8.self)
    }

    @Test(arguments: [
        ("Hello world", "Hello, world."),
        ("Hello,world", "Hello, world!"),
        ("Привіт друже Як справи", "Привіт, друже! Як справи?"),
        ("Bonjour comment ça va", "Bonjour, comment ça va\u{202F}?"),
        ("你好世界", "你好，世界。"),
        ("don't worry", "don’t worry."),
        ("Hi 👩🏽‍💻 how are you", "Hi, 👩🏽‍💻! how are you?"),
        ("See https://example.com/path", "See https://example.com/path."),
        ("Call `print(1)` please", "Call `print(1)`, please."),
        ("Use ``a`b`` please", "Use ``a`b``, please."),
        ("Use `a,b` please", "Use `a,b`, please."),
        ("Hello (world how are you)", "Hello (world, how are you?)!")
    ])
    func acceptsPunctuationAndItsSpacingWithoutRewritingContent(pair: (String, String)) async throws {
        let response = try reply(pair.1)
        let provider = MockProvider { _ in .init(chunks: [response]) }
        let result = try await PunctuationCorrector.correct(pair.0, model: model, using: provider)
        #expect(result == pair.1)
        #expect(provider.requests.count == 1)
        #expect(provider.requests[0].model == model)
        #expect(provider.requests[0].format?.name == "punctuation_correction")
        let input = try JSONDecoder().decode(JSONValue.self, from: Data(provider.requests[0].input.utf8))
        #expect(input["text"]?.stringValue == pair.0)
    }

    @Test(arguments: [
        ("Hello world", "Hi, world!"),
        ("hello world", "Hello, world!"),
        ("hello world", "helloworld."),
        ("hello", "hel lo!"),
        ("Hello,world", "Helloworld."),
        ("nowhere", "now,here!"),
        ("some_word", "someword."),
        ("Hello world", "world, Hello!"),
        ("Hello\nworld", "Hello, world!"),
        ("Hi 👩🏽‍💻", "Hi, 👩‍💻!"),
        ("2 + 2", "2 − 2."),
        ("Привіт друже", "Hello, friend!")
    ])
    func rejectsChangedWordsCasingSymbolsAndParagraphs(pair: (String, String)) async throws {
        let response = try reply(pair.1)
        let provider = MockProvider { _ in .init(chunks: [response]) }
        await #expect(throws: LLMError.self) {
            try await PunctuationCorrector.correct(pair.0, model: model, using: provider)
        }
    }

    @Test(arguments: [
        ("Pay 1.25", "Pay 125."),
        ("Pay 1,000", "Pay 1.000."),
        ("Pay 1234", "Pay 1,234."),
        ("See https://example.com/ab", "See https://example.com/a-b."),
        ("Email user.name@example.com", "Email username@example.com.")
    ])
    func rejectsNumericAndLinkPunctuationChanges(pair: (String, String)) async throws {
        let response = try reply(pair.1)
        let provider = MockProvider { _ in .init(chunks: [response]) }
        await #expect(throws: LLMError.self) {
            try await PunctuationCorrector.correct(pair.0, model: model, using: provider)
        }
    }

    @Test(arguments: [
        ("Use `a,b` please", "Use `a;b` please."),
        ("Example:\n```swift\nfoo(a,b)\n```", "Example:\n```swift\nfoo(a;b)\n```"),
        ("Use `a,b` please", "Use `a,b`` please."),
        ("Open items [0]", "Open items[0].")
    ])
    func rejectsChangesInsideIdentifiableCode(pair: (String, String)) async throws {
        let response = try reply(pair.1)
        let provider = MockProvider { _ in .init(chunks: [response]) }
        await #expect(throws: LLMError.self) {
            try await PunctuationCorrector.correct(pair.0, model: model, using: provider)
        }
    }

    @Test func preservesSurroundingWhitespaceAndProvidesAnIndependentLanguageHint() async throws {
        let provider = MockProvider { _ in
            .init(chunks: [#"{"correctedText":"Привіт, друже! Як справи?"}"#])
        }
        let result = try await PunctuationCorrector.correct(" \tПривіт друже Як справи\n", model: model, using: provider)
        #expect(result == " \tПривіт, друже! Як справи?\n")
        let input = try JSONDecoder().decode(JSONValue.self, from: Data(provider.requests[0].input.utf8))
        #expect(input["text"]?.stringValue == "Привіт друже Як справи")
        #expect(input["languageHint"]?.stringValue == "Ukrainian")
    }

    @Test(arguments: ["not JSON", #"{"correctedText":""}"#, #"{"correctedText":"  \n"}"#, #"{"translation":"Hi"}"#])
    func unusableResponsesAreErrorsRatherThanEmptyCorrections(response: String) async {
        let provider = MockProvider { _ in .init(chunks: [response]) }
        await #expect(throws: LLMError.self) {
            try await PunctuationCorrector.correct("Hello world", model: model, using: provider)
        }
    }

    @Test func immutableSelectionsNeverStartAnAIRequest() async throws {
        let inputs = [" \tprint(1)\n", "items[0]", "obj.call(a,b)", "`a,b`", "```swift\nfoo(a,b)\n```", #"{"a":1}"#, "text with `unclosed"]
        let provider = MockProvider { _ in .init(chunks: [], error: LLMError.unauthorized) }
        for input in inputs {
            let result = try await PunctuationCorrector.correct(input, model: model, using: provider)
            #expect(result == input)
        }
        #expect(provider.requests.isEmpty)
    }

    @Test func emptySelectionNeverStartsAnAIRequest() async {
        let provider = MockProvider()
        await #expect(throws: LLMError.self) {
            try await PunctuationCorrector.correct(" \t\n", model: model, using: provider)
        }
        #expect(provider.requests.isEmpty)
    }

    @Test func anAlreadyCorrectSelectionIsReturnedUnchanged() async throws {
        let provider = MockProvider { _ in .init(chunks: [#"{"correctedText":"Hello, world!"}"#]) }
        #expect(try await PunctuationCorrector.correct("  Hello, world!\n", model: model, using: provider) == "  Hello, world!\n")
    }

    @Test func providerFailuresAreNotHiddenByReturningTheOriginal() async {
        let provider = MockProvider { _ in .init(chunks: [], error: LLMError.unauthorized) }
        await #expect(throws: LLMError.unauthorized) {
            try await PunctuationCorrector.correct("Hello world", model: model, using: provider)
        }
    }

    @Test func cancellationDiscardsACompletedCorrection() async throws {
        let provider = ControlledProvider()
        let task = Task { try await PunctuationCorrector.correct("Hello world", model: model, using: provider) }
        try #require(await eventually { provider.requests.count == 1 })
        task.cancel()
        provider.finish(0, text: #"{"correctedText":"Hello, world!"}"#)
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
