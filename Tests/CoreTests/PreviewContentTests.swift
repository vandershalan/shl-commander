import Foundation
import Testing

@testable import ShlCommander

@Suite("Preview")
struct PreviewContentTests {
    private func write(_ tree: TempTree, _ name: String, _ data: Data) throws -> URL {
        let url = tree.root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    @Test("each kind of file opens in the mode that suits it")
    func automaticModes() throws {
        let tree = try TempTree("preview-modes")
        defer { tree.remove() }
        let binary = Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0xFF, 0x01])

        #expect(PreviewMode.automatic(for: try write(tree, "a.jar", binary)) == .hex)
        #expect(PreviewMode.automatic(for: try write(tree, "a.zzqx", binary)) == .hex)
        #expect(PreviewMode.automatic(for: try write(tree, "a.zzqx2", Data("hi".utf8))) == .text)
        #expect(PreviewMode.automatic(for: try write(tree, "NOTES", Data("hi".utf8))) == .text)
        #expect(PreviewMode.automatic(for: try write(tree, "a.swift", Data("let".utf8))) == .text)
        #expect(PreviewMode.automatic(for: try write(tree, "a.md", Data("# x".utf8))) == .markdown)
        #expect(PreviewMode.automatic(for: try write(tree, "a.html", Data("<p>".utf8))) == .html)
        #expect(PreviewMode.automatic(for: try write(tree, "a.png", binary)) == .quickLook)
        #expect(PreviewMode.automatic(for: try write(tree, "a.pdf", binary)) == .quickLook)
    }

    @Test("binary bytes read as text keep line breaks and turn controls into dots")
    func binaryAsText() {
        let text = PreviewContent.text(Data([0x41, 0x00, 0x0A, 0x42, 0x07]))
        #expect(text == "A.\nB.")
    }

    @Test("hex mode dumps, and a long file is marked as cut short")
    func hexAndTruncation() throws {
        let tree = try TempTree("preview-hex")
        defer { tree.remove() }
        let small = try write(tree, "s.bin", Data([0xCA, 0xFE]))
        let rendered = PreviewContent.render(small, as: .hex)
        #expect(rendered.body.contains("ca fe"))
        #expect(!rendered.truncated)

        let big = try tree.file("big.bin", bytes: PreviewContent.hexLimit + 1)
        #expect(PreviewContent.render(big, as: .hex).truncated)
    }

    @Test("markdown becomes headings, lists, code, tables and inline marks")
    func markdown() {
        let html = MarkdownHTML.render(
            """
            # Title
            Some **bold** and *it* with `a<b` and [link](http://x).

            - one
            - two

            1. first

            ```
            <tag>
            ```

            | A | B |
            |---|---|
            | 1 | 2 |

            > quoted
            """)
        #expect(html.contains("<h1>Title</h1>"))
        #expect(html.contains("<strong>bold</strong>"))
        #expect(html.contains("<em>it</em>"))
        #expect(html.contains("<code>a&lt;b</code>"))
        #expect(html.contains(#"<a href="http://x">link</a>"#))
        #expect(html.contains("<ul>\n<li>one</li>\n<li>two</li>\n</ul>"))
        #expect(html.contains("<ol>\n<li>first</li>"))
        #expect(html.contains("<pre><code>&lt;tag&gt;</code></pre>"))
        #expect(html.contains("<th>A</th><th>B</th>"))
        #expect(html.contains("<td>1</td><td>2</td>"))
        #expect(html.contains("<blockquote><p>quoted</p></blockquote>"))
    }
}
