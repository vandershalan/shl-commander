import SwiftUI

/// Two panes side by side with a draggable divider.
///
/// Built from an `HStack` plus a drag handle rather than `HSplitView` because the divider
/// position has to persist across launches, and `HSplitView` does not expose it.
struct MainWindow: View {
    let state: AppState

    @AppStorage("dividerFraction") private var dividerFraction: Double = 0.5
    /// Divider fraction at the moment the current drag started, or nil when idle.
    @State private var dragStartFraction: Double?
    /// Favourite chip being dragged, shared so it can cross between the two groups.
    @State private var draggedFavorite: Favorite?
    /// Tab being dragged, shared so it can cross between the two panes.
    @State private var draggedTab: TabDrag?

    /// Everything the window draws is sized through this, so ⌘+/⌘- rescale the lot.
    private var scale: UIScale { UIScale(factor: state.settings.uiScale) }

    /// Keeps either pane from being dragged down to an unusable sliver. Scaled with the rest:
    /// the columns inside a pane grow too, and a 260pt pane cannot hold them at ⌘+.
    private var minimumPaneWidth: CGFloat { scale(260) }
    private let dividerWidth: CGFloat = 6

    private var router: KeyRouter {
        KeyRouter(state: state, dispatcher: CommandDispatcher(state: state))
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            panes
            if let progress = state.operations.progress {
                Divider()
                OperationProgressBar(
                    progress: progress,
                    isBackgrounded: state.operationSheet.isBackgrounded,
                    onCancel: { state.operations.cancel() },
                    onReveal: { state.operationSheet.showRunning() }
                )
            }
            if let search = SearchActivity.shared.backgroundSearch {
                Divider()
                SearchProgressBar(model: search) { SearchWindow.show(state: state) }
            }
        }
        .frame(minWidth: 2 * minimumPaneWidth + dividerWidth, minHeight: scale(400))
        // A sheet is attached to the window and centred on it, which is where a confirmation
        // belongs — a free-standing alert lands in the middle of the screen instead.
        .sheet(isPresented: .constant(state.operationSheet.isPresented)) {
            OperationSheetView(
                model: state.operationSheet,
                progress: state.operations.progress,
                onCancelOperation: { state.operations.cancel() }
            )
        }
        // Outermost, so the sheet is inside it: sheet content is presented from here and takes
        // the environment as it stands at this point, not as it was inside the VStack.
        .environment(\.uiScale, scale)
        .toolbar { titleBarButtons }
        .task { state.start() }
    }

    /// Favourites across the top of the window: the left pane's against the left edge, the
    /// right pane's against the right.
    private var topBar: some View {
        let dispatcher = CommandDispatcher(state: state)
        return HStack(spacing: scale(8)) {
            ForEach(AppState.Side.allCases, id: \.self) { side in
                FavoritesBarView(
                    store: state.favorites,
                    colors: state.pathColors,
                    side: side,
                    onOpen: { dispatcher.open($0, inNewTab: $1) },
                    dragging: $draggedFavorite
                )
            }
        }
        .font(.system(size: scale(13)))
        .padding(.horizontal, scale(8))
        .frame(height: scale(26))
        .background(.bar)
    }

    /// Buttons that do not belong to any one pane, in the window's title bar.
    @ToolbarContentBuilder
    private var titleBarButtons: some ToolbarContent {
        let dispatcher = CommandDispatcher(state: state)
        // Both panes share the setting, so either one answers for it.
        let showingHidden = state.activePanel.showHidden
        let grouping = state.settings.directoriesFirst

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                dispatcher.perform(.addFavorite)
            } label: {
                Image(systemName: "plus")
            }
            .help("Add the active folder to favourites (\u{2318}\u{21E7}D)")

            Button {
                dispatcher.perform(.toggleHidden)
            } label: {
                Image(systemName: showingHidden ? "eye" : "eye.slash")
                    // Tinted when on, so the state reads at a glance rather than only from
                    // which of two similar glyphs is showing.
                    .foregroundStyle(showingHidden ? Color.accentColor : Color.secondary)
            }
            .help(
                showingHidden
                    ? "Hide hidden files (\u{2318}\u{21E7}.)"
                    : "Show hidden files (\u{2318}\u{21E7}.)"
            )

            Button {
                dispatcher.perform(.toggleDirectoriesFirst)
            } label: {
                Image(systemName: grouping ? "folder.fill" : "folder")
                    .foregroundStyle(grouping ? Color.accentColor : Color.secondary)
            }
            .help(
                grouping
                    ? "Folders group before files \u{2014} click to sort them together (\u{2303}G)"
                    : "Folders sort among the files \u{2014} click to group them first (\u{2303}G)"
            )

            Button {
                dispatcher.perform(.showShortcuts)
            } label: {
                Image(systemName: "keyboard")
            }
            .help("Keyboard shortcuts (\u{2318}/)")
        }
        // Plain glyphs in the title bar, without the glass capsule grouped items get.
        .sharedBackgroundVisibility(.hidden)
    }

    private var panes: some View {
        GeometryReader { geometry in
            let available = geometry.size.width - dividerWidth
            let leftWidth = clampedLeftWidth(in: available)

            HStack(spacing: 0) {
                PanelView(
                    panel: state.left,
                    side: .left,
                    volumes: state.volumes,
                    cloud: state.cloud,
                    pathColors: state.pathColors,
                    isActive: state.active == .left,
                    favoriteNames: state.favorites.names(preferring: .left),
                    cutURLs: state.clipboard.cutURLs,
                    onConnectToServer: { connectToServer() },
                    onDrop: accept(drop:to:copying:),
                    onContextMenu: { row in
                        RowContextMenu.build(row: row, panel: state.left, state: state)
                    },
                    onActivate: { state.active = .left },
                    draggedTab: $draggedTab,
                    onTransferTab: { state.transferTab(id: $0.id, from: $0.side, at: $1) },
                    onKeyDown: router.handle
                )
                .frame(width: leftWidth)

                divider(available: available)

                PanelView(
                    panel: state.right,
                    side: .right,
                    volumes: state.volumes,
                    cloud: state.cloud,
                    pathColors: state.pathColors,
                    isActive: state.active == .right,
                    favoriteNames: state.favorites.names(preferring: .right),
                    cutURLs: state.clipboard.cutURLs,
                    onConnectToServer: { connectToServer() },
                    onDrop: accept(drop:to:copying:),
                    onContextMenu: { row in
                        RowContextMenu.build(row: row, panel: state.right, state: state)
                    },
                    onActivate: { state.active = .right },
                    draggedTab: $draggedTab,
                    onTransferTab: { state.transferTab(id: $0.id, from: $0.side, at: $1) },
                    onKeyDown: router.handle
                )
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func accept(drop urls: [URL], to destination: URL, copying: Bool) {
        CommandDispatcher(state: state).acceptDrop(urls, onto: destination, copying: copying)
    }

    private func connectToServer() {
        CommandDispatcher(state: state).perform(.connectToServer)
    }

    private func clampedLeftWidth(in available: CGFloat) -> CGFloat {
        guard available > 2 * minimumPaneWidth else { return available / 2 }
        return min(max(available * dividerFraction, minimumPaneWidth), available - minimumPaneWidth)
    }

    private func divider(available: CGFloat) -> some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: dividerWidth)
            .overlay(
                Rectangle()
                    .fill(Color(nsColor: .tertiaryLabelColor))
                    .frame(width: 1, height: scale(24))
            )
            .onHover { inside in
                if inside {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                DragGesture()
                    .onChanged { value in
                        guard available > 2 * minimumPaneWidth else { return }
                        // `translation` is measured from where the drag began, so the
                        // baseline has to be the fraction at that moment. Reading the live
                        // fraction here would compound each delta and race the cursor.
                        let start = dragStartFraction ?? dividerFraction
                        if dragStartFraction == nil { dragStartFraction = start }

                        let width = available * start + value.translation.width
                        dividerFraction = Double(
                            min(max(width, minimumPaneWidth), available - minimumPaneWidth)
                                / available
                        )
                    }
                    .onEnded { _ in dragStartFraction = nil }
            )
    }
}
