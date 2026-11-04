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
    ///   - batch: called with each group of new hits, in walk order.
    ///   - isCancelled: polled between items so a Stop takes effect at once.
    /// - Returns: how many items were looked at.
    @discardableResult
    static func search(
        in root: URL,
        pattern: String,
        includeHidden: Bool,
        batchSize: Int = 200,
        isCancelled: () -> Bool = { false },
        batch: ([SearchResult]) -> Void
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
        while let url = enumerator.nextObject() as? URL {
            if isCancelled() { break }
            scanned += 1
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
            if pending.count >= batchSize {
                batch(pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        if !pending.isEmpty { batch(pending) }
        return scanned
    }
}
