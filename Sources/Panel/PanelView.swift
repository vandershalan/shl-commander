import AppKit
import SwiftUI

/// One pane: path bar on top, file table in the middle, tallies at the bottom.
struct PanelView: View {
    let panel: PanelViewModel
    let side: AppState.Side
    let volumes: VolumeService
    let cloud: CloudService
    let pathColors: PathColorStore
    let isActive: Bool
    /// Favourite names by path, used as tab titles.
    let favoriteNames: [String: String]
    /// Files cut to the clipboard, drawn dimmed until they are pasted.
    let cutURLs: Set<URL>
    /// Opens the Connect to Server window, which belongs to no one pane.
    let onConnectToServer: () -> Void
    /// Files dropped on this pane, and where they should land.
    let onDrop: (_ urls: [URL], _ destination: URL, _ copying: Bool) -> Void
    /// Builds this pane's right-click menu; nil row means the folder itself.
    let onContextMenu: (Int?) -> NSMenu?
    let onActivate: () -> Void
    /// Tab being dragged in either pane.
    @Binding var draggedTab: TabDrag?
    /// Moves a tab from the other pane into this one, at an index or at the end.
    let onTransferTab: (TabDrag, Int?) -> Void
    /// Every key press goes to `KeyRouter`; the panel itself binds nothing.
    let onKeyDown: (NSEvent) -> Bool

    @Environment(\.uiScale) private var scale

