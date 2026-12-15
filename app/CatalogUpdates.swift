import Foundation

// Only IDs seen in the three public feeds. Manual and device records never
// participate in the history. The first snapshot is the baseline.
struct CatalogChanges: Codable, Equatable {
    static let key = "publicCatalogChanges.v1"
    static let feeds: Set<String> = ["back-to-iphone", "ipa-downloader", "restoreipa-supplement"]
    private(set) var known = Set<Int64>()
    private(set) var unread = Set<Int64>()

    static func saved(in preferences: UserDefaults) -> Self {
        guard let data = preferences.data(forKey: key), data.count <= 1_000_000,
              let state = try? JSONDecoder().decode(Self.self, from: data),
              state.known.count <= 30_000, state.unread.isSubset(of: state.known),
              state.known.allSatisfy({ (1...99_999_999_999).contains($0) }) else { return Self() }
        return state
    }

    mutating func observe(_ apps: [CatalogApp], complete: Bool) {
        let ids = Set(apps.lazy.filter { !Self.feeds.isDisjoint(with: $0.sources) }.map(\.id))
        guard !ids.isEmpty else { return }
        if !known.isEmpty { unread.formUnion(ids.subtracting(known)) }
        if complete {
            known = ids
            unread.formIntersection(ids)
        } else {
            // A missing file or a temporary offline fallback doesn't mean removal.
            known.formUnion(ids)
        }
    }

    mutating func markRead() { unread.removeAll() }
}

enum CatalogCheckPolicy {
    // Events only. No timer or scheduled process while AppRestore is idle.
    static func due(last: Date?, successful: Bool, now: Date = Date()) -> Bool {
        guard let last else { return true }
        let age = now.timeIntervalSince(last)
        return age < 0 || age >= (successful ? 6 * 3600 : 15 * 60)
    }
}
