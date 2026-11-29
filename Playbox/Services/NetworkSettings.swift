import Foundation
import Network

/// DNS resolvers offered in Settings → Network.
enum DNSResolver: String, CaseIterable, Identifiable, Sendable {
    case system
    case cloudflare
    case google
    case quad9

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "System (router / carrier)"
        case .cloudflare: "Cloudflare 1.1.1.1"
        case .google: "Google 8.8.8.8"
        case .quad9: "Quad9 9.9.9.9"
        }
    }

    /// DNS-over-HTTPS endpoint. IP-literal URLs skip the bootstrap lookup of
    /// the resolver's own hostname, which would otherwise go through the same
    /// slow or broken router DNS this setting is meant to avoid. Each
    /// provider's certificate covers its IP address.
    var dohURL: URL? {
        switch self {
        case .system: nil
        case .cloudflare: URL(string: "https://1.1.1.1/dns-query")
        case .google: URL(string: "https://8.8.8.8/dns-query")
        case .quad9: URL(string: "https://9.9.9.9/dns-query")
        }
    }
}

/// App-wide network preferences, applied at launch and when changed.
enum NetworkSettings {
    static let resolverKey = "playbox.network.dnsResolver"
    static let disabledTrackersKey = "playbox.network.disabledTrackers"
    static let knownTrackersKey = "playbox.network.knownTrackers"

    static var resolver: DNSResolver {
        DNSResolver(rawValue: UserDefaults.standard.string(forKey: resolverKey) ?? "") ?? .system
    }

    static func applyAtLaunch() {
        apply(resolver)
    }

    /// Routes the app's name lookups through DNS-over-HTTPS.
    ///
    /// This is Apple's app-wide encrypted DNS (iOS 14+), not a VPN: a VPN like
    /// the WARP app needs the NetworkExtension entitlement, which a sideloaded
    /// IPA does not get. The default privacy context covers URLSession and
    /// Network.framework connections made by this app (add-ons, catalogs,
    /// subtitles, artwork, direct streams, downloads). It applies to new
    /// lookups right away.
    ///
    /// Limitation: libtorrent resolves tracker hostnames itself with
    /// getaddrinfo, which this setting does not cover. Peers are reached by IP
    /// address and DHT needs no DNS, so only the initial tracker lookups still
    /// use the system resolver.
    static func apply(_ resolver: DNSResolver) {
        let context = NWParameters.PrivacyContext.default
        if let url = resolver.dohURL {
            context.requireEncryptedNameResolution(true, fallbackResolver: .https(url))
        } else {
            context.requireEncryptedNameResolution(false, fallbackResolver: nil)
        }
    }

    static func select(_ resolver: DNSResolver) {
        UserDefaults.standard.set(resolver.rawValue, forKey: resolverKey)
        apply(resolver)
    }

    // MARK: Trackers

    static var disabledTrackers: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: disabledTrackersKey) ?? [])
    }

    static func setTracker(_ tracker: String, enabled: Bool) {
        var disabled = disabledTrackers
        let key = normalizedTracker(tracker)
        if enabled { disabled.remove(key) } else { disabled.insert(key) }
        UserDefaults.standard.set(disabled.sorted(), forKey: disabledTrackersKey)
    }

    /// Trackers seen in recent magnets plus the app's built-in fallbacks.
    static var knownTrackers: [String] {
        let saved = UserDefaults.standard.stringArray(forKey: knownTrackersKey) ?? []
        var seen = Set<String>()
        return (saved + AddonStream.fallbackTrackers).filter { seen.insert(normalizedTracker($0)).inserted }
    }

    /// Remembers trackers from a magnet so Settings can test and disable them.
    static func recordTrackers(in magnet: String) {
        let found = trackers(in: magnet)
        guard !found.isEmpty else { return }
        var seen = Set<String>()
        let merged = (found + (UserDefaults.standard.stringArray(forKey: knownTrackersKey) ?? []))
            .filter { seen.insert(normalizedTracker($0)).inserted }
        UserDefaults.standard.set(Array(merged.prefix(80)), forKey: knownTrackersKey)
    }

    /// Removes trackers the user turned off in Settings.
    static func filteringDisabledTrackers(from magnet: String) -> String {
        let disabled = disabledTrackers
        guard !disabled.isEmpty, var components = URLComponents(string: magnet) else { return magnet }
        components.queryItems = components.queryItems?.filter { item in
            guard item.name.lowercased() == "tr", let value = item.value else { return true }
            return !disabled.contains(normalizedTracker(value))
        }
        return components.string ?? magnet
    }

    static func trackers(in magnet: String) -> [String] {
        URLComponents(string: magnet)?.queryItems?
            .filter { $0.name.lowercased() == "tr" }
            .compactMap(\.value) ?? []
    }

    static func normalizedTracker(_ tracker: String) -> String {
        var value = tracker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
}
