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
            window.makeKeyAndOrderFront(nil)
            model.isWindowVisible = true
            model.focusPattern()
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
        // Tuned before the window goes on screen, so the columns are not seen settling.
        window.contentView?.layoutSubtreeIfNeeded()
        pinFlexibleColumn(in: window)
        window.makeKeyAndOrderFront(nil)

        self.window = window
        self.model = model
    }

    /// Makes the Path column the one that absorbs a window resize.
    ///
    /// SwiftUI's `Table` gives no say over this, and its default hands the change to the last
    /// column, so Modified grew with the window.
    private static func pinFlexibleColumn(in window: NSWindow, retry: Bool = true) {
        guard let table = firstTable(in: window.contentView) else {
            // Not built yet: one more pass, then give up rather than poll.
            if retry { DispatchQueue.main.async { pinFlexibleColumn(in: window, retry: false) } }
            return
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for column in table.tableColumns.dropFirst() {
            column.resizingMask = .userResizingMask
        }
    }

    private static func firstTable(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = firstTable(in: child) { return table }
        }
        return nil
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

// MARK: - Model

@MainActor
@Observable
final class SearchModel {
    var root: URL
    var pattern = ""
    /// Bumped to ask the view to focus the pattern field and select its text.
    private(set) var focusRequest = 0
    var includeHidden: Bool
    /// Rows in display order.
    private(set) var results: [SearchResult] = []
    var selection: Set<SearchResult.ID> = [] {
        didSet { refreshPreviewIfShowing() }
    }
    var sortOrder: [SearchResultComparator] = [SearchResultComparator(field: .path)] {
        didSet { resort() }
    }
    private(set) var isSearching = false
    /// Items looked at by the current or last search.
    private(set) var scanned = 0
    /// Folder the walk is in, shown under the table while searching.
    private(set) var currentDirectory: String = ""
    /// Nil until a search has been run, so the window can tell "nothing yet" from "no hits".
    private(set) var lastPattern: String?
    /// Folder the shown results came from. `root` moves with the pane between searches; this
    /// stays with the results.
    private(set) var resultsRoot: URL?
    /// False while the window is hidden, which is when the main window shows the search's
    /// progress instead.
    var isWindowVisible = true

    @ObservationIgnored private let state: AppState
    @ObservationIgnored weak var mainWindow: NSWindow?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    /// Re-sorting the whole list on every batch is wasted work once the list is long; past this,
    /// the order is fixed up once the walk ends.
    private static let liveSortLimit = 20_000

    init(root: URL, includeHidden: Bool, state: AppState) {
        self.root = root
        self.includeHidden = includeHidden
        self.state = state
    }

    /// Names the folder searched, so the window needs no separate line for it.
    var title: String {
        "Find Files in \((root.path as NSString).abbreviatingWithTildeInPath)"
    }

    func focusPattern() { focusRequest += 1 }

    /// `12 345`: a plain space between thousands, whatever the system locale says.
    static func count(_ value: Int) -> String {
        countFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private static let countFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = " "
        formatter.groupingSize = 3
        return formatter
    }()

    /// `12 found, 3 456 scanned`.
    var counts: String {
        "\(Self.count(results.count)) found, \(Self.count(scanned)) scanned"
    }

    var status: String {
        let found = counts
        if isSearching { return "Searching… \(found)" }
        guard lastPattern != nil else { return "Wildcards: * ? [ ]. Separate patterns with ;" }
        return found
    }

    // MARK: Searching

    func start() {
        stop()
        guard !FileSearcher.globs(from: pattern).isEmpty else { return }
        results = []
        selection = []
        lastPattern = pattern
        resultsRoot = root
        scanned = 0
        currentDirectory = root.path
        isSearching = true

        let root = self.root
        let pattern = self.pattern
        let hidden = includeHidden
        let stream = AsyncStream<SearchProgress> { continuation in
            let worker = Task.detached(priority: .userInitiated) {
                FileSearcher.search(
                    in: root,
                    pattern: pattern,
                    includeHidden: hidden,
                    isCancelled: { Task.isCancelled }
                ) { continuation.yield($0) }
                continuation.finish()
            }
            continuation.onTermination = { _ in worker.cancel() }
        }

        searchTask = Task { [weak self] in
            for await progress in stream {
                guard let self, !Task.isCancelled else { return }
                self.scanned = progress.scanned
                if let directory = progress.directory { self.currentDirectory = directory.path }
                guard !progress.hits.isEmpty else { continue }
                self.results.append(contentsOf: progress.hits)
                if self.results.count <= Self.liveSortLimit { self.resort() }
            }
            guard let self, !Task.isCancelled else { return }
            self.resort()
            self.isSearching = false
        }
    }

    func stop() {
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
    }

    private func resort() {
        results.sort(using: sortOrder)
    }

    // MARK: Actions

    /// Selected rows in the order they are shown.
    var selectedResults: [SearchResult] {
        results.filter { selection.contains($0.id) }
    }

    func act(on ids: Set<SearchResult.ID>, _ action: () -> Void) {
        if !ids.isEmpty, ids != selection { selection = ids }
        action()
    }

    func preview() {
        guard prepareQuickLook() else { return }
        QuickLookController.shared.toggle()
    }

    /// Keeps an open preview in step with the selection, so arrowing down the list previews
    /// each file in turn.
    private func refreshPreviewIfShowing() {
        guard let panel = QLPreviewPanel.shared(), panel.isVisible,
            panel.dataSource === QuickLookController.shared,
            mainWindow?.isKeyWindow != true,
            prepareQuickLook()
        else { return }
        panel.reloadData()
    }

    private func prepareQuickLook() -> Bool {
        let files = selectedResults.filter { !$0.isDirectory }.map(\.url)
        return QuickLookController.shared.prepare(files, startingAt: 0)
    }

    func viewAsText() {
        guard let file = selectedResults.first(where: { !$0.isDirectory }) else { return }
        InternalViewer.show(file.url)
    }

    /// Opens the folder holding the first selected item in the active pane, with the cursor on
    /// it, and brings the main window forward.
    func goToFile() {
        guard let result = selectedResults.first else { return }
        let panel = state.activePanel
        // A hidden hit would otherwise land in a pane that hides it, leaving the cursor nowhere.
        let hidden = (try? result.url.resourceValues(forKeys: [.isHiddenKey]))?.isHidden == true
        if hidden, !panel.showHidden {
            state.left.showHidden = true
            state.right.showHidden = true
        }
        panel.navigate(to: result.folder, selecting: result.name)
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    /// Lists the results in a new tab of the active pane, named after the pattern, where they can
    /// be copied, moved, deleted or packed like any folder's contents.
    func openInPanel() {
        guard let lastPattern, let resultsRoot, !results.isEmpty else { return }
        let listing = SearchListing(
            pattern: lastPattern.trimmingCharacters(in: .whitespaces),
            root: resultsRoot,
            urls: results.map(\.url)
        )
        state.activePanel.openTab(location: .search(listing))
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    func revealInFinder() {
        let urls = selectedResults.map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func copyPaths() {
        let paths = selectedResults.map(\.path)
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    func open() {
        for result in selectedResults where !result.isDirectory {
            NSWorkspace.shared.open(result.url)
        }
    }

    /// The panes' own bindings, reused so F3, ⌘Y and Return mean the same thing here.
    /// Space previews too, as it does in the Finder.
    func handleKey(_ event: NSEvent) -> Bool {
        if event.keyCode == 49,
            event.modifierFlags.intersection(KeyChord.significant).isEmpty
        {
            preview()
            return true
        }
        switch state.keymap.command(for: event) {
        case .quickLook: preview()
        case .viewInternal: viewAsText()
        case .openCursor: goToFile()
        case .editFile: open()
        case .revealInFinder: revealInFinder()
        case .copyPathToClipboard, .copyToClipboard: copyPaths()
        default: return false
        }
        return true
    }
}

// MARK: - View

struct SearchView: View {
    @Bindable var model: SearchModel

    @Environment(\.uiScale) private var scale
    @FocusState private var focus: Field?

    private enum Field { case pattern, table }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(scale(12))
            Divider()
            table
            Divider()
            footer
        }
        .font(.system(size: scale(12)))
        .defaultFocus($focus, .pattern)
        .onAppear(perform: focusPattern)
        .onChange(of: model.focusRequest) { focusPattern() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: scale(8)) {
            HStack(spacing: scale(8)) {
                TextField("Name pattern, e.g. *.swift; report*", text: $model.pattern)
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .pattern)
                    .onSubmit(search)
                Toggle("Hidden files", isOn: $model.includeHidden)
                if model.isSearching {
                    Button("Stop", action: model.stop)
                } else {
                    Button("Search", action: search)
                        .keyboardShortcut(.defaultAction)
                        .disabled(FileSearcher.globs(from: model.pattern).isEmpty)
                }
            }
        }
    }

    /// Tinted so it reads as the window's status bar rather than as one more row of results.
    private var footer: some View {
        HStack(spacing: scale(8)) {
            if model.isSearching { ProgressView().controlSize(.small) }
            Text(model.status)
                .monospacedDigit()
                .layoutPriority(1)
            if model.isSearching {
                Text(model.currentDirectory)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.currentDirectory)
            }
            Spacer(minLength: scale(8))
            Button("Preview", action: model.preview)
                .disabled(model.selection.isEmpty)
            Button("Go to File", action: model.goToFile)
                .disabled(model.selection.isEmpty)
            Button("Open in Panel", action: model.openInPanel)
                .disabled(model.results.isEmpty)
                .help("List the results in a new tab of the active pane")
        }
        .padding(.horizontal, scale(12))
        .padding(.vertical, scale(8))
        .background(Color.accentColor.opacity(0.14))
    }

    private var table: some View {
        Table(model.results, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Path", sortUsing: SearchResultComparator(field: .path)) { result in
                HStack(spacing: scale(4)) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: result.path))
                        .resizable()
                        .frame(width: scale(16), height: scale(16))
                    Text(result.path)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(result.path)
                }
            }
            // The only flexible column, so it takes whatever width the window has to spare and
            // the fixed ones stay packed against the right edge.
            .width(min: scale(200), ideal: scale(800))
            TableColumn("Ext", sortUsing: SearchResultComparator(field: .ext)) { result in
                Text(result.ext)
            }
            .width(scale(50))
            TableColumn("Size", sortUsing: SearchResultComparator(field: .size)) { result in
                Text(result.isDirectory ? "<DIR>" : Formatters.size(result.size))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(scale(80))
            TableColumn("Modified", sortUsing: SearchResultComparator(field: .modified)) { result in
                Text(Formatters.timestamp.string(from: result.modified))
            }
            .width(scale(108))
        }
        .focused($focus, equals: .table)
        .contextMenu(forSelectionType: SearchResult.ID.self) { ids in
            // A right-click on a row outside the selection acts on that row alone.
            Button("Preview") { model.act(on: ids, model.preview) }
            Button("View as Text") { model.act(on: ids, model.viewAsText) }
            Button("Go to File") { model.act(on: ids, model.goToFile) }
            Divider()
            Button("Open") { model.act(on: ids, model.open) }
            Button("Reveal in Finder") { model.act(on: ids, model.revealInFinder) }
            Button("Copy Path") { model.act(on: ids, model.copyPaths) }
        } primaryAction: { ids in
            model.act(on: ids, model.goToFile)
        }
    }

    /// Focuses the pattern and selects it, so typing replaces the last search outright.
    ///
    /// Deferred twice: the hosting view is not in a window yet on first appearance, and the field
    /// editor only exists once focus has actually moved.
    private func focusPattern() {
        DispatchQueue.main.async {
            focus = .pattern
            DispatchQueue.main.async {
                if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                    editor.selectAll(nil)
                }
            }
        }
    }

    private func search() {
        model.start()
        focus = .table
    }
}
