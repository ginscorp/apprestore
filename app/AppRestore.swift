import SwiftUI
import AppKit
import Combine
import Darwin

// The pipe has no listening socket, credential arguments, terminal output or disk log.
final class EngineBridge: @unchecked Sendable {
    private let queue = DispatchQueue(label: "apprestore.engine")
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var buffered = Data()
    private let lock = NSLock()
    private var child: Process?
    private func start() throws {
        if process?.isRunning == true { return }
        guard let resources = Bundle.main.resourceURL else { throw BridgeError(code: "engine_missing") }
        let p = Process(); p.executableURL = resources.appendingPathComponent("apprestore-engine")
        let publicCache = StartupCatalog.cacheDirectory
        p.environment = ["PATH":"/usr/bin:/bin", "APPRESTORE_RUNTIME":resources.appendingPathComponent("Runtime").path,
                         "APPRESTORE_CATALOG_SEED":resources.appendingPathComponent("Catalog").path,
                         "APPRESTORE_CATALOG_CACHE":publicCache.path, "APPRESTORE_LIBRARY":PublicEdition.dataRoot.appendingPathComponent("Library").path, "TMPDIR":NSTemporaryDirectory()]
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin; p.standardOutput = stdout; p.standardError = FileHandle.nullDevice
        try p.run(); process = p; input = stdin.fileHandleForWriting; output = stdout.fileHandleForReading; buffered.removeAll()
        lock.lock(); child = p; lock.unlock()
    }
    func call(_ payload: [String:Any]) async throws -> [String:Any] {
        guard !PublicEdition.preview else { throw BridgeError(code:"preview_read_only") }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    try self.start()
                    var data = try JSONSerialization.data(withJSONObject: payload); data.append(10)
                    try self.input?.write(contentsOf: data); data.resetBytes(in: 0..<data.count)
                    while !self.buffered.contains(10) {
                        guard let chunk = self.output?.availableData, !chunk.isEmpty else { throw BridgeError(code: "engine_stopped") }
                        self.buffered.append(chunk)
                        if self.buffered.count > 8_000_000 { throw BridgeError(code: "invalid_response") }
                    }
                    let end = self.buffered.firstIndex(of: 10)!
                    let line = self.buffered[..<end]; let decoded = try JSONSerialization.jsonObject(with: line) as? [String:Any]
                    self.buffered.removeSubrange(...end)
                    guard let response = decoded else { throw BridgeError(code: "invalid_response") }
                    if let diagnostic = response["diagnostic"], let bytes = try? JSONSerialization.data(withJSONObject:diagnostic,options:[.sortedKeys,.prettyPrinted]),bytes.count<32768 {
                        let file=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("AppRestorePublic/diagnostic-last-check.json")
                        try? bytes.write(to:file,options:.atomic)
                        if response["ok"] as? Bool != true {throw BridgeError(code:response["error"] as? String ?? "apple_request_failed",diagnostic:String(data:bytes,encoding:.utf8))}
                    }
                    guard response["ok"] as? Bool == true else { throw BridgeError(code: response["error"] as? String ?? "apple_request_failed") }
                    continuation.resume(returning: response["data"] as? [String:Any] ?? [:])
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    func catalog() async throws -> CatalogPayload {
        defer { stop() }
        let value = try await call(["action":"catalog"])
        return try JSONDecoder().decode(CatalogPayload.self, from: JSONSerialization.data(withJSONObject: value))
    }

    func stop() {
        lock.lock(); let running = child; child = nil; lock.unlock()
        // EOF normally runs the helper's cleanup; termination is a bounded fallback.
        queue.async { try? self.input?.close(); self.process = nil; self.input = nil; self.output = nil; self.buffered.removeAll() }
        if let running, running.isRunning { running.terminate() }
    }
    deinit {
        // Do not enqueue a closure retaining self from deinit. SwiftUI can
        // discard an unused view/model during scene recomputation.
        try? input?.close()
        if let child,child.isRunning {child.terminate()}
        try? output?.close()
        buffered.resetBytes(in:0..<buffered.count)
    }
}

final class USBBridge: @unchecked Sendable {
    private let queue=DispatchQueue(label:"apprestore.usb")
    private let lock=NSLock()
    private var child:Process?
    private var cancelled=false
    func cancel() {lock.lock();cancelled=true;let p=child;lock.unlock();p?.terminate()}
    func call(_ payload:[String:Any],progress:(@Sendable ([String:Any])->Void)?=nil) async throws ->[String:Any] {
        guard !PublicEdition.preview else { throw BridgeError(code:"preview_read_only") }
        return try await withCheckedThrowingContinuation {continuation in
            queue.async {
                do {
                    guard let resources=Bundle.main.resourceURL else{throw BridgeError(code:"usb_missing")}
                    let p=Process();p.executableURL=resources.appendingPathComponent("USB/apprestore-usb")
                    p.environment=["PATH":"/usr/bin:/bin","PYTHONNOUSERSITE":"1","PYTHONDONTWRITEBYTECODE":"1","TMPDIR":NSTemporaryDirectory()]
                    let input=Pipe(),output=Pipe();p.standardInput=input;p.standardOutput=output;p.standardError=FileHandle.nullDevice
                    self.lock.lock();self.cancelled=false;self.child=p;self.lock.unlock()
                    defer {self.lock.lock();self.child=nil;self.lock.unlock();if p.isRunning{p.terminate()}}
                    try p.run()
                    var request=try JSONSerialization.data(withJSONObject:payload);request.append(10)
                    try input.fileHandleForWriting.write(contentsOf:request);request.resetBytes(in:0..<request.count);try input.fileHandleForWriting.close()
                    var buffer=Data();var result:[String:Any]?
                    while result == nil {
                        let chunk=output.fileHandleForReading.availableData
                        guard !chunk.isEmpty else {
                            self.lock.lock();let wasCancelled=self.cancelled;self.lock.unlock()
                            throw BridgeError(code:wasCancelled ? "operation_cancelled" : "usb_failed")
                        }
                        buffer.append(chunk);guard buffer.count<=16*1024*1024 else{throw BridgeError(code:"invalid_response")}
                        while let end=buffer.firstIndex(of:10) {
                            let data=Data(buffer[..<end]);buffer.removeSubrange(...end)
                            guard let response=try JSONSerialization.jsonObject(with:data) as? [String:Any] else{throw BridgeError(code:"invalid_response")}
                            if let event=response["event"] as? String {
                                if event == "progress",let fraction=response["fraction"] as? Double,fraction.isFinite,(0...1).contains(fraction){progress?(["event":"progress","fraction":fraction])}
                                else if event == "storage_ready"{progress?(["event":"storage_ready"])}
                                else if event == "job",let directory=response["directory"] as? String,directory.count<4096 {progress?(["event":"job","directory":directory])}
                                continue
                            }
                            guard response["ok"] as? Bool == true else{throw BridgeError(code:response["error"] as? String ?? "usb_failed")}
                            result=response["data"] as? [String:Any] ?? [:]
                        }
                    }
                    p.waitUntilExit();guard p.terminationStatus==0 else{throw BridgeError(code:"usb_failed")}
                    continuation.resume(returning:result ?? [:])
                } catch {continuation.resume(throwing:error)}
            }
        }
    }
}

// Keep the expensive locale-aware ordering and alias normalization out of
// the keystroke path. Search is a stable subsequence of the chosen order.
private struct CatalogIndex {
    let order: CatalogSort
    let ordered: [CatalogApp]
    private let keys: [String]
    private let offsets: [Int64:Int]

