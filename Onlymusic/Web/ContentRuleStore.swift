import Foundation
import WebKit

/// Compiles and caches the bundled ad-blocking content rule list (docs/ARCHITECTURE.md §6).
/// Compilation is asynchronous and its completion may run on any queue: callers must hop
/// to the main actor before touching the web view configuration.
enum ContentRuleStore {
    /// Bump the suffix whenever `adblock-rules.json` changes: the store returns the
    /// previously compiled list for an identifier that already exists.
    static let identifier = "onlymusic-adblock-rules-v1"
    static let resourceName = "adblock-rules"

    /// Loads (or compiles and caches) the rule list. The completion receives the list —
    /// `nil` if the resource is missing or compilation failed — and the number of rules
    /// in the bundled rule file.
    static func load(completion: @escaping (WKContentRuleList?, Int) -> Void) {
        let bundled = encodedRules()

        guard let store = WKContentRuleListStore.default() else {
            NSLog("[Onlymusic] content rule store unavailable")
            completion(nil, bundled.count)
            return
        }

        store.lookUpContentRuleList(forIdentifier: identifier) { cached, _ in
            if let cached {
                completion(cached, bundled.count)
                return
            }
            guard let encoded = bundled.encoded else {
                NSLog("[Onlymusic] content rules resource missing: \(resourceName).json")
                completion(nil, 0)
                return
            }
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: encoded) { list, error in
                if let error {
                    NSLog("[Onlymusic] content rule compile failed: \(error.localizedDescription)")
                }
                completion(list, bundled.count)
            }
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
