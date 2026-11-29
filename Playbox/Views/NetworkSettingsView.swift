import SwiftUI
import Network

/// Settings → Network: DNS server picker with live speed tests, encrypted DNS,
/// add-on response times, trackers and diagnostics.
struct NetworkSettingsView: View {
    @EnvironmentObject private var store: AddonStore
    @AppStorage(NetworkSettings.resolverKey) private var resolverRaw = DNSResolver.system.rawValue
    @State private var dnsResults: [DNSResolver: ProbeResult] = [:]
    @State private var testingDNS: Set<DNSResolver> = []
    @State private var addonResults: [String: ProbeResult] = [:]
    @State private var testingAddons: Set<String> = []
    @State private var autoPickedMessage: String?

    private var resolver: DNSResolver { DNSResolver(rawValue: resolverRaw) ?? .system }

    private var encryptedDNS: Binding<Bool> {
        Binding(
            get: { resolver != .system },
            set: { enabled in choose(enabled ? .cloudflare : .system) }
        )
    }

    var body: some View {
        Form {
            Section {
                Toggle("Use Cloudflare 1.1.1.1 (encrypted DNS)", isOn: encryptedDNS)
            } footer: {
                Text("Sends this app's DNS lookups over HTTPS instead of through your router or ISP. This often fixes add-ons and GitHub loading slowly on home Wi-Fi. It is not a VPN: your traffic still goes over your normal connection. Torrent tracker lookups made inside libtorrent still use the system DNS.")
            }

            Section {
                ForEach(DNSResolver.allCases) { option in
                    Button { choose(option) } label: {
                        HStack {
                            Image(systemName: option == resolver ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(option == resolver ? Color.accentColor : .secondary)
                            Text(option.title).foregroundStyle(.primary)
                            Spacer()
                            ResultLabel(result: dnsResults[option], testing: testingDNS.contains(option))
                        }
                    }
                }
                Button {
                    Task { await testAllDNS() }
                } label: {
                    Label("Test all and pick the fastest", systemImage: "speedometer")
                }
                .disabled(!testingDNS.isEmpty)
            } header: {
                Text("DNS server")
            } footer: {
                Text(autoPickedMessage ?? "Measures the lookup time of each server from this network. Run it on Wi-Fi and on 5G to compare.")
            }

            Section {
                if store.addons.isEmpty {
                    Text("No add-ons installed.").foregroundStyle(.secondary)
                }
                ForEach(store.addons) { addon in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(addon.manifest.name)
                            Text(addon.baseURL.host ?? addon.baseURL.absoluteString)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        ResultLabel(result: addonResults[addon.id], testing: testingAddons.contains(addon.id))
                    }
                }
                if !store.addons.isEmpty {
                    Button {
                        Task { await testAddons() }
                    } label: {
                        Label("Test add-on servers", systemImage: "puzzlepiece.extension")
                    }
                    .disabled(!testingAddons.isEmpty)
                }
            } header: {
                Text("Add-on servers")
            } footer: {
                Text("Time to download each add-on's manifest over a fresh connection.")
            }

            Section {
                NavigationLink {
                    TrackerListView()
                } label: {
                    Label("Trackers", systemImage: "antenna.radiowaves.left.and.right")
                }
                NavigationLink {
                    NetworkDiagnosticsView()
                } label: {
                    Label("Network diagnostics", systemImage: "stethoscope")
                }
            } footer: {
                Text("Torrents download from other people, not from one server, so there is no torrent server to pick. Trackers help find those people; turn off ones that never answer.")
            }
        }
        .navigationTitle("Network")
    }

    private func choose(_ option: DNSResolver) {
        resolverRaw = option.rawValue
        NetworkSettings.select(option)
    }

