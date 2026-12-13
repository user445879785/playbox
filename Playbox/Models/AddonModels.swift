import Foundation

struct AddonManifest: Codable, Identifiable {
    let id: String
    let version: String?
    let name: String
    let description: String?
    // The add-on protocol permits resources as strings or descriptor objects.
    let resources: [AddonResource]?
    let types: [String]?
    let catalogs: [AddonCatalog]?
    let idPrefixes: [String]?
    let logo: String?
    let behaviorHints: AddonBehaviorHints?

    enum CodingKeys: String, CodingKey {
        case id, version, name, description, resources, types, catalogs, idPrefixes, logo, behaviorHints
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexString(.id) ?? ""
        version = c.flexString(.version)
        name = c.flexString(.name) ?? id
        description = c.flexString(.description)
        resources = (try? c.decodeIfPresent([Lossy<AddonResource>].self, forKey: .resources))?.compactMap(\.value)
        types = (try? c.decodeIfPresent([Lossy<String>].self, forKey: .types))?.compactMap(\.value)
        catalogs = (try? c.decodeIfPresent([Lossy<AddonCatalog>].self, forKey: .catalogs))?.compactMap(\.value)
        idPrefixes = (try? c.decodeIfPresent([Lossy<String>].self, forKey: .idPrefixes))?.compactMap(\.value)
        logo = c.flexString(.logo)
        behaviorHints = try? c.decodeIfPresent(AddonBehaviorHints.self, forKey: .behaviorHints)
        if id.isEmpty {
            throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "missing id")
        }
    }

    /// The add-on answers `resource` requests for this type and id (both optional).
    /// Follows the protocol: a bare resource name uses the manifest's types and idPrefixes,
    /// a descriptor its own.
    func serves(_ resource: String, type: String? = nil, id: String? = nil) -> Bool {
        for entry in resources ?? [] {
            let name: String
            let entryTypes: [String]?
            let prefixes: [String]?
            switch entry {
            case .name(let value):
                name = value
                entryTypes = types
                prefixes = idPrefixes
            case .descriptor(let value):
                name = value.name
                entryTypes = value.types ?? types
                prefixes = value.idPrefixes ?? idPrefixes
            }
            guard name == resource else { continue }
            if let type, let entryTypes, !entryTypes.isEmpty, !entryTypes.contains(type) { continue }
            if let id, let prefixes, !prefixes.isEmpty, !prefixes.contains(where: { id.hasPrefix($0) }) { continue }
            return true
        }
        return false
    }

    func servesMeta(type: String, id: String) -> Bool { serves("meta", type: type, id: id) }

    /// What the add-on brings to Playbox, in words; empty = nothing Playbox can use.
    var kinds: [String] {
        var list: [String] = []
        if serves("stream") { list.append("Sources") }
        if !(catalogs ?? []).isEmpty { list.append("Catalogs") }
        else if serves("meta") { list.append("Details") }
        if serves("subtitles") { list.append("Subtitles") }
        return list
    }
}

struct AddonBehaviorHints: Codable, Hashable {
    let adult: Bool?
    let p2p: Bool?
    let configurable: Bool?
    let configurationRequired: Bool?
}

enum AddonResource: Codable, Hashable {
    case name(String)
    case descriptor(AddonResourceDescriptor)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let name = try? container.decode(String.self) {
            self = .name(name)
        } else {
            self = .descriptor(try container.decode(AddonResourceDescriptor.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .name(let name): try container.encode(name)
        case .descriptor(let descriptor): try container.encode(descriptor)
        }
    }
}

struct AddonResourceDescriptor: Codable, Hashable {
    let name: String
    let types: [String]?
    let idPrefixes: [String]?
}

struct AddonCatalog: Codable, Hashable {
    let type: String
    let id: String
    let name: String?
    let extra: [AddonCatalogExtra]?
    // Legacy manifests list supported extras by name only.
    let extraSupported: [String]?

    var supportsSearch: Bool {
        extra?.contains { $0.name == "search" } == true || extraSupported?.contains("search") == true
    }
}

struct AddonCatalogExtra: Codable, Hashable {
    let name: String
    let isRequired: Bool?
}

struct MetaPreview: Codable, Identifiable, Hashable {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let description: String?
    let imdbRating: String?
    let releaseInfo: String?
    let genres: [String]?
    let runtime: String?
    let background: String?
    let videos: [MetaVideo]?
    /// The episode being played, when this is a series: resume positions are kept per
    /// episode, not per show. Never sent by add-ons and never encoded.
    var playbackID: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, type, name, poster, description, imdbRating, releaseInfo, genres, runtime, background, videos
        case year
    }

