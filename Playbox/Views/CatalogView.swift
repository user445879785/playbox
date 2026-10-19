import SwiftUI

private struct CatalogSection: Identifiable {
    let id: String
    let title: String
    let items: [MetaPreview]
}

struct CatalogView: View {
    @EnvironmentObject private var store: AddonStore
    @AppStorage("playbox.library.posterColumns") private var posterColumns = 4
    @AppStorage("playbox.library.posterSizingMode") private var posterSizingMode = "columns"
    @AppStorage("playbox.library.posterWidth") private var posterWidth = 135.0
    @State private var sections: [CatalogSection] = []
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var searchGeneration = 0
    @State private var isShowingSearch = false

    private struct SearchKey: Equatable {
        let text: String
        let generation: Int
    }

    private let cinemeta = URL(string: "https://v3-cinemeta.strem.io")!

    var body: some View {
        GeometryReader { proxy in
            let layout = PosterLayout(
                availableWidth: proxy.size.width,
                columns: posterColumns,
                sizingMode: posterSizingMode,
                preferredWidth: posterWidth
            )
            catalogContent(layout: layout)
        }
        .overlay { if loading && sections.isEmpty { ProgressView() } }
        .navigationTitle("Playbox")
        .searchable(text: $searchText, prompt: "Movies and series")
        .autocorrectionDisabled()
        .onSubmit(of: .search) { searchGeneration += 1 }
        // Restarting the task cancels the previous, now stale, search.
        .task(id: SearchKey(text: searchText, generation: searchGeneration)) {
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if query.isEmpty {
                if isShowingSearch { await load() }
                return
            }
            guard query.count >= 2 else { return }
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            await search(query)
        }
        .navigationDestination(for: MetaPreview.self) { DetailView(item: $0) }
        .task { await load() }
    }