    private func testAllDNS() async {
        autoPickedMessage = nil
        dnsResults = [:]
        testingDNS = Set(DNSResolver.allCases)
        await withTaskGroup(of: (DNSResolver, ProbeResult).self) { group in
            for option in DNSResolver.allCases {
                group.addTask {
                    let result = option == .system
                        ? await NetworkProbe.systemDNSLatency()
                        : await NetworkProbe.dohLatency(option)
                    return (option, result)
                }
            }
            // Results appear one by one as each server answers.
            for await (option, result) in group {
                dnsResults[option] = result
                testingDNS.remove(option)
            }
        }
        let fastest = dnsResults
            .compactMap { option, result in result.milliseconds.map { (option, $0) } }
            .min { $0.1 < $1.1 }
        if let fastest {
            let (option, milliseconds) = fastest
            choose(option)
            autoPickedMessage = String(format: "Picked %@ (%.0f ms), the fastest from this network.", option.title, milliseconds)
        } else {
            autoPickedMessage = "No DNS server answered. Check the connection."
        }
    }

    private func testAddons() async {
        let addons = store.addons.map { ($0.id, $0.baseURL.appendingPathComponent("manifest.json")) }
        addonResults = [:]
        testingAddons = Set(addons.map { $0.0 })
        await withTaskGroup(of: (String, ProbeResult).self) { group in
            for (id, url) in addons {
                group.addTask { (id, await NetworkProbe.httpLatency(url)) }
            }
            for await (id, result) in group {
                addonResults[id] = result
                testingAddons.remove(id)
            }
        }
    }
}

/// Trackers seen in recent magnets plus the built-in ones, with live
/// reachability tests and an on/off switch for each.
struct TrackerListView: View {
    @State private var trackers = NetworkSettings.knownTrackers
    @State private var disabled = NetworkSettings.disabledTrackers
    @State private var results: [String: ProbeResult] = [:]
    @State private var testing: Set<String> = []

