import Foundation

@MainActor
final class AddonStore: ObservableObject {
    struct InstalledAddon: Identifiable {
        var id: String { manifest.id }
        let baseURL: URL
        let manifest: AddonManifest
    }

    struct FeaturedAddon: Identifiable {
        let id: String
        let name: String
        let summary: String
        let category: String
        let manifestURL: String
    }

    static let featured: [FeaturedAddon] = [
        .init(id: "cinemeta", name: "Cinemeta", summary: "Movie and series catalogs, metadata and ratings", category: "Catalogs", manifestURL: "https://v3-cinemeta.strem.io/manifest.json"),
        .init(id: "opensubtitles", name: "OpenSubtitles v3", summary: "Subtitles in multiple languages", category: "Subtitles", manifestURL: "https://opensubtitles-v3.strem.io/manifest.json"),
        .init(id: "watchhub", name: "WatchHub", summary: "Find official streaming availability", category: "Discovery", manifestURL: "https://watchhub.strem.io/manifest.json"),
        .init(id: "torrentio", name: "Torrentio", summary: "Community source index with direct and torrent sources.", category: "Community", manifestURL: "https://torrentio.strem.fun/manifest.json")
    ]

    /// The public add-on lists the store shows, asked in order (the first to list an
    /// add-on wins): Stremio's own collection, then the community's list.
    static let catalogueURLs = [
        "https://api.strem.io/addonscollection.json",
        "https://stremio-addons.net/api/addon_catalog/all/stremio-addons.net.json"
    ]

    @Published private(set) var catalogue: [AddonListEntry] = []
    @Published private(set) var catalogueLoading = false
    @Published private(set) var catalogueError: String?
    @Published private(set) var catalogueDate: Date?
    @Published var notice: String?
    @Published private(set) var addons: [InstalledAddon] = []
    @Published var errorMessage: String?
    @Published var installingURL: String?
    private let client = AddonClient()
    private let storageKey = "playbox.addons.urls"

    init() {
        loadCachedCatalogue()
        Task {
            let urls = UserDefaults.standard.stringArray(forKey: storageKey) ?? []
            if urls.isEmpty {
                await install(Self.featured[0].manifestURL)
            } else {
                for url in urls { await install(url) }
            }
        }
    }

    func isInstalled(_ featured: FeaturedAddon) -> Bool {
        isInstalled(url: featured.manifestURL)
    }

    func isInstalled(url: String) -> Bool {
        let base = baseURLString(url)
        return addons.contains { $0.baseURL.absoluteString == base }
    }

    func isInstalling(url: String) -> Bool {
        installingURL == baseURLString(url)
    }

    func uninstall(url: String) {
        let base = baseURLString(url)
        addons.removeAll { $0.baseURL.absoluteString == base }
        persist()
    }

    /// The page where an add-on that needs settings is set up (its own website).
    func configureURL(for entry: AddonListEntry) -> URL? {
        URL(string: baseURLString(entry.transportUrl) + "/configure")
    }

    // MARK: - Store catalogue

    /// Reads the public add-on lists again (at most once a day unless forced).
    func refreshCatalogue(force: Bool = false) async {
        if catalogueLoading { return }
        if !force, let date = catalogueDate, Date().timeIntervalSince(date) < 24 * 3600, !catalogue.isEmpty {
            return
        }
        catalogueLoading = true
        defer { catalogueLoading = false }

        var lists: [[AddonListEntry]] = Array(repeating: [], count: Self.catalogueURLs.count)
        var failures: [String] = []
        await withTaskGroup(of: (Int, [AddonListEntry]?, String).self) { group in
            for (index, raw) in Self.catalogueURLs.enumerated() {
                group.addTask {
                    guard let url = URL(string: raw) else { return (index, nil, raw) }
                    let list = try? await AddonClient().addonList(url: url)
                    return (index, list, url.host ?? raw)
                }
            }
            for await (index, list, host) in group {
                if let list { lists[index] = list } else { failures.append(host) }
            }
        }

        let merged = Self.merge(lists)
        if merged.isEmpty {
            catalogueError = failures.isEmpty
                ? "The add-on lists were empty."
                : "Couldn't reach \(failures.joined(separator: " and ")). Check the connection and try again."
            return
        }
        catalogue = merged
        catalogueDate = Date()
        catalogueError = failures.isEmpty ? nil : "Some add-ons may be missing: \(failures.joined(separator: ", ")) didn't answer."
        saveCachedCatalogue()
    }

