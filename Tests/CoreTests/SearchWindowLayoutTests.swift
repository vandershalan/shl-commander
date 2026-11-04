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

    @Test("the date column fits a full timestamp at every zoom")
    func dateFits() {
        for factor in [0.8, 1.0, 1.5] {
            let scale = UIScale(factor: factor)
            let font = NSFont.monospacedDigitSystemFont(ofSize: scale(12), weight: .regular)
            let field = NSTextField(labelWithString: "2026-12-31 23:59")
            field.font = font
            let needed = field.intrinsicContentSize.width + 4
            #expect(SearchResultsTable.Coordinator.dateWidth(in: font) >= needed)
        }
    }

    @Test("the pattern field has focus, text selected, before the window is shown")
    func focusBeforeShow() throws {
        let state = AppState(settings: isolatedSettings())
        let model = SearchModel(root: URL(fileURLWithPath: "/tmp"), includeHidden: false, state: state)
        model.pattern = "*.txt"
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SearchView(model: model))
        window.contentView?.layoutSubtreeIfNeeded()

        SearchWindow.focusPatternField(in: window)

        #expect(!window.isVisible)
        let editor = try #require(window.firstResponder as? NSTextView)
        #expect(editor.string == "*.txt")
        #expect(editor.selectedRange() == NSRange(location: 0, length: 5))
        window.close()
    }
}
