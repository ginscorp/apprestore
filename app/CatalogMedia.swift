import Foundation
import AppKit
import Combine
import ImageIO

enum CatalogSort: String, CaseIterable, Identifiable {
    case nameAscending, nameDescending, idDescending, idAscending
    var id: String { rawValue }
    var title: String {
        switch self {
        case .nameAscending: return L("Название: А → Я")
        case .nameDescending: return L("Название: Я → А")
        case .idDescending: return L("App ID: сначала большие")
        case .idAscending: return L("App ID: сначала маленькие")
        }
    }
    func order(_ apps: [CatalogApp]) -> [CatalogApp] {
        apps.sorted { a,b in
            switch self {
            case .idDescending: return a.id > b.id
            case .idAscending: return a.id < b.id
            case .nameAscending, .nameDescending:
                let c = a.name.localizedCaseInsensitiveCompare(b.name)
                if c == .orderedSame { return a.id < b.id }
                return self == .nameAscending ? c == .orderedAscending : c == .orderedDescending
            }
        }
    }
}

struct PublicAppInfo: Codable {
    let id: Int64
    var title: String = ""
    var publisher: String = ""
    var bundle: String = ""
    var publicVersion: String = ""
    var releaseDate: String = ""
    var minimumOS: String = ""
    var region: String = ""
    var checkedAt: Date = .distantPast
}
struct VersionObservation: Codable, Identifiable {
    let version: String
    let date: Date
    var id: String { version }
}
struct MediaIndex: Codable {
    var schema = 1
    var apps: [String:PublicAppInfo] = [:]
    var versions: [String:[VersionObservation]] = [:]
    var lookupChecked: [String:Date] = [:]
    // Public storefront presence only; never an account entitlement or purchase result.
    // Optional so old schema-1 files round-trip without adding fields during verification.
    var lookupPresence: [String:Bool]? = nil
}

enum PublicListingState: Equatable {
    case unknown, listed(Date), missing(Date)
}

struct PublicLookupSnapshot {
    let rows: [[String:Any]]
    let returnedIDs: Set<Int64>
    static func decode(_ data: Data, requestedIDs: Set<Int64>) throws -> Self {
        guard let json = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let count = json["resultCount"] as? Int, let rows = json["results"] as? [[String:Any]],
              count == rows.count, count >= 0, count <= requestedIDs.count else { throw BridgeError(code:"invalid_public_lookup") }
        var ids = Set<Int64>()
        for row in rows {
            guard let number = row["trackId"] as? NSNumber,
                  requestedIDs.contains(number.int64Value), ids.insert(number.int64Value).inserted,
                  row["trackName"] is String, row["version"] is String else { throw BridgeError(code:"invalid_public_lookup") }
        }
        return Self(rows:rows,returnedIDs:ids)
    }
}

enum PublicMediaPolicy {
    static let maximumBytes = 2 * 1024 * 1024
    static func allowed(_ u: URL) -> Bool {
        guard u.scheme == "https", u.user == nil, u.password == nil,
              u.port == nil || u.port == 443, u.fragment == nil else { return false }
        let host = u.host?.lowercased() ?? ""
        if host == "itunes.apple.com" {
            guard u.path == "/lookup", let parts = URLComponents(url:u,resolvingAgainstBaseURL:false),
                  let queries = parts.queryItems, queries.count <= 3 else { return false }
            return queries.allSatisfy { item in
                switch item.name {
                case "id": return item.value?.range(of:"^[0-9,]{1,1200}$", options:.regularExpression) != nil
                case "country": return ["ru","us","kz","tr"].contains(item.value ?? "")
                case "entity": return item.value == "software"
                default: return false
                }
            }
        }
        if host.hasSuffix(".mzstatic.com") && u.query == nil { return true }
        if host == "raw.githubusercontent.com", u.query == nil {
            return u.path.range(of:"^/n0hard/back-to-iphone/main/app/ui/icons/[0-9]{1,11}\\.png$",options:.regularExpression) != nil
        }
        return false
    }
    static func normalizedPNG(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= maximumBytes,
              let src = CGImageSourceCreateWithData(data as CFData,nil), CGImageSourceGetCount(src) == 1,
              let type = CGImageSourceGetType(src) as String?, ["public.png","public.jpeg"].contains(type),
              let props = CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 4096, height <= 4096,
              let cg = CGImageSourceCreateThumbnailAtIndex(src,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:256] as CFDictionary) else { return nil }
        let result = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(result,"public.png" as CFString,1,nil) else { return nil }
        CGImageDestinationAddImage(dst,cg,nil)
        guard CGImageDestinationFinalize(dst), result.length <= maximumBytes else { return nil }
        return result as Data
    }
}

