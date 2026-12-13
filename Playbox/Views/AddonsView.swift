import SwiftUI
import UIKit

/// The add-on store: the featured add-ons, then every add-on Playbox can use from the public
/// add-on lists (Stremio's collection and the community list), with one tap to install.
/// Add-ons are web services that answer the add-on protocol: they add Discover rows, details,
/// sources and subtitles. Ones that need settings are set up on their own website, whose
/// Install button (a stremio:// link) opens Playbox and installs it.
struct AddonsView: View {
    @EnvironmentObject private var store: AddonStore
    @Environment(\.openURL) private var openURL
    @State private var addonURL = ""
    @State private var search = ""
    @State private var category: StoreCategory = .all
    @State private var limit = 40
    @State private var setupEntry: AddonListEntry?

    enum StoreCategory: String, CaseIterable, Identifiable {
        case all = "All"
        case sources = "Sources"
        case catalogs = "Catalogs"
        case subtitles = "Subtitles"
        var id: String { rawValue }

        func matches(_ manifest: AddonManifest) -> Bool {
            let kinds = manifest.kinds
            switch self {
            case .all: return true
            case .sources: return kinds.contains("Sources")
            case .catalogs: return kinds.contains("Catalogs") || kinds.contains("Details")
            case .subtitles: return kinds.contains("Subtitles")
            }
        }
    }

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var featured: [AddonStore.FeaturedAddon] {
        guard !query.isEmpty else { return AddonStore.featured }
        return AddonStore.featured.filter {
            $0.name.localizedCaseInsensitiveContains(query) ||
            $0.summary.localizedCaseInsensitiveContains(query) ||
            $0.category.localizedCaseInsensitiveContains(query)
        }
    }