    init(id: String, type: String, name: String, poster: String?, description: String?,
         imdbRating: String?, releaseInfo: String?, genres: [String]?, runtime: String?,
         background: String?, videos: [MetaVideo]?, playbackID: String? = nil) {
        self.id = id
        self.type = type
        self.name = name
        self.poster = poster
        self.description = description
        self.imdbRating = imdbRating
        self.releaseInfo = releaseInfo
        self.genres = genres
        self.runtime = runtime
        self.background = background
        self.videos = videos
        self.playbackID = playbackID
    }

    // Add-ons are loose about types (numbers for ratings or years, a single genre string,
    // one malformed episode). Decoding must never fail for the whole title because of that,
    // or a series page shows no episodes at all.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexString(.id) ?? ""
        type = c.flexString(.type) ?? "movie"
        name = c.flexString(.name) ?? id
        poster = c.flexString(.poster)
        description = c.flexString(.description)
        imdbRating = c.flexString(.imdbRating)
        releaseInfo = c.flexString(.releaseInfo) ?? c.flexString(.year)
        if let list = try? c.decodeIfPresent([String].self, forKey: .genres) {
            genres = list
        } else {
            genres = c.flexString(.genres).map { [$0] }
        }
        runtime = c.flexString(.runtime)
        background = c.flexString(.background)
        if let lossy = try? c.decodeIfPresent([Lossy<MetaVideo>].self, forKey: .videos) {
            videos = lossy.compactMap(\.value).filter { !$0.id.isEmpty }
        } else {
            videos = nil
        }
        if id.isEmpty {
            throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "missing id")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(type, forKey: .type)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(imdbRating, forKey: .imdbRating)
        try c.encodeIfPresent(releaseInfo, forKey: .releaseInfo)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(runtime, forKey: .runtime)
        try c.encodeIfPresent(background, forKey: .background)
        try c.encodeIfPresent(videos, forKey: .videos)
    }

    /// A title whose page lists episodes: a series, or any other kind an add-on sends with
    /// videos (anime, channels). Films list their sources directly.
    var hasEpisodes: Bool {
        type == "series" || (type != "movie" && !(videos ?? []).isEmpty)
    }
}

struct MetaVideo: Codable, Identifiable, Hashable {
    let id: String
    let title: String?
    let season: Int?
    let episode: Int?
    let released: String?
    let overview: String?
    let thumbnail: String?
    let runtime: String?

    enum CodingKeys: String, CodingKey {
        case id, title, season, episode, released, overview, thumbnail, runtime
        case name, number, description, firstAired
    }

    // Cinemeta sends the episode title as "name" and its number as "number" (newer entries
    // also "episode"); other add-ons send numbers as strings. All of these are accepted.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexString(.id) ?? ""
        title = c.flexString(.title) ?? c.flexString(.name)
        season = c.flexInt(.season)
        episode = c.flexInt(.episode) ?? c.flexInt(.number)
        released = c.flexString(.released) ?? c.flexString(.firstAired)
        overview = c.flexString(.overview) ?? c.flexString(.description)
        thumbnail = c.flexString(.thumbnail)
        runtime = c.flexString(.runtime)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(season, forKey: .season)
        try c.encodeIfPresent(episode, forKey: .episode)
        try c.encodeIfPresent(released, forKey: .released)
        try c.encodeIfPresent(overview, forKey: .overview)
        try c.encodeIfPresent(thumbnail, forKey: .thumbnail)
        try c.encodeIfPresent(runtime, forKey: .runtime)
    }
}

/// Decodes one element of a list, or nil if that element is malformed, so one bad entry
/// doesn't throw away the whole list.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

extension KeyedDecodingContainer {
    /// A string, or a number/bool written as text; nil when absent, null or anything else.
    func flexString(_ key: Key) -> String? {
        if let v = try? decodeIfPresent(String.self, forKey: key) { return v }
        if let v = try? decodeIfPresent(Int.self, forKey: key) { return String(v) }
        if let v = try? decodeIfPresent(Double.self, forKey: key) {
            return v.rounded() == v && abs(v) < 1e15 ? String(Int(v)) : String(v)
        }
        if let v = try? decodeIfPresent(Bool.self, forKey: key) { return String(v) }
        return nil
    }

    /// An integer, also from "3" or 3.0; nil otherwise.
    func flexInt(_ key: Key) -> Int? {
        if let v = try? decodeIfPresent(Int.self, forKey: key) { return v }
        if let v = try? decodeIfPresent(Double.self, forKey: key), v.isFinite { return Int(v) }
        if let v = try? decodeIfPresent(String.self, forKey: key) {
            return Int(v.trimmingCharacters(in: .whitespaces))
        }
        return nil
    }
}

