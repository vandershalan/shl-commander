import Foundation

/// A Find Files result list opened in a pane: a fixed set of paths rather than a folder.
///
/// Compared by `id` only, so two result lists are never the same place even when they hold the
/// same paths, and a list of thousands is not hashed path by path.
struct SearchListing: Hashable, Sendable {
    let id: UUID
    /// What was searched for, which is what the tab is called.
    let pattern: String
    /// The folder the search ran under. Rows show their path relative to it, `..` leads back to
    /// it, and commands that need a real folder use it.
    let root: URL
    let urls: [URL]

    init(id: UUID = UUID(), pattern: String, root: URL, urls: [URL]) {
        self.id = id
        self.pattern = pattern
        self.root = root
        self.urls = urls
    }

    static func == (lhs: SearchListing, rhs: SearchListing) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// `sub/dir/file.txt` for a hit under the root, the full path for anything else.
    func relativePath(of url: URL) -> String {
        let base = root.standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        let path = url.standardizedFileURL.path
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }
}

/// Where a pane is looking.
///
/// A pane is either on the filesystem or inside an archive. Modelling it as one value keeps the
/// distinction in one place instead of scattering "are we in a zip" checks through the panel.
enum PanelLocation: Hashable, Sendable {
    case directory(URL)
    /// `path` is the directory within the archive; `""` is the archive's own root.
    case archive(archive: URL, path: String)
    /// Results of a search, listed as one flat set of rows.
    case search(SearchListing)

    /// The real directory this location sits in or under.
    ///
    /// Inside an archive that is the folder holding the archive file, which is what commands
    /// needing somewhere real — Open in Terminal, free space, a copy destination — should use.
    var containingDirectory: URL {
        switch self {
        case .directory(let url): return url
        case .archive(let archive, _): return archive.deletingLastPathComponent()
        case .search(let listing): return listing.root
        }
    }

    var searchListing: SearchListing? {
        if case .search(let listing) = self { return listing }
        return nil
    }

    var isSearchResults: Bool { searchListing != nil }

    var archiveURL: URL? {
        switch self {
        case .directory, .search: return nil
        case .archive(let archive, _): return archive
        }
    }

    var archivePath: String? {
        switch self {
        case .directory, .search: return nil
        case .archive(_, let path): return path
        }
    }

    var isInsideArchive: Bool { archiveURL != nil }

    /// What the path bar shows. Inside an archive the archive's own path continues into the
    /// member path, so one line reads as a single location.
    var displayPath: String {
        switch self {
        case .directory(let url):
            return ICloudDrive.friendlyPath(of: url) ?? url.path
        case .archive(let archive, let path):
            return path.isEmpty ? archive.path : archive.path + "/" + path
        case .search(let listing):
            let root = ICloudDrive.friendlyPath(of: listing.root) ?? listing.root.path
            return "Search \u{201C}\(listing.pattern)\u{201D} in \(root)"
        }
    }

    /// The location's real path, for a tooltip under a `displayPath` that may be friendlier.
    var fullPath: String {
        switch self {
        case .directory(let url):
            return url.path
        case .archive(let archive, let path):
            return path.isEmpty ? archive.path : archive.path + "/" + path
        case .search(let listing):
            return listing.root.path
        }
    }

    /// Name for a tab, which is the innermost component either way.
    var title: String {
        switch self {
        case .directory(let url):
            if let title = ICloudDrive.title(of: url) { return title }
            let name = url.lastPathComponent
            return name.isEmpty || name == "/" ? "Root" : name
        case .archive(let archive, let path):
            return path.isEmpty
                ? archive.lastPathComponent
                : (path.components(separatedBy: "/").last ?? archive.lastPathComponent)
        case .search(let listing):
            // Marked, so a tab of results is never mistaken for a folder of that name.
            return "S:\(listing.pattern)"
        }
    }