    private var filtered: [AddonListEntry] {
        store.catalogue.filter { entry in
            let m = entry.manifest
            guard category.matches(m) else { return false }
            guard !query.isEmpty else { return true }
            return m.name.localizedCaseInsensitiveContains(query)
                || (m.description ?? "").localizedCaseInsensitiveContains(query)
                || (m.types ?? []).contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        List {
            Section {
                Picker("Show", selection: $category) {
                    ForEach(StoreCategory.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            if category == .all && !featured.isEmpty {
                Section("Featured") {
                    ForEach(featured) { addon in
                        HStack(alignment: .center, spacing: 12) {
                            Image(systemName: icon(for: addon.category))
                                .font(.title2)
                                .foregroundStyle(.tint)
                                .frame(width: 44, height: 44)
                                .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(addon.name).font(.headline)
                                Text(addon.summary)
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 4)
                            installButton(url: addon.manifestURL, needsSetup: false, entry: nil)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }

            catalogueSection

            Section {
                TextField("https://example.com/manifest.json", text: $addonURL)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                HStack {
                    Button("Paste Link") {
                        if let text = UIPasteboard.general.string {
                            addonURL = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    Button("Install") {
                        let value = addonURL
                        Task {
                            await store.install(value)
                            if store.errorMessage == nil { addonURL = "" }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(addonURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let error = store.errorMessage {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Install from Link")
            } footer: {
                Text("Paste an add-on's manifest link, or a stremio:// link from an add-on's website.")
            }

            Section("Installed (\(store.addons.count))") {
                if store.addons.isEmpty {
                    Text("No add-ons installed yet.").foregroundStyle(.secondary)
                }
                ForEach(store.addons) { addon in
                    HStack(spacing: 12) {
                        AddonLogo(name: addon.manifest.name, logo: addon.manifest.logo, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(addon.manifest.name).font(.headline)
                            Text(kindLine(addon.manifest)).font(.caption).foregroundStyle(.secondary)
                            Text(addon.baseURL.host ?? addon.baseURL.absoluteString)
                                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                        }
                    }
                }
                .onDelete(perform: store.remove)
            }
        }
        .navigationTitle("Add-on Store")
        .searchable(text: $search, prompt: "Search add-ons")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .refreshable { await store.refreshCatalogue(force: true) }
        .task { await store.refreshCatalogue() }
        .onChange(of: category) { limit = 40 }
        .onChange(of: search) { limit = 40 }
        .overlay(alignment: .bottom) {
            if let notice = store.notice {
                Text(notice)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(2))
                        withAnimation { store.notice = nil }
                    }
            }
        }
        .animation(.easeOut(duration: 0.2), value: store.notice)
        .confirmationDialog(
            setupEntry.map { "Set up \($0.manifest.name)" } ?? "",
            isPresented: Binding(get: { setupEntry != nil }, set: { if !$0 { setupEntry = nil } }),
            titleVisibility: .visible,
            presenting: setupEntry
        ) { entry in
            if let url = store.configureURL(for: entry) {
                Button("Open Setup Page") { openURL(url) }
            }
            Button("Install Without Setup") {
                Task { await store.install(entry.transportUrl) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This add-on needs your settings first. Its setup page opens in Safari: when it's done, tap its Install button and Playbox installs it (or copy its link and paste it under Install from Link).")
        }
    }

    @ViewBuilder private var catalogueSection: some View {
        let list = filtered
        Section {
            if store.catalogue.isEmpty {
                if store.catalogueLoading {
                    HStack { Spacer(); ProgressView("Loading the add-on lists…"); Spacer() }
                        .padding(.vertical, 8)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(store.catalogueError ?? "The add-on lists haven't loaded yet.")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("Try Again") { Task { await store.refreshCatalogue(force: true) } }
                    }
                    .padding(.vertical, 4)
                }
            } else if list.isEmpty {
                Text(query.isEmpty ? "No add-ons in this category." : "No add-ons match “\(query)”.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(list.prefix(limit)) { entry in
                    row(entry)
                }
                if list.count > limit {
                    Button("Show More (\(list.count - limit) left)") { limit += 40 }
                        .frame(maxWidth: .infinity)
                }
            }
        } header: {
            HStack {
                Text(store.catalogue.isEmpty ? "All Add-ons" : "All Add-ons (\(list.count))")
                Spacer()
                if store.catalogueLoading && !store.catalogue.isEmpty { ProgressView().controlSize(.small) }
            }
        } footer: {
            if !store.catalogue.isEmpty {
                Text((store.catalogueError.map { $0 + " " } ?? "") + "From Stremio's add-on collection and stremio-addons.net. Pull down to refresh.")
            }
        }
    }

    private func row(_ entry: AddonListEntry) -> some View {
        let m = entry.manifest
        let needsSetup = m.behaviorHints?.configurationRequired == true
        return HStack(alignment: .top, spacing: 12) {
            AddonLogo(name: m.name, logo: m.logo, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(m.name).font(.headline).lineLimit(1)
                Text(kindLine(m)).font(.caption).foregroundStyle(.tint).lineLimit(1)
                if let description = m.description, !description.isEmpty {
                    Text(description)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            Spacer(minLength: 4)
            installButton(url: entry.transportUrl, needsSetup: needsSetup, entry: entry)
                .padding(.top, 6)
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func installButton(url: String, needsSetup: Bool, entry: AddonListEntry?) -> some View {
        if store.isInstalled(url: url) {
            Menu {
                Button("Remove", role: .destructive) { store.uninstall(url: url) }
            } label: {
                Label("Installed", systemImage: "checkmark")
                    .font(.caption.weight(.semibold))
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .tint(.green)
        } else if store.isInstalling(url: url) {
            ProgressView().frame(width: 60)
        } else if needsSetup, let entry {
            Button("Set Up") { setupEntry = entry }
                .buttonStyle(.bordered)
                .font(.caption.weight(.semibold))
        } else {
            Button("Install") { Task { await store.install(url) } }
                .buttonStyle(.borderedProminent)
                .font(.caption.weight(.semibold))
                .disabled(store.installingURL != nil)
        }
    }

    private func kindLine(_ manifest: AddonManifest) -> String {
        var parts = manifest.kinds
        let types = (manifest.types ?? []).prefix(4).map { $0 == "tv" ? "TV" : $0.capitalized }
        if !types.isEmpty { parts.append(types.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    private func icon(for category: String) -> String {
        switch category {
        case "Catalogs": return "film.stack"
        case "Subtitles": return "captions.bubble"
        case "Discovery": return "magnifyingglass"
        default: return "square.stack.3d.up"
        }
    }
}

/// An add-on's logo, or its first letter on a tinted square.
struct AddonLogo: View {
    let name: String
    let logo: String?
    let size: CGFloat

    var body: some View {
        Group {
            if let logo, let url = URL(string: logo), url.scheme?.hasPrefix("http") == true {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFit()
                    } else {
                        letter
                    }
                }
            } else {
                letter
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
    }

    private var letter: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22).fill(.tint.opacity(0.15))
            Text(String(name.prefix(1)).uppercased())
                .font(.system(size: size * 0.45, weight: .bold, design: .rounded))
                .foregroundStyle(.tint)
        }
    }
}
