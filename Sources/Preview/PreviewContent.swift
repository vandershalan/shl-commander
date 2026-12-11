import Foundation
import UniformTypeIdentifiers

/// How the preview window shows a file.
enum PreviewMode: Int, CaseIterable, Sendable {
    /// The system's own renderer: images, PDFs, video, office documents.
    case quickLook
    case text
    case hex
    case html
    case markdown

    var title: String {
        switch self {
        case .quickLook: return "Preview"
        case .text: return "Text"
        case .hex: return "Hex"
        case .html: return "HTML"
        case .markdown: return "Markdown"
        }
    }

    /// The mode a file opens in: whatever shows it best, falling back to text or hex by what
    /// its bytes look like. The user can switch from there.
    static func automatic(for url: URL) -> PreviewMode {
        let ext = url.pathExtension.lowercased()
        if ["md", "markdown", "mdown", "mkd"].contains(ext) { return .markdown }

        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
        if let type, !type.isDynamic {
            if type.conforms(to: .html) { return .html }
            if type.conforms(to: .text) || type.conforms(to: .sourceCode)
                || type.conforms(to: .propertyList) || type.conforms(to: .xml)
                || type.conforms(to: .json)
            {
                // rtf is "text" to UTType, but only Quick Look shows it as written.
                if type.conforms(to: .rtf) || type.conforms(to: .rtfd) { return .quickLook }
                return .text
            }
            let rendered: [UTType] = [
                .image, .pdf, .audiovisualContent, .presentation, .spreadsheet, .font,
                .rtfd, .vCard, .usdz, .threeDContent,
            ]
            if rendered.contains(where: { type.conforms(to: $0) }) { return .quickLook }
            let documents = [
                "org.openxmlformats.wordprocessingml.document", "com.microsoft.word.doc",
                "com.apple.iwork.pages.sffpages",
            ]
            if documents.contains(where: { UTType($0).map(type.conforms(to:)) ?? false }) {
                return .quickLook
            }
        }
        return looksLikeText(url) ? .text : .hex
    }

    /// No NUL bytes and valid UTF-8 in the first few KB. A multi-byte character cut off at the
    /// end of the sample does not count against it.
    static func looksLikeText(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let sample = try? handle.read(upToCount: 8192) else { return true }
        if sample.contains(0) { return false }
        for trim in 0...3 where sample.count >= trim {
            if String(data: sample.dropLast(trim), encoding: .utf8) != nil { return true }
        }
        return false
    }
}

/// Reads and renders a file for one of the text-based modes. Pure and off the main actor, so
/// a large file never stalls the panes.
enum PreviewContent {
    static let textLimit = 2 << 20  // 2 MiB
    static let hexLimit = 512 << 10  // 512 KiB: a hex dump is about five times the input

    struct Rendered: Sendable {
        let body: String
        /// True when only the start of the file was read.
        let truncated: Bool
    }

    static func render(_ url: URL, as mode: PreviewMode) -> Rendered {
        let limit = mode == .hex ? hexLimit : textLimit
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return Rendered(body: "Could not open the file for reading.", truncated: false)
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: limit)) ?? Data()
        let truncated = data.count == limit

        switch mode {
        case .hex:
            return Rendered(body: InternalViewer.hexDump(data), truncated: truncated)
        case .text, .quickLook:
            return Rendered(body: text(data), truncated: truncated)
        case .html:
            return Rendered(body: String(decoding: data, as: UTF8.self), truncated: truncated)
        case .markdown:
            let body = MarkdownHTML.render(String(decoding: data, as: UTF8.self))
            return Rendered(body: markdownPage(body), truncated: truncated)
        }
    }

    /// Bytes as text, whatever they are: invalid UTF-8 becomes �, and control characters other
    /// than line breaks and tabs become dots so a binary file stays legible as a listing.
    static func text(_ data: Data) -> String {
        let decoded = String(decoding: data, as: UTF8.self)
        guard decoded.unicodeScalars.contains(where: isControl) else { return decoded }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(decoded.unicodeScalars.count)
        for scalar in decoded.unicodeScalars {
            scalars.append(isControl(scalar) ? "." : scalar)
        }
        return String(scalars)
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D: return false
        case 0..<0x20, 0x7F: return true
        default: return false
        }
    }

    private static func markdownPage(_ body: String) -> String {
        """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <style>
        :root { color-scheme: light dark; }
        body { font: 14px -apple-system, sans-serif; line-height: 1.5; margin: 24px;
               max-width: 860px; }
        pre, code { font: 12px ui-monospace, Menlo, monospace; }
        code { background: rgba(127,127,127,.15); padding: 1px 4px; border-radius: 4px; }
        pre { background: rgba(127,127,127,.12); padding: 10px; border-radius: 6px;
              overflow-x: auto; }
        pre code { background: none; padding: 0; }
        blockquote { margin: 0; padding-left: 12px; border-left: 3px solid rgba(127,127,127,.4);
                     color: gray; }
        table { border-collapse: collapse; }
        th, td { border: 1px solid rgba(127,127,127,.35); padding: 4px 8px; }
        img { max-width: 100%; }
        h1, h2 { border-bottom: 1px solid rgba(127,127,127,.25); padding-bottom: 4px; }
        </style></head><body>
        \(body)
        </body></html>
        """
    }
}