struct MetaResponse: Codable { let meta: MetaPreview }
struct CatalogResponse: Decodable {
    let metas: [MetaPreview]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        metas = (try c.decode([Lossy<MetaPreview>].self, forKey: .metas)).compactMap(\.value)
    }
    enum CodingKeys: String, CodingKey { case metas }
}
struct StreamResponse: Decodable {
    let streams: [AddonStream]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        streams = (try c.decode([Lossy<AddonStream>].self, forKey: .streams)).compactMap(\.value)
    }
    enum CodingKeys: String, CodingKey { case streams }
}

struct SubtitleResponse: Decodable {
    let subtitles: [AddonSubtitle]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subtitles = (try c.decode([Lossy<AddonSubtitle>].self, forKey: .subtitles)).compactMap(\.value)
    }
    enum CodingKeys: String, CodingKey { case subtitles }
}

struct AddonSubtitle: Codable, Identifiable, Hashable {
    let id: String?
    let url: String
    let lang: String?

    var stableID: String { id ?? url }
}

struct AddonStream: Codable, Identifiable, Hashable {
    let name: String?
    let title: String?
    /// Newer add-ons put the source's details here instead of in title.
    let description: String?
    let url: String?
    let infoHash: String?
    let fileIdx: Int?
    let sources: [String]?

    /// The source's details: title, or description for newer add-ons.
    var details: String? { title ?? description }

    var id: String {
        [name, details, url, infoHash, fileIdx.map(String.init), sources?.joined(separator: ",")]
            .compactMap { $0 }.joined(separator: "|")
    }

    var playableURL: URL? {
        guard let raw = url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        let encoded = raw.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? raw
        guard let value = URL(string: encoded),
              ["http", "https"].contains(value.scheme?.lowercased() ?? "") else { return nil }
        return value
    }

    var playbackStatus: String {
        if playableURL != nil { return "Direct stream · Tap to play" }
        if isTorrent { return "Torrent source · Play or download" }
        return "Unsupported stream URL"
    }

    var isTorrent: Bool {
        infoHash != nil || url?.lowercased().hasPrefix("magnet:") == true
    }

    var torrentMagnetURI: String? {
        if let raw = url?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.lowercased().hasPrefix("magnet:") {
            return magnetURIByMergingTrackers(raw)
        }

        guard let infoHash = infoHash?.trimmingCharacters(in: .whitespacesAndNewlines),
              !infoHash.isEmpty else { return nil }

        var components = URLComponents()
        components.scheme = "magnet"

        var queryItems = [
            URLQueryItem(name: "xt", value: "urn:btih:\(infoHash)")
        ]

        if let displayName = details ?? name, !displayName.isEmpty {
            queryItems.append(URLQueryItem(name: "dn", value: displayName))
        }

        for tracker in torrentTrackers {
            queryItems.append(URLQueryItem(name: "tr", value: tracker))
        }

        components.queryItems = queryItems
        return components.string
    }

    private func magnetURIByMergingTrackers(_ raw: String) -> String {
        let sourceTrackers = torrentTrackers
        guard !sourceTrackers.isEmpty,
              var components = URLComponents(string: raw) else {
            return raw
        }

        var queryItems = components.queryItems ?? []
        var existingTrackers = Set(
            queryItems
                .filter { $0.name.lowercased() == "tr" }
                .compactMap(\.value)
                .map(normalizedTracker)
        )

        for tracker in sourceTrackers {
            if existingTrackers.insert(normalizedTracker(tracker)).inserted {
                queryItems.append(URLQueryItem(name: "tr", value: tracker))
            }
        }

        components.queryItems = queryItems
        return components.string ?? raw
    }

    var torrentTrackerCount: Int { torrentTrackers.count }

    private static let fallbackHTTPSSTrackers = [
        "https://tracker.pmman.tech:443/announce",
        "https://tracker.nekomi.cn:443/announce",
        "https://004430.xyz:443/announce",
        "https://tracker.7471.top:443/announce",
        "https://tr.nyacat.pw:443/announce",
        "https://open.ftorrent.com:443/announce",
        "https://tracker.foreverpirates.co:443/announce",
        "https://tracker.bug38.com:443/announce",
        "https://pybittrack.retiolus.net:443/announce",
        "https://t.213891.xyz:443/announce"
    ]