    private func catalogContent(layout: PosterLayout) -> some View {
        Group {
            if sections.isEmpty && !loading {
                ContentUnavailableView(
                    errorMessage == nil ? "No Titles Found" : "Couldn't Load Discover",
                    systemImage: "film.stack",
                    description: Text(errorMessage ?? "Pull down to refresh.")
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 28) {
                        if searchText.isEmpty, let hero = sections.first?.items.first {
                            NavigationLink(value: hero) {
                                ZStack(alignment: .bottomLeading) {
                                    AsyncImage(url: hero.poster.flatMap(URL.init(string:))) { image in
                                        image.resizable().scaledToFill()
                                    } placeholder: { Rectangle().fill(.gray.opacity(0.2)) }
                                    .frame(height: 330).clipped()

                                    LinearGradient(
                                        colors: [.clear, .black.opacity(0.9)],
                                        startPoint: .center, endPoint: .bottom
                                    )
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(hero.name).font(.largeTitle.bold()).foregroundStyle(.white)
                                        HStack {
                                            if let rating = hero.imdbRating {
                                                Label(rating, systemImage: "star.fill")
                                            }
                                            Text(hero.type.capitalized)
                                        }
                                        .font(.subheadline).foregroundStyle(.white.opacity(0.9))
                                        Label("View details", systemImage: "play.circle.fill")
                                            .font(.headline).foregroundStyle(.white)
                                    }.padding(20)
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 18))
                                .padding(.horizontal, layout.horizontalPadding)
                            }
                            .buttonStyle(.plain)
                        }

                        ForEach(sections) { section in
                            VStack(alignment: .leading, spacing: 12) {
                                Text(section.title).font(.title2.bold()).padding(.horizontal, layout.horizontalPadding)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: layout.spacing) {
                                        ForEach(section.items) { item in
                                            NavigationLink(value: item) {
                                                VStack(alignment: .leading, spacing: 6) {
                                                    ZStack(alignment: .topTrailing) {
                                                        AsyncImage(url: item.poster.flatMap(URL.init(string:))) { image in
                                                            image.resizable().scaledToFill()
                                                        } placeholder: {
                                                            Rectangle().fill(.gray.opacity(0.2))
                                                                .overlay { Image(systemName: "film").foregroundStyle(.secondary) }
                                                        }
                                                        .frame(width: layout.width, height: layout.height).clipped()
                                                        .clipShape(RoundedRectangle(cornerRadius: layout.compact ? 4 : 11))
                                                        if !layout.compact, let rating = item.imdbRating {
                                                            Text("★ \(rating)")
                                                                .font(.caption2.bold()).padding(5)
                                                                .background(.black.opacity(0.75), in: Capsule())
                                                                .foregroundStyle(.white).padding(6)
                                                        }
                                                    }
                                                    if layout.showsTitle {
                                                        Text(item.name)
                                                            .font(layout.compact ? .system(size: 9.5, weight: .semibold) : .caption.weight(.semibold))
                                                            .lineLimit(1)
                                                    }
                                                    if !layout.compact {
                                                        Text(item.type.capitalized).font(.caption2).foregroundStyle(.secondary)
                                                    }
                                                }
                                                .frame(width: layout.width, alignment: .leading)
                                            }
                                            .buttonStyle(.plain)
                                            .foregroundStyle(.primary)
                                            .accessibilityLabel(item.name)
                                        }
                                    }.padding(.horizontal, layout.horizontalPadding)
                                }
                            }
                        }
                    }.padding(.vertical)
                }.refreshable { await load() }
            }
        }
    }

    /// Searches Cinemeta plus every installed add-on catalog that declares
    /// search support, then merges, de-duplicates and ranks the results.
    private func search(_ query: String) async {
        var sources: [(URL, String, String)] = [
            (cinemeta, "movie", "top"),
            (cinemeta, "series", "top")
        ]
        for addon in store.addons where addon.manifest.id != "com.linvo.cinemeta" {
            for catalog in addon.manifest.catalogs ?? [] where catalog.supportsSearch {
                sources.append((addon.baseURL, catalog.type, catalog.id))
            }
        }

        loading = true
        defer { loading = false }
        var batches: [(Int, [MetaPreview])] = []
        await withTaskGroup(of: (Int, [MetaPreview]).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    let items = try? await AddonClient().search(
                        baseURL: source.0, type: source.1, catalogID: source.2, query: query
                    )
                    return (index, items ?? [])
                }
            }
            for await batch in group { batches.append(batch) }
        }
        guard !Task.isCancelled else { return }

        var seen = Set<String>()
        var ranked: [(score: Int, order: Int, item: MetaPreview)] = []
        for (sourceIndex, items) in batches.sorted(by: { $0.0 < $1.0 }) {
            for (position, item) in items.enumerated() where seen.insert(item.type + ":" + item.id).inserted {
                ranked.append((Self.relevance(of: item.name, to: query), sourceIndex * 1000 + position, item))
            }
        }
        let ordered = ranked
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
            .map(\.item)

        let movies = ordered.filter { $0.type == "movie" }
        let series = ordered.filter { $0.type == "series" }
        let other = ordered.filter { $0.type != "movie" && $0.type != "series" }
        var results: [CatalogSection] = []
        if !movies.isEmpty { results.append(CatalogSection(id: "search-movie", title: "Movies", items: movies)) }
        if !series.isEmpty { results.append(CatalogSection(id: "search-series", title: "Series", items: series)) }
        if !other.isEmpty { results.append(CatalogSection(id: "search-other", title: "More Results", items: other)) }
        sections = results
        isShowingSearch = true
        errorMessage = results.isEmpty ? "No matching titles were found for \u{201C}\(query)\u{201D}." : nil
    }

    /// Exact title > prefix > whole-word > substring > all query words present.
    private static func relevance(of title: String, to query: String) -> Int {
        let normalize: (String) -> String = {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }
        let name = normalize(title)
        let needle = normalize(query)
        guard !needle.isEmpty else { return 0 }
        if name == needle { return 100 }
        if name.hasPrefix(needle + " ") || name.hasPrefix(needle) { return 80 }
        if (" " + name + " ").contains(" " + needle + " ") { return 60 }
        if name.contains(needle) { return 40 }
        let words = needle.split(separator: " ")
        let matched = words.filter { name.contains($0) }.count
        return matched == words.count ? 30 : matched * 10 / max(words.count, 1)
    }

    private func load() async {
        isShowingSearch = false
        loading = true
        defer { loading = false }
        var sources: [(String, URL, String, String)] = [
            ("Popular Movies", cinemeta, "movie", "top"),
            ("Popular Series", cinemeta, "series", "top"),
            ("Top Rated Movies", cinemeta, "movie", "imdbRating"),
            ("Top Rated Series", cinemeta, "series", "imdbRating")
        ]
        for addon in store.addons where addon.manifest.id != "com.linvo.cinemeta" {
            for catalog in addon.manifest.catalogs ?? [] {
                sources.append((catalog.name ?? addon.manifest.name, addon.baseURL, catalog.type, catalog.id))
            }
        }
        var results: [CatalogSection] = []
        await withTaskGroup(of: (Int, [MetaPreview]?).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    let items = try? await AddonClient().catalog(baseURL: source.1, type: source.2, id: source.3)
                    return (index, items)
                }
            }
            for await (index, items) in group where items?.isEmpty == false {
                results.append(CatalogSection(id: String(index), title: sources[index].0, items: items!))
            }
        }
        sections = results.sorted { (Int($0.id) ?? 0) < (Int($1.id) ?? 0) }
        errorMessage = sections.isEmpty ? "No catalog data was returned. Check your connection." : nil
    }
}
