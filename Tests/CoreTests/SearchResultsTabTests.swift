import Foundation
import Testing

@testable import ShlCommander

@Suite("Search results")
struct SearchResultComparatorTests {
    private func result(_ path: String, size: Int64, directory: Bool = false) -> SearchResult {
        SearchResult(
            url: URL(fileURLWithPath: path), isDirectory: directory, size: size,
            modified: .distantPast)
    }

    @Test("sorted by size, folders come last whichever way the sort runs")
    func foldersLastBySize() {
        let rows = [
            result("/a/dir", size: 0, directory: true),
            result("/a/big", size: 300),
            result("/a/small", size: 10),
        ]
        let up = rows.sorted(using: SearchResultComparator(field: .size))
        #expect(up.map(\.name) == ["small", "big", "dir"])
        let down = rows.sorted(using: SearchResultComparator(field: .size, order: .reverse))
        #expect(down.map(\.name) == ["big", "small", "dir"])
    }

    @Test("ties fall back to the path")
    func tiesByPath() {
        let rows = [result("/b/x.txt", size: 1), result("/a/x.txt", size: 1)]
        let sorted = rows.sorted(using: SearchResultComparator(field: .ext))
        #expect(sorted.map(\.path) == ["/a/x.txt", "/b/x.txt"])
    }
}

@MainActor
@Suite("Search results tab")
struct SearchResultsTabTests {
    @Test("results open as a tab named after the pattern, rows named by relative path")
    func opensAsTab() async throws {
        let tree = try TempTree("search-tab")
        defer { tree.remove() }
        let hit = try tree.file("sub/deep/a.txt", bytes: 3)
        let gone = try tree.file("b.txt")
        let root = tree.root.resolvingSymlinksInPath()

        let panel = PanelViewModel(directory: tree.root)
        panel.navigate(to: tree.root)
        await panel.settle()

        let listing = SearchListing(
            pattern: "*.txt", root: tree.root,
            urls: [hit, gone])
        try FileManager.default.removeItem(at: gone)
        panel.openTab(location: .search(listing))
        await panel.settle()

        #expect(panel.tabs.count == 2)
        #expect(panel.tabs[1].title == "S:*.txt")
        #expect(panel.isSearchResults)
        // The vanished hit is dropped; `..` leads back to the searched folder.
        #expect(panel.entries.map(\.name) == ["..", "sub/deep/a.txt"])
        #expect(panel.directory.resolvingSymlinksInPath() == root)

        panel.goUp()
        await panel.settle()
        #expect(!panel.isSearchResults)
        #expect(panel.directory.resolvingSymlinksInPath().path == root.path)
    }

    @Test("a search tab is saved as the folder it searched")
    func notPersisted() throws {
        let listing = SearchListing(
            pattern: "x", root: URL(fileURLWithPath: "/tmp"), urls: [URL(fileURLWithPath: "/tmp/x")])
        let tab = PanelTab(location: .search(listing))
        let data = try JSONEncoder().encode(tab)
        let restored = try JSONDecoder().decode(PanelTab.self, from: data)
        #expect(restored.search == nil)
        #expect(restored.location == .directory(URL(fileURLWithPath: "/tmp")))
    }
}
