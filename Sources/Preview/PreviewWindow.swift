import AVKit
import AppKit
import Observation
import QuickLookUI
import UniformTypeIdentifiers
import WebKit

/// The Space preview: a floating panel that shows the file under the cursor and follows the
/// cursor as it moves, with a switch between Preview, Text, Hex, HTML and Markdown.
///
/// A window of the app's own rather than the system Quick Look panel: that one opens with a
/// zoom from a small placeholder, has no way to show a file as text or hex, and shows only an
/// icon for anything macOS has no viewer for.
///
/// The panel takes the keyboard while it is open, so the arrows move around inside the
/// document; ⌥↑ / ⌥↓ step the pane's cursor to the previous or next file and the preview
/// follows.
@MainActor
final class PreviewWindow: NSObject, NSWindowDelegate, NSSearchFieldDelegate {
    static let shared = PreviewWindow()

    private var panel: NSPanel?
    private let modeControl = NSSegmentedControl()
    private let container = NSView()
    private let status = NSTextField(labelWithString: "")
    private let searchField = NSSearchField()
    private var textScroll: NSScrollView?
    private var textView: NSTextView?
    private var webView: WKWebView?
    private var quickLookView: QLPreviewView?
    private var playerView: AVPlayerView?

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
        panel.makeKey()
        installKeyMonitor()
        shownEntry = nil
        follow()
    }

    /// F3 and ⌘Y: open on the cursor row, or close if already open.
    func toggle(for state: AppState) {
        if isVisible { close() } else { show(for: state) }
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
        stopPlayback()
        webView?.loadHTMLString("", baseURL: nil)
        textView?.string = ""
        shownEntry = nil
        shownURL = nil
        searchField.stringValue = ""
        searchField.isHidden = true
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        // The panel had the keyboard; hand it back to the pane.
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
            if Self.isPlayable(url) {
                showPlayer(url)
            } else {
                showQuickLook(url)
            }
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

    /// Sound and video get a real player, so they can be played, paused and scrubbed.
    private func showPlayer(_ url: URL) {
        let view = playerView ?? makePlayerView()
        view.player?.pause()
        let player = AVPlayer(url: url)
        view.player = player
        present(view, note: "")
        // Starts at once, the way Quick Look in the Finder does.
        player.play()
    }

    private func stopPlayback() {
        playerView?.player?.pause()
        playerView?.player = nil
    }

    private static func isPlayable(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
        return type?.conforms(to: .audiovisualContent) ?? false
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
        if view !== playerView { stopPlayback() }
        // The shown document takes the keyboard, unless a search is being typed.
        if let panel, panel.firstResponder !== searchField.currentEditor() {
            panel.makeFirstResponder(view === textScroll ? textView : view)
        }
    }

    // MARK: - Keys

    /// While the preview is open: 1–5 pick a mode, ⌘F searches, ⌥↑ / ⌥↓ step to the previous
    /// or next file, the arrows scroll the document, and Space, Escape or F3 close it. Keys
    /// typed into a text field — the search field, the pane's filter, a rename — are left alone.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible else { return event }
            guard event.window === self.panel || event.window === self.returnWindow else {
                return event
            }
            let modifiers = event.modifierFlags.intersection(KeyChord.significant)

            if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "f" {
                self.beginSearch()
                return nil
            }
            if Self.isTyping(in: event.window) { return event }

            if modifiers == .option, event.keyCode == 126 || event.keyCode == 125 {
                self.step(event.keyCode == 125 ? 1 : -1)
                return nil
            }
            if modifiers.isEmpty, let index = Self.digitKeys.firstIndex(of: event.keyCode),
                let mode = PreviewMode(rawValue: index), self.shownURL != nil
            {
                self.display(mode)
                return nil
            }
            guard event.window === self.panel, modifiers.isEmpty else { return event }
            switch event.keyCode {
            case 49, 53, 99:  // Space, Escape, F3
                self.close()
                return nil
            default:
                return self.scrollText(event.keyCode) ? nil : event
            }
        }
    }

    /// Moves the pane's cursor; the preview follows it.
    private func step(_ delta: Int) {
        guard let panel = state?.activePanel else { return }
        panel.cursor += delta
    }

    /// Arrows, Page Up/Down, Home and End scroll the text view as a reader expects, rather
    /// than moving an invisible insertion point. Web and Quick Look views scroll themselves.
    private func scrollText(_ keyCode: UInt16) -> Bool {
        guard let scroll = textScroll, !scroll.isHidden, let textView,
            panel?.firstResponder === textView
        else { return false }
        let clip = scroll.contentView
        let line = (textView.font?.boundingRectForFont.height ?? 16)
        let page = max(line, clip.bounds.height - line)
        var origin = clip.bounds.origin
        switch keyCode {
        case 126: origin.y -= line * 3  // Up
        case 125: origin.y += line * 3  // Down
        case 123: origin.x -= line * 3  // Left
        case 124: origin.x += line * 3  // Right
        case 116: origin.y -= page  // Page Up
        case 121: origin.y += page  // Page Down
        case 115: origin.y = 0  // Home
        case 119: origin.y = .greatestFiniteMagnitude  // End
        default: return false
        }
        let document = textView.frame.size
        origin.y = min(max(0, origin.y), max(0, document.height - clip.bounds.height))
        origin.x = min(max(0, origin.x), max(0, document.width - clip.bounds.width))
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
        return true
    }

    /// True when the keyboard is in an editable text field, where digits and Space are text.
    private static func isTyping(in window: NSWindow?) -> Bool {
        guard let text = window?.firstResponder as? NSText else { return false }
        return text.isEditable
    }

    /// Key codes of 1–5 on the main row, so any keyboard layout works.
    private static let digitKeys: [UInt16] = [18, 19, 20, 21, 23]

    // MARK: - Search

    /// ⌘F: shows the search field and gives the panel the keyboard so it can be typed into.
    private func beginSearch() {
        guard let panel, mode != .quickLook, shownURL != nil else { return }
        searchField.isHidden = false
        panel.makeKey()
        panel.makeFirstResponder(searchField)
        searchField.currentEditor()?.selectAll(nil)
    }

    /// Escape in the field hides it and hands the keyboard back to the pane.
    private func endSearch() {
        searchField.isHidden = true
        status.stringValue = ""
        // Back to the document, so the arrows scroll it again.
        guard let panel else { return }
        let shown = container.subviews.first { !$0.isHidden }
        panel.makeFirstResponder(shown === textScroll ? textView : shown)
    }

    func controlTextDidChange(_ notification: Notification) {
        find(forward: true, fromSelectionStart: true)
    }

    func control(
        _ control: NSControl, textView: NSTextView, doCommandBy selector: Selector
    ) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
            find(forward: !backwards, fromSelectionStart: false)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            endSearch()
            return true
        default:
            return false
        }
    }

    /// Return finds the next match, ⇧Return the previous; typing re-searches from the current
    /// match so it narrows in place rather than jumping ahead.
    private func find(forward: Bool, fromSelectionStart: Bool) {
        let query = searchField.stringValue
        guard !query.isEmpty else {
            status.stringValue = ""
            return
        }
        switch mode {
        case .text, .hex:
            findInText(query, forward: forward, fromSelectionStart: fromSelectionStart)
        case .html, .markdown:
            let configuration = WKFindConfiguration()
            configuration.backwards = !forward
            configuration.caseSensitive = false
            configuration.wraps = true
            webView?.find(query, configuration: configuration) { [weak self] result in
                self?.status.stringValue = result.matchFound ? "" : "Not found"
            }
        case .quickLook:
            break
        }
    }

    private func findInText(_ query: String, forward: Bool, fromSelectionStart: Bool) {
        guard let textView else { return }
        let text = textView.string as NSString
        let selection = textView.selectedRange()
        let start =
            forward
            ? (fromSelectionStart ? selection.location : NSMaxRange(selection))
            : selection.location
        var options: NSString.CompareOptions = [.caseInsensitive]
        if !forward { options.insert(.backwards) }

        let first =
            forward
            ? NSRange(location: start, length: text.length - start)
            : NSRange(location: 0, length: start)
        var found = text.range(of: query, options: options, range: first)
        if found.location == NSNotFound {
            // Wrap around once.
            found = text.range(of: query, options: options)
        }
        guard found.location != NSNotFound else {
            status.stringValue = "Not found"
            return
        }
        status.stringValue = ""
        textView.setSelectedRange(found)
        textView.scrollRangeToVisible(found)
        textView.showFindIndicator(for: found)
    }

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
            // The key is part of the label, so it is never a guess which digit does what.
            modeControl.setLabel("\(mode.rawValue + 1) \(mode.title)", forSegment: mode.rawValue)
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

        searchField.placeholderString = "Find"
        searchField.sendsSearchStringImmediately = true
        searchField.delegate = self
        searchField.isHidden = true
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(searchField)
        content.addSubview(modeControl)
        content.addSubview(status)
        content.addSubview(container)
        NSLayoutConstraint.activate([
            modeControl.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            modeControl.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            status.centerYAnchor.constraint(equalTo: modeControl.centerYAnchor),
            status.leadingAnchor.constraint(
                greaterThanOrEqualTo: modeControl.trailingAnchor, constant: 10),
            status.trailingAnchor.constraint(equalTo: searchField.leadingAnchor, constant: -10),
            searchField.centerYAnchor.constraint(equalTo: modeControl.centerYAnchor),
            searchField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            searchField.widthAnchor.constraint(equalToConstant: 220),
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
        // Every page is drawn in the window's own colours: the system background and text,
        // whatever the page asked for, so a preview never flashes up white in dark mode.
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: Self.themeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.underPageBackgroundColor = .textBackgroundColor
        web.setValue(false, forKey: "drawsBackground")
        webView = web
        return web
    }

    /// Adds a stylesheet rather than running anything of the page's own; user scripts run even
    /// with the page's JavaScript turned off.
    private static let themeScript = """
        const style = document.createElement('style');
        style.textContent = `
          :root { color-scheme: light dark; }
          html { background: Canvas !important; }
          *, *::before, *::after {
            background-color: transparent !important;
            color: CanvasText !important;
            border-color: color-mix(in srgb, CanvasText 30%, transparent) !important;
          }
          a, a * { color: LinkText !important; }
          pre, code { background-color: color-mix(in srgb, CanvasText 10%, transparent) !important; }
        `;
        (document.head || document.documentElement).appendChild(style);
        """

    private func makePlayerView() -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        playerView = view
        return view
    }

    private func makeQuickLookView() -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.shouldCloseWithWindow = false
        quickLookView = view
        return view
    }
}
