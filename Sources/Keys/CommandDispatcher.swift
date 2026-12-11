import AppKit

/// Turns a `Command` into an effect on `AppState`. The single place a command's meaning is
/// defined, shared by the keymap and the menu bar so the two can never drift.
@MainActor
struct CommandDispatcher {
    let state: AppState

    func perform(_ command: Command) {
        let panel = state.activePanel

        switch command {
        // Help
        case .showShortcuts:
            ShortcutsWindow.show(keymap: state.keymap)

        // Viewing
        case .quickLook:
            quickLook(panel)
        case .viewInternal:
            guard let entry = panel.actionTargets.first, !entry.isDirectory else { break }
            Task {
                guard let urls = await materialise([entry], reportingTo: panel),
                    let url = urls.first
                else { return }
                InternalViewer.show(url)
            }
        case .editFile:
            edit(panel)

        // Clipboard
        case .copyToClipboard:
            copyToClipboard(panel, cutting: false)
        case .cutToClipboard:
            copyToClipboard(panel, cutting: true)
        case .pasteFromClipboard:
            paste(into: panel, forcingMove: false)
        case .pasteMoving:
            paste(into: panel, forcingMove: true)

        // File operations
        case .newFolder:
            createItem(on: panel, directory: true)
        case .newFile:
            createItem(on: panel, directory: false)
        case .copyToOtherPane:
            startTransfer(.copy)
        case .moveToOtherPane:
            startTransfer(.move)
        case .duplicate:
            duplicate(on: panel)
        case .renameInPlace:
            guard !panel.isInsideArchive else {
                refuseArchiveWrite()
                break
            }
            guard !refuseCloudAppFolders([panel.cursorEntry].compactMap { $0 }) else { break }
            panel.requestRename()
        case .moveToTrash:
            delete(on: panel, toTrash: true)
        case .deletePermanently:
            delete(on: panel, toTrash: false)
        case .createArchive:
            pack(on: panel)
        case .unpackArchive:
            unpack(on: panel)
        case .getInfo:
            InfoWindow.show(for: panel.actionTargets, in: panel.directory)
        case .findFiles:
            SearchWindow.show(state: state)

        // Navigation
        case .switchPane:
            state.toggleActive()
        case .openCursor:
            panel.openCursor()
        case .goUp:
            panel.goUp()
        case .goToVolumeRoot:
            panel.goToVolumeRoot()
        case .historyBack:
            panel.historyBack()
        case .historyForward:
            panel.historyForward()
        case .refresh:
            panel.reload()
        case .connectToServer:
            ConnectServerWindow.show { [state] mountPoint in
                state.activePanel.navigate(to: mountPoint)
            }

        // Display
        case .sortByName:
            panel.sort = panel.sort.toggled(to: .name)
        case .sortByExtension:
            panel.sort = panel.sort.toggled(to: .ext)
        case .sortByDate:
            panel.sort = panel.sort.toggled(to: .date)
        case .sortBySize:
            panel.sort = panel.sort.toggled(to: .size)
        case .toggleDirectoriesFirst:
            // Both panes follow, like Show Hidden Files: one grouping rule for the window.
            let grouping = !state.settings.directoriesFirst
            state.settings.directoriesFirst = grouping
            state.left.setDirectoriesFirst(grouping)
            state.right.setDirectoriesFirst(grouping)
        case .toggleHidden:
            // Both panes follow, so the two never disagree about what exists.
            let showing = !panel.showHidden
            state.left.showHidden = showing
            state.right.showHidden = showing
        case .clearFilter:
            // Escape peels back one layer at a time: the preview, the filter, then the marks.
            if PreviewWindow.shared.isVisible {
                PreviewWindow.shared.close()
            } else if panel.isFiltering {
                panel.stopFiltering()
            } else {
                panel.clearMarks()
            }
        case .measureSelectedDirectories:
            panel.measureSelectedDirectories()
        case .measureAllDirectories:
            panel.measureAllDirectories()
        case .zoomIn:
            state.settings.uiScale = UIScale.zoomedIn(from: state.settings.uiScale)
        case .zoomOut:
            state.settings.uiScale = UIScale.zoomedOut(from: state.settings.uiScale)
        case .resetZoom:
            state.settings.uiScale = UIScale.standard.factor

        // Marking
        case .markToggle:
            // Space previews a file, the way it does in the Finder, and closes the preview
            // again. On a folder it marks and measures, as in Total Commander — the quickest
            // way to size one directory. Files are still marked with ⇧Space or Insert.
            if PreviewWindow.shared.isVisible {
                PreviewWindow.shared.close()
                return
            }
            if QuickLookController.shared.isVisible {
                QuickLookController.shared.toggle()
                return
            }
            if let entry = panel.cursorEntry, !entry.isDirectory {
                PreviewWindow.shared.show(for: state)
                return
            }
            if let entry = panel.cursorEntry, entry.isDirectory, !entry.isParent {
                panel.sizer.request([entry])
            }
            panel.toggleMarkAtCursor(advance: false)
        case .markToggleAndAdvance:
            panel.toggleMarkAtCursor(advance: true)
        case .markByPattern:
            promptForPattern(on: panel, marked: true)
        case .unmarkByPattern:
            promptForPattern(on: panel, marked: false)
        case .invertMarks:
            panel.invertMarks()
        case .markAll:
            panel.markAll()
        case .markNone:
            panel.clearMarks()

        // Tabs
        case .newTab:
            panel.openTab()
        case .closeTab:
            panel.closeActiveTab()
        case .nextTab:
            panel.nextTab()
        case .previousTab:
            panel.previousTab()
        case .openInOtherPaneTab:
            openInOtherPaneTab(from: panel)

        // Favourites
        case .addFavorite:
            // A favourite is a real folder; bookmarking a spot inside an archive would point at
            // something that stops existing the moment the archive is rebuilt.
            // A favourite is a real folder. Inside an archive that is the folder holding it —
            // bookmarking a spot inside would point at something that stops existing the moment
            // the archive is rebuilt.
            addFavorite(panel.directory, side: state.active)
        case .showFavorites:
            showFavoritesMenu()
        case .leftFavorite1, .leftFavorite2, .leftFavorite3, .leftFavorite4, .leftFavorite5,
            .leftFavorite6, .leftFavorite7, .leftFavorite8, .leftFavorite9,
            .rightFavorite1, .rightFavorite2, .rightFavorite3, .rightFavorite4, .rightFavorite5,
            .rightFavorite6, .rightFavorite7, .rightFavorite8, .rightFavorite9:
            guard let slot = command.favoriteSlot,
                let favorite = state.favorites.favorite(number: slot.number, on: slot.side)
            else { break }
            // Same as a click on the bar: a new tab, so the current folder stays a tab away.
            open(favorite, inNewTab: true)

        // Panes
        case .sendPathToOtherPane:
            state.inactivePanel.navigate(to: panel.directory)
        case .takePathFromOtherPane:
            panel.navigate(to: state.inactivePanel.directory)
        case .swapPanes:
            let leftDirectory = state.left.directory
            state.left.navigate(to: state.right.directory)
            state.right.navigate(to: leftDirectory)

        // Shell integration
        case .openInTerminal:
            openTerminal(at: panel.directory)
        case .revealInFinder:
            revealInFinder(panel)
        case .copyPathToClipboard:
            copyPaths(panel)
        }
    }

