import AppKit
import Observation
import QuickLookUI

/// State behind the Find Files window: the search itself, its results, and what the user does
/// with them.
@MainActor
@Observable
final class SearchModel {
    var root: URL
    var pattern = ""
    /// Narrows the results already found without searching again.
    var filter = "" {
        didSet { if filter != oldValue { rebuildRows() } }
    }
    /// Bumped to ask the view to focus the pattern field and select its text.
    private(set) var focusRequest = 0
    var includeHidden: Bool
    /// Everything found, sorted.
    private(set) var results: [SearchResult] = []
    /// What the table shows: `results` passed through the filter.
    private(set) var rows: [SearchResult] = []
    /// Bumped whenever `rows` is replaced, so the table reloads only then.
    private(set) var rowsVersion = 0
    var selection: Set<SearchResult.ID> = [] {
        didSet { refreshPreviewIfShowing() }
    }
    var sortOrder: [SearchResultComparator] = [SearchResultComparator(field: .path)] {
        didSet { resort() }
    }
    private(set) var isSearching = false
    /// Items looked at by the current or last search.
    private(set) var scanned = 0
    /// Folder the walk is in, shown in the footer while searching.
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
    @ObservationIgnored weak var tableView: NSTableView?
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

    func focusTable() {
        guard let tableView else { return }
        tableView.window?.makeFirstResponder(tableView)
        if tableView.selectedRow < 0, tableView.numberOfRows > 0 {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
    }

    // MARK: Status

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

    /// `12 found, 3 456 scanned`, with how many the filter lets through when one is set.
    var counts: String {
        let found = "\(Self.count(results.count)) found, \(Self.count(scanned)) scanned"
        guard isFiltering else { return found }
        return "\(Self.count(rows.count)) shown, " + found
    }

    var status: String {
        if isSearching { return "Searching… \(counts)" }
        guard lastPattern != nil else { return "Wildcards: * ? [ ]. Separate patterns with ;" }
        return counts
    }

    // MARK: Searching

    func start() {
        stop()
        guard !FileSearcher.globs(from: pattern).isEmpty else { return }
        results = []
        selection = []
        rebuildRows()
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
                if self.results.count <= Self.liveSortLimit {
                    self.resort()
                } else {
                    self.rebuildRows()
                }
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
        rebuildRows()
    }

    // MARK: Filtering

    var isFiltering: Bool { !filter.trimmingCharacters(in: .whitespaces).isEmpty }

    private func rebuildRows() {
        rows = Self.filtered(results, by: filter)
        rowsVersion += 1
    }

    /// Wildcards match against the name, as the search does; plain text matches anywhere in the
    /// path, so typing a folder's name narrows to what lies under it.
    static func filtered(_ results: [SearchResult], by filter: String) -> [SearchResult] {
        let text = filter.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return results }
        if text.contains(where: { "*?[".contains($0) }) {
            let globs = FileSearcher.globs(from: text)
            return results.filter { FileSearcher.matches($0.name, globs: globs) }
        }
        return results.filter { $0.path.localizedCaseInsensitiveContains(text) }
    }

    // MARK: Actions

    /// Selected rows in the order they are shown.
    var selectedResults: [SearchResult] {
        rows.filter { selection.contains($0.id) }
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

    /// Lists the rows on show — filtered, if a filter is set — in a new tab of the active pane,
    /// where they can be copied, moved, deleted or packed like any folder's contents.
    func openInPanel() {
        guard let lastPattern, let resultsRoot, !rows.isEmpty else { return }
        let listing = SearchListing(
            pattern: lastPattern.trimmingCharacters(in: .whitespaces),
            root: resultsRoot,
            urls: rows.map(\.url)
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
