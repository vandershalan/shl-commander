import Foundation

/// One hit from a file search.
struct SearchResult: Identifiable, Hashable, Sendable {
    let url: URL
    let isDirectory: Bool
    /// Bytes for a file, zero for a folder: folders are not measured during a search.
    let size: Int64
    let modified: Date

    var id: URL { url }
    var name: String { url.lastPathComponent }
    var path: String { url.path }
    /// Lower-cased, empty for folders and for names without one — what the Ext column sorts on.
    var ext: String { isDirectory ? "" : url.pathExtension.lowercased() }
    var folder: URL { url.deletingLastPathComponent() }
}

/// What a search has done since it last reported.
struct SearchProgress: Sendable {
    /// New hits since the previous report, in walk order.
    let hits: [SearchResult]
    /// Folder the walk was in when it reported.
    let directory: URL?
    /// Items looked at so far, in total.
    let scanned: Int
}

/// Recursive name search under a folder, matching shell wildcards against each item's name.
///
/// `nonisolated` and free of shared state so it can run on a background task; results are handed
/// out in batches so a search over a large tree fills the window while it is still walking.
enum FileSearcher {
    /// Splits what the user typed into globs.
    ///
    /// Several patterns are separated by `;` or `,` (`*.jpg; *.png`). A pattern with no wildcard
    /// in it matches anywhere in the name, which is what typing a plain word is expected to do.
    static func globs(from text: String) -> [String] {
        text.split(whereSeparator: { $0 == ";" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { $0.contains(where: { "*?[".contains($0) }) ? $0 : "*\($0)*" }
    }

    /// True when `name` matches any of `globs`, ignoring case.
    static func matches(_ name: String, globs: [String]) -> Bool {
        name.withCString { cName in
            globs.contains { glob in
                glob.withCString { fnmatch($0, cName, FNM_CASEFOLD) == 0 }
            }
        }
    }

    /// Walks `root` and reports every item whose name matches.
    ///
    /// - Parameters:
    ///   - includeHidden: also walks into and reports dot-files and hidden folders.
    ///   - interval: longest gap between reports, so the window shows where the walk is and
    ///     what it has found even when hits are rare. Reports also go out every `batchSize` hits.
    ///   - isCancelled: polled between items so a Stop takes effect at once.
    ///   - report: called with progress and new hits; always called once more at the end.
    /// - Returns: how many items were looked at.
    @discardableResult
    static func search(
        in root: URL,
        pattern: String,
        includeHidden: Bool,
        batchSize: Int = 200,
        interval: Duration = .milliseconds(100),
        isCancelled: () -> Bool = { false },
        report: (SearchProgress) -> Void
    ) -> Int {
        let globs = globs(from: pattern)
        guard !globs.isEmpty else { return 0 }

        let keys: [URLResourceKey] = [
            .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey,
        ]
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !includeHidden { options.insert(.skipsHiddenFiles) }

        // An unreadable folder is skipped rather than ending the search: a tree under the home
        // folder always has a few the app has not been granted.
        guard
            let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: keys,
                options: options,
                errorHandler: { _, _ in true }
            )
        else { return 0 }

        var pending: [SearchResult] = []
        var scanned = 0
        var current: URL?
        let clock = ContinuousClock()
        var deadline = clock.now + interval

        func flush() {
            report(SearchProgress(
                hits: pending, directory: current?.deletingLastPathComponent(), scanned: scanned))
            pending.removeAll(keepingCapacity: true)
            deadline = clock.now + interval
        }

        while let url = enumerator.nextObject() as? URL {
            if isCancelled() { break }
            scanned += 1
            current = url
            // The clock is read every 64 items only: cheap as it is, it would still be the
            // most expensive thing done for a name that does not match.
            if scanned & 63 == 0, clock.now >= deadline { flush() }
            guard matches(url.lastPathComponent, globs: globs) else { continue }

            let values = try? url.resourceValues(forKeys: Set(keys))
            // A symlink to a folder is reported as a link, not followed: the enumerator does not
            // descend through it either.
            let isDirectory = values?.isDirectory == true && values?.isSymbolicLink != true
            pending.append(
                SearchResult(
                    url: url,
                    isDirectory: isDirectory,
                    size: isDirectory ? 0 : Int64(values?.fileSize ?? 0),
                    modified: values?.contentModificationDate ?? .distantPast
                )
            )
            if pending.count >= batchSize { flush() }
        }
        flush()
        return scanned
    }
}

/// Orders the result list by one column.
///
/// A comparator of its own rather than a key path, for the one rule a key path cannot express:
/// sorted by size, folders go to the end whichever way the sort runs, since they carry no size
/// to compare. Ties fall back to the path so the order is stable between sorts.
struct SearchResultComparator: SortComparator, Hashable, Sendable {
    enum Field: Hashable, Sendable { case path, ext, size, modified }

    var field: Field
    var order: Foundation.SortOrder = .forward

    func compare(_ a: SearchResult, _ b: SearchResult) -> ComparisonResult {
        if field == .size, a.isDirectory != b.isDirectory {
            return a.isDirectory ? .orderedDescending : .orderedAscending
        }
        var result: ComparisonResult
        switch field {
        case .path: result = Self.paths(a, b)
        case .ext: result = a.ext.compare(b.ext)
        case .size: result = Self.values(a.size, b.size)
        case .modified: result = Self.values(a.modified, b.modified)
        }
        if result == .orderedSame, field != .path { result = Self.paths(a, b) }
        guard order == .reverse else { return result }
        switch result {
        case .orderedAscending: return .orderedDescending
        case .orderedDescending: return .orderedAscending
        case .orderedSame: return .orderedSame
        }
    }

    private static func paths(_ a: SearchResult, _ b: SearchResult) -> ComparisonResult {
        a.path.localizedStandardCompare(b.path)
    }

    private static func values<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }
}
