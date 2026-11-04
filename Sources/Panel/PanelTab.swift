import Foundation

/// One tab in a pane.
///
/// A tab is a snapshot rather than a second panel: giving every tab its own view model would
/// mean its own FSEvents stream and size cache running in the background. Switching re-points
/// the single panel instead, which costs one listing — fast, and guaranteed current.
struct PanelTab: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    /// A directory on disk, or the archive file when the tab is inside an archive.
    var path: String
    /// Path within the archive, or nil when the tab is an ordinary directory.
    ///
    /// Optional so a `session.json` written before archive support still decodes: a missing key
    /// leaves it nil, which is exactly "an ordinary directory".
    var archivePath: String?
    var sort: SortOrder
    /// Row to restore the cursor to, by name.
    var cursorName: String?
    /// Set when the tab shows search results. Not saved: a restored session reopens such a tab
    /// on the folder that was searched, since the result list may be long and is soon stale.
    var search: SearchListing?

    private enum CodingKeys: String, CodingKey {
        case id, path, archivePath, sort, cursorName
    }

    init(
        id: UUID = UUID(),
        path: String,
        archivePath: String? = nil,
        sort: SortOrder = SortOrder(),
        cursorName: String? = nil
    ) {
        self.id = id
        self.path = path
        self.archivePath = archivePath
        self.sort = sort
        self.cursorName = cursorName
    }

    init(location: PanelLocation, sort: SortOrder = SortOrder(), cursorName: String? = nil) {
        switch location {
        case .directory(let url):
            self.init(
                path: url.standardizedFileURL.path, archivePath: nil, sort: sort,
                cursorName: cursorName)
        case .archive(let archive, let inner):
            self.init(
                path: archive.standardizedFileURL.path, archivePath: inner, sort: sort,
                cursorName: cursorName)
        case .search(let listing):
            self.init(
                path: listing.root.standardizedFileURL.path, archivePath: nil, sort: sort,
                cursorName: cursorName)
            search = listing
        }
    }

    /// Convenience for the common case of a plain directory.
    init(url: URL, sort: SortOrder = SortOrder(), cursorName: String? = nil) {
        self.init(location: .directory(url.standardizedFileURL), sort: sort, cursorName: cursorName)
    }

    var url: URL { URL(fileURLWithPath: path) }

    var location: PanelLocation {
        if let search { return .search(search) }
        if let archivePath {
            return .archive(archive: url, path: archivePath)
        }
        return .directory(url)
    }

    mutating func setLocation(_ location: PanelLocation) {
        switch location {
        case .directory(let url):
            path = url.standardizedFileURL.path
            archivePath = nil
            search = nil
        case .archive(let archive, let inner):
            path = archive.standardizedFileURL.path
            archivePath = inner
            search = nil
        case .search(let listing):
            path = listing.root.standardizedFileURL.path
            archivePath = nil
            search = listing
        }
    }

    /// What the tab strip shows.
    var title: String { location.title }

    /// The favourite's name when the tab sits on a bookmarked folder, so a tab opened on
    /// `com~apple~CloudDocs` reads as whatever the favourite calls it.
    func title(favoriteNames: [String: String]) -> String {
        archivePath == nil && search == nil ? favoriteNames[path] ?? title : title
    }
}
