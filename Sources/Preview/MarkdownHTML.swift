import Foundation

/// A small Markdown-to-HTML converter for the preview window.
///
/// Covers what READMEs and notes actually use — headings, paragraphs, lists, block quotes,
/// fenced code, tables, rules, and the inline marks — without pulling in a dependency. Anything
/// it does not understand comes through as plain paragraph text, which is still readable.
enum MarkdownHTML {
    static func render(_ markdown: String) -> String {
        var html: [String] = []
        var paragraph: [String] = []
        var listTag: String?
        var quote: [String] = []

        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        var index = 0

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            html.append("<p>" + inline(paragraph.joined(separator: "\n")) + "</p>")
            paragraph = []
        }
        func closeList() {
            if let tag = listTag { html.append("</\(tag)>") }
            listTag = nil
        }
        func flushQuote() {
            guard !quote.isEmpty else { return }
            html.append("<blockquote>" + render(quote.joined(separator: "\n")) + "</blockquote>")
            quote = []
        }
        func flushAll() {
            flushParagraph()
            closeList()
            flushQuote()
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code: everything up to the closing fence is taken verbatim.
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushAll()
                let fence = String(trimmed.prefix(3))
                var code: [String] = []
                index += 1
                while index < lines.count,
                    !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence)
                {
                    code.append(lines[index])
                    index += 1
                }
                html.append("<pre><code>" + escape(code.joined(separator: "\n")) + "</code></pre>")
                index += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                closeList()
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                index += 1
                continue
            }
            flushQuote()

            if trimmed.isEmpty {
                flushParagraph()
                closeList()
                index += 1
                continue
            }

            if let level = headingLevel(trimmed) {
                flushAll()
                let text = trimmed.dropFirst(level).trimmingCharacters(in: .whitespaces)
                html.append("<h\(level)>" + inline(text) + "</h\(level)>")
                index += 1
                continue
            }

            if isRule(trimmed) {
                flushAll()
                html.append("<hr>")
                index += 1
                continue
            }

            // A table is a row of cells followed by a separator row of dashes.
            if trimmed.contains("|"), index + 1 < lines.count, isTableSeparator(lines[index + 1]) {
                flushAll()
                var table = "<table><thead><tr>"
                table += cells(trimmed).map { "<th>" + inline($0) + "</th>" }.joined()
                table += "</tr></thead><tbody>"
                index += 2
                while index < lines.count, lines[index].contains("|"),
                    !lines[index].trimmingCharacters(in: .whitespaces).isEmpty
                {
                    table += "<tr>" + cells(lines[index]).map { "<td>" + inline($0) + "</td>" }
                        .joined() + "</tr>"
                    index += 1
                }
                html.append(table + "</tbody></table>")
                continue
            }

            if let (tag, item) = listItem(trimmed) {
                flushParagraph()
                if listTag != tag {
                    closeList()
                    html.append("<\(tag)>")
                    listTag = tag
                }
                html.append("<li>" + inline(item) + "</li>")
                index += 1
                continue
            }

            closeList()
            paragraph.append(trimmed)
            index += 1
        }
        flushAll()
        return html.joined(separator: "\n")
    }

    // MARK: - Blocks

    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = line.dropFirst(hashes)
        return rest.isEmpty || rest.first == " " ? hashes : nil
    }

    private static func isRule(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.contains("-") && trimmed.contains("|")
            && trimmed.allSatisfy { "|-: ".contains($0) }
    }

    private static func cells(_ line: String) -> [String] {
        var row = line.trimmingCharacters(in: .whitespaces)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|") { row.removeLast() }
        return row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func listItem(_ line: String) -> (tag: String, text: String)? {
        for bullet in ["- ", "* ", "+ "] where line.hasPrefix(bullet) {
            return ("ul", String(line.dropFirst(2)))
        }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, line.dropFirst(digits.count).hasPrefix(". ") {
            return ("ol", String(line.dropFirst(digits.count + 2)))
        }
        return nil
    }

    // MARK: - Inline

    /// Code spans are cut out first so nothing inside them is read as emphasis or a link.
    static func inline(_ text: String) -> String {
        let parts = text.components(separatedBy: "`")
        var out = ""
        for (i, part) in parts.enumerated() {
            if i % 2 == 1, i < parts.count - 1 {
                out += "<code>" + escape(part) + "</code>"
            } else {
                out += (i % 2 == 1 ? "`" : "") + marks(escape(part))
            }
        }
        return out
    }

    private static let rules: [(NSRegularExpression, String)] = [
        (#"!\[([^\]]*)\]\(([^)\s]+)[^)]*\)"#, #"<img alt="$1" src="$2">"#),
        (#"\[([^\]]+)\]\(([^)\s]+)[^)]*\)"#, #"<a href="$2">$1</a>"#),
        (#"\*\*(.+?)\*\*"#, "<strong>$1</strong>"),
        (#"__(.+?)__"#, "<strong>$1</strong>"),
        (#"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])"#, "<em>$1</em>"),
        (#"(?<!\w)_(?!\s)(.+?)(?<!\s)_(?!\w)"#, "<em>$1</em>"),
        (#"~~(.+?)~~"#, "<del>$1</del>"),
        (#"\n"#, " "),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    private static func marks(_ text: String) -> String {
        var result = text
        for (regex, template) in rules {
            result = regex.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result),
                withTemplate: template)
        }
        return result
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
