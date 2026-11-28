import Foundation
import NaturalLanguage

/// Punctuation-only editing, independent of the translator's source, target, and tone.
public enum PunctuationCorrector {
    public static func correct(_ text: String, model: ModelChoice, using provider: any LLMProvider) async throws -> String {
        try Task.checkCancellation()
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw LLMError.invalidResponse("No text selected.") }
        guard let originalCode = try editableCode(in: body) else { return text }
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
        try validate(original: body, corrected: corrected, originalCode: originalCode)
        let leading = String(text.prefix { $0.isWhitespace })
        let trailing = String(text.reversed().prefix { $0.isWhitespace }.reversed())
        return leading + corrected + trailing
    }

    private static func validate(original: String, corrected: String, originalCode: [String]) throws {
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
        guard links(original) == links(corrected), try editableCode(in: corrected) == originalCode else { throw changedContent() }
    }

    /// Returns marked code in editable prose, or nil when the entire selection is immutable.
    private static func editableCode(in text: String) throws -> [String]? {
        let ns = text as NSString
        let codeLike = try NSRegularExpression(pattern: #"\b[\p{L}_][\p{L}\p{N}_]*(?:\(|\[|\{)"#)
        var marked: [String] = []
        var plainStart = 0
        var hasProse = false
        func isEditableRegion(endingAt end: Int) -> Bool {
            let range = NSRange(location: plainStart, length: end - plainStart)
            guard range.length > 0 else { return true }
            guard codeLike.firstMatch(in: text, range: range) == nil else { return false }
            if !hasProse {
                hasProse = !ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return true
        }

        // Match whole delimiter runs of equal length. Each code unit is traversed once;
        // a partial delimiter is ambiguous and cannot open or close a span.
        let units = text.utf16
        var index = units.startIndex
        var offset = 0
        var opening: (start: Int, length: Int)?
        while index != units.endIndex {
            guard units[index] == 0x60 else {
                units.formIndex(after: &index)
                offset += 1
                continue
            }
            let start = offset
            repeat {
                units.formIndex(after: &index)
                offset += 1
            } while index != units.endIndex && units[index] == 0x60
            let length = offset - start
            if let delimiter = opening {
                if delimiter.length == length {
                    marked.append(ns.substring(with: NSRange(location: delimiter.start, length: offset - delimiter.start)))
                    opening = nil
                    plainStart = offset
                }
            } else {
                guard isEditableRegion(endingAt: start) else { return nil }
                opening = (start, length)
            }
        }
        guard opening == nil, isEditableRegion(endingAt: offset), hasProse else { return nil }
        if let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)), json is [String: Any] || json is [Any] {
            return nil
        }
        return marked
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
