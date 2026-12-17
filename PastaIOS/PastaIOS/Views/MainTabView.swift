import SwiftUI
import PastaCore

struct MainTabView: View {
    @State private var selectedTab = 0
    @State private var historySelection: UUID?
    @State private var searchSelection: UUID?

    var body: some View {
        TabView(selection: $selectedTab) {
            EntryBrowser(selection: $historySelection) {
                EntryListView(selection: $historySelection)
            }
            .tabItem {
                Label("History", systemImage: "clock.arrow.circlepath")
            }
            .tag(0)

            EntryBrowser(selection: $searchSelection) {
                SearchView(selection: $searchSelection)
            }
            .tabItem {
                Label("Search", systemImage: "magnifyingglass")
            }
            .tag(1)

            NavigationStack {
                SettingsView()
            }
            .tabItem {
                Label("Settings", systemImage: "gear")
            }
            .tag(2)
        }
    }
}

/// The system owns column collapse, toolbar placement, and fold avoidance.
/// Each tab keeps its own entry selection while the available space changes.
private struct EntryBrowser<Sidebar: View>: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var width
    @Binding var selection: UUID?
    @ViewBuilder var sidebar: Sidebar
    @State private var columns = NavigationSplitViewVisibility.doubleColumn

    private var selectedEntry: ClipboardEntry? {
        guard let selection else { return nil }
        return appState.entries.first { $0.id == selection }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            sidebar
        } detail: {
            if let selectedEntry {
                EntryDetailView(entry: selectedEntry)
                    .id(selectedEntry.id)
            } else {
                ContentUnavailableView("Select an Entry", systemImage: "clipboard")
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: width) { previous, current in
            // Reopen the list beside the current detail without rebuilding the tab.
            if previous == .compact && current == .regular {
                columns = .doubleColumn
            }
        }
        .onChange(of: selectedEntry == nil) { _, isMissing in
            if isMissing { selection = nil }
        }
    }
}