    init(_ apps: [CatalogApp], order: CatalogSort) {
        self.order = order
        let ordered = order.order(apps)
        self.ordered = ordered
        keys = ordered.map { $0.searchable.precomposedStringWithCanonicalMapping }
        var offsets = Dictionary<Int64,Int>(minimumCapacity: ordered.count)
        for i in ordered.indices where offsets[ordered[i].id] == nil { offsets[ordered[i].id]=i }
        self.offsets=offsets
    }

    func app(_ id:Int64) -> CatalogApp? { offsets[id].map { ordered[$0] } }

    func results(_ query: String, section: String) -> [CatalogApp] {
        let all = section == "Все приложения"
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "online", with: "онлайн").precomposedStringWithCanonicalMapping
        if all && q.isEmpty { return ordered }
        var results=[CatalogApp]()
        for i in ordered.indices {
            if !all && ordered[i].category != section {continue}
            if !q.isEmpty && keys[i].range(of:q,options:.literal) == nil {continue}
            results.append(ordered[i])
        }
        return results
    }
}

@MainActor final class AppModel: ObservableObject {
    private var catalogIndex = CatalogIndex([], order: .nameAscending)
    private var preparedIndex: CatalogIndex?
    @Published var apps: [CatalogApp] = [] {
        didSet {
            catalogIndex = preparedIndex ?? CatalogIndex(apps, order: sort)
            preparedIndex = nil
            updateFiltered()
        }
    }
    @Published var statuses: [CatalogStatus] = []
    @Published private(set) var catalogAttempt: Date?
    @Published private(set) var catalogFailed = false
    @Published private(set) var recentIDs = Set<Int64>()
    @Published var onlyRecent = false { didSet { updateFiltered() } }
    private var changes = CatalogChanges()
    private var catalogStarted = false
    private var catalogReady = false
    var catalogCurrent: Bool {
        !catalogFailed && statuses.count == CatalogChanges.feeds.count &&
        statuses.allSatisfy { $0.checked && $0.persisted }
    }
    private func persistChanges() {
        guard !preview, let data = try? JSONEncoder().encode(changes) else { return }
        UserDefaults.standard.set(data, forKey: CatalogChanges.key)
    }
    func markCatalogRead() {
        changes.markRead()
        recentIDs = []
        onlyRecent = false
        persistChanges()
    }
    func showNewApps() {
        search = ""
        section = "Все приложения"
        onlyRecent = true
        if let selected, !recentIDs.contains(selected) { self.selected = nil }
    }
    func refreshIfDue() async {
        guard catalogReady, CatalogCheckPolicy.due(last: catalogAttempt, successful: catalogCurrent) else { return }
        await refresh()
    }
    @Published var search = "" { didSet { updateFiltered() } }
    @Published var selected: Int64? {
        didSet {
            guard oldValue != selected else{return}
            licenseChecked=nil;availableVersion="";checkDiagnostic=""
            invalidateConfirmations()
        }
    }
    @Published var busy = false
    @Published private(set) var catalogRefreshing = false
    var diagnosticCollectionPaused = false
    @Published var message: UIMessage = "Проверяем обновления каталогов…"
    @Published var account = "" {didSet{if account != oldValue {invalidateConfirmations();licenseChecked=nil;availableVersion="";checkDiagnostic=""}}}
    @Published var needsCode = false
    @Published var licenseChecked: Int64?
    @Published var availableVersion = ""
    @Published var packagePath = "" {didSet{if oldValue != packagePath {invalidateConfirmations()}}}
    @Published var packageApp: Int64?
    @Published var devices: [Device] = []
    @Published var target = "" {didSet{if oldValue != target {invalidateConfirmations()}}}
    @Published var sourceApps: [DeviceApp] = []
    @Published var showTransfer = false
    @Published var confirmInstall = false
    @Published var confirmAcquire = false
    let preview: Bool
    let media: CatalogMedia
    @Published var sort = CatalogSort(rawValue:UserDefaults.standard.string(forKey:"catalogSort") ?? "nameAscending") ?? .nameAscending { didSet { updateFiltered() } }
    @Published var section = "Все приложения" { didSet { updateFiltered() } }
    @Published var cacheUsed = false
    @Published var cacheStored = false
    @Published var lastOperation: UIMessage = ""
    @Published var checkDiagnostic = ""
    @Published var compatibility:PackageCompatibility?
    private var preparedInstall:(device:String,id:Int64,path:String)?
    private var requestedApp:Int64?
    func invalidateConfirmations() {
        preparedInstall=nil;requestedApp=nil
        if compatibility != nil {compatibility=nil}
        if confirmInstall {confirmInstall=false}
        if confirmAcquire {confirmAcquire=false}
    }
    func requestAcquisition() {
        guard !preview,!busy,!account.isEmpty,let id=selected else{return}
        requestedApp=id
        confirmAcquire=true
    }
    init(preview: Bool = false) { self.preview = preview; self.media = CatalogMedia(preview:preview) }
    let engine = EngineBridge()
    let catalogEngine = EngineBridge()
    let usb = USBBridge()
    var selectedApp: CatalogApp? { selected.flatMap { catalogIndex.app($0) } }
    @Published private(set) var filtered: [CatalogApp] = []
    private func updateFiltered() {
        if catalogIndex.order != sort { catalogIndex = CatalogIndex(apps, order: sort) }
        let matches = catalogIndex.results(search, section: section)
        filtered = onlyRecent ? matches.filter { recentIDs.contains($0.id) } : matches
    }

