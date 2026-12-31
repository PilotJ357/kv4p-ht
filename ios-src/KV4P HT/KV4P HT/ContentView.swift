import SwiftUI

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var systemColorScheme
    @State private var store = RadioStore()
    @State private var selectedTab: Tab = .voice

    enum Tab: String, CaseIterable {
        case voice, aprs, map, memories, more
        var label: String {
            switch self {
            case .voice:    return "Voice"
            case .aprs:     return "APRS"
            case .map:      return "Map"
            case .memories: return "Memories"
            case .more:     return "More"
            }
        }
        var icon: String {
            switch self {
            case .voice:    return "waveform"
            case .aprs:     return "message"
            case .map:      return "map"
            case .memories: return "star"
            case .more:     return "ellipsis.circle"
            }
        }
    }

    private var theme: AppTheme { AppTheme.forMode(store.themeMode, systemColorScheme: systemColorScheme) }

    // The iOS 26 glass tab bar draws unselected items in a vibrant white that
    // ignores tint and UITabBarAppearance; pre-colored icons keep Night red.
    // The titles stay system-colored — the bar drops any text color.
    @ViewBuilder private func tabLabel(_ tab: Tab) -> some View {
        // Original-mode images skip the bar's automatic .fill variant.
        if theme.mode == .night,
           let icon = (UIImage(systemName: tab.icon + ".fill") ?? UIImage(systemName: tab.icon))?
            .withTintColor(UIColor(theme.label2), renderingMode: .alwaysOriginal) {
            Label { Text(tab.label) } icon: { Image(uiImage: icon) }
        } else {
            Label(tab.label, systemImage: tab.icon)
        }
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                VoiceView(store: store)
            }
            .tabItem { tabLabel(.voice) }
            .tag(Tab.voice)

            NavigationStack {
                APRSView(store: store)
            }
            .tabItem { tabLabel(.aprs) }
            .tag(Tab.aprs)

            NavigationStack {
                APRSMapView(store: store)
            }
            .tabItem { tabLabel(.map) }
            .tag(Tab.map)

            NavigationStack {
                MemoriesView(store: store)
            }
            .tabItem { tabLabel(.memories) }
            .tag(Tab.memories)

            NavigationStack {
                MoreView(store: store)
            }
            .tabItem { tabLabel(.more) }
            .tag(Tab.more)
        }
        .environment(\.theme, theme)
        .preferredColorScheme(store.themeMode == .system ? nil : (theme.isDark ? .dark : .light))
        .tint(theme.accent)
        .onAppear { store.theme = theme; NativeChrome.apply(theme) }
        .onChange(of: theme.mode) { _, _ in store.theme = theme; NativeChrome.apply(theme) }
        .onChange(of: systemColorScheme) { _, _ in store.theme = theme }
        .onChange(of: store.pendingMapFocusID) { _, id in
            if id != nil { selectedTab = .map }
        }
        // APRS Live Activity: only while connected and tuned to an APRS freq.
        .onChange(of: store.ble.bleState) { _, _ in store.syncLiveActivity() }
        .onChange(of: store.isAprsActive) { _, _ in store.syncLiveActivity() }
        .onChange(of: store.aprsNotify.liveActivityEnabled) { _, _ in store.syncLiveActivity() }
        .onOpenURL { url in
            if url.scheme == "kv4pht", url.host == "aprs" { selectedTab = .aprs }
        }
        .onChange(of: scenePhase) { _, phase in
            // .inactive is ignored — it fires for Control Center, incoming
            // calls, etc. Audio/BLE deliberately keep running in background.
            switch phase {
            case .background: store.enterBackground()
            case .active:     store.enterForeground()
            default:          break
            }
        }
        .alert(store.notice?.title ?? "", isPresented: Binding(
            get: { store.notice != nil },
            set: { if !$0 { store.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.notice?.message ?? "")
        }
    }
}

#Preview("Dark") {
    ContentView()
}

#Preview("Light") {
    ContentView()
        .onAppear {
            // Preview helper — set via store after init
        }
}
