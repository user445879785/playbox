import SwiftUI

@main
struct PlayboxApp: App {
    @StateObject private var store = AddonStore()
    @StateObject private var library = LibraryStore()
    @StateObject private var downloads = DownloadManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(library)
                .environmentObject(downloads)
                // Add-on websites' "Install" buttons open stremio:// links: those (and
                // playbox://install?url=...) install the add-on here.
                .onOpenURL { url in
                    let scheme = url.scheme?.lowercased()
                    guard scheme == "stremio" || scheme == "playbox" else { return }
                    Task { await store.install(url.absoluteString) }
                }
        }
    }
}