    /// True when the command would currently do nothing, so menus can grey it out.
    func isEnabled(_ command: Command) -> Bool {
        let panel = state.activePanel
        switch command {
        case .historyBack: return panel.canGoBack
        case .historyForward: return panel.canGoForward
        case .clearFilter:
            return PreviewWindow.shared.isVisible || panel.isFiltering || !panel.marks.isEmpty
        case .markNone, .invertMarks: return !panel.entries.isEmpty
        case .createArchive: return !panel.actionTargets.isEmpty && !panel.isInsideArchive
        case .unpackArchive:
            return panel.actionTargets.contains {
                !$0.isArchiveMember && !$0.isDirectory && $0.isBrowsableArchive
            }
        case .goUp: return DirectoryLister.parent(of: panel.directory) != nil
        default: return true
        }
    }

    // MARK: - File operations

    /// Copy and move both confirm through a dialog holding the other pane's path, which is
    /// how Total Commander works: Enter accepts, and the path can be edited to send the files
    /// somewhere else entirely.
    private func startTransfer(_ kind: FileOperationKind) {
        let panel = state.activePanel
        let targets = panel.actionTargets
        guard !targets.isEmpty, !state.operations.isRunning else { return }

        // Copying out of an archive is extraction; moving out of one would mean deleting from
        // it, which is not supported.
        if let archive = panel.location.archiveURL {
            guard kind == .copy else {
                refuseArchiveWrite()
                return
            }
            extract(targets, from: archive, on: panel)
            return
        }
        if kind == .move, refuseCloudAppFolders(targets) { return }

        let summary = targets.count == 1
            ? "\u{22}\(targets[0].name)\u{22}"
            : "\(targets.count) items"
        let bytes = targets.reduce(Int64(0)) { $0 + max(0, $1.size) }

        Task { [state] in
            guard
                let typed = await state.operationSheet.confirm(
                    OperationSheetModel.Confirmation(
                        title: "\(kind.title) \(summary)",
                        detail: bytes > 0 ? Formatters.size(bytes) : "",
                        paths: targets.map(\.url.path),
                        confirmTitle: kind.title,
                        destination: state.inactivePanel.directory.path
                    )
                ),
                let destination = resolveDestination(typed)
            else { return }

            state.operationSheet.showRunning()
            state.operations.start(
                FileOperationRequest(
                    kind: kind,
                    sources: targets.map(\.url),
                    destinationDirectory: destination
                ),
                prompt: SheetConflictPrompt(model: state.operationSheet)
            )
        }
    }