    var body: some View {
        VStack(spacing: 0) {
            if panel.hasMultipleTabs {
                // No divider: the active tab runs straight into the path bar below it.
                TabStripView(
                    panel: panel,
                    side: side,
                    colors: pathColors,
                    isActive: isActive,
                    favoriteNames: favoriteNames,
                    onActivate: onActivate,
                    dragging: $draggedTab,
                    onTransfer: onTransferTab
                )
            }
            pathBar
                // A pane with one tab has no strip, so its path bar is where a tab from the
                // other pane lands.
                .onDrop(
                    of: [.text],
                    delegate: TabDropDelegate(
                        side: side, panel: panel, index: nil, dragging: $draggedTab,
                        onTransfer: onTransferTab)
                )
            Divider()
            FileTableView(
                entries: panel.entries,
                listingID: panel.listingID,
                cursor: panel.cursor,
                marks: panel.marks,
                cutURLs: cutURLs,
                directorySizes: panel.sizer.sizes,
                measuringDirectories: panel.measuringDirectories,
                sort: panel.sort,
                scale: scale,
                boldDirectories: AppSettings.shared.boldDirectories,
                boldFiles: AppSettings.shared.boldFiles,
                isActive: isActive,
                renameRequestID: panel.renameRequestID,
                onCursorChange: { panel.cursor = $0 },
                onMove: { panel.move($0) },
                onExtendMarks: { panel.extendMarks($0) },
                onMarkRange: { panel.markRange(to: $0) },
                onToggleMark: { panel.toggleMark(at: $0) },
                onOpen: { panel.openCursor() },
                onSort: { key, ascending in
                    panel.sort = SortOrder(
                        key: key,
                        ascending: ascending,
                        directoriesFirst: panel.sort.directoriesFirst
                    )
                },
                onActivate: onActivate,
                onRename: { row, newName in
                    if let message = panel.commitRename(at: row, to: newName) {
                        OperationPrompts.report([
                            OperationFailure(
                                url: panel.directory.appendingPathComponent(newName),
                                message: message
                            )
                        ])
                    }
                },
                onKeyDown: onKeyDown,
                contextMenu: { row in
                    onActivate()
                    // The cursor follows the right-click, the way a selection does in the
                    // Finder: several commands act on the cursor row, not on a target list.
                    if let row { panel.cursor = row }
                    return onContextMenu(row)
                },
                dragSources: { panel.dragSources(at: $0) },
                dropDestination: { panel.dropDestination(row: $0) },
                onDrop: { urls, destination, copying in
                    // The pane a drop lands on becomes the active one, so the follow-up
                    // confirmation talks about the pane the user was pointing at.
                    onActivate()
                    onDrop(urls, destination, copying)
                }
            )
            if panel.isFiltering {
                Divider()
                FilterBarView(
                    text: panel.filter,
                    matchCount: panel.entries.count(where: { !$0.isParent }),
                    isActive: isActive
                )
            }
            Divider()
            footer
        }
        .background(Color(nsColor: .controlBackgroundColor))
        // The active pane is outlined rather than tinted so file colours stay honest.
        .overlay(
            Rectangle()
                .strokeBorder(isActive ? Color.activeOutline : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture { onActivate() }
    }

    private var pathBar: some View {
        HStack(spacing: 6) {
            volumePicker
            if panel.shownLocation.isInsideArchive {
                // Marks the pane as looking inside a file rather than at a folder, and says
                // plainly that nothing here can be written to.
                Image(systemName: "doc.zipper")
                    .font(.system(size: scale(10), weight: .semibold))
                    .foregroundStyle(.secondary)
                    .help(panel.archiveNote ?? "Inside an archive — read-only")
            }
            crumbsText
            Spacer(minLength: 0)
            if panel.showsLoading {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, scale(8))
        .frame(height: scale(24))
        .background(pathColors.barFill(for: panel.shownDirectory.path, isActive: isActive))
    }

    /// The path, one piece per folder; a click on a folder goes straight there. Too long to
    /// fit, it loses folders from the front, the way the plain text it replaces truncated.
    private var crumbsText: some View {
        let crumbs = panel.shownLocation.crumbs
        let font = Font.system(size: scale(12), weight: .medium)
        return TailFirstLayout {
            Text("\u{2026}").font(font)
            ForEach(Array(crumbs.enumerated()), id: \.offset) { index, crumb in
                PathCrumbView(
                    text: crumb.text,
                    font: font,
                    isLink: crumb.target != nil && index < crumbs.count - 1
                ) {
                    onActivate()
                    panel.go(to: crumb)
                }
            }
        }
        .clipped()
        .help(panel.shownLocation.fullPath)
    }

    /// Total Commander's drive buttons, condensed into one menu per pane — plus the places
    /// that are not volumes at all: cloud folders, and servers waiting to be mounted.
    private var volumePicker: some View {
        Menu {
            ForEach(volumes.volumes) { volume in
                Button {
                    onActivate()
                    panel.navigate(to: volume.url)
                } label: {
                    Text(
                        "\(volume.name) — \(Formatters.size(volume.availableCapacity)) free"
                    )
                }
            }

            // Each provider gets its own submenu: one OneDrive install can hold a personal
            // account and several shared libraries, which flattened would swamp the volumes.
            if !cloud.places.isEmpty || !cloud.hasGoogleDrive {
                Divider()
                ForEach(cloud.byProvider, id: \.provider) { group in
                    if group.places.count == 1, let place = group.places.first {
                        Button(place.displayProvider) {
                            onActivate()
                            panel.navigate(to: place.url)
                        }
                    } else {
                        Menu(CloudService.displayName(for: group.provider)) {
                            ForEach(group.places) { place in
                                Button(place.title) {
                                    onActivate()
                                    panel.navigate(to: place.url)
                                }
                            }
                        }
                    }
                }

                // Google Drive is browsed through its File Provider folder like every other
                // cloud here, so with the desktop app missing there is nothing to open — only
                // somewhere to send anyone who wants it.
                if !cloud.hasGoogleDrive {
                    Button("Google Drive (not installed)…") {
                        NSWorkspace.shared.open(CloudService.googleDriveDownload)
                    }
                }
            }

            Divider()
            Button("Connect to Server… (\u{2318}K)", action: onConnectToServer)

            let ejectable = volumes.volumes.filter(\.canEject)
            if !ejectable.isEmpty {
                Divider()
                ForEach(ejectable) { volume in
                    Button("Eject \(volume.name)") {
                        if let message = volumes.eject(volume) {
                            OperationPrompts.report([
                                OperationFailure(url: volume.url, message: message)
                            ])
                        }
                    }
                }
            }
        } label: {
            Text(volumes.volume(containing: panel.shownDirectory)?.name ?? "Volume")
                .font(.system(size: scale(11)))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Switch volume")
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let error = panel.loadError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(error).lineLimit(1)
                if panel.isPrivacyBlocked {
                    Button("Grant Access…") { PrivacyAccess.openSettings() }
                        .buttonStyle(.link)
                        .help("Open Full Disk Access in System Settings")
                }
            } else {
                Text(selectionSummary)
                    .foregroundStyle(panel.markedCount > 0 ? Color.red : Color.secondary)
                Spacer(minLength: 0)
                Text("\(panel.directoryCount) dirs, \(panel.fileCount) files")
                if let free = panel.freeSpace {
                    Text("· \(Formatters.size(free)) free")
                }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: scale(11)))
        .foregroundStyle(.secondary)
        .padding(.horizontal, scale(8))
        .frame(height: scale(22))
    }

    private var selectionSummary: String {
        let marked = panel.markedCount
        let total = panel.fileCount + panel.directoryCount
        return "\(marked) of \(total) marked, "
            + Formatters.size(panel.markedBytes) + " of " + Formatters.size(panel.totalBytes)
    }

}

extension Color {
    /// Outline of the active pane and its selected tab: light grey, so it marks focus without
    /// competing with the folder colours.
    static let activeOutline = Color(nsColor: .lightGray)
}

/// One folder in the path bar, underlined under the pointer when it leads somewhere.
private struct PathCrumbView: View {
    let text: String
    let font: Font
    let isLink: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        let label = Text(text)
            .font(font)
            .lineLimit(1)
            .truncationMode(.head)
        if isLink {
            label
                .underline(hovering)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .pointerStyle(.link)
                .onTapGesture(perform: action)
        } else {
            label
        }
    }
}

/// Lays out its first subview — an ellipsis — followed by the rest in a row, keeping the
/// row's tail. When everything fits the ellipsis is hidden; otherwise leading pieces are
/// dropped and the ellipsis stands in for them. The last piece alone too wide is truncated.
private struct TailFirstLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let pieces = subviews.dropFirst()
        let width = pieces.reduce(0) { $0 + $1.sizeThatFits(.unspecified).width }
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: min(width, proposal.width ?? width), height: height)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        guard let ellipsis = subviews.first else { return }
        let pieces = Array(subviews.dropFirst())
        let widths = pieces.map { $0.sizeThatFits(.unspecified).width }
        let hidden = CGPoint(x: bounds.minX - 100_000, y: bounds.midY)
        let total = widths.reduce(0, +)

        // How many pieces from the tail fit, leaving room for the ellipsis when some are cut.
        var first = 0
        var ellipsisWidth: CGFloat = 0
        if total > bounds.width {
            ellipsisWidth = ellipsis.sizeThatFits(.unspecified).width
            var used = ellipsisWidth
            first = pieces.count
            while first > 0, used + widths[first - 1] <= bounds.width {
                first -= 1
                used += widths[first]
            }
            // The last piece is always shown, truncated if need be.
            first = min(first, pieces.count - 1)
        }

        var x = bounds.minX
        if ellipsisWidth > 0 {
            ellipsis.place(
                at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                proposal: .unspecified)
            x += ellipsisWidth
        } else {
            ellipsis.place(at: hidden, anchor: .leading, proposal: .unspecified)
        }
        for (index, piece) in pieces.enumerated() {
            guard index >= first else {
                piece.place(at: hidden, anchor: .leading, proposal: .unspecified)
                continue
            }
            let width = min(widths[index], max(0, bounds.maxX - x))
            piece.place(
                at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}
