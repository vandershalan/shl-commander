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

    /// The path as one line of text whose folders are links, so it still truncates from the
    /// head like plain text; a click on a folder goes straight there.
    private var crumbsText: some View {
        let crumbs = panel.shownLocation.crumbs
        var line = AttributedString()
        for (index, crumb) in crumbs.enumerated() {
            var piece = AttributedString(crumb.text)
            if crumb.target != nil, index < crumbs.count - 1 {
                piece.link = URL(string: "\(Self.crumbScheme):\(index)")
            }
            line += piece
        }
        return Text(line)
            .font(.system(size: scale(12), weight: .medium))
            .lineLimit(1)
            .truncationMode(.head)
            .tint(.primary)
            .help(panel.shownLocation.fullPath)
            .environment(
                \.openURL,
                OpenURLAction { url in
                    guard url.scheme == Self.crumbScheme, let index = Int(url.absoluteString
                        .dropFirst(Self.crumbScheme.count + 1)),
                        crumbs.indices.contains(index)
                    else { return .systemAction }
                    onActivate()
                    panel.go(to: crumbs[index])
                    return .handled
                })
    }

    private static let crumbScheme = "shl-crumb"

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
