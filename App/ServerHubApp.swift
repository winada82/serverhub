import SwiftUI

@main
struct ServerHubApp: App {
    @StateObject private var store = MetricsStore()
    @StateObject private var qb = QBittorrentStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(qb)
        }
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            MonitoringView()
                .tabItem { Label("监控", systemImage: "cpu") }
            ModulesView()
                .tabItem { Label("模块", systemImage: "puzzlepiece.extension") }
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
        }
    }
}