protocol PublicMediaFetching: Sendable { func fetch(_ url: URL) async throws -> Data }

// A separate, bounded, cookie-free public client. No account IPC data enters it.
final class PublicMediaClient: NSObject, URLSessionDataDelegate, PublicMediaFetching, @unchecked Sendable {
    private struct Pending { var data = Data(); let completion: CheckedContinuation<Data,Error> }
    private let lock = NSLock()
    private var pending: [Int:Pending] = [:]
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil; cfg.httpShouldSetCookies = false; cfg.urlCredentialStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 10; cfg.timeoutIntervalForResource = 15
        cfg.httpMaximumConnectionsPerHost = 3
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        return URLSession(configuration:cfg,delegate:self,delegateQueue:queue)
    }()
    func fetch(_ url: URL) async throws -> Data {
        guard PublicMediaPolicy.allowed(url) else { throw BridgeError(code:"media_address_blocked") }
        return try await withCheckedThrowingContinuation { continuation in
            var request = URLRequest(url:url); request.httpShouldHandleCookies = false
            request.setValue("AppRestorePublic/0.2 PublicCatalog",forHTTPHeaderField:"User-Agent")
            let task = session.dataTask(with:request)
            lock.lock(); pending[task.taskIdentifier] = Pending(completion:continuation); lock.unlock()
            task.resume()
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, PublicMediaPolicy.allowed(url) else { completionHandler(nil); return }
        var clean = URLRequest(url:url); clean.httpShouldHandleCookies = false
        clean.setValue("AppRestorePublic/0.2 PublicCatalog",forHTTPHeaderField:"User-Agent")
        completionHandler(clean)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let url = response.url, PublicMediaPolicy.allowed(url),
              response.expectedContentLength <= PublicMediaPolicy.maximumBytes else { completionHandler(.cancel); return }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if var item = pending[dataTask.taskIdentifier] {
            if item.data.count + data.count > PublicMediaPolicy.maximumBytes { lock.unlock(); dataTask.cancel(); return }
            item.data.append(data); pending[dataTask.taskIdentifier] = item
        }
        lock.unlock()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let item = pending.removeValue(forKey:task.taskIdentifier); lock.unlock()
        guard let item else { return }
        if let error { item.completion.resume(throwing:error) }
        else if let status = (task.response as? HTTPURLResponse)?.statusCode, status == 200 { item.completion.resume(returning:item.data) }
        else { item.completion.resume(throwing:BridgeError(code:"media_unavailable")) }
    }
}

