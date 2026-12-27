import Foundation
import WebKit

/// Compiles and caches the bundled ad-blocking content rule list (docs/ARCHITECTURE.md §6).
enum ContentRuleStore {
    /// Bump the suffix whenever `adblock-rules.json` changes: the store returns the
    /// previously compiled list for an identifier that already exists.
    static let identifier = "onlymusic-adblock-rules-v1"
    static let resourceName = "adblock-rules"

    /// Loads (or compiles and caches) the rule list. `list` is `nil` if the resource is missing or
    /// compilation failed; `ruleCount` is the number of rules in the bundled file.
    static func load() async -> (list: WKContentRuleList?, ruleCount: Int) {
        let bundled = encodedRules()
        guard let store = WKContentRuleListStore.default() else {
            NSLog("[Onlymusic] content rule store unavailable")
            return (nil, bundled.count)
        }
        // Throws if there is no compiled list yet.
        if let cached = try? await store.contentRuleList(forIdentifier: identifier) {
            return (cached, bundled.count)
        }
        guard let encoded = bundled.encoded else {
            NSLog("[Onlymusic] content rules resource missing: \(resourceName).json")
            return (nil, 0)
        }
        do {
            let list = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: encoded)
            return (list, bundled.count)
        } catch {
            NSLog("[Onlymusic] content rule compile failed: \(error.localizedDescription)")
            return (nil, bundled.count)
        }
    }

    /// Returns the bundled rule JSON and how many rules it contains.
    private static func encodedRules() -> (encoded: String?, count: Int) {
        guard let url = Bundle.main.url(forResource: resourceName, withExtension: "json"),
              let encoded = try? String(contentsOf: url, encoding: .utf8) else {
            return (nil, 0)
        }
        let object = try? JSONSerialization.jsonObject(with: Data(encoded.utf8))
        let count = (object as? [[String: Any]])?.count ?? 0
        return (encoded, count)
    }
}
