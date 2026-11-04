import AppKit
import QuickLookUI
import SwiftUI

/// Find Files: a recursive name search under the active pane's folder, with its results in a
/// window of their own.
///
/// A single window that hides rather than closes, so reopening it brings back the last pattern
/// and its results. A search left running keeps running while the window is hidden.
@MainActor
enum SearchWindow {
    private static var window: SearchResultsWindow?
    private static var model: SearchModel? {
        get { SearchActivity.shared.model }
        set { SearchActivity.shared.model = newValue }
    }

    static func show(state: AppState) {
        let panel = state.activePanel
        let reference = AuxiliaryWindow.referenceWindow(excluding: window)

        if let window, let model {
            // The next search runs from wherever the pane is now; the results on screen keep
            // their full paths, so they stay meaningful.
            if !model.isSearching { model.root = panel.directory }
            model.mainWindow = reference
            window.title = model.title
            if !window.isVisible { AuxiliaryWindow.centre(window, over: reference) }
            focusPatternField(in: window)
            window.makeKeyAndOrderFront(nil)
            model.isWindowVisible = true
            return
        }

        let model = SearchModel(
            root: panel.directory,
            includeHidden: panel.showHidden,
            state: state
        )
        model.mainWindow = reference

        let scale = UIScale(factor: AppSettings.shared.uiScale)
        let window = SearchResultsWindow(
            contentRect: NSRect(x: 0, y: 0, width: scale(1100), height: scale(620)),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = model.title
        window.contentView = NSHostingView(rootView: SearchView(model: model).appZoom())
        window.isReleasedWhenClosed = false
        window.delegate = window
        AuxiliaryWindow.centre(window, over: reference)
        // Never torn down: closing only hides the window, so it never posts willClose.
        AuxiliaryWindow.closeOnEscape(window)
        _ = SearchKeyHandler(window: window, model: model)
        window.contentView?.layoutSubtreeIfNeeded()
        focusPatternField(in: window)
        window.makeKeyAndOrderFront(nil)

        self.window = window
        self.model = model
    }
}

extension SearchWindow {
    /// Puts the pattern field in charge before the window is on screen, with its text selected.
    ///
    /// Focusing it after the window appears — all SwiftUI's focus state can do — makes the
    /// system animate the focus ring in, which reads as something unfolding out of the field.
    static func focusPatternField(in window: NSWindow) {
        guard let field = patternField(in: window.contentView) else { return }
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// The leftmost editable field: the pattern sits to the left of the filter.
    private static func patternField(in root: NSView?) -> NSTextField? {
        var fields: [NSTextField] = []
        func collect(_ view: NSView) {
            if let field = view as? NSTextField, field.isEditable { fields.append(field) }
            view.subviews.forEach(collect)
        }
        if let root { collect(root) }
        return fields.min { a, b in
            a.convert(a.bounds, to: nil).minX < b.convert(b.bounds, to: nil).minX
        }
    }
}

/// The one Find Files session, observable so the main window can show a search that is still
/// running after its window was closed.
@MainActor
@Observable
final class SearchActivity {
    static let shared = SearchActivity()
    var model: SearchModel?

    /// A search still walking while its window is hidden.
    var backgroundSearch: SearchModel? {
        guard let model, model.isSearching, !model.isWindowVisible else { return nil }
        return model
    }
}

/// Claims Quick Look while it is the key window, so the preview panel shows the search results
/// rather than whatever the panes last offered it.
final class SearchResultsWindow: NSWindow, NSWindowDelegate {
    /// Hides instead of closing, which is what keeps the last search for the next open.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        MainActor.assumeIsolated {
            if let preview = QLPreviewPanel.shared(), preview.isVisible,
                preview.dataSource === QuickLookController.shared
            {
                preview.orderOut(nil)
            }
            sender.orderOut(nil)
            SearchActivity.shared.model?.isWindowVisible = false
        }
        return false
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = QuickLookController.shared
            panel.delegate = QuickLookController.shared
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
        }
    }
}

/// Routes the app's own bindings for preview, view, open and reveal to the result list while
/// the search window is key. The pattern field keeps its keys: nothing here fires while text is
/// being edited.
@MainActor
private final class SearchKeyHandler {
    /// The window lives as long as the app, so its handler does too.
    private static var live: [SearchKeyHandler] = []
    private var monitor: Any?

    init(window: NSWindow, model: SearchModel) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            guard let model, event.window === window,
                !(window.firstResponder is NSTextView)
            else { return event }
            return model.handleKey(event) ? nil : event
        }
        Self.live.append(self)
    }
}

