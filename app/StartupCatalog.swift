import Foundation

enum StartupCatalog {
    private struct Entry: Decodable {
        let id: Int64
        let name: String
        var aliases: [String]?
        var category: String?
        var icon: String?
    }

    private struct Source: Decodable { let apps: [Entry] }
    private static let sources = ["back-to-iphone", "ipa-downloader", "restoreipa-supplement"]

    static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AppRestorePublic/Catalog")
    }

    static func load(seed: URL, cache: URL?) -> CatalogPayload {
        var merged: [Int64: CatalogApp] = [:]
        var statuses: [CatalogStatus] = []
        for source in sources {
            let filename = source + ".json"
            let saved = cache.flatMap { read($0.appendingPathComponent(filename), source: source, cached: true) }
            let entries = saved ?? read(seed.appendingPathComponent(filename), source: source) ?? []
            if !entries.isEmpty {
                statuses.append(CatalogStatus(source: source, status: saved == nil ? "bundled" : "cached", count: entries.count))
            }
            for entry in entries {
                guard let old = merged[entry.id] else {
                    merged[entry.id] = entry
                    continue
                }
                let aliases = old.aliases + entry.aliases.filter { !old.aliases.contains($0) }
                let sources = old.sources + entry.sources.filter { !old.sources.contains($0) }
                merged[entry.id] = CatalogApp(id: old.id, name: old.name, aliases: aliases,
                    sources: sources.sorted(), category: old.category.isEmpty ? entry.category : old.category, icon: old.icon ?? entry.icon)
            }
        }
        return CatalogPayload(apps: merged.values.sorted { $0.id < $1.id }, status: statuses)
    }

    private static func read(_ url: URL, source: String, cached: Bool = false) -> [CatalogApp]? {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({ $0.isRegularFile == true && $0.isSymbolicLink != true }) == true,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...4 * 1024 * 1024).contains(size), let data = try? Data(contentsOf: url),
              data.count <= 4 * 1024 * 1024, let entries = try? JSONDecoder().decode(Source.self, from: data).apps,
              (1...10_000).contains(entries.count) else { return nil }
        let apps: [CatalogApp] = entries.compactMap { entry in
            let name = clean(entry.name)
            guard (1...99_999_999_999).contains(entry.id), !name.isEmpty else { return nil }
            var aliases = [name]
            for alias in (entry.aliases ?? []).prefix(100).map(clean) where !alias.isEmpty && !aliases.contains(alias) {
                aliases.append(alias)
            }
            return CatalogApp(id: entry.id, name: name, aliases: aliases, sources: [source], category: clean(entry.category ?? ""), icon: source == "back-to-iphone" ? entry.icon : nil)
        }
        return apps.isEmpty || (cached && apps.count != entries.count) ? nil : apps
    }

    private static func clean(_ text: String) -> String {
        let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.filter {
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
        }
        return String(String.UnicodeScalarView(stripped.prefix(240)))
    }
}