    /// Compared by path rather than by URL, because `standardizedFileURL` marks an existing
    /// directory with a trailing slash and two URLs for one folder then differ.
    func isSamePlace(as other: PanelLocation) -> Bool {
        switch (self, other) {
        case (.directory(let a), .directory(let b)):
            return a.path == b.path
        case (.archive(let archiveA, let pathA), .archive(let archiveB, let pathB)):
            // Canonical, so a zip reached as /var/… and as /private/var/… is one place.
            return archiveA.canonicalPath == archiveB.canonicalPath
                && ArchiveIndex.normalise(pathA) == ArchiveIndex.normalise(pathB)
        case (.search(let a), .search(let b)):
            return a.id == b.id
        default:
            return false
        }
    }

    /// One level up. Leaving an archive's root lands back on the archive file's own folder;
    /// `nil` means there is nowhere further up.
    var parent: PanelLocation? {
        switch self {
        case .directory(let url):
            return DirectoryLister.parent(of: url).map { .directory($0) }
        case .archive(let archive, let path):
            let normalised = ArchiveIndex.normalise(path)
            guard !normalised.isEmpty else {
                return .directory(archive.deletingLastPathComponent())
            }
            var components = normalised.components(separatedBy: "/")
            components.removeLast()
            return .archive(archive: archive, path: components.joined(separator: "/"))
        case .search(let listing):
            return .directory(listing.root)
        }
    }

    /// The name to put the cursor on after going up, so leaving somewhere selects where you were.
    var nameWithinParent: String? {
        switch self {
        case .directory(let url):
            if let container = ICloudDrive.appContainer(of: url) {
                return ICloudDrive.appName(ofContainer: container)
            }
            return url.lastPathComponent
        case .archive(let archive, let path):
            let normalised = ArchiveIndex.normalise(path)
            return normalised.isEmpty
                ? archive.lastPathComponent
                : normalised.components(separatedBy: "/").last
        case .search:
            return nil
        }
    }
}

/// One piece of the path bar: a folder that can be clicked, or a `/` between two of them.
struct PathCrumb: Hashable, Sendable {
    let text: String
    /// Where clicking the piece goes; `nil` for a separator or for text that leads nowhere.
    let target: PanelLocation?
    /// The name to put the cursor on after going there, so the folder you came out of is
    /// selected.
    let selecting: String?
}

extension PanelLocation {
    /// `displayPath` cut into clickable pieces, one per ancestor. The pieces' text joined is
    /// always exactly `displayPath`.
    ///
    /// Each ancestor's piece is whatever its display path adds to its parent's. Where that does
    /// not hold — iCloud Drive's friendly name is not a continuation of the real folder above
    /// it — the earlier pieces are dropped and the line starts over at the friendly name.
    var crumbs: [PathCrumb] {
        if case .search = self {
            return [PathCrumb(text: displayPath, target: nil, selecting: nil)]
        }
        var chain: [PanelLocation] = [self]
        while let up = chain.last?.parent, chain.count < 512 { chain.append(up) }
        chain.reverse()

        var crumbs: [PathCrumb] = []
        var shown = ""
        for (index, location) in chain.enumerated() {
            let display = location.displayPath
            var piece: Substring
            if !shown.isEmpty, display.hasPrefix(shown) {
                piece = display.dropFirst(shown.count)
            } else {
                crumbs.removeAll()
                piece = Substring(display)
            }
            shown = display
            // A leading slash belongs between two folders, not to either of them; the root's
            // own `/` stays, since it is the whole of its name.
            var separator = ""
            while piece.count > 1, piece.hasPrefix("/") {
                separator += "/"
                piece = piece.dropFirst()
            }
            if !separator.isEmpty, !crumbs.isEmpty {
                crumbs.append(PathCrumb(text: separator, target: nil, selecting: nil))
            } else {
                piece = Substring(separator) + piece
            }
            let next = index + 1 < chain.count ? chain[index + 1] : nil
            crumbs.append(
                PathCrumb(
                    text: String(piece), target: location,
                    selecting: next?.nameWithinParent))
        }
        return crumbs
    }
}
