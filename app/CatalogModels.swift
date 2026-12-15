import Foundation

struct CatalogApp: Decodable, Identifiable, Hashable {
    let id: Int64
    let name: String
    let aliases: [String]
    let sources: [String]
    let category: String
    var icon: String? = nil
    var communityIconID: Int64? {
        guard sources.contains("back-to-iphone"), let icon, icon.hasPrefix("icons/"), icon.hasSuffix(".png"),
              let id = Int64(icon.dropFirst(6).dropLast(4)), (1...99_999_999_999).contains(id),
              icon == "icons/\(id).png" else { return nil }
        return id
    }
    var searchable: String { ([name, String(id)] + aliases).joined(separator: " ").lowercased().replacingOccurrences(of: "online", with: "онлайн") }
}
struct CatalogStatus: Decodable {
    let source: String
    let status: String
    let count: Int
    var checked: Bool { ["updated", "unchanged", "updated_cache_write_failed"].contains(status) }
    var persisted: Bool { status != "updated_cache_write_failed" }
    var title: String {
        switch source {
        case "ipa-downloader": return "IPA Downloader"
        case "back-to-iphone": return "Back to iPhone"
        case "restoreipa-supplement": return "RestoreIPA"
        default: return source
        }
    }
}
struct CatalogPayload: Decodable { let apps: [CatalogApp]; let status: [CatalogStatus] }
struct Device: Decodable, Identifiable, Hashable {
    let udid: String; let name: String; let ios: String; let model: String; let paired: Bool
    var build:String? = nil
    var id: String { udid }
}
struct DeviceApp: Decodable, Identifiable, Hashable {
    let bundle: String; let name: String; let version: String; let app_id: Int64?
    var minimum_ios:String? = nil
    var file_sharing:Bool? = nil
    var id: String { bundle }
}
struct BridgeError: Error { let code: String; var diagnostic: String? = nil }

struct PackageCompatibility: Codable,Equatable {
    let ios:String;let minimum_ios:String;let compatible:Bool;let version:String;let bundle:String
}

