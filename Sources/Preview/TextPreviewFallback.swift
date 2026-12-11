import Foundation
import UniformTypeIdentifiers

/// Lets Quick Look show files the system has no type for as text.
///
/// Quick Look only shows an icon for a file whose extension macOS does not know, or one with
/// no extension at all (`Makefile`, `LICENSE`, `.env`). Such a file is handed over as a
/// `.txt` copy of its first part instead — text when it decodes, a hex dump otherwise — so
/// the preview still shows what is inside.
enum TextPreviewFallback {
    /// Copy at most this much: enough to read, small enough to write instantly.
    static let byteLimit = 256 * 1024

    /// The file Quick Look should be given in place of `url`.
    static func previewURL(for url: URL) -> URL {
        guard needsFallback(url), let copy = try? writeTextCopy(of: url) else { return url }
        return copy
    }

    /// True when macOS has no real type for the file, so Quick Look could only show an icon.
    static func needsFallback(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isRegularFileKey])
        guard values?.isRegularFile ?? false else { return false }
        guard let type = values?.contentType else { return true }
        return type.isDynamic || type == .data || type == .item
    }

    static var root: URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("shl-commander-text-previews", isDirectory: true)
    }

    static func removeScratch() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Writes `<root>/<n>/<name>.txt`. A directory per call keeps two same-named files from
    /// different folders apart.
    private static func writeTextCopy(of url: URL) throws -> URL {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: byteLimit) ?? Data()

        var text = InternalViewer.render(data)
        if data.count == byteLimit {
            text += "\n\n… (first \(byteLimit / 1024) KB shown)"
        }

        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent(url.lastPathComponent + ".txt")
        try text.write(to: copy, atomically: true, encoding: .utf8)
        return copy
    }
}