    var body: some View {
        List {
            Section {
                Button {
                    Task { await testAll() }
                } label: {
                    Label("Test all trackers", systemImage: "speedometer")
                }
                .disabled(!testing.isEmpty)

                Button(role: .destructive) {
                    disableFailing()
                } label: {
                    Label("Turn off trackers that failed", systemImage: "xmark.circle")
                }
                .disabled(!results.values.contains { $0.milliseconds == nil })
            } footer: {
                Text("Turned-off trackers are removed from magnets before playback. DHT still finds peers without them.")
            }

            Section("\(enabledCount) of \(trackers.count) on") {
                ForEach(trackers, id: \.self) { tracker in
                    Toggle(isOn: binding(for: tracker)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(URL(string: tracker)?.host ?? tracker)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text(URL(string: tracker)?.scheme?.uppercased() ?? "")
                                ResultLabel(result: results[tracker], testing: testing.contains(tracker))
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Trackers")
    }

    private var enabledCount: Int {
        trackers.filter { !disabled.contains(NetworkSettings.normalizedTracker($0)) }.count
    }

    private func binding(for tracker: String) -> Binding<Bool> {
        let key = NetworkSettings.normalizedTracker(tracker)
        return Binding(
            get: { !disabled.contains(key) },
            set: { enabled in
                NetworkSettings.setTracker(tracker, enabled: enabled)
                disabled = NetworkSettings.disabledTrackers
            }
        )
    }

    private func disableFailing() {
        for (tracker, result) in results where result.milliseconds == nil {
            NetworkSettings.setTracker(tracker, enabled: false)
        }
        disabled = NetworkSettings.disabledTrackers
    }

    private func testAll() async {
        results = [:]
        testing = Set(trackers)
        await withTaskGroup(of: (String, ProbeResult).self) { group in
            for tracker in trackers {
                group.addTask { (tracker, await NetworkProbe.trackerLatency(tracker)) }
            }
            for await (tracker, result) in group {
                results[tracker] = result
                testing.remove(tracker)
            }
        }
    }
}

/// Side-by-side numbers to compare home Wi-Fi with 5G.
struct NetworkDiagnosticsView: View {
    @EnvironmentObject private var store: AddonStore
    @ObservedObject private var torrent = TorrentLiveStats.shared
    @State private var path: NWPath?
    @State private var monitor: NWPathMonitor?
    @State private var rows: [DiagnosticRow] = []
    @State private var running = false
    @State private var speed: String?

    private struct DiagnosticRow: Identifiable {
        let id: String
        let title: String
        var result: ProbeResult?
        var hint: String = ""
    }

    var body: some View {
        List {
            Section("Connection") {
                LabeledContent("Network", value: interfaceName)
                LabeledContent("IPv4", value: path.map { $0.supportsIPv4 ? "Yes" : "No" } ?? "…")
                LabeledContent("IPv6", value: path.map { $0.supportsIPv6 ? "Yes" : "No" } ?? "…")
                LabeledContent("DNS in this app", value: NetworkSettings.resolver.title)
            }

            Section {
                Button {
                    Task { await runAll() }
                } label: {
                    Label(running ? "Testing…" : "Run all tests", systemImage: "play.circle")
                }
                .disabled(running)
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(row.title)
                            Spacer()
                            ResultLabel(result: row.result, testing: running && row.result == nil)
                        }
                        if !row.hint.isEmpty {
                            Text(row.hint).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let speed {
                    LabeledContent("Download speed", value: speed)
                }
            } header: {
                Text("Tests")
            } footer: {
                Text(verdict)
            }

            Section("Torrent") {
                LabeledContent("Connected peers", value: torrent.isActive ? "\(torrent.peers)" : "–")
                LabeledContent("Speed", value: torrent.isActive ? Self.formatSpeed(torrent.bytesPerSecond) : "–")
                Text(torrent.details).font(.caption).foregroundStyle(.secondary)
                if let startup = UserDefaults.standard.object(forKey: "playbox.playback.lastStartupSeconds") as? Double {
                    LabeledContent("Last video start", value: String(format: "%.1f s after Play", startup))
                }
            }

            Section {
                ShareLink(item: report) {
                    Label("Share report", systemImage: "square.and.arrow.up")
                }
            }
        }
        .navigationTitle("Diagnostics")
        .onAppear(perform: startMonitor)
        .onDisappear {
            monitor?.cancel()
            monitor = nil
        }
    }

    private var interfaceName: String {
        guard let path else { return "…" }
        if path.status != .satisfied { return "Offline" }
        if path.usesInterfaceType(.wifi) { return "Wi-Fi" }
        if path.usesInterfaceType(.cellular) { return "Cellular" }
        if path.usesInterfaceType(.wiredEthernet) { return "Ethernet" }
        return "Other"
    }

    private func value(_ id: String) -> ProbeResult? { rows.first { $0.id == id }?.result }

    /// Plain-language reading of the results.
    private var verdict: String {
        guard !rows.isEmpty, !running else {
            return "Run this on home Wi-Fi, then on 5G, and compare. Share the report if you want help reading it."
        }
        var notes: [String] = []
        if let system = value("dns-system")?.milliseconds, let doh = value("dns-doh")?.milliseconds,
           system > doh * 2, system > 80 {
            notes.append("Your router/ISP DNS is slow. Turn on encrypted DNS in Network settings.")
        } else if value("dns-system")?.milliseconds == nil {
            notes.append("The system DNS failed. Turn on encrypted DNS in Network settings.")
        }
        if value("tcp-v4")?.milliseconds != nil, value("tcp-v6")?.milliseconds == nil, path?.supportsIPv6 == true {
            notes.append("IPv6 looks broken on this network. Turning off IPv6 on the router usually fixes stalls.")
        }
        if value("tcp-v4")?.milliseconds != nil, value("tls-v4")?.milliseconds == nil {
            notes.append("TCP connects but TLS does not finish. This points to an MTU problem: set the router's WAN MTU to 1492 (or 1480).")
        }
        return notes.isEmpty ? "No obvious problem with DNS, IPv6 or MTU on this network." : notes.joined(separator: "\n")
    }

    private var report: String {
        var lines = ["Playbox network report", "Network: \(interfaceName)",
                     "IPv4: \(path?.supportsIPv4 == true) · IPv6: \(path?.supportsIPv6 == true)",
                     "DNS in app: \(NetworkSettings.resolver.title)"]
        lines += rows.map { "\($0.title): \($0.result?.label ?? "not run")" }
        if let speed { lines.append("Download speed: \(speed)") }
        lines.append("Torrent: \(torrent.details)")
        lines.append(verdict)
        return lines.joined(separator: "\n")
    }

    private func startMonitor() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { newPath in
            Task { @MainActor in path = newPath }
        }
        monitor.start(queue: DispatchQueue(label: "playbox.path-monitor"))
        self.monitor = monitor
    }

    private func runAll() async {
        running = true
        speed = nil
        let host = "raw.githubusercontent.com"
        let doh = NetworkSettings.resolver == .system ? DNSResolver.cloudflare : NetworkSettings.resolver
        var tests: [(DiagnosticRow, () async -> ProbeResult)] = [
            (DiagnosticRow(id: "dns-system", title: "System DNS lookup", hint: "Router or carrier DNS, uncached"), {
                await NetworkProbe.systemDNSLatency()
            }),
            (DiagnosticRow(id: "dns-doh", title: "Encrypted DNS (\(doh.title))"), {
                await NetworkProbe.dohLatency(doh)
            }),
            (DiagnosticRow(id: "tcp-v4", title: "IPv4 connect", hint: host), {
                await NetworkProbe.connectLatency(host: host, port: 443, tls: false, version: .v4)
            }),
            (DiagnosticRow(id: "tcp-v6", title: "IPv6 connect", hint: host), {
                await NetworkProbe.connectLatency(host: host, port: 443, tls: false, version: .v6)
            }),
            (DiagnosticRow(id: "tls-v4", title: "IPv4 TLS handshake", hint: "Fails with MTU problems"), {
                await NetworkProbe.connectLatency(host: host, port: 443, tls: true, version: .v4)
            }),
            (DiagnosticRow(id: "tls-v6", title: "IPv6 TLS handshake"), {
                await NetworkProbe.connectLatency(host: host, port: 443, tls: true, version: .v6)
            }),
            (DiagnosticRow(id: "github", title: "GitHub file request", hint: host), {
                await NetworkProbe.httpLatency(URL(string: "https://\(host)/github/gitignore/main/README.md")!)
            })
        ]
        for addon in store.addons {
            let url = addon.baseURL.appendingPathComponent("manifest.json")
            tests.append((DiagnosticRow(id: "addon-\(addon.id)", title: "Add-on: \(addon.manifest.name)"), {
                await NetworkProbe.httpLatency(url)
            }))
        }
        rows = tests.map { $0.0 }
        // One at a time so tests do not compete for the same link.
        for (row, test) in tests {
            let result = await test()
            if let index = rows.firstIndex(where: { $0.id == row.id }) {
                rows[index].result = result
            }
        }
        switch await NetworkProbe.downloadMbps() {
        case .success(let mbps): speed = String(format: "%.0f Mbit/s", mbps)
        case .failure(let error): speed = NetworkProbe.shortError(error)
        }
        running = false
    }

    private static func formatSpeed(_ bytesPerSecond: Double) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(max(0, bytesPerSecond))) + "/s"
    }
}

private struct ResultLabel: View {
    let result: ProbeResult?
    let testing: Bool

    var body: some View {
        if testing {
            ProgressView().controlSize(.small)
        } else if let result {
            Text(result.label)
                .font(.callout.monospacedDigit())
                .foregroundStyle(color(for: result))
        }
    }

    private func color(for result: ProbeResult) -> Color {
        guard let milliseconds = result.milliseconds else { return .red }
        switch milliseconds {
        case ..<80: return .green
        case ..<250: return .orange
        default: return .red
        }
    }
}
