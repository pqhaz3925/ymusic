import SwiftUI

/// Keep the filter while editing the query. A new search owns a fresh scroll position
/// and page cursor, while navigating back to a result retains both.
struct CatalogResults<Content: View>: View {
    let query: String
    var onSuccess: (String) -> Void = { _ in }
    @ViewBuilder let content: (SearchResults, SearchScope) -> Content
    @Environment(AppModel.self) private var app
    @State private var scope = SearchScope.all

    var body: some View {
        VStack(spacing: 0) {
            filters
            ResultPages(query: query, scope: scope, onSuccess: onSuccess, content: content)
                .id(query)
                .id(scope)
                .id(app.accountGeneration)
        }
    }

    private var filters: some View {
        ScrollView(.horizontal) {
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 8) {
                    ForEach(SearchScope.allCases, id: \.self) { option in
                        let selected = option == scope
                        Button { scope = option } label: {
                            Text(option.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(selected ? .black : Color.primary)
                                .padding(.horizontal, 15)
                                .padding(.vertical, 9)
                                .contentShape(.capsule)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.tint(selected ? Theme.accent : nil).interactive(), in: .capsule)
                        .background(selected ? Theme.accent : .clear, in: .capsule)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .padding(.vertical, 10)
            #if os(macOS)
            .padding(.horizontal, Layout.gutter)
            #else
            .padding(.horizontal, Theme.gutter)
            #endif
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
    }
}

private struct ResultPages<Content: View>: View {
    let query: String
    let scope: SearchScope
    let onSuccess: (String) -> Void
    let content: (SearchResults, SearchScope) -> Content

    @Environment(AppModel.self) private var app
    @State private var results = SearchResults()
    @State private var page: UInt32 = 0
    @State private var request = UUID()
    @State private var loading = true
    @State private var failure: String?
    @State private var hasMore = false
    @State private var local: SearchResults?

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                if let local {
                    HStack {
                        Text("Из коллекции и истории").font(.subheadline.weight(.medium))
                        if loading { ProgressView().controlSize(.small) }
                        if failure != nil { Button("Повторить поиск") { reload() }.buttonStyle(.glass) }
                    }
                    .foregroundStyle(.secondary)
                    content(local, scope)
                } else {
                    if !results.isEmpty { content(results, scope) }
                    if loading {
                        ProgressView().padding(.top, results.isEmpty ? 64 : 0)
                    } else if let failure {
                        VStack(spacing: 10) {
                            Text("Поиск не удался").font(.headline)
                            Text(failure).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            Button("Повторить") { reload() }
                        }
                        .padding()
                    } else if hasMore {
                        Button("Показать ещё") { reload() }
                            .buttonStyle(.glass)
                    } else if results.isEmpty {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
        #if os(iOS)
        .scrollDismissesKeyboard(.immediately)
        .scrollIndicators(.hidden)
        #endif
        .task(id: request) { await load() }
        .task(id: request) {
            // Keep the catalog first on fast links. Avoid decoding the cache for every keystroke.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, page == 0, local == nil, app.isSignedIn else { return }
            let tracks = app.store.downloaded + (app.cachedTracks(of: .liked) ?? []) + (app.cachedTracks(of: .history) ?? [])
            let artists = app.library.cached(.likedArtists) ?? []
            let albums = app.library.cached(.likedAlbums) ?? []
            let playlists = app.library.cached(.playlists) ?? []
            let hits = await Task.detached(priority: .userInitiated) { [query, scope] in
                SearchResults.local(query, scope: scope, tracks: tracks, artists: artists,
                                    albums: albums, playlists: playlists)
            }.value
            guard !Task.isCancelled, page == 0, !hits.isEmpty else { return }
            local = hits
            onSuccess(query)
        }
    }

    private func reload() {
        loading = true
        request = UUID()
    }

    private func load() async {
        guard loading else { return }
        do {
            if page == 0 && failure == nil { try await Task.sleep(for: .milliseconds(300)) }
            let batch = try await app.service.search(query, scope: scope, page: page)
            try Task.checkCancellation()
            if page == 0 {
                local = nil
                results = batch.results
            } else {
                results.append(batch.results)
            }
            if !results.isEmpty { onSuccess(query) }
            hasMore = batch.hasMore
            page += 1
            failure = nil
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.isNetworkFailure
                ? "Сервис не отвечает. Проверьте подключение к интернету."
                : "Не удалось получить результаты. Попробуйте ещё раз."
        }
        loading = false
    }
}
