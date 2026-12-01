import SwiftUI
import PastaCore
import PastaSync

struct SearchView: View {
    @EnvironmentObject var appState: AppState
    @Binding var selection: UUID?
    @State private var searchText = ""
    @State private var selectedFilter: ContentType?
    @State private var mixedOnly = false
    @State private var results: [ClipboardEntry] = []
    @State private var searchTask: Task<Void, Never>?
    // Mapping every entry on each keystroke's body pass was O(n); cache it.
    @State private var availableTypes: [ContentType] = []

    var body: some View {
        List(selection: $selection) {
            filterChips

            if searchText.isEmpty {
                recentSearchesSection
            } else if results.isEmpty {
                noResultsView
            } else {
                ForEach(results, id: \.id) { entry in
                    NavigationLink(value: entry.id) {
                        EntryRowView(entry: entry)
                    }
                    .accessibilityIdentifier("search.row")
                }
            }
        }
        .listStyle(.sidebar)
        .accessibilityIdentifier("search.list")
        .navigationTitle("Search")
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search clipboard history"
        )
        .onChange(of: searchText) { _, newValue in
            performSearch(query: newValue)
        }
        .onChange(of: selectedFilter) { _, _ in
            performSearch(query: searchText)
        }
        .onChange(of: mixedOnly) { _, _ in
            performSearch(query: searchText)
        }
        .onAppear {
            performSearch(query: searchText)
        }
        // `$entries` publishes before the property changes; use the value.
        .onReceive(appState.$entries) { entries in
            let typesInEntries = Set(entries.map(\.contentType))
            availableTypes = ContentType.allCases.filter { typesInEntries.contains($0) && $0 != .unknown }
        }
        .onDisappear {
            searchTask?.cancel()
        }
    }

    // MARK: - Filter Chips

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                FilterChip(
                    title: "All Types",
                    isSelected: selectedFilter == nil && !mixedOnly
                ) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selectedFilter = nil
                        mixedOnly = false
                    }
                }
                FilterChip(title: "Mixed", icon: "square.stack.3d.up", isSelected: mixedOnly) {
                    selectedFilter = nil
                    mixedOnly.toggle()
                }
                ForEach(availableTypes, id: \.self) { type in
                    FilterChip(
                        title: type.displayName,
                        icon: type.iconName,
                        tintColor: type.tintColor,
                        isSelected: selectedFilter == type
                    ) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedFilter = (selectedFilter == type) ? nil : type
                            mixedOnly = false
                        }
                    }
                }
            }
            .padding(.horizontal, 4)
        }
        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
        .listRowBackground(Color.clear)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search type filters")
    }

    private var recentSearchesSection: some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(.tertiary)
                Text("Search your clipboard history")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("Find text, URLs, code, emails, and more")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("search.emptyPrompt")
        }
        .listRowBackground(Color.clear)
    }

    private var noResultsView: some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(.tertiary)
                Text("No results for \"\(searchText)\"")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("search.noResults")
        }
        .listRowBackground(Color.clear)
    }

    private func performSearch(query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            results = []
            return
        }

        let filter = selectedFilter
        let mixed = mixedOnly
        searchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms debounce
            guard !Task.isCancelled else { return }

            let searchResults = await appState.searchEntries(query: trimmed, contentType: filter, mixedOnly: mixed)
            guard !Task.isCancelled else { return }
            results = searchResults
        }
    }
}
