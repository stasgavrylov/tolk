import Foundation
import NaturalLanguage

/// Punctuation-only editing, independent of the translator's source, target, and tone.
public enum PunctuationCorrector {
    public static func correct(_ text: String, model: ModelChoice, using provider: any LLMProvider) async throws -> String {
        try Task.checkCancellation()
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw LLMError.invalidResponse("No text selected.") }
        var input: [String: JSONValue] = ["text": .string(body)]
        // Selection corrections must also work for languages not enabled in the translation window.
        if let detection = LanguageDetector(candidates: LanguageCatalog.all.map(\.code)).detect(body),
           let language = LanguageCatalog.language(for: detection.code) {
            input["languageHint"] = .string(language.name)
        }
        let request = LLMRequest(model: model, instructions: Prompts.punctuationCorrection,
                                 input: String(decoding: try JSONEncoder().encode(input), as: UTF8.self),
                                 format: StructuredFormat(name: "punctuation_correction", schema: Prompts.punctuationSchema))
        let raw = try await provider.complete(request)
        try Task.checkCancellation()
        struct Response: Decodable { let correctedText: String }
        let response: Response
        do {
            response = try JSONDecoder().decode(Response.self, from: Data(raw.utf8))
        } catch {
            throw LLMError.invalidResponse("Could not read the punctuation correction. Nothing was replaced.")
        }
        let corrected = response.correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !corrected.isEmpty else { throw LLMError.invalidResponse("The punctuation correction was empty.") }
        try validate(original: body, corrected: corrected)
        let leading = String(text.prefix { $0.isWhitespace })
        let trailing = String(text.reversed().prefix { $0.isWhitespace }.reversed())
        return leading + corrected + trailing
    }

    private static func validate(original: String, corrected: String) throws {
        let before = parts(original), after = parts(corrected)
        guard before.content == after.content, wordContents(original) == wordContents(corrected) else { throw changedContent() }
        for (old, new) in zip(before.gaps, after.gaps) where old != new {
            // Whitespace may change next to punctuation, never to silently join/split ordinary words.
            guard old.unicodeScalars.contains(where: CharacterSet.punctuationCharacters.contains)
                    || new.unicodeScalars.contains(where: CharacterSet.punctuationCharacters.contains) else {
                throw changedContent()
            }
            if old.contains(where: \.isWhitespace), new.isEmpty { throw changedContent() }
        }
        // A punctuation-only mutation can still change an address or URL's destination.
        let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        func links(_ text: String) -> [String] {
            let ns = text as NSString
            return detector.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
        }
        guard links(original) == links(corrected), try protectedCode(original) == protectedCode(corrected) else { throw changedContent() }
    }

    /// Marked code has explicit boundaries. Unmarked call/index-like syntax and complete JSON
    /// make the whole selection immutable rather than guessing where arbitrary programming code ends.
    private static func protectedCode(_ text: String) throws -> [String] {
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let markdown = try NSRegularExpression(pattern: #"(?s)(`+).*?\1"#)
        let marked = markdown.matches(in: text, range: whole).map(\.range)
        let backticks = try NSRegularExpression(pattern: "`+")
        if backticks.matches(in: text, range: whole).contains(where: { run in
            !marked.contains { NSLocationInRange(run.range.location, $0) }
        }) { return [text] }
        let codeLike = try NSRegularExpression(pattern: #"\b[\p{L}_][\p{L}\p{N}_]*(?:\(|\[|\{)"#)
        if codeLike.matches(in: text, range: whole).contains(where: { prefix in
            !marked.contains { NSLocationInRange(prefix.range.location, $0) }
        }) { return [text] }
        if let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)), json is [String: Any] || json is [Any] {
            return [text]
        }
        return marked.map { ns.substring(with: $0) }
    }

    /// Keep word boundaries too: punctuation removal must not fuse words, or insertion split one.
    private static func wordContents(_ text: String) -> [[Unicode.Scalar]] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var words: [[Unicode.Scalar]] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let content = parts(String(text[range])).content
            if !content.isEmpty { words.append(content) }
            return true
        }
        return words
    }

    /// Non-punctuation scalars, newlines, numeric separators, and identifier connectors are immutable anchors.
    private static func parts(_ text: String) -> (content: [Unicode.Scalar], gaps: [String]) {
        let scalars = Array(text.unicodeScalars)
        var content: [Unicode.Scalar] = []
        var gaps = [""]
        for (index, scalar) in scalars.enumerated() {
            let punctuation = CharacterSet.punctuationCharacters.contains(scalar) && scalar.properties.generalCategory != .connectorPunctuation
            let numericSeparator = punctuation && index > 0 && index + 1 < scalars.count
                && scalars[index - 1].properties.numericType != nil && scalars[index + 1].properties.numericType != nil
            let horizontalSpace = CharacterSet.whitespaces.contains(scalar) && !CharacterSet.newlines.contains(scalar)
            if (punctuation && !numericSeparator) || horizontalSpace {
                gaps[gaps.count - 1].unicodeScalars.append(scalar)
            } else {
                content.append(scalar)
                gaps.append("")
            }
        }
        return (content, gaps)
    }

    private static func changedContent() -> LLMError {
        .invalidResponse("The AI changed more than punctuation. Nothing was replaced.")
    }
}
