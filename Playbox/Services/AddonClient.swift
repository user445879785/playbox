import Foundation

enum AddonError: LocalizedError {
    case invalidURL
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid add-on URL."
        case .invalidResponse: return "The add-on returned an invalid response."
        }
    }
}

struct AddonClient {
    private let decoder = JSONDecoder()

    func manifest(baseURL: URL) async throws -> AddonManifest {
        try await get(baseURL.appendingPathComponent("manifest.json"))
    }

    func catalog(baseURL: URL, type: String, id: String) async throws -> [MetaPreview] {
        let value: CatalogResponse = try await get(
            baseURL.appendingPathComponent("catalog")
                .appendingPathComponent(type)
                .appendingPathComponent(id + ".json")
        )
        return value.metas
    }

    func search(baseURL: URL, type: String, catalogID: String = "top", query: String) async throws -> [MetaPreview] {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#&=+")
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(
                  string: "catalog/\(type)/\(catalogID)/search=\(encoded).json",
                  relativeTo: baseURL.hasDirectoryPath ? baseURL : baseURL.appendingPathComponent("")
              )?.absoluteURL
        else { throw AddonError.invalidURL }
        let value: CatalogResponse = try await get(url)
        return value.metas
    }

    func meta(baseURL: URL, type: String, id: String) async throws -> MetaPreview {
        let value: MetaResponse = try await get(
            baseURL.appendingPathComponent("meta")
                .appendingPathComponent(type)
                .appendingPathComponent(id + ".json")
        )
        return value.meta
    }

    func subtitles(baseURL: URL, type: String, id: String) async throws -> [AddonSubtitle] {
        let value: SubtitleResponse = try await get(
            baseURL.appendingPathComponent("subtitles")
                .appendingPathComponent(type)
                .appendingPathComponent(id + ".json")
        )
        return value.subtitles
    }

    func streams(baseURL: URL, type: String, id: String) async throws -> [AddonStream] {
        let value: StreamResponse = try await get(
            baseURL.appendingPathComponent("stream")
                .appendingPathComponent(type)
                .appendingPathComponent(id + ".json")
        )
        return value.streams
    }

    /// Every add-on a public add-on list names: Stremio's collection (a JSON array of
    /// {transportUrl, manifest}) or the protocol's addon_catalog answer ({"addons": [...]}).
    /// Malformed entries are skipped.
    func addonList(url: URL) async throws -> [AddonListEntry] {
        let data = try await getData(url, timeout: 40)
        let decoder = JSONDecoder()
        if let list = try? decoder.decode([Lossy<AddonListEntry>].self, from: data) {
            return list.compactMap(\.value)
        }
        struct Wrapped: Decodable { let addons: [Lossy<AddonListEntry>] }
        return try decoder.decode(Wrapped.self, from: data).addons.compactMap(\.value)
    }

    private func get<T: Decodable>(_ url: URL) async throws -> T {
        try decoder.decode(T.self, from: try await getData(url))
    }

    private func getData(_ url: URL, timeout: TimeInterval = 25) async throws -> Data {
        // An add-on that never answers must not keep a page loading for a minute.
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              200..<300 ~= http.statusCode else { throw AddonError.invalidResponse }
        return data
    }
}

/// One entry of a public add-on list.
struct AddonListEntry: Codable, Identifiable, Hashable {
    let transportUrl: String
    let manifest: AddonManifest

    var id: String { transportUrl }

    static func == (a: AddonListEntry, b: AddonListEntry) -> Bool { a.transportUrl == b.transportUrl }
    func hash(into hasher: inout Hasher) { hasher.combine(transportUrl) }
}
