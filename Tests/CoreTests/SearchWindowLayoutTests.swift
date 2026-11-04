import AppKit
import SwiftUI
import Testing

@testable import ShlCommander

@MainActor
@Suite("Search window layout")
struct SearchWindowLayoutTests {
    private func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = table(in: child) { return table }
        }
        return nil
    }

    @Test("Path takes the spare width and the other columns keep theirs on resize")
    func pathAbsorbsResize() throws {
        let state = AppState(settings: isolatedSettings())
        let model = SearchModel(root: URL(fileURLWithPath: "/tmp"), includeHidden: false, state: state)
        let host = NSHostingView(
            rootView: SearchResultsTable(model: model, version: 0, scale: .standard))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 500),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let table = try #require(table(in: host))
        let clip = try #require(table.enclosingScrollView?.contentView)
        func rightEdge() -> CGFloat { table.rect(ofColumn: table.numberOfColumns - 1).maxX }
        let fixed = table.tableColumns.dropFirst().map(\.width)

        #expect(abs(rightEdge() - clip.bounds.width) < 2)

        window.setContentSize(NSSize(width: 1400, height: 500))
        host.layoutSubtreeIfNeeded()
        #expect(table.tableColumns.dropFirst().map(\.width) == fixed)
        #expect(abs(rightEdge() - clip.bounds.width) < 2)
        window.close()
    }

    @Test("the filter matches paths by text and names by wildcard")
    func filter() {
        let rows = ["/a/src/one.swift", "/a/docs/two.md", "/a/src/three.md"].map {
            SearchResult(url: URL(fileURLWithPath: $0), isDirectory: false, size: 0, modified: .distantPast)
        }
        #expect(SearchModel.filtered(rows, by: "SRC").map(\.name) == ["one.swift", "three.md"])
        #expect(SearchModel.filtered(rows, by: "*.md").map(\.name) == ["two.md", "three.md"])
        #expect(SearchModel.filtered(rows, by: "  ").count == 3)
    }
}
