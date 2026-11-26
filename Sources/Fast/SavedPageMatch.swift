import Foundation

/// Names are words, rather than arbitrary substrings of a title or URL path.
enum SavedPageMatch {
    static func matches(_ text: String, title: String, url: URL?) -> Bool {
        matches(Wording.split(text.lowercased()), names: names(title: title, url: url))
    }

    /// The typed words split once, for a pass over many titles.
    static func matches(_ words: [Substring], names: [Substring]) -> Bool {
        guard !words.isEmpty else { return false }
        return words.allSatisfy { word in names.contains { $0.hasPrefix(word) } }
    }

    static func names(title: String, url: URL?) -> [Substring] {
        Wording.split(title.lowercased()) + Wording.split(url?.host()?.lowercased() ?? "")
    }
}

/// Every keepable bookmark, its address read and its names split, made
/// again only when the bookmarks change rather than at every key.
@MainActor
enum SavedPageIndex {
    struct Entry {
        let title: String
        let url: URL
        let key: String
        let names: [Substring]
    }

    private static var made: (owner: ObjectIdentifier, revision: Int)?
    private static var entries: [Entry] = []
    /// Times the list was made, for tests.
    private(set) static var builds = 0

    static func entries(of bookmarks: Bookmarks) -> [Entry] {
        let stamp = (ObjectIdentifier(bookmarks), bookmarks.revision)
        if let made, made == stamp { return entries }
        var out: [Entry] = []
        // Children before their folder, as the rows were always walked.
        func walk(_ nodes: [Bookmark]) {
            for node in nodes {
                if let children = node.children { walk(children) }
                guard let address = node.url, let url = URL(string: address), Bookmark.keepable(url) else { continue }
                out.append(Entry(title: node.title, url: url, key: History.key(for: url),
                                 names: SavedPageMatch.names(title: node.title, url: url)))
            }
        }
        walk(bookmarks.roots)
        entries = out
        made = stamp
        builds += 1
        return out
    }
}

extension Browser {
    /// Saved names get their own pass so a frequent history entry cannot
    /// crowd a bookmark out of the history provider's limited result set.
    func savedPageRows(matching text: String) -> [Suggestion] {
        let words = Wording.split(text.lowercased())
        guard !words.isEmpty else { return [] }
        var rows: [Suggestion] = []
        var seen = Set<String>()
        for entry in SavedPageIndex.entries(of: bookmarks) where SavedPageMatch.matches(words, names: entry.names) {
            guard seen.insert(entry.key).inserted else { continue }
            rows.append(Suggestion(key: entry.key, title: entry.title, url: entry.url, kind: .visited, bookmarked: true))
        }
        return rows
    }
}