    /// Files dropped on a pane. Confirmed through the same dialog `F5` and `F6` use — the
    /// destination is prefilled and editable, so a drop that landed on the wrong folder can be
    /// corrected instead of undone.
    func acceptDrop(_ urls: [URL], onto destination: URL, copying: Bool) {
        guard !urls.isEmpty, !state.operations.isRunning else { return }
        let kind: FileOperationKind = copying ? .copy : .move

        // Moving something into the folder it already sits in is not an operation; copying
        // there is, and the conflict dialog is what handles the collision.
        let sources =
            kind == .move
            ? urls.filter {
                $0.deletingLastPathComponent().standardizedFileURL
                    != destination.standardizedFileURL
            }
            : urls
        guard !sources.isEmpty else { return }

        let summary = sources.count == 1
            ? "\u{22}\(sources[0].lastPathComponent)\u{22}"
            : "\(sources.count) items"

        Task { [state] in
            guard
                let typed = await state.operationSheet.confirm(
                    OperationSheetModel.Confirmation(
                        title: "\(kind.title) \(summary)",
                        detail: "Dropped on \(destination.lastPathComponent)",
                        paths: sources.map(\.path),
                        confirmTitle: kind.title,
                        destination: destination.path
                    )
                ),
                let resolved = resolveDestination(typed)
            else { return }

            state.operationSheet.showRunning()
            state.operations.start(
                FileOperationRequest(
                    kind: kind,
                    sources: sources,
                    destinationDirectory: resolved
                ),
                prompt: SheetConflictPrompt(model: state.operationSheet)
            )
        }
    }

