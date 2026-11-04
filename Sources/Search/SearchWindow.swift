import AppKit
import QuickLookUI
import SwiftUI

/// Find Files: a recursive name search under the active pane's folder, with its results in a
/// window of their own.
///
/// One window per search, like Get Info, so two result lists can sit side by side.
@MainActor
enum SearchWindow {
    private static var windows: [NSWindow] = []

    static func show(state: AppState) {
        let panel = state.activePanel
        let model = SearchModel(
            root: panel.directory,
            includeHidden: panel.showHidden,
            state: state
        )
        let reference = AuxiliaryWindow.referenceWindow()
        model.mainWindow = reference

        let scale = UIScale(factor: AppSettings.shared.uiScale)
        let window = SearchResultsWindow(
            contentRect: NSRect(x: 0, y: 0, width: scale(860), height: scale(560)),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Find Files in \(panel.directory.lastPathComponent)"
        window.contentView = NSHostingView(rootView: SearchView(model: model).appZoom())
        window.isReleasedWhenClosed = false
        AuxiliaryWindow.centre(window, over: reference)
        AuxiliaryWindow.closeOnEscape(window)
        window.makeKeyAndOrderFront(nil)
        windows.append(window)

        let keys = SearchKeyHandler(window: window, model: model)
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [window] _ in
            MainActor.assumeIsolated {
                model.stop()
                keys.remove()
                if let preview = QLPreviewPanel.shared(), preview.isVisible,
                    preview.dataSource === QuickLookController.shared, window.isKeyWindow
                {
                    preview.orderOut(nil)
                }
                windows.removeAll { $0 === window }
            }
        }
    }
}

/// Claims Quick Look while it is the key window, so the preview panel shows the search results
/// rather than whatever the panes last offered it.
final class SearchResultsWindow: NSWindow {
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
    private var monitor: Any?

    init(window: NSWindow, model: SearchModel) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            guard let model, event.window === window,
                !(window.firstResponder is NSTextView)
            else { return event }
            return model.handleKey(event) ? nil : event
        }
    }

    func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

// MARK: - Model

@MainActor
@Observable
final class SearchModel {
    let root: URL
    var pattern = ""
    var includeHidden: Bool
    /// Rows in display order.
    private(set) var results: [SearchResult] = []
    var selection: Set<SearchResult.ID> = [] {
        didSet { refreshPreviewIfShowing() }
    }
    var sortOrder: [KeyPathComparator<SearchResult>] = [KeyPathComparator(\.path)] {
        didSet { resort() }
    }
    private(set) var isSearching = false
    /// Nil until a search has been run, so the window can tell "nothing yet" from "no hits".
    private(set) var lastPattern: String?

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

    var status: String {
        let count = results.count
        let found = "\(count) item\(count == 1 ? "" : "s") found"
        if isSearching { return "Searching… \(found)" }
        guard lastPattern != nil else { return "Wildcards: * ? [ ]. Separate patterns with ;" }
        return found
    }

    /// Path shown in the table: relative to the folder searched, which is the part that differs.
    func displayPath(_ result: SearchResult) -> String {
        let base = root.standardizedFileURL.path
        let path = result.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    // MARK: Searching

    func start() {
        stop()
        guard !FileSearcher.globs(from: pattern).isEmpty else { return }
        results = []
        selection = []
        lastPattern = pattern
        isSearching = true

        let root = self.root
        let pattern = self.pattern
        let hidden = includeHidden
        let stream = AsyncStream<[SearchResult]> { continuation in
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
            for await batch in stream {
                guard let self, !Task.isCancelled else { return }
                self.results.append(contentsOf: batch)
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
            Text("In \(model.root.path) and its subfolders")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            table

            HStack(spacing: scale(8)) {
                if model.isSearching { ProgressView().controlSize(.small) }
                Text(model.status).foregroundStyle(.secondary)
                Spacer()
                Button("Preview", action: model.preview)
                    .disabled(model.selection.isEmpty)
                Button("Go to File", action: model.goToFile)
                    .disabled(model.selection.isEmpty)
            }
        }
        .padding(scale(12))
        .font(.system(size: scale(12)))
        .onAppear { focus = .pattern }
    }

    private var table: some View {
        Table(model.results, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Name", value: \.name) { result in
                HStack(spacing: scale(4)) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: result.path))
                        .resizable()
                        .frame(width: scale(16), height: scale(16))
                    Text(result.name).lineLimit(1)
                }
            }
            .width(min: scale(120), ideal: scale(200))
            TableColumn("Path", value: \.path) { result in
                Text(model.displayPath(result))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(result.path)
            }
            .width(min: scale(160), ideal: scale(320))
            TableColumn("Ext", value: \.ext) { result in
                Text(result.ext)
            }
            .width(min: scale(36), ideal: scale(50))
            TableColumn("Size", value: \.size) { result in
                Text(result.isDirectory ? "<DIR>" : Formatters.size(result.size))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: scale(60), ideal: scale(80))
            TableColumn("Modified", value: \.modified) { result in
                Text(Formatters.timestamp.string(from: result.modified))
            }
            .width(min: scale(110), ideal: scale(130))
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

    private func search() {
        model.start()
        focus = .table
    }
}