    private static let fallbackUDPTrackers = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://open.demonii.com:1337/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://tracker.qu.ax:6969/announce",
        "udp://tracker2.dler.org:80/announce",
        "udp://tracker.dler.org:6969/announce"
    ]

    private var torrentTrackers: [String] {
        let sourceTrackers = (sources ?? []).compactMap { source -> String? in
            let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.lowercased().hasPrefix("tracker:") else { return nil }

            let tracker = String(value.dropFirst("tracker:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = tracker.lowercased()

            guard lowered.hasPrefix("http://")
                    || lowered.hasPrefix("https://")
                    || lowered.hasPrefix("udp://") else { return nil }
            return tracker
        }

        // Prefer HTTPS on iOS. UDP/DHT may be blocked by the current network and
        // cleartext HTTP can be rejected by App Transport Security.
        let ordered = sourceTrackers.filter { $0.lowercased().hasPrefix("https://") }
            + Self.fallbackHTTPSSTrackers
            + sourceTrackers.filter { !$0.lowercased().hasPrefix("https://") }
            + Self.fallbackUDPTrackers

        var seen = Set<String>()
        return ordered.filter { seen.insert(normalizedTracker($0)).inserted }
    }

    private func normalizedTracker(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var sourceText: String { [name, details].compactMap { $0 }.joined(separator: " ") }

    var quality: String {
        let text = sourceText.lowercased()
        if text.contains("2160p") || text.contains("4k") { return "4K" }
        if text.contains("1080p") { return "1080p" }
        if text.contains("720p") { return "720p" }
        if text.contains("480p") { return "480p" }
        return "Auto"
    }

    var codec: String? {
        let text = sourceText.lowercased()
        if text.contains("av1") { return "AV1" }
        if text.contains("hevc") || text.contains("h265") || text.contains("x265") { return "HEVC" }
        if text.contains("h264") || text.contains("x264") { return "H.264" }
        return nil
    }

    var dynamicRange: String? {
        let text = sourceText.lowercased()
        if text.contains("dolby vision") || text.contains(" dv ") { return "Dolby Vision" }
        if text.contains("hdr10+") { return "HDR10+" }
        if text.contains("hdr") { return "HDR" }
        return nil
    }

    var fileSize: String? {
        let pattern = #"(?i)(\d+(?:\.\d+)?)\s*(GB|MB)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: sourceText, range: NSRange(sourceText.startIndex..., in: sourceText)),
              let valueRange = Range(match.range(at: 1), in: sourceText),
              let unitRange = Range(match.range(at: 2), in: sourceText) else { return nil }
        return "\(sourceText[valueRange]) \(sourceText[unitRange].uppercased())"
    }

    // Add-ons such as Torrentio include swarm counts in their title text.
    // A missing count stays unknown; it is never treated as a live peer count.
    private static let seederPatterns = [
        try! NSRegularExpression(pattern: #"(?:👤|👥|🌱)\s*([0-9][0-9,.]*\s*[kKmM]?)"#),
        try! NSRegularExpression(
            pattern: #"\b(?:seeders?|seeds?)\s*[:=]?\s*([0-9][0-9,.]*\s*[kKmM]?)\b"#,
            options: [.caseInsensitive]
        )
    ]

    var seederCount: Int? {
        for text in [details, name].compactMap({ $0 }) {
            let fullRange = NSRange(text.startIndex..., in: text)
            for pattern in Self.seederPatterns {
                guard let match = pattern.firstMatch(in: text, range: fullRange),
                      let range = Range(match.range(at: 1), in: text) else { continue }

                let value = String(text[range])
                    .replacingOccurrences(of: " ", with: "")
                    .lowercased()
                let multiplier: Double
                if value.hasSuffix("k") {
                    multiplier = 1_000
                } else if value.hasSuffix("m") {
                    multiplier = 1_000_000
                } else {
                    multiplier = 1
                }

                let digits = multiplier == 1 ? value : String(value.dropLast())
                let normalized = multiplier == 1
                    ? digits.replacingOccurrences(of: #"[,.]"#, with: "", options: .regularExpression)
                    : digits.replacingOccurrences(of: ",", with: "")
                if let number = Double(normalized), number.isFinite,
                   let count = Int(exactly: (number * multiplier).rounded()) {
                    return count
                }
            }
        }
        return nil
    }

    var sourceSummary: String {
        [quality, codec, dynamicRange, fileSize].compactMap { $0 }.joined(separator: " · ")
    }

    var qualityRank: Int {
        switch quality {
        case "4K": return 4
        case "1080p": return 3
        case "720p": return 2
        case "480p": return 1
        default: return 0
        }
    }
}
