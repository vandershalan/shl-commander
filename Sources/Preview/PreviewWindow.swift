import AppKit
import Observation
import QuickLookUI
import WebKit

/// The Space preview: a floating panel that shows the file under the cursor and follows the
/// cursor as it moves, with a switch between Preview, Text, Hex, HTML and Markdown.
///
/// A window of the app's own rather than the system Quick Look panel: that one opens with a
/// zoom from a small placeholder, has no way to show a file as text or hex, and shows only an
/// icon for anything macOS has no viewer for.
///
/// The panel never takes the keyboard on its own (`becomesKeyOnlyIfNeeded`), so the arrows
/// keep moving the pane's cursor and the preview keeps up.
@MainActor
final class PreviewWindow: NSObject, NSWindowDelegate {
    static let shared = PreviewWindow()

    private var panel: NSPanel?
    private let modeControl = NSSegmentedControl()
    private let container = NSView()
    private let status = NSTextField(labelWithString: "")
    private var textScroll: NSScrollView?
    private var textView: NSTextView?
    private var webView: WKWebView?
    private var quickLookView: QLPreviewView?

    private weak var state: AppState?
    private weak var returnWindow: NSWindow?
    private var keyMonitor: Any?
    private var loadTask: Task<Void, Never>?

    /// What is on screen now, so a cursor move onto the same file does not reload it.
    private var shownEntry: FileEntry?
    private var shownURL: URL?
    private var mode: PreviewMode = .text

    var isVisible: Bool { panel?.isVisible ?? false }

    // MARK: - Showing and hiding

    func show(for state: AppState) {
        self.state = state
        returnWindow = AuxiliaryWindow.referenceWindow(excluding: panel)
        let panel = self.panel ?? makePanel()
        if !panel.isVisible {
            if !panel.setFrameUsingName(Self.frameName) {
                AuxiliaryWindow.centre(panel, over: returnWindow)
            }
            panel.orderFront(nil)
        }
        installKeyMonitor()
        shownEntry = nil
        follow()
    }

    func close() {
        guard let panel, panel.isVisible else { return }
        panel.saveFrame(usingName: Self.frameName)
        panel.orderOut(nil)
        teardown()
    }

    private func teardown() {
        loadTask?.cancel()
        loadTask = nil
        quickLookView?.previewItem = nil
        webView?.loadHTMLString("", baseURL: nil)
        textView?.string = ""
        shownEntry = nil
        shownURL = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        // The panel may have taken the keyboard for a text selection; hand it back.
        returnWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        panel?.saveFrame(usingName: Self.frameName)
        teardown()
    }

    private static let frameName = "FilePreviewWindow"

    // MARK: - Following the cursor

    /// Shows the active pane's cursor row, and re-arms itself to run again when either changes.
    private func follow() {
        guard isVisible, let state else { return }
        let entry = withObservationTracking {
            state.activePanel.cursorEntry
        } onChange: { [weak self] in
            Task { @MainActor in self?.follow() }
        }
        guard entry != shownEntry else { return }
        shownEntry = entry
        load(entry)
    }

    private func load(_ entry: FileEntry?) {
        loadTask?.cancel()
        guard let entry, !entry.isDirectory else {
            shownURL = nil
            panel?.title = entry.map { $0.isParent ? ".." : $0.name } ?? "Preview"
            modeControl.isEnabled = false
            showText(entry?.isDirectory == true ? "Folder" : "", note: "")
            return
        }
        panel?.title = entry.name
        modeControl.isEnabled = true

        loadTask = Task { [weak self] in
            // A member of an archive is pulled out to a scratch copy first.
            var url = entry.url
            if let origin = entry.archive {
                do {
                    url = try await ArchiveStore.shared.materialise(
                        member: origin.member, from: origin.archive)
                } catch {
                    self?.showText(error.localizedDescription, note: "")
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            let target = url
            let mode = await Task.detached { PreviewMode.automatic(for: target) }.value
            guard !Task.isCancelled else { return }
            self.shownURL = url
            self.display(mode)
        }
    }

    // MARK: - Modes

    private func display(_ mode: PreviewMode) {
        self.mode = mode
        modeControl.selectedSegment = mode.rawValue
        guard let url = shownURL else { return }

        if mode == .quickLook {
            showQuickLook(url)
            return
        }
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let rendered = await Task.detached { PreviewContent.render(url, as: mode) }.value
            guard !Task.isCancelled, let self, self.shownURL == url, self.mode == mode else {
                return
            }
            let note = rendered.truncated ? "Showing the start of the file only" : ""
            switch mode {
            case .text, .hex, .quickLook:
                self.showText(rendered.body, note: note)
            case .html, .markdown:
                self.showWeb(rendered.body, base: url.deletingLastPathComponent(), note: note)
            }
        }
    }

    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        guard let mode = PreviewMode(rawValue: sender.selectedSegment) else { return }
        display(mode)
    }

