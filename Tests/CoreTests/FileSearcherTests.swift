import Foundation
import Testing

@testable import ShlCommander

@Suite("FileSearcher")
struct FileSearcherTests {
    private func names(in tree: TempTree, _ pattern: String, hidden: Bool = false) -> Set<String> {
        var found: [SearchResult] = []
        FileSearcher.search(in: tree.root, pattern: pattern, includeHidden: hidden) {
            found += $0.hits
        }
        let base = tree.root.resolvingSymlinksInPath().path + "/"
        return Set(found.map { $0.url.resolvingSymlinksInPath().path.replacingOccurrences(of: base, with: "") })
    }

    @Test("a plain word matches anywhere in the name; wildcards are taken as written")
    func globs() {
        #expect(FileSearcher.globs(from: "report") == ["*report*"])
        #expect(FileSearcher.globs(from: "*.jpg; *.png,a?c") == ["*.jpg", "*.png", "a?c"])
        #expect(FileSearcher.globs(from: " ; ").isEmpty)
    }

    @Test("finds matches in subfolders, ignoring case")
    func recursive() throws {
        let tree = try TempTree("search")
        defer { tree.remove() }
        try tree.file("a.TXT")
        try tree.file("sub/b.txt")
        try tree.file("sub/deep/c.txt")
        try tree.file("sub/d.md")

        #expect(names(in: tree, "*.txt") == ["a.TXT", "sub/b.txt", "sub/deep/c.txt"])
        #expect(names(in: tree, "*.md;c.*") == ["sub/d.md", "sub/deep/c.txt"])
    }

    @Test("folders match by name too, and report no size")
    func folders() throws {
        let tree = try TempTree("search")
        defer { tree.remove() }
        try tree.directory("photos/2024")
        try tree.file("photos/x.jpg", bytes: 10)

        var found: [SearchResult] = []
        FileSearcher.search(in: tree.root, pattern: "photo", includeHidden: false) { found += $0.hits }
        #expect(found.count == 1)
        #expect(found.first?.isDirectory == true)
        #expect(found.first?.size == 0)

        found = []
        FileSearcher.search(in: tree.root, pattern: "*.jpg", includeHidden: false) { found += $0.hits }
        #expect(found.first?.size == 10)
        #expect(found.first?.ext == "jpg")
    }

    @Test("hidden items are skipped unless asked for")
    func hidden() throws {
        let tree = try TempTree("search")
        defer { tree.remove() }
        try tree.file(".secret.txt")
        try tree.file(".git/config.txt")
        try tree.file("plain.txt")

        #expect(names(in: tree, "*.txt") == ["plain.txt"])
        #expect(names(in: tree, "*.txt", hidden: true) == [".secret.txt", ".git/config.txt", "plain.txt"])
    }

    @Test("a cancelled search stops early")
    func cancel() throws {
        let tree = try TempTree("search")
        defer { tree.remove() }
        for index in 0..<50 { try tree.file("f\(index).txt") }

        var found = 0
        FileSearcher.search(in: tree.root, pattern: "*", includeHidden: false, isCancelled: { true }) {
            found += $0.hits.count
        }
        #expect(found == 0)
    }

    @Test("the last report carries the total scanned, even with no hits")
    func progress() throws {
        let tree = try TempTree("search")
        defer { tree.remove() }
        try tree.file("a/b.txt")
        try tree.file("c.txt")

        var last: SearchProgress?
        let scanned = FileSearcher.search(in: tree.root, pattern: "nothing", includeHidden: false) {
            last = $0
        }
        #expect(scanned == 3)
        #expect(last?.scanned == 3)
        #expect(last?.hits.isEmpty == true)
    }

    @MainActor
    @Test("counters group thousands with a space")
    func counts() {
        #expect(SearchModel.count(999) == "999")
        #expect(SearchModel.count(12_345) == "12 345")
        #expect(SearchModel.count(1_234_567) == "1 234 567")
    }
}
