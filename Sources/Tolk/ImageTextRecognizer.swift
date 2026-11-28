import Darwin
import Foundation
import ImageIO
import Vision

enum ImageTextRecognizer {
    enum Source: Sendable {
        case data(Data)
        case fileURL(URL)
    }

    enum ReadError: Error { case unsupportedImage }

    static let maxImageBytes = 50 * 1024 * 1024
    private static let maxPixels = 40_000_000
    private static let readChunkBytes = 256 * 1024

    /// Reads a regular file up to `maxBytes` without blocking on FIFOs or loading unbounded input.
    nonisolated static func readBoundedFile(at url: URL, maxBytes: Int = maxImageBytes) throws -> Data {
        guard url.isFileURL else { throw ReadError.unsupportedImage }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw ReadError.unsupportedImage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            throw ReadError.unsupportedImage
        }
        var data = Data()
        while true {
            try Task.checkCancellation()
            let budget = maxBytes - data.count + 1
            guard let chunk = try handle.read(upToCount: min(readChunkBytes, budget)), !chunk.isEmpty else { break }
            data.append(chunk)
            if data.count > maxBytes { throw ReadError.unsupportedImage }
        }
        guard !data.isEmpty else { throw ReadError.unsupportedImage }
        return data
    }

    @concurrent static func recognize(_ source: Source) async throws -> String {
        try Task.checkCancellation()
        let data: Data
        switch source {
        case .data(let raw):
            guard !raw.isEmpty, raw.count <= maxImageBytes else { throw ReadError.unsupportedImage }
            data = raw
        case .fileURL(let url):
            data = try readBoundedFile(at: url, maxBytes: maxImageBytes)
        }
        try Task.checkCancellation()
        // Inspect dimensions before decoding to bound memory used by an image paste or drop.
        guard let image = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maxPixels / height else {
            throw ReadError.unsupportedImage
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        // VNRequest.cancel() is documented thread-safe; wrap so task cancellation aborts in-flight Vision work.
        final class RequestBox: @unchecked Sendable {
            let request = VNRecognizeTextRequest()
            init() {
                request.recognitionLevel = .accurate
                request.automaticallyDetectsLanguage = true
            }
        }
        let box = RequestBox()
        return try await withTaskCancellationHandler {
            try VNImageRequestHandler(data: data, orientation: orientation).perform([box.request])
            try Task.checkCancellation()
            return (box.request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        } onCancel: {
            box.request.cancel()
        }
    }
}