    /// Keeps each add-on once (by address), drops adult ones, ones with nothing Playbox can
    /// use and ones without a web address; sources first (what makes things play), then by name.
    static func merge(_ lists: [[AddonListEntry]]) -> [AddonListEntry] {
        var seen = Set<String>()
        var out: [AddonListEntry] = []
        for list in lists {
            for entry in list {
                var raw = entry.transportUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.lowercased().hasPrefix("stremio://") { raw = "https://" + raw.dropFirst("stremio://".count) }
                if raw.hasSuffix("/manifest.json") { raw.removeLast("/manifest.json".count) }
                while raw.hasSuffix("/") { raw.removeLast() }
                guard let url = URL(string: raw),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                      entry.manifest.behaviorHints?.adult != true,
                      !entry.manifest.name.isEmpty,
                      !entry.manifest.kinds.isEmpty,
                      seen.insert(raw.lowercased()).inserted else { continue }
                out.append(AddonListEntry(transportUrl: raw + "/manifest.json", manifest: entry.manifest))
            }
        }
        return out.enumerated().sorted { a, b in
            let sa = a.element.manifest.serves("stream"), sb = b.element.manifest.serves("stream")
            if sa != sb { return sa }
            let na = a.element.manifest.name.lowercased(), nb = b.element.manifest.name.lowercased()
            if na != nb { return na < nb }
            return a.offset < b.offset
        }.map(\.element)
    }

    private struct CachedCatalogue: Codable {
        let date: Date
        let entries: [AddonListEntry]
    }

    private var catalogueFile: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("addon-catalogue.json")
    }

    private func loadCachedCatalogue() {
        guard let file = catalogueFile,
              let data = try? Data(contentsOf: file),
              let cached = try? JSONDecoder().decode(CachedCatalogue.self, from: data) else { return }
        catalogue = cached.entries
        catalogueDate = cached.date
    }

    private func saveCachedCatalogue() {
        guard let file = catalogueFile, let date = catalogueDate else { return }
        let value = CachedCatalogue(date: date, entries: catalogue)
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(value) {
                try? data.write(to: file, options: .atomic)
            }
        }
    }

    func install(_ input: String) async {
        let normalized = baseURLString(input)
        guard let url = URL(string: normalized),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            errorMessage = AddonError.invalidURL.localizedDescription
            return
        }
        if addons.contains(where: { $0.baseURL == url }) { return }
        installingURL = normalized
        defer { installingURL = nil }
        do {
            let manifest = try await client.manifest(baseURL: url)
            addons.removeAll { $0.manifest.id == manifest.id }
            addons.append(.init(baseURL: url, manifest: manifest))
            errorMessage = nil
            notice = "\(manifest.name) installed"
            persist()
        } catch {
            errorMessage = "\(url.host ?? "Add-on"): \(error.localizedDescription)"
        }
    }

    func remove(at offsets: IndexSet) {
        addons.remove(atOffsets: offsets)
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(addons.map { $0.baseURL.absoluteString }, forKey: storageKey)
    }

    private func baseURLString(_ input: String) -> String {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Install buttons on add-on websites use stremio:// links: the same address over https.
        if value.lowercased().hasPrefix("stremio://") {
            value = "https://" + value.dropFirst("stremio://".count)
        }
        // playbox://install?url=<manifest> (sent by this app's own link handler).
        if value.lowercased().hasPrefix("playbox://"),
           let components = URLComponents(string: value),
           let target = components.queryItems?.first(where: { $0.name == "url" })?.value {
            return baseURLString(target)
        }
        if value.hasSuffix("/manifest.json") { value.removeLast("/manifest.json".count) }
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
}