    // Only the background refresh owns this replacement. Keep entries that
    // the user added while the index was being built.
    @discardableResult
    func applyCatalog(_ result: CatalogPayload, initial: Bool) async -> Bool {
        let order = sort
        let prepared = await Task.detached(priority: .userInitiated) {
            CatalogIndex(result.apps, order: order)
        }.value
        guard !Task.isCancelled, initial ? apps.isEmpty : (!busy && account.isEmpty) else { return false }
        let previous = changes
        changes.observe(result.apps, complete: !initial && result.status.count == CatalogChanges.feeds.count && result.status.allSatisfy { $0.checked })
        if changes != previous { persistChanges() }
        let newIDs = changes.unread.intersection(result.apps.map(\.id))
        if newIDs != recentIDs { recentIDs = newIDs }
        if onlyRecent && newIDs.isEmpty { onlyRecent = false }
        let added = apps.filter { app in
            prepared.app(app.id) == nil &&
            (app.sources.contains("Добавлен вручную") || app.sources.contains("Твой iPhone"))
        }
        let next = result.apps + added
        if apps != next {
            if added.isEmpty && sort == order { preparedIndex = prepared }
            apps = next
        }
        if let selected, catalogIndex.app(selected) == nil { self.selected = nil }
        if onlyRecent { updateFiltered() }
        statuses = result.status
        media.setCatalog(apps)
        return true
    }
    func decode<T:Decodable>(_ type:T.Type,_ object:Any) throws -> T { try JSONDecoder().decode(type,from:JSONSerialization.data(withJSONObject:object)) }
    func refresh(starting: Bool = false) async {
        guard !catalogRefreshing, !busy, account.isEmpty, !preview else { return }
        catalogRefreshing = true
        defer { catalogRefreshing = false }
        do {
            // Public metadata uses its own short-lived helper. A login or a
            // confirmed installation that began meanwhile takes priority.
            let result = try await catalogEngine.catalog()
            guard await applyCatalog(result, initial: false) else { return }
            catalogAttempt = Date()
            catalogFailed = false
            if !diagnosticCollectionPaused {
                if statuses.contains(where: { !$0.persisted }) {
                    message = "Каталог обновлен, но часть данных не удалось сохранить."
                } else if !catalogCurrent {
                    message = "Каталог готов. Часть источников доступна из сохраненной копии."
                } else {
                    message = .format("Каталоги обновлены: %@ приложений.", [String(result.apps.count)])
                }
            }
            if !starting {
                let latest = recentIDs
                Task { [media] in
                    await media.warm(result.apps, all: true, priority: latest)
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            catalogAttempt = Date()
            catalogFailed = true
            if !busy && account.isEmpty && !diagnosticCollectionPaused {
                if apps.isEmpty { fail(error) }
                else { message = "Не удалось обновить каталог. Показаны сохраненные данные." }
            }
        }
    }
    func login(email:String,password:String,code:String) async {
        guard !busy && !preview else {return}; lastOperation = "Вход в App Store"; busy = true; message = "Входим в App Store…"; defer { busy = false }
        do { let data = try await engine.call(["action":"login","email":email,"password":password,"code":code]); account = data["email"] as? String ?? email; needsCode = false; message = "Сеанс открыт. Выбери приложение и проверь доступность." }
        catch { if (error as? BridgeError)?.code == "two_factor_required" { needsCode = true }; fail(error) }
    }
    func check() async {
        checkDiagnostic = ""
        guard let id = selected, !preview, !account.isEmpty, !busy else {return}; let checkedName = selectedApp?.name ?? String(id); lastOperation = .format("Проверка «%@»",[checkedName]); busy = true;licenseChecked = nil;message = "Apple проверяет право на загрузку…";defer{busy = false}
        do { let data = try await engine.call(["action":"check","app_id":id]);guard selected == id else{message="Выбери приложение";return};licenseChecked = id;availableVersion = data["version"] as? String ?? "";await media.recordVersion(id:id,version:availableVersion);guard selected==id else{message="Выбери приложение";return};message = .format("Apple разрешает загрузку %@. Версия: %@.",[checkedName,availableVersion.isEmpty ? "—" : availableVersion]) } catch { fail(error) }
    }
    func acquire() async {
        guard !preview,!account.isEmpty,let id=selected,id==requestedApp,!busy else{return};requestedApp=nil;busy = true;message = "Получаем бесплатное приложение в App Store…";defer{busy = false}
        do {_ = try await engine.call(["action":"acquire","app_id":id,"confirmed":true]);message = "Бесплатное приложение добавлено в покупки. Проверь доступность."}catch{fail(error)}
    }
    func download() async {
        guard let id = selected, !account.isEmpty, !busy, !preview else { return }
        // Returning to a prepared package clears the UI check, not the Apple session.
        // Recheck before downloading; retain the prepared package if Apple refuses.
        if licenseChecked != id { await check() }
        guard selected == id, licenseChecked == id, !account.isEmpty, !busy else { return }
        lastOperation = "Загрузка приложения";busy = true;packagePath = "";packageApp = nil;message = "Загружаем приложение с серверов Apple…";defer{busy = false}
        do {let data = try await engine.call(["action":"download","app_id":id,"confirmed":true]);guard data["license_ready"] as? Bool == true else {throw BridgeError(code:"license_data_missing")};packagePath = data["path"] as? String ?? "";packageApp = id;cacheUsed = data["cache_used"] as? Bool ?? false;cacheStored = data["cache_stored"] as? Bool ?? false;Task {await media.backupNow()};message = "Пакет загружен, лицензия Apple подготовлена и проверена. Можно установить на выбранный iPhone."}catch{fail(error)}
    }
    func scanDevices() async {
        guard !preview,!busy else{return};busy = true;defer{busy = false}
        do {let data = try await usb.call(["action":"devices"]);devices = try decode([Device].self,data["devices"] ?? []);if !devices.contains(where:{$0.udid == target}){target = devices.count == 1 ? devices[0].udid : ""};message = devices.isEmpty ? "Подключи iPhone кабелем и разблокируй его." : "Выбери iPhone для работы."}catch{fail(error)}
    }
    func readSource() async {
        guard !preview,!target.isEmpty,!busy else{return};busy = true;defer{busy = false}
        do{let data = try await usb.call(["action":"apps","udid":target]);sourceApps = try decode([DeviceApp].self,data["apps"] ?? []);showTransfer = true;message = "Список с iPhone прочитан. Выбери приложение для повторной загрузки."}catch{fail(error)}
    }
    func chooseSource(_ app:DeviceApp){
        if let id = app.app_id {
            if !apps.contains(where:{$0.id == id}){apps.append(CatalogApp(id:id,name:app.name,aliases:[app.name],sources:["Твой iPhone"],category:"С устройства"));media.setCatalog(apps)}
            section = "Все приложения";selected = id;search = "";licenseChecked = nil;message = .format("Выбрано %@. Войди в Apple ID, которому принадлежит приложение. Затем подключи целевой iPhone.",[app.name])
        }else{section = "Все приложения";selected = nil;search = app.name;message = "iPhone не сообщил App ID. Подбери точную запись по названию или введи App ID."}
        onlyRecent = false
        showTransfer = false
    }
    func prepareInstall() async {
        guard !preview,!busy,!target.isEmpty,!packagePath.isEmpty,!account.isEmpty,
              let id=selected,packageApp==id else{return}
        guard devices.contains(where:{$0.udid==target && $0.paired}) else{fail(BridgeError(code:"not_paired"));return}
        let phone=target,path=packagePath
        invalidateConfirmations()
        busy=true;defer{busy=false}
        do {
            let result=try await usb.call(["action":"package_check","udid":phone,"path":path])
            guard target==phone,packagePath==path,selected==id,packageApp==id,
                  devices.contains(where:{$0.udid==phone && $0.paired}) else{throw BridgeError(code:"installation_plan_changed")}
            let checked=try decode(PackageCompatibility.self,result)
            guard checked.compatible,!checked.bundle.isEmpty else{throw BridgeError(code:"invalid_response")}
            compatibility=checked
            preparedInstall=(phone,id,path)
            confirmInstall=true
        } catch {invalidateConfirmations();fail(error)}
    }
    func install() async {
        guard !preview,!busy,!account.isEmpty,let compatibility,let preparedInstall,
              packageApp==selected,selected==preparedInstall.id,target==preparedInstall.device,packagePath==preparedInstall.path,
              devices.contains(where:{$0.udid==target && $0.paired}) else{return}
        invalidateConfirmations()
        busy=true;message="Устанавливаем на выбранный iPhone…";defer{busy=false}
        do {
            let binding=try JSONSerialization.jsonObject(with:JSONEncoder().encode(compatibility))
            let result=try await usb.call(["action":"install","udid":target,"path":packagePath,"confirmed":true,"compatibility":binding])
            guard result["installed"] as? Bool == true,result["bundle"] as? String == compatibility.bundle else{throw BridgeError(code:"invalid_response")}
            message="iPhone подтвердил установку. Открой приложение на телефоне и проверь запуск."
        }catch{fail(error)}
    }
    func end() async {
        guard !preview,!busy else{return};busy = true
        var cleanupOK = true
        do {_ = try await engine.call(["action":"close"])} catch {cleanupOK = false}
        engine.stop();account = "";needsCode = false;licenseChecked = nil;packagePath = "";packageApp = nil;sourceApps = [];devices = [];target = "";message = cleanupOK ? "Сеанс закрыт. Временная загрузка удалена." : "Сеанс закрыт. Удаление временного пакета нужно проверить.";busy = false
    }
    func fail(_ error:Error){
        let code = (error as? BridgeError)?.code ?? "unexpected_error"
        let texts:[String:String] = [
            "two_factor_required":"Apple запросила код подтверждения. Введи свежий код в окне приложения; пароль повторно вводить не нужно.",
            "license_required":"У этого Apple ID нет права на приложение. Если оно еще доступно, можно получить бесплатную лицензию.",
            "session_expired":"Apple завершила сеанс. Заверши работу с аккаунтом и войди заново.",
            "runtime_missing":"Комплект компонентов неполный. Нужна повторная сборка приложения.",
            "invalid_credentials":"Apple отклонила Apple ID или пароль. Проверь данные именно учетной записи App Store.",
            "app_not_available":"Apple не нашла это приложение в магазине данной учетной записи.",
            "free_apps_only":"Получение платных приложений отключено.",
            "not_paired":"Для работы нужно доверие этому Mac. Открой iPhone в Finder и подтверди доверие на телефоне.",
            "device_not_found":"Выбранный iPhone отключен. Подключи его и обнови список.",
            "verification_failed":"iPhone отклонил подпись или лицензию приложения. Перенос на эту учетную запись не подтвержден.",
            "destination_blocked":"Адрес ответа не входит в разрешенные сервисы Apple. Операция остановлена.",
            "license_data_missing":"В пакете не подтверждена лицензия Apple. Установка заблокирована.",
            "package_integrity_failed":"Контрольная сумма загрузки не совпала с ответом Apple. Установка остановлена; повтори загрузку.",
            "package_size_limit":"Пакет или его метаданные превышают допустимый размер. Установка остановлена.",
            "package_preparation_failed":"Пакет не прошел подготовку или проверку. Установка заблокирована.",
            "cleanup_failed":"Не удалось подтвердить удаление временного пакета. Сеанс нужно завершить и проверить очистку.",
            "usb_missing":"В сборке отсутствует модуль подключения iPhone.",
            "apple_request_failed":"Apple не выполнила запрос. Проверь учетные данные и доступность сервиса. Полный ответ с секретами не записывается.",
            "ios_too_old":"Пакет требует более новую iOS. Выбранный iPhone не изменен.",
            "package_minimum_ios_missing":"В IPA не указана минимальная iOS; автоматическая установка остановлена.",
            "package_device_family_mismatch":"Этот пакет не предназначен для выбранного типа устройства.",
            "installation_plan_changed":"Устройство или требования пакета изменились. Повтори проверку установки.",
            "usb_failed":"Не удалось выполнить операцию с iPhone. Проверь кабель, разблокировку и доверие этому Mac."
        ]
        var extra:[String:String] = ["network_timeout":"Apple не ответила вовремя. Сведения о покупке не изменились. Повтори проверку позже.","network_unavailable":"Не удалось связаться с Apple. Проверь подключение к интернету.","apple_rate_limited":"Apple временно ограничила частоту запросов. Подожди несколько минут.","apple_service_unavailable":"Сервис Apple временно недоступен. Повтори проверку позже.","app_temporarily_unavailable":"Apple сейчас не выдает сведения по этому App ID. Наличие установленной копии не отменяется этим ответом.","apple_access_denied":"Apple отклонила запрос этого приложения. Это не доказывает отсутствие прежней покупки.","apple_verification_failed":"Apple не приняла проверку устройства для этого запроса. Повтори проверку позже.","apple_request_failed":"Не удалось получить корректный ответ Apple. Причина не подтверждена; прежняя покупка не считается отсутствующей."]
        if case .key("Вход в App Store") = lastOperation {
            extra["apple_request_failed"]="Apple вернула ответ, который клиент не смог обработать. Пароль не подтвержден как неверный; сохранена безопасная диагностика входа."
            extra["network_timeout"]="Не удалось дождаться ответа Apple при входе. Повтори позже."
            extra["apple_access_denied"]="Сервис Apple отклонил запрос входа. Это не подтверждает ошибку пароля."
            extra["app_temporarily_unavailable"]="Адрес службы входа Apple сейчас недоступен. Повтори позже."
        }
        checkDiagnostic = (error as? BridgeError)?.diagnostic ?? ""
        message = .sequence((lastOperation.isEmpty ? [] : [lastOperation, .literal(": ")]) + [.key(extra[code] ?? texts[code] ?? "Операция не завершена."), .literal(" [\(code)]")])
    }
    func startup() async {
        if preview { await media.loadCachedMetadata(); return }
        if catalogStarted { await refreshIfDue(); return }
        catalogStarted = true
        defer { if Task.isCancelled { catalogStarted = false } }
        await media.loadCachedMetadata()
        await refresh(starting: true)
        catalogReady = true
        guard !Task.isCancelled else { return }
        await media.seedBundledIcons()
        guard !Task.isCancelled else { return }
        let publicApps = apps.filter { !CatalogChanges.feeds.isDisjoint(with: $0.sources) }
        await media.warm(publicApps, all: true, priority: recentIDs)
        guard !Task.isCancelled else { return }
        await media.backupNow()
    }
    func loadBundledPreview() {
        guard let url=Bundle.main.resourceURL?.appendingPathComponent("Demo/catalog.json"),
              let data=try? Data(contentsOf:url),
              let json=try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let entries=json["apps"] as? [[String:Any]] else { apps=[];return }
        apps=entries.compactMap{ entry in
            guard let id=entry["id"] as? NSNumber,let name=entry["name"] as? String else{return nil}
            return CatalogApp(id:id.int64Value,name:name,aliases:[],sources:["demo"],category:entry["category"] as? String ?? "")
        }
        media.setCatalog(apps)
        message="Демонстрация: вымышленные данные, операции отключены"
    }

    func loadStartupCatalog() async {
        if preview { loadBundledPreview(); return }

        guard apps.isEmpty, let seed = Bundle.main.resourceURL?.appendingPathComponent("Catalog") else { return }
        let cache = preview ? nil : StartupCatalog.cacheDirectory
        let local = await Task.detached(priority: .userInitiated) { StartupCatalog.load(seed: seed, cache: cache) }.value
        guard !Task.isCancelled, apps.isEmpty, !local.apps.isEmpty else { return }
        if !preview { changes = CatalogChanges.saved(in: .standard) }
        await applyCatalog(local, initial: true)
        if preview {
            message = "Предпросмотр интерфейса · данные каталога из сборки"
        }
    }

}

final class InputFields: ObservableObject {
    @Published var email = ""
    @Published var password = ""
    @Published var code = ""
    @Published var manualID = ""
    @Published var showSignIn = false
    @Published var showCache = false
    @Published var accountMode:AccountMode = .guest
    @Published var saveAccountName=false
    @Published var savePassword=false
    @Published var savedAccountID:UUID?
    @Published var vaultBusy=false
    @Published var vaultMessage:UIMessage=""
}