    private func showText(_ text: String, note: String) {
        let view = textScroll ?? makeTextView()
        textView?.string = text
        textView?.scroll(.zero)
        present(view, note: note)
    }

    private func showWeb(_ html: String, base: URL, note: String) {
        let web = webView ?? makeWebView()
        web.loadHTMLString(html, baseURL: base)
        present(web, note: note)
    }

    private func showQuickLook(_ url: URL) {
        let view = quickLookView ?? makeQuickLookView()
        view.previewItem = url as NSURL
        present(view, note: "")
    }

    /// Swaps the visible renderer. The others stay alive so the next switch is instant.
    private func present(_ view: NSView, note: String) {
        for subview in container.subviews where subview !== view { subview.isHidden = true }
        if view.superview !== container {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                view.topAnchor.constraint(equalTo: container.topAnchor),
                view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }
        view.isHidden = false
        status.stringValue = note
    }

    // MARK: - Keys

    /// Space and Escape close the preview from inside it; ⌥1–⌥5 pick a mode from anywhere in
    /// the app while it is open.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible else { return event }
            let modifiers = event.modifierFlags.intersection(KeyChord.significant)

            if modifiers == .option, let index = Self.digitKeys.firstIndex(of: event.keyCode),
                let mode = PreviewMode(rawValue: index), self.shownURL != nil
            {
                self.display(mode)
                return nil
            }
            if event.window === self.panel, modifiers.isEmpty,
                event.keyCode == 49 || event.keyCode == 53  // Space, Escape
            {
                self.close()
                return nil
            }
            return event
        }
    }

    /// Key codes of 1–5 on the main row, so ⌥ works whatever character the layout makes of it.
    private static let digitKeys: [UInt16] = [18, 19, 20, 21, 23]

    // MARK: - Building

    private func makePanel() -> NSPanel {
        let scale = UIScale(factor: AppSettings.shared.uiScale)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: scale(820), height: scale(620)),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        // No zoom-in from a placeholder: the window is simply there.
        panel.animationBehavior = .none
        panel.delegate = self
        panel.minSize = NSSize(width: 360, height: 240)

        modeControl.segmentCount = PreviewMode.allCases.count
        for mode in PreviewMode.allCases {
            modeControl.setLabel(mode.title, forSegment: mode.rawValue)
            modeControl.setToolTip("⌥\(mode.rawValue + 1)", forSegment: mode.rawValue)
        }
        modeControl.trackingMode = .selectOne
        modeControl.segmentStyle = .rounded
        // Clicking a mode must not pull the keyboard away from the pane.
        modeControl.refusesFirstResponder = true
        modeControl.target = self
        modeControl.action = #selector(modeChanged(_:))
        modeControl.translatesAutoresizingMaskIntoConstraints = false

        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.translatesAutoresizingMaskIntoConstraints = false
        container.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(modeControl)
        content.addSubview(status)
        content.addSubview(container)
        NSLayoutConstraint.activate([
            modeControl.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            modeControl.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            status.centerYAnchor.constraint(equalTo: modeControl.centerYAnchor),
            status.leadingAnchor.constraint(
                greaterThanOrEqualTo: modeControl.trailingAnchor, constant: 10),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            container.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 8),
            container.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        panel.contentView = content
        self.panel = panel
        return panel
    }

    private func makeTextView() -> NSScrollView {
        let scale = UIScale(factor: AppSettings.shared.uiScale)
        let scroll = NSTextView.scrollableTextView()
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: scale(12), weight: .regular)
        text.textContainerInset = NSSize(width: scale(6), height: scale(6))
        // Long lines scroll sideways rather than wrapping, as a listing should.
        scroll.hasHorizontalScroller = true
        text.isHorizontallyResizable = true
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.layoutManager?.allowsNonContiguousLayout = true
        textScroll = scroll
        textView = text
        return scroll
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // A preview should not run a page's scripts.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = WKWebView(frame: .zero, configuration: configuration)
        webView = web
        return web
    }

    private func makeQuickLookView() -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.shouldCloseWithWindow = false
        quickLookView = view
        return view
    }
}
