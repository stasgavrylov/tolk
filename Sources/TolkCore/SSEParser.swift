import Foundation

/// Incremental Server-Sent Events parser. Feed raw bytes; get complete event `data` payloads.
public struct SSEParser: Sendable {
    private static let lineLimit = 1_048_576
    private static let eventLimit = 2_097_152
    private var line = Data()
    private var dataLines: [String] = []
    private var eventBytes = 0

    public init() {}

    /// Appends bytes and returns the data payloads of every event completed by them.
    public mutating func feed(_ bytes: Data) throws -> [String] {
        var events: [String] = []
        for byte in bytes {
            if let event = try append(byte) { events.append(event) }
        }
        return events
    }

    mutating func append(_ byte: UInt8) throws -> String? {
        if byte == 0x0A { return try endLine() }
        guard line.count < Self.lineLimit else { throw LLMError.invalidResponse("stream line exceeded size limit") }
        line.append(byte)
        return nil
    }

    /// Flushes a trailing event not terminated by a blank line.
    public mutating func finish() throws -> [String] {
        if !line.isEmpty, let event = try endLine() { return [event] }
        return takeEvent().map { [$0] } ?? []
    }

    private mutating func endLine() throws -> String? {
        defer { line.removeAll(keepingCapacity: true) }
        let bytes = line.last == 0x0D ? line.dropLast() : line[...]
        if bytes.isEmpty { return takeEvent() }
        // `event`, `id`, `retry`, and comments are not needed by Codex.
        guard bytes.starts(with: [0x64, 0x61, 0x74, 0x61, 0x3A]) else { return nil } // data:
        let size = bytes.count + 1
        guard size <= Self.eventLimit - eventBytes else { throw LLMError.invalidResponse("stream event exceeded size limit") }
        eventBytes += size
        let value = bytes.dropFirst(5)
        dataLines.append(String(decoding: value.first == 0x20 ? value.dropFirst() : value, as: UTF8.self))
        return nil
    }

    private mutating func takeEvent() -> String? {
        guard !dataLines.isEmpty else { return nil }
        defer { dataLines.removeAll(); eventBytes = 0 }
        return dataLines.joined(separator: "\n")
    }
}