@MainActor final class CatalogMedia: ObservableObject {
    @Published private(set) var index = MediaIndex()
    @Published private(set) var revision = 0
    @Published private(set) var preloading = false
    @Published private(set) var progress: UIMessage = ""
    @Published var backupMessage = "Резервная копия еще не проверялась"
    let root: URL
    private let client: any PublicMediaFetching
    // Decoded artwork used to grow with every card ever visited.
    private let images: NSCache<NSNumber, NSImage> = {
        let cache = NSCache<NSNumber, NSImage>()
        cache.countLimit = 72
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    private var missingImages = Set<Int64>()
    private var iconVersions: [Int64:Int] = [:]
    private let imageLoader = CatalogImageLoader()
    private var inFlight = Set<Int64>()
    private var waiting: [Int64:CatalogApp] = [:]
    private var expedited = Set<Int64>()
    private var forced = Set<Int64>()
    private var bundled: [String:String] = [:]
    private var knownIDs = Set<Int64>()
    private var backupTask: Task<Void,Never>?
    private var metadataTask:Task<MediaIndex?,Never>?
    init(preview: Bool = false, client: any PublicMediaFetching = PublicMediaClient()) {
        self.client = client
        #if APPRESTORE_LAYOUT_TEST
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AppRestore-layout-\(getpid())/Library")
        #else
        root = PublicEdition.dataRoot.appendingPathComponent(preview ? "PreviewLibrary" : "Library")
        #endif
        let metadata = root.appendingPathComponent("metadata.json")
        metadataTask=Task.detached(priority:.userInitiated) {
            guard let size=try? metadata.resourceValues(forKeys:[.fileSizeKey]).fileSize,
                  (1...4*1024*1024).contains(size),let data=try? Data(contentsOf:metadata),data.count<=4*1024*1024,
                  let cached=try? JSONDecoder().decode(MediaIndex.self,from:data),cached.schema==1 else{return nil}
            return cached
        }
        if let resources = Bundle.main.resourceURL,
           let data = try? Data(contentsOf:resources.appendingPathComponent("MediaSeed/icon-map.json")),
           let map = try? JSONDecoder().decode([String:String].self,from:data) { bundled = map }
        try? FileManager.default.createDirectory(at:root.appendingPathComponent("icons"),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    }
    func loadCachedMetadata() async {
        guard let task=metadataTask else{return}
        let cached=await task.value
        guard metadataTask != nil else{return}
        metadataTask=nil
        if let cached {index=cached}
    }
    func setCatalog(_ apps: [CatalogApp]) {
        knownIDs = Set(apps.map(\.id))
    }

    func seedBundledIcons() async {
        guard let directory = Bundle.main.resourceURL?.appendingPathComponent("MediaSeed/icons"),
              !bundled.isEmpty else { return }
        let names = bundled.filter { key, _ in Int64(key).map(knownIDs.contains) == true }
        let folder = root.appendingPathComponent("icons")
        await Task.detached(priority: .utility) {
            for (key, name) in names {
                guard !Task.isCancelled else { return }
                guard let id = Int64(key), String(id) == key,
                      name.range(of:"^[0-9]+\\.png$", options: .regularExpression) != nil else { continue }
                let dest = folder.appendingPathComponent("\(id).png")
                guard !FileManager.default.fileExists(atPath: dest.path) else { continue }
                autoreleasepool {
                    guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                          let png = PublicMediaPolicy.normalizedPNG(data) else { return }
                    // If the user refreshed this icon meanwhile, keep the newer one.
                    try? png.write(to: dest, options: .withoutOverwriting)
                }
            }
        }.value
    }
    func imageRevision(_ id:Int64)->Int {iconVersions[id] ?? 0}
    func image(_ id:Int64)->NSImage? { images.object(forKey: NSNumber(value:id)) }
    func loadImage(_ id:Int64)async->NSImage? {
        if let cached=image(id) { return cached }
        let requestedRevision = imageRevision(id)
        guard !missingImages.contains(id) else{return nil}
        let local=root.appendingPathComponent("icons/\(id).png")
        let bundledURL=bundled[String(id)].flatMap { name in
            name.range(of:"^[0-9]+\\.png$",options:.regularExpression) == nil ? nil:Bundle.main.resourceURL?.appendingPathComponent("MediaSeed/icons/\(name)")
        }
        let decoded = await imageLoader.load(local:local,fallback:bundledURL)
        guard !Task.isCancelled, requestedRevision == imageRevision(id) else { return image(id) }
        guard let cg = decoded else { missingImages.insert(id); return nil }
        let icon = NSImage(cgImage:cg,size:NSSize(width:cg.width,height:cg.height))
        images.setObject(icon, forKey:NSNumber(value:id), cost:cg.bytesPerRow * cg.height)
        return icon
    }
    private func hasIcon(_ id:Int64)->Bool {image(id) != nil || FileManager.default.fileExists(atPath:root.appendingPathComponent("icons/\(id).png").path) || bundled[String(id)] != nil}
    var imageCount: Int { (try? FileManager.default.contentsOfDirectory(atPath:root.appendingPathComponent("icons").path).filter{$0.range(of:"^[0-9]{1,11}\\.png$",options:.regularExpression) != nil}.count) ?? 0 }
    var versionCount: Int { index.versions.values.reduce(0) { $0 + $1.count } }
    func info(_ id: Int64) -> PublicAppInfo? { index.apps[String(id)] }
    func listingState(_ id: Int64) -> PublicListingState {
        guard let present = index.lookupPresence?[String(id)], let date = index.lookupChecked[String(id)] else { return .unknown }
        return present ? .listed(date) : .missing(date)
    }
    func observations(_ id: Int64) -> [VersionObservation] { index.versions[String(id)] ?? [] }
    func recordVersion(id: Int64, version: String) async {
        await loadCachedMetadata()
        guard knownIDs.contains(id), !version.isEmpty, version.count <= 64 else { return }
        var history = index.versions[String(id)] ?? []
        if !history.contains(where:{$0.version == version}) { history.insert(VersionObservation(version:version,date:Date()),at:0);index.versions[String(id)] = Array(history.prefix(32)); await save() }
    }
    private let metadataWriter=MetadataWriter()
    private var saveNumber:UInt64=0
    private func save() async {
        saveNumber &+= 1
        let number=saveNumber
        let saved=await metadataWriter.write(index,to:root.appendingPathComponent("metadata.json"),number:number)
        guard saveNumber==number else{return}
        if saved {revision += 1;scheduleBackup()}
        else {progress = "Не удалось сохранить сведения на Mac"}
    }
    private func storeIcon(_ data: Data, id: Int64) async {
        let url = root.appendingPathComponent("icons/\(id).png")
        guard knownIDs.contains(id), !Task.isCancelled,
              await imageLoader.store(data, at: url) else { return }
        images.removeObject(forKey: NSNumber(value:id))
        missingImages.remove(id)
        iconVersions[id,default:0] += 1
        revision += 1
    }
    private func lookup(_ ids: [Int64], in country: String) async throws -> PublicLookupSnapshot {
        guard (1...40).contains(ids.count), ["ru","us"].contains(country) else { throw BridgeError(code:"invalid_public_lookup") }
        var url = URLComponents(string:"https://itunes.apple.com/lookup")!
        url.queryItems = [URLQueryItem(name:"country",value:country),
                          URLQueryItem(name:"id",value:ids.map(String.init).joined(separator:",")),
                          URLQueryItem(name:"entity",value:"software")]
        let data = try await client.fetch(url.url!)
        return try await Task.detached(priority: .utility) {
            try PublicLookupSnapshot.decode(data, requestedIDs: Set(ids))
        }.value
    }

    private static func artworkURL(in row: [String:Any]) -> URL? {
        for key in ["artworkUrl512","artworkUrl100"] {
            if let value=row[key] as? String, let url=URL(string:value),
               url.host?.lowercased().hasSuffix(".mzstatic.com") == true, PublicMediaPolicy.allowed(url) { return url }
        }
        return nil
    }

    private func downloadArt(_ artwork: [(Int64,URL)]) async {
        let client = self.client
        // At most three in flight. Normalization / disk writes stay serialized.
        await withTaskGroup(of: (Int64,Data?).self) { tasks in
            var remaining = artwork.makeIterator()
            func addNext() {
                guard !Task.isCancelled, let (id,url) = remaining.next() else { return }
                tasks.addTask { (id, try? await client.fetch(url)) }
            }
            for _ in 0..<3 { addNext() }
            while let (id,data) = await tasks.next() {
                if Task.isCancelled { tasks.cancelAll(); return }
                addNext()
                if let data { await storeIcon(data,id:id) }
            }
        }
    }

    // Only artwork is read here. US responses must never be merged into the
    // Russian listing state, version history, or any account operation.
    private func missingArtwork(_ ids: [Int64]) async -> Bool {
        do {
            let response = try await lookup(ids, in:"us")
            let files: [(Int64,URL)] = response.rows.compactMap { row in
                guard let id = (row["trackId"] as? NSNumber)?.int64Value, !hasIcon(id),
                      let url = Self.artworkURL(in:row) else { return nil }
                return (id,url)
            }
            await downloadArt(files)
            return true
        } catch { return false }
    }

    func warm(_ apps: [CatalogApp], all: Bool = false, force: Bool = false,
              priority: Set<Int64> = []) async {
        await loadCachedMetadata()
        guard !Task.isCancelled else { return }
        let now = Date()
        var queued = 0
        for app in apps where knownIDs.contains(app.id) {
            let key = String(app.id)
            guard force || (!inFlight.contains(app.id) && (index.lookupPresence?[key] == nil ||
                now.timeIntervalSince(index.lookupChecked[key] ?? .distantPast) >= 86400)) else { continue }
            waiting[app.id] = app
            if !all || priority.contains(app.id) { expedited.insert(app.id) }
            if force { forced.insert(app.id) }
            queued += 1
            if !all && queued == 40 { break }
        }
        // A refresh while preloading can add work, including a forced single
        // card refresh. The existing consumer picks it up between pages.
        guard !preloading else { return }
        guard !waiting.isEmpty else { if all || force { progress = "Сохраненные сведения актуальны" }; return }
        preloading = true
        defer {
            waiting.removeAll(); expedited.removeAll(); forced.removeAll(); inFlight.removeAll()
            preloading = false
            scheduleBackup()
        }
        var done = 0
        var missing = Set<Int64>()
        var tryOtherArtwork = true
        while (!waiting.isEmpty || !missing.isEmpty) && !Task.isCancelled {
            if waiting.isEmpty {
                let next = Array(missing.sorted().prefix(40))
                missing.subtract(next)
                let ids = next.filter { knownIDs.contains($0) && !hasIcon($0) }
                if ids.isEmpty { continue }
                progress = "Проверяем недостающие значки…"
                if !(await missingArtwork(ids)) { missing.removeAll(); tryOtherArtwork = false }
                if !missing.isEmpty || !waiting.isEmpty { try? await Task.sleep(nanoseconds:3_000_000_000) }
                continue
            }
            let urgent = forced.sorted() + expedited.subtracting(forced).sorted()
            let nextIDs = Array((urgent + waiting.keys.filter { !expedited.contains($0) }.sorted()).prefix(40))
            let refreshIcons = forced.intersection(nextIDs)
            let group = nextIDs.compactMap { waiting.removeValue(forKey: $0) }.filter { knownIDs.contains($0.id) }
            expedited.subtract(nextIDs)
            forced.subtract(nextIDs)
            if group.isEmpty { continue }
            inFlight = Set(group.map(\.id))
            var sourceResponded = false
            do {
                let snapshot = try await lookup(group.map(\.id), in:"ru")
                sourceResponded = true
                let checkedAt = Date()
                var batch = index
                var artwork: [(Int64, URL)] = []
                for row in snapshot.rows {
                    guard let number = row["trackId"] as? NSNumber else { continue }
                    let id = number.int64Value
                    let safe: (String)->String = { key in String((row[key] as? String ?? "").prefix(240)) }
                    let old = index.apps[String(id)]
                    batch.apps[String(id)] = PublicAppInfo(id:id,title:safe("trackName"),publisher:safe("sellerName"),bundle:safe("bundleId"),publicVersion:safe("version"),releaseDate:safe("currentVersionReleaseDate"),minimumOS:safe("minimumOsVersion"),region:"ru",checkedAt:checkedAt)
                    if refreshIcons.contains(id) || old?.publicVersion != safe("version") || !hasIcon(id),
                       let url = Self.artworkURL(in:row) {
                        artwork.append((id,url))
                    }
                }
                if batch.lookupPresence == nil { batch.lookupPresence = [:] }
                for app in group {
                    batch.lookupChecked[String(app.id)] = checkedAt
                    batch.lookupPresence?[String(app.id)] = snapshot.returnedIDs.contains(app.id)
                }
                // Commit each batch before awaiting images. A version recorded
                // during the fetch must not get overwritten by an old snapshot.
                index = batch
                await save()
                await downloadArt(artwork)
            } catch { progress = "Показываем сохраненные сведения. Источник временно недоступен." }
            // Several App IDs can use the same picture. A missing Apple
            // listing alone says nothing about whether a GitHub file exists.
            var shared: [Int64:[Int64]] = [:]
            for app in group {
                if let iconID = app.communityIconID, !hasIcon(app.id) {
                    shared[iconID, default: []].append(app.id)
                }
            }
            for (file, ids) in shared where !Task.isCancelled {
                guard let url = URL(string:"https://raw.githubusercontent.com/n0hard/back-to-iphone/main/app/ui/icons/\(file).png"),
                      let bytes = try? await client.fetch(url) else { continue }
                for id in ids { await storeIcon(bytes, id:id) }
            }
            inFlight.removeAll()
            done += group.count
            if !sourceResponded { break }
            if tryOtherArtwork {
                for app in group where !hasIcon(app.id) && !CatalogChanges.feeds.isDisjoint(with:app.sources) {
                    missing.insert(app.id)
                }
            }
            progress = .format("Сведения: %@ из %@",[String(done),String(done + waiting.count)])
            if !waiting.isEmpty || !missing.isEmpty { try? await Task.sleep(nanoseconds:3_000_000_000) }
        }
        if case .key("Проверяем недостающие значки…") = progress {
            progress = tryOtherArtwork ? "Проверка значков завершена" : "Часть значков пока недоступна"
        }
    }
    func prepare(_ apps: [CatalogApp]) async {
        await warm(apps, all: true)
        await backupNow()
    }
    private func scheduleBackup() {
        backupTask?.cancel()
        backupTask = Task { try? await Task.sleep(nanoseconds:8_000_000_000);guard !Task.isCancelled else{return};backupTask=nil;await backupNow() }
    }
    func backupNow() async {
        guard !preloading else { backupMessage = "Идет предзагрузка · резерв будет обновлен после нее"; return }
        backupTask?.cancel()
        backupTask = nil
        let result = await PublicLibraryBackup.run(source:root)
        backupMessage = result
    }
}

// One background actor bounds decode concurrency. No filesystem/decode work in View.body.
actor CatalogImageLoader {
    func store(_ data: Data, at url: URL) -> Bool {
        guard !Task.isCancelled, let png = PublicMediaPolicy.normalizedPNG(data) else { return false }
        do { try png.write(to: url, options: .atomic); return true }
        catch { return false }
    }
    func load(local:URL,fallback:URL?)->CGImage? {
        for url in [local,fallback].compactMap({$0}) {
            guard let size=try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize,size>0,size<=PublicMediaPolicy.maximumBytes,
                  let data=try? Data(contentsOf:url),let src=CGImageSourceCreateWithData(data as CFData,nil),
                  let type=CGImageSourceGetType(src) as String?,["public.png","public.jpeg"].contains(type),
                  let props=CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any],
                  let width=props[kCGImagePropertyPixelWidth] as? Int,let height=props[kCGImagePropertyPixelHeight] as? Int,
                  width>0,height>0,width<=4096,height<=4096,
                  let image=CGImageSourceCreateThumbnailAtIndex(src,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:256,kCGImageSourceShouldCacheImmediately:true] as CFDictionary) else {continue}
            return image
        }
        return nil
    }
}


// Keep whole snapshots ordered when a storefront refresh overlaps a manual check.
private actor MetadataWriter {
    private var newest:UInt64=0
    func write(_ value:MediaIndex,to url:URL,number:UInt64)->Bool {
        guard number>newest else{return false}
        newest=number
        do {
            let encoder=JSONEncoder()
            encoder.outputFormatting=[.sortedKeys]
            let data=try encoder.encode(value)
            guard data.count<=4*1024*1024 else{return false}
            try data.write(to:url,options:.atomic)
            return true
        } catch {return false}
    }
}