    /// Turns typed text into a usable destination directory, creating it when needed.
    private func resolveDestination(_ typed: String) -> URL? {
        let expanded = (typed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        var isDirectory: ObjCBool = false

        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                report([OperationFailure(url: url, message: "Not a folder.")])
                return nil
            }
            return url
        }

        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        } catch {
            report([OperationFailure(url: url, message: error.localizedDescription)])
            return nil
        }
    }

    // MARK: - Clipboard

    /// Puts the targets on the system pasteboard. A cut only marks them: the sources stay where
    /// they are until a paste moves them, so a cut that is never pasted costs nothing.
    private func copyToClipboard(_ panel: PanelViewModel, cutting: Bool) {
        // The menu owns ⌘C / ⌘X ahead of any text field, so a field being edited gets them
        // handed back here.
        if forwardToTextEditor(cutting ? #selector(NSText.cut(_:)) : #selector(NSText.copy(_:))) {
            return
        }
        let targets = panel.actionTargets
        guard !targets.isEmpty else { return }

        if cutting, refuseCloudAppFolders(targets) { return }
        guard panel.isInsideArchive else {
            let urls = targets.map(\.url)
            if cutting { state.clipboard.cut(urls) } else { state.clipboard.copy(urls) }
            return
        }
        // Members have no file of their own, so the clipboard gets extracted copies — which
        // can be copied anywhere, but not cut out of an archive that is read-only.
        guard !cutting else {
            refuseArchiveWrite()
            return
        }
        Task { [state] in
            guard let urls = await materialise(targets, reportingTo: panel) else { return }
            state.clipboard.copy(urls)
        }
    }

    /// Pastes into the pane's folder without asking, as the Finder does; collisions still go
    /// through the conflict dialog.
    private func paste(into panel: PanelViewModel, forcingMove: Bool) {
        if !forcingMove, forwardToTextEditor(#selector(NSText.paste(_:))) { return }
        guard !state.operations.isRunning,
            let contents = state.clipboard.contents()
        else { return }
        guard !panel.isInsideArchive else {
            refuseArchiveWrite()
            return
        }

        let destination = panel.directory
        let target = destination.standardizedFileURL.path
        if let folder = contents.urls.first(where: {
            let source = $0.standardizedFileURL.path
            return target == source || target.hasPrefix(source + "/")
        }) {
            report([
                OperationFailure(url: folder, message: "A folder cannot be pasted inside itself.")
            ])
            return
        }

        let kind: FileOperationKind = contents.isCut || forcingMove ? .move : .copy
        var request = FileOperationRequest(
            kind: kind, sources: contents.urls, destinationDirectory: destination)

        if kind == .move {
            // Moving something into the folder it already sits in is not an operation.
            let sources = contents.urls.filter {
                $0.deletingLastPathComponent().standardizedFileURL
                    != destination.standardizedFileURL
            }
            guard !sources.isEmpty else { return }
            request = FileOperationRequest(
                kind: kind, sources: sources, destinationDirectory: destination)
            state.clipboard.finishCut()
        } else if FileTableController.allSit(in: destination, contents.urls) {
            // Pasting a copy back where it came from is a duplicate, as in the Finder.
            request.automaticResolution = .rename
        }

        state.operationSheet.showRunning()
        state.operations.start(request, prompt: SheetConflictPrompt(model: state.operationSheet))
    }

    /// Sends a standard edit action to the text field being edited, if there is one.
    private func forwardToTextEditor(_ action: Selector) -> Bool {
        guard NSApp.keyWindow?.firstResponder is NSTextView else { return false }
        return NSApp.sendAction(action, to: nil, from: nil)
    }

    // MARK: - Packing

    /// Asks for an archive name, then writes the selection into it.
    ///
    /// The name is what picks the format: type `stuff.tar.gz` and that is what comes out. It
    /// beats a separate format menu, because the name has to be typed anyway and the suffix is
    /// what anyone receiving the archive will judge it by.
    private func pack(on panel: PanelViewModel) {
        let targets = panel.actionTargets
        guard !targets.isEmpty, !state.operations.isRunning else { return }
        guard !panel.isInsideArchive else {
            // Members have no path on disk to hand to the packer; F5 copies them out first.
            refuseArchiveWrite()
            return
        }

        let summary = targets.count == 1
            ? "\u{22}\(targets[0].name)\u{22}"
            : "\(targets.count) items"
        let suggestion = ArchiveWriter.suggestedName(
            for: targets.map(\.url), in: panel.directory, format: .default)
        // The other pane is where a packed archive usually belongs — the same default F5 uses.
        let proposed = state.inactivePanel.directory.appendingPathComponent(suggestion).path

        Task { [state] in
            guard
                let typed = await state.operationSheet.confirm(
                    OperationSheetModel.Confirmation(
                        title: "Pack \(summary)",
                        detail: "The suffix picks the format: "
                            + ArchiveWriter.writableFormats.map { "." + $0.rawValueSuffix }
                                .joined(separator: ", ") + ".",
                        paths: targets.map(\.url.path),
                        confirmTitle: "Pack",
                        destination: proposed,
                        fieldLabel: "Archive"
                    )
                ),
                let archive = resolveArchivePath(typed, suggestedName: suggestion)
            else { return }

            state.operationSheet.showRunning()
            state.operations.startPacking(
                targets,
                into: archive.url,
                format: archive.format,
                from: panel.directory
            )
        }
    }

    /// Turns the typed text into an archive path and the format its name asks for.
    ///
    /// A path naming a folder gets the suggested file name appended, and a name with no known
    /// suffix gets `.zip` — otherwise a typo would produce a file nothing can open.
    private func resolveArchivePath(
        _ typed: String,
        suggestedName: String
    ) -> (url: URL, format: ArchiveWriter.Format)? {
        let expanded = (typed as NSString).expandingTildeInPath
            .trimmingCharacters(in: .whitespaces)
        guard !expanded.isEmpty else { return nil }
        var url = URL(fileURLWithPath: expanded).standardizedFileURL

        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        {
            url = url.appendingPathComponent(suggestedName)
        }

        var format = ArchiveWriter.Format.matching(name: url.lastPathComponent)
        if format == nil {
            format = .default
            url = url.appendingPathExtension("zip")
        }

        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            report([
                OperationFailure(
                    url: url.deletingLastPathComponent(), message: error.localizedDescription)
            ])
            return nil
        }
        return (url, format ?? .default)
    }

    /// Unpacks the selected archives into the other pane, without entering them first.
    private func unpack(on panel: PanelViewModel) {
        let archives = panel.actionTargets.filter {
            !$0.isArchiveMember && !$0.isDirectory && $0.isBrowsableArchive
        }
        guard !state.operations.isRunning else { return }
        guard !archives.isEmpty else {
            report([
                OperationFailure(
                    url: panel.cursorEntry?.url ?? panel.directory,
                    message: "Not an archive this app can unpack."
                )
            ])
            return
        }

        let summary = archives.count == 1
            ? "\u{22}\(archives[0].name)\u{22}"
            : "\(archives.count) archives"

        Task { [state] in
            guard
                let typed = await state.operationSheet.confirm(
                    OperationSheetModel.Confirmation(
                        title: "Unpack \(summary)",
                        detail: "Everything inside goes into the destination folder.",
                        paths: archives.map(\.url.path),
                        confirmTitle: "Unpack",
                        destination: state.inactivePanel.directory.path
                    )
                ),
                let destination = resolveDestination(typed)
            else { return }

            state.operationSheet.showRunning()
            state.operations.startUnpacking(
                archives.map(\.url),
                to: destination,
                prompt: SheetConflictPrompt(model: state.operationSheet)
            )
        }
    }

    /// Asks where to extract, then pulls the selection out of the archive.
    private func extract(_ targets: [FileEntry], from archive: URL, on panel: PanelViewModel) {
        let summary = targets.count == 1
            ? "\u{22}\(targets[0].name)\u{22}"
            : "\(targets.count) items"

        Task { [state] in
            guard
                let typed = await state.operationSheet.confirm(
                    OperationSheetModel.Confirmation(
                        title: "Extract \(summary)",
                        detail: "From \(archive.lastPathComponent)",
                        paths: targets.map(\.url.path),
                        confirmTitle: "Extract",
                        destination: state.inactivePanel.directory.path
                    )
                ),
                let destination = resolveDestination(typed)
            else { return }

            state.operationSheet.showRunning()
            state.operations.startExtraction(
                from: archive,
                members: targets.filter(\.isArchiveMember),
                to: destination,
                prompt: SheetConflictPrompt(model: state.operationSheet)
            )
        }
    }

    /// Errors go to the sheet so they land centred on the window; an alert is the fallback for
    /// when the sheet is busy holding a running operation.
    private func report(_ failures: [OperationFailure]) {
        if !state.operationSheet.showFailures(failures) {
            OperationPrompts.report(failures)
        }
    }

    /// Reports and returns true when `targets` include an app's iCloud folder, which only looks
    /// like an ordinary folder: renaming, moving, or deleting it would act on the app's own
    /// `Documents`.
    private func refuseCloudAppFolders(_ targets: [FileEntry]) -> Bool {
        guard let folder = targets.first(where: \.isCloudAppFolder) else { return false }
        report([
            OperationFailure(url: folder.url, message: PanelViewModel.cloudAppFolderMessage)
        ])
        return true
    }

    private func refuseArchiveWrite() {
        report([
            OperationFailure(
                url: state.activePanel.location.archiveURL ?? state.activePanel.directory,
                message: PanelViewModel.readOnlyArchiveMessage
            )
        ])
    }

    /// Copies into the current directory, where every name collides by definition — so it
    /// resolves to "keep both" without asking.
    private func duplicate(on panel: PanelViewModel) {
        let targets = panel.actionTargets
        guard !targets.isEmpty, !state.operations.isRunning else { return }
        guard !panel.isInsideArchive else {
            refuseArchiveWrite()
            return
        }

        Task { [state] in
            guard
                await state.operationSheet.confirm(
                    OperationSheetModel.Confirmation(
                        title: targets.count == 1
                            ? "Duplicate \u{22}\(targets[0].name)\u{22}"
                            : "Duplicate \(targets.count) items",
                        detail: "Copies are added alongside the originals.",
                        paths: targets.map(\.url.path),
                        confirmTitle: "Duplicate"
                    )
                ) != nil
            else { return }

            state.operationSheet.showRunning()
            state.operations.start(
                FileOperationRequest(
                    kind: .copy,
                    sources: targets.map(\.url),
                    destinationDirectory: panel.directory,
                    automaticResolution: .rename
                ),
                prompt: SheetConflictPrompt(model: state.operationSheet)
            )
        }
    }

    private func delete(on panel: PanelViewModel, toTrash: Bool) {
        let targets = panel.actionTargets
        guard !targets.isEmpty, !state.operations.isRunning else { return }
        guard !panel.isInsideArchive else {
            refuseArchiveWrite()
            return
        }
        guard !refuseCloudAppFolders(targets) else { return }
        // Both kinds confirm, listing what is about to go: a mistaken Trash move is
        // recoverable, but only once you work out what disappeared.
        let summary = OperationPrompts.deleteSummary(targets, toTrash: toTrash)
        let needsTyping = OperationPrompts.deleteNeedsTypedConfirmation(targets, toTrash: toTrash)

        Task { [state] in
            guard
                await state.operationSheet.confirm(
                    OperationSheetModel.Confirmation(
                        title: summary.headline,
                        detail: summary.detail,
                        paths: summary.paths,
                        confirmTitle: toTrash ? "Move to Trash" : "Delete",
                        isDestructive: true,
                        requiredWord: needsTyping ? "delete" : nil
                    )
                ) != nil
            else { return }

            state.operationSheet.showRunning()
            state.operations.startDeletion(of: targets.map(\.url), toTrash: toTrash)
        }
    }

    private func createItem(on panel: PanelViewModel, directory: Bool) {
        guard !panel.isInsideArchive else {
            refuseArchiveWrite()
            return
        }
        Task { [state] in
            guard
                let name = await state.operationSheet.confirm(
                    OperationSheetModel.Confirmation(
                        title: directory ? "New folder" : "New file",
                        detail: "In \(panel.directory.path)",
                        paths: [],
                        confirmTitle: "Create",
                        destination: "",
                        fieldLabel: "Name"
                    )
                )?.trimmingCharacters(in: .whitespacesAndNewlines),
                !name.isEmpty
            else { return }

            // "/" is a path separator and ":" is one to the classic Finder APIs; neither can
            // appear in a name.
            guard !name.contains("/"), !name.contains(":") else {
                report([
                    OperationFailure(
                        url: panel.directory.appendingPathComponent(name),
                        message: "A name cannot contain / or :"
                    )
                ])
                return
            }

            let url = panel.directory.appendingPathComponent(name)
            do {
                if directory {
                    try FileManager.default.createDirectory(
                        at: url, withIntermediateDirectories: false)
                } else {
                    guard !FileManager.default.fileExists(atPath: url.path) else {
                        throw CocoaError(.fileWriteFileExists)
                    }
                    try Data().write(to: url, options: .withoutOverwriting)
                }
                panel.reload(selecting: name)
            } catch {
                report([OperationFailure(url: url, message: error.localizedDescription)])
            }
        }
    }

    // MARK: - Viewing

    /// Previews the marked set, or the cursor row when nothing is marked, so the panel's own
    /// arrows step through exactly the selection.
    private func quickLook(_ panel: PanelViewModel) {
        let targets = panel.actionTargets.filter { !$0.isDirectory }
        guard !targets.isEmpty else { return }
        let cursorURL = panel.cursorEntry?.url
        let start = targets.firstIndex { $0.url == cursorURL } ?? 0

        Task { [weak panel] in
            // Quick Look needs real files, so members are pulled out to scratch copies first.
            guard let urls = await materialise(targets, reportingTo: panel) else { return }
            // A file macOS has no type for would only show as an icon, so it goes in as text.
            let previews = urls.map(TextPreviewFallback.previewURL(for:))
            guard QuickLookController.shared.prepare(previews, startingAt: start) else { return }
            QuickLookController.shared.toggle()
        }
    }

    /// Resolves entries to files on disk, extracting any that live inside an archive.
    ///
    /// Returns nil when something could not be extracted, having already reported it — the
    /// caller should do nothing rather than act on a partial set.
    private func materialise(
        _ entries: [FileEntry],
        reportingTo panel: PanelViewModel?
    ) async -> [URL]? {
        var urls: [URL] = []
        for entry in entries {
            guard let origin = entry.archive else {
                urls.append(entry.url)
                continue
            }
            do {
                urls.append(
                    try await ArchiveStore.shared.materialise(
                        member: origin.member, from: origin.archive))
            } catch {
                OperationPrompts.report([
                    OperationFailure(url: entry.url, message: error.localizedDescription)
                ])
                return nil
            }
        }
        return urls
    }

    /// Opens in the configured editor, or in whatever the system would use otherwise.
    ///
    /// A member of an archive opens as an extracted copy, so edits to it are not written back.
    private func edit(_ panel: PanelViewModel) {
        guard let entry = panel.actionTargets.first, !entry.isDirectory else { return }
        guard entry.archive == nil else {
            Task {
                guard let urls = await materialise([entry], reportingTo: panel),
                    let url = urls.first
                else { return }
                openInEditor(url)
            }
            return
        }
        openInEditor(entry.url)
    }

    private func openInEditor(_ url: URL) {
        let identifier = AppSettings.shared.editorBundleIdentifier
        guard
            !identifier.isEmpty,
            let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)
        else {
            NSWorkspace.shared.open(url)
            return
        }
        NSWorkspace.shared.open(
            [url],
            withApplicationAt: application,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }

    // MARK: - Tabs and favourites

    /// Total Commander's Ctrl+Up: send the folder under the cursor to the other pane as a new
    /// tab, without leaving the pane you are in.
    private func openInOtherPaneTab(from panel: PanelViewModel) {
        guard let entry = panel.cursorEntry else { return }
        let target = entry.isParent || entry.isDirectory ? entry.url : panel.directory
        state.inactivePanel.openTab(at: target)
    }

    func open(_ favorite: Favorite, inNewTab: Bool = false) {
        guard favorite.exists else {
            report([
                OperationFailure(url: favorite.url, message: "This folder no longer exists.")
            ])
            return
        }
        // A favourite belongs to one pane and opens there, whichever pane has focus.
        let panel = state.panel(favorite.side)
        if inNewTab {
            panel.openTab(at: favorite.url, atEnd: true)
        } else {
            panel.navigate(to: favorite.url)
        }
    }

    private func addFavorite(_ url: URL, side: AppState.Side) {
        let suggested = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        Task { [state] in
            guard
                let name = await state.operationSheet.confirm(
                    OperationSheetModel.Confirmation(
                        title: "Add to favourites",
                        detail: url.path,
                        paths: [],
                        confirmTitle: "Add",
                        destination: suggested,
                        fieldLabel: "Name"
                    )
                )?.trimmingCharacters(in: .whitespacesAndNewlines),
                !name.isEmpty
            else { return }
            state.favorites.add(url, name: name, side: side)
        }
    }

    /// Popped up from code because a SwiftUI Menu cannot be opened by a keyboard command.
    private func showFavoritesMenu() {
        let menu = NSMenu(title: "Favourites")
        if state.favorites.favorites.isEmpty {
            let empty = NSMenuItem(title: "No favourites yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for side in AppState.Side.allCases {
            let group = state.favorites.favorites(on: side)
            guard !group.isEmpty else { continue }
            menu.addItem(.sectionHeader(title: side == .left ? "Left pane" : "Right pane"))
            for favorite in group {
                let number = state.favorites.number(of: favorite)
                let item = NSMenuItem(
                    title: favorite.name,
                    action: #selector(FavoriteMenuTarget.open(_:)),
                    keyEquivalent: number.map(String.init) ?? ""
                )
                item.keyEquivalentModifierMask = side == .left ? .control : .command
                item.target = state.favoriteMenuTarget
                item.representedObject = favorite.id.uuidString
                item.toolTip = favorite.path
                item.isEnabled = favorite.exists
                menu.addItem(item)
            }
        }

        state.favoriteMenuTarget.onOpen = { [state] id in
            guard let favorite = state.favorites.favorites.first(where: { $0.id.uuidString == id })
            else { return }
            CommandDispatcher(state: state).open(favorite, inNewTab: true)
        }
        let window = NSApp.keyWindow
        let location = NSPoint(x: 20, y: (window?.contentView?.bounds.height ?? 400) - 20)
        menu.popUp(positioning: nil, at: location, in: window?.contentView)
    }

    // MARK: - Effects

    private func promptForPattern(on panel: PanelViewModel, marked: Bool) {
        let alert = NSAlert()
        alert.messageText = marked ? "Mark files matching" : "Unmark files matching"
        alert.informativeText = "Shell wildcards, for example *.txt or report?.pdf"
        let field = NSTextField(string: "*")
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: marked ? "Mark" : "Unmark")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        panel.mark(matching: field.stringValue, marked: marked)
    }

    private func revealInFinder(_ panel: PanelViewModel) {
        // A member has no file of its own to select, so the archive is what gets revealed.
        if let archive = panel.location.archiveURL {
            NSWorkspace.shared.activateFileViewerSelecting([archive])
            return
        }
        let targets = panel.actionTargets.map(\.url)
        if targets.isEmpty {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: panel.directory.path)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(targets)
        }
    }

    private func copyPaths(_ panel: PanelViewModel) {
        let targets = panel.actionTargets.map(\.url.path)
        let text = targets.isEmpty ? panel.directory.path : targets.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Prefers iTerm when it is installed, since anyone who has it installed wants it.
    func openTerminal(at directory: URL) {
        let candidates = ["com.googlecode.iterm2", "com.apple.Terminal"]
        let application = candidates.lazy
            .compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            .first
        guard let application else { return }
        NSWorkspace.shared.open(
            [directory],
            withApplicationAt: application,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }
}
