//
//  AIView.swift
//  Nova
//
//  Assisted discovery and library management. Save recommendations as shelves,
//  collections, or queued titles. Library search also works with a local index.
//

import SwiftUI

struct AIView: View {
    @Binding var path: NavigationPath
    @EnvironmentObject private var nav: NavigationCoordinator
    @AppStorage(AISearchService.providerKey) private var providerRaw = AISearchService.provider.rawValue
    @AppStorage(AISearchService.workerURLKey) private var workerAddressRaw = ""
    @EnvironmentObject private var env: AppEnvironment
    @AppStorage(NovaPortableAISettings.preferenceKey) private var suggestedProviderRaw = ""
    @AppStorage(SafeMode.key) private var safeMode = false
    @EnvironmentObject private var library: LibraryStore

    @State private var capability: AISearchService.Capability = .buildCollection
    @State private var savedBuild: (collection: MediaCollection, suggested: Int)?
    @State private var prompt = ""
    @State private var catalogResults: [CatalogItem] = []
    @State private var libraryResults: [MediaItem] = []
    @State private var collectionSuggestions: [AISearchService.CollectionSuggestion] = []
    @State private var state: ViewState = .idle
    @State private var lastPrompt = ""
    @State private var playerItem: MediaItem?
    @State private var editItem: MediaItem?
    @State private var opensAISettings = false
    @State private var management: Management?

    private enum Management: String, Identifiable {
        case shelves = "Manage Shelves"
        case collections = "Manage Collections"
        case cleanup = "Clean Up Library"
        case duplicates = "Review Duplicates"

        var id: String { rawValue }
    }
    @State private var requestID = UUID()
    @FocusState private var promptFocused: Bool

    enum ViewState: Equatable { case idle, working, results, empty, error(String), saveError(String) }

    private var columns: [GridItem] { Theme.posterGridColumns }

    private var suggestions: [String] {
        switch capability {
        case .discover:
            return ["Dark sci-fi thrillers", "Comfort TV shows",
                    "Mind-bending movies like Inception", "Feel-good 90s comedies"]
        case .librarySearch:
            if !aiIsConfigured { return ["Alien", "Star Wars", "Planet Earth"] }
            return ["Something funny but not stupid", "A movie with aliens",
                    "Something short to watch tonight"]
        case .buildCollection:
            return ["Build me a collection of Marvel movies in release order", "Build a collection of cozy autumn movies", "Build a collection of great courtroom dramas"]
        case .buildLineup:
            return ["Friday night, 3 films", "A horror double feature", "Date night picks"]
        case .similarTo:
            return ["More like Inception", "More like Breaking Bad", "More like Studio Ghibli"]
        case .moodMatch:
            return ["I feel nostalgic", "I want to be scared", "Something uplifting"]
        case .franchiseOrder:
            return ["The MCU in story order", "Star Wars chronological", "The Conjuring universe"]
        case .hiddenGems:
            return ["Underrated 2010s sci-fi", "Overlooked thrillers", "Quiet indie dramas"]
        case .familyFriendly:
            return ["Fun for a 7 year old", "Whole-family movie night", "Gentle bedtime shows"]
        case .quickWatch:
            return ["Under 100 minutes", "A single tight episode", "Quick laughs"]
        case .surpriseMe:
            return ["Surprise me", "Something I'd never pick", "Dealer's choice"]
        case .fillGaps:
            return ["Classics I should have seen", "Essential 90s films", "Must-see documentaries"]
        case .buildShelf:
            return ["Neo-noir crime", "Cozy sci-fi", "Feel-good comedies"]
        case .doubleFeature:
            return ["A horror double bill", "Two space epics", "Classic and remake"]
        case .bingeQueue:
            return ["Bingeable sci-fi series", "Addictive crime dramas", "Bingeable sitcoms"]
        case .decade:
            return ["The best of the 90s", "Essential 80s films", "2010s standouts"]
        case .director:
            return ["Denis Villeneuve films", "Christopher Nolan movies", "Studio Ghibli"]
        case .criticPicks:
            return ["Award-winning dramas", "Best Picture winners", "Critically acclaimed sci-fi"]
        case .genreBlend:
            return ["Romantic comedies with sci-fi", "Horror comedies", "Action thrillers with heart"]
        case .foreign:
            return ["Korean thrillers", "French New Wave", "Japanese animation"]
        case .comfortWatch:
            return ["Cozy rewatchable shows", "Comfort movies", "Easy background TV"]
        case .soundtrack:
            return ["Films with iconic scores", "Great musicals", "Movies with killer soundtracks"]
        case .basedOnBooks:
            return ["Great book adaptations", "Novels made into films", "Book-to-series adaptations"]
        }
    }

    private var aiIsConfigured: Bool {
        guard !safeMode else { return false }
        return AISearchService.isConfigured
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                Theme.Colors.appBackground.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                        workspaceHeader
                        composer
                        if state == .idle {
                            suggestionChips
                        } else if state != .working {
                            followUpPrompts
                        }
                        if !aiIsConfigured || !suggestedProviderRaw.isEmpty {
                            setupBanner
                        }
                        if capability.searchesLibrary && (state == .results || state == .empty),
                           let reason = env.aiSearch.lastFallbackReason {
                            Label(reason, systemImage: "info.circle")
                                .font(.footnote)
                                .foregroundStyle(Theme.Colors.textSecondary)
                        }
                        resultsSection
                    }
                    .frame(maxWidth: 1100, alignment: .leading)
                    .padding(Theme.Spacing.edge)
                    .frame(maxWidth: .infinity)
                }
            }
            #if os(tvOS)
            .tvRootMenu()
            #endif
            .sheet(item: $management) { destination in
                if destination == .shelves {
                    HomeCustomizeView()
                } else {
                    NavigationStack {
                        managementContent(destination)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Done") { management = nil }
                                }
                            }
                    }
                }
            }
            .navigationDestination(for: MediaCollection.self) { collection in
                CollectionDetailView(collection: collection) { playerItem = $0 }
            }
            .navigationDestination(for: CatalogItem.self) { item in
                ContentDetailView(item: item)
            }
            .navigationDestination(isPresented: $opensAISettings) { AISearchSettingsView() }
            .sheet(item: $editItem) { item in
                NavigationStack { LibraryMetadataEditor(item: library.item(id: item.id) ?? item) }
            }
            .novaFullScreenCover(item: $playerItem) { item in
                // Present the player as a full-screen cover so no tab bar, sidebar,
                // or mini-bar remains visible during playback on any platform.
                NavigationStack { PlayerView(item: item) }
            }
        }
        .onAppear {
            chooseAvailableTask()
            openPendingTask()
            if let first = library.recentlyAdded.first ?? library.items.first {
                ArtworkHeaderCoordinator.shared.select(first, in: .ai)
            }
        }
        .onChange(of: nav.pendingAITask) { _, _ in openPendingTask() }
        .onChange(of: aiIsConfigured) { wasConfigured, isConfigured in
            if !wasConfigured && isConfigured && capability.searchesLibrary { capability = .buildCollection }
            chooseAvailableTask()
        }
        .onChange(of: capability) { _, _ in resetResults() }
        .onChange(of: providerRaw) { _, _ in resetResults(clearPrompt: false) }
        .onChange(of: workerAddressRaw) { _, _ in
            if providerRaw == AIProvider.worker.rawValue { resetResults(clearPrompt: false) }
        }
    }

    private var workspaceActions: some View {
        Menu {
            Button("AI & Family", systemImage: "gearshape") { opensAISettings = true }
            Section("Library tools") {
                Button(Management.shelves.rawValue, systemImage: "rectangle.split.3x1") { management = .shelves }
                Button(Management.collections.rawValue, systemImage: "rectangle.stack") { management = .collections }
                #if !os(tvOS)
                Button(Management.cleanup.rawValue, systemImage: "wand.and.stars") { management = .cleanup }
                Button(Management.duplicates.rawValue, systemImage: "rectangle.on.rectangle") { management = .duplicates }
                #endif
            }
        } label: {
            Label("Tools", systemImage: "slider.horizontal.3")
                .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(NovaChipButtonStyle(providesSurface: true))
        .accessibilityLabel("AI settings and library tools")
    }

    @ViewBuilder
    private func managementContent(_ destination: Management) -> some View {
        switch destination {
        case .shelves: EmptyView()
        case .collections: CollectionsView(presentedFromAI: true)
        case .cleanup: LibraryEnrichView()
        case .duplicates: DuplicatesView()
        }
    }

    private func openPendingTask() {
        guard let task = nav.pendingAITask else { return }
        nav.pendingAITask = nil
        resetResults()
        if aiIsConfigured || task.searchesLibrary {
            capability = task
        } else {
            opensAISettings = true
        }
    }

    private func chooseAvailableTask() {
        if !aiIsConfigured && !capability.searchesLibrary { capability = .librarySearch }
    }

    // MARK: - Discovery workspace

    private var workspaceHeader: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    workspaceBadge.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: Theme.Spacing.md)
                    workspaceActions
                }
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    workspaceBadge
                    workspaceActions
                }
            }
            Text(aiIsConfigured ? "What do you want to build?" : "Find something to watch")
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(Theme.Colors.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)
            Text(aiIsConfigured
                 ? "Build collections and watch orders from a plain-language prompt."
                 : "Search the movies and shows already in your library.")
                .font(.subheadline)
                .foregroundStyle(Theme.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var workspaceBadge: some View {
        Label("Nova AI", systemImage: "sparkles")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.Colors.accent)
    }

    private var capabilityPicker: some View {
        Menu {
            Picker("AI task", selection: $capability) {
                ForEach(AISearchService.Capability.Category.allCases) { category in
                    Section(category.rawValue) {
                        ForEach(AISearchService.Capability.allCases.filter { $0.category == category }) { cap in
                            Label(cap.rawValue, systemImage: cap.systemImage)
                                .tag(cap)
                                .disabled(!aiIsConfigured && !cap.searchesLibrary)
                        }
                    }
                }
            }
        } label: {
            Label(capability.rawValue, systemImage: capability.systemImage)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(NovaChipButtonStyle(providesSurface: true))
        .accessibilityLabel("AI task, \(capability.rawValue)")
        .accessibilityIdentifier("nova.ai.task")
        .disabled(state == .working)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Text(capability.searchesLibrary ? "Search your library" : (capability == .buildCollection ? "Build a collection" : "Ask Nova"))
                .font(.headline)
                .foregroundStyle(Theme.Colors.textPrimary)
                .accessibilityAddTraits(.isHeader)
            HStack(alignment: .top, spacing: Theme.Spacing.sm) {
                TextField("Prompt", text: $prompt, prompt: Text(promptPlaceholder)
                    .foregroundStyle(Theme.Colors.textSecondary), axis: .vertical)
                    .focused($promptFocused)
                    .font(.title3)
                    .lineLimit(2...5)
                    .submitLabel(capability == .buildCollection ? .done : .search)
                    .onSubmit {
                        if capability == .buildCollection { promptFocused = false } else { run() }
                    }
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .accessibilityLabel(capability.searchesLibrary ? "Library search prompt" : "Ask Nova prompt")
                    .accessibilityIdentifier("nova.ai.prompt")
                if !prompt.isEmpty {
                    Button { prompt = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Theme.Colors.textTertiary)
                    }
                    .buttonStyle(NovaIconButtonStyle())
                    .accessibilityLabel("Clear prompt")
                }
            }
            .padding(Theme.Spacing.md)
            .background(Theme.Colors.backgroundElevated, in: RoundedRectangle(cornerRadius: 16))
            ViewThatFits(in: .horizontal) {
                HStack {
                    capabilityPicker.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: Theme.Spacing.md)
                    submitButton.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    capabilityPicker
                    submitButton
                }
            }
        }
        .padding(Theme.Spacing.lg)
        .background {
            RoundedRectangle(cornerRadius: 26)
                .fill(Theme.Colors.card)
                .overlay {
                    RoundedRectangle(cornerRadius: 26)
                        .fill(Theme.Colors.cardGradient)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 26)
                        .strokeBorder(Theme.Colors.accent.opacity(promptFocused ? 0.75 : 0.24), lineWidth: 1)
                }
        }
    }

    private var submitButton: some View {
        Button { run() } label: {
            Label(capability.searchesLibrary ? "Search" : (capability == .buildCollection
                      ? (AISearchService.requestedCollectionCount(in: prompt) == 1 ? "Build & Save" : "Preview Collections")
                      : "Find picks"),
                  systemImage: capability.searchesLibrary ? "magnifyingglass" : "arrow.up")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(Theme.Colors.onAccent)
                .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.borderedProminent)
        .tint(Theme.Colors.accent)
        .accessibilityIdentifier("nova.ai.submit")
        .disabled(state == .working || (!aiIsConfigured && !capability.searchesLibrary)
                  || (prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && capability != .surpriseMe))
    }

    private var promptPlaceholder: String {
        if capability == .buildCollection { return "Build me a collection of Marvel movies in order" }
        return capability.searchesLibrary && !aiIsConfigured ? "Try a movie or show title" : capability.placeholder
    }

    private var suggestionChips: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text("Try a prompt")
                .font(.headline)
                .foregroundStyle(Theme.Colors.textPrimary)
                .accessibilityAddTraits(.isHeader)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 205), spacing: Theme.Spacing.sm)],
                      alignment: .leading, spacing: Theme.Spacing.sm) {
                ForEach(suggestions, id: \.self) { suggestion in
                    Button {
                        useSuggestion(suggestion)
                    } label: {
                        HStack(alignment: .top, spacing: Theme.Spacing.sm) {
                            Image(systemName: "arrow.up.left")
                                .foregroundStyle(Theme.Colors.accent)
                                .accessibilityHidden(true)
                            Text(suggestion)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.Colors.textPrimary)
                        .padding(Theme.Spacing.md)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    }
                    .buttonStyle(NovaListRowStyle())
                    .accessibilityHint("Runs this search")
                }
            }
        }
    }

    private func useSuggestion(_ suggestion: String) {
        prompt = suggestion
        if capability == .buildCollection { promptFocused = true } else { run() }
    }

    private var followUpPrompts: some View {
        Menu {
            ForEach(suggestions, id: \.self) { suggestion in
                Button(suggestion) {
                    useSuggestion(suggestion)
                }
            }
        } label: {
            Label("Try another prompt", systemImage: "lightbulb")
                .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(NovaChipButtonStyle(providesSurface: true))
    }

    // MARK: - Results

    @ViewBuilder
    private var resultsSection: some View {
        switch state {
        case .idle:
            EmptyView()
        case .working:
            HStack(spacing: Theme.Spacing.md) {
                ProgressView().tint(Theme.Colors.accent)
                Text(capability.searchesLibrary ? "Searching your library…" : (capability == .buildCollection ? "Building your collection…" : "Building your picks…"))
                    .font(.appFont(18))
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            .padding(.top, Theme.Spacing.lg)
        case .results:
            if let savedBuild {
                savedCollectionCard(savedBuild.collection, suggested: savedBuild.suggested)
            } else {
                standardResults
            }
        case .empty:
            ContentStateView(state: .empty(
                systemImage: "sparkles",
                title: "No matches",
                message: capability.searchesLibrary
                    ? "Nothing in your library matched that. Try different words."
                    : "AI couldn't turn that into titles we could find. Try rephrasing."))
                .frame(height: 320)
        case .saveError(let msg):
            ContentStateView(state: .error(
                title: "Collection not saved",
                message: msg,
                actionTitle: "Build & Save Again",
                action: { run() }))
                .frame(height: 320)
        case .error(let msg):
            ContentStateView(state: .error(
                title: "AI search unavailable",
                message: msg,
                actionTitle: "Set Up AI",
                action: { opensAISettings = true }))
                .frame(height: 320)
        }
    }

    @ViewBuilder private var standardResults: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            if !lastPrompt.isEmpty {
                Text("Results for “\(lastPrompt)”")
                    .font(.appFont(20, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textPrimary)
            }
            if !collectionSuggestions.isEmpty {
                collectionProposalSection
            } else if !capability.searchesLibrary {
                saveActions
                LazyVGrid(columns: columns, spacing: Theme.Spacing.lg) {
                    ForEach(catalogResults) { item in
                        NavigationLink(value: item) {
                            catalogCard(item)
                        }
                        .buttonStyle(NovaArtworkButtonStyle())
                        .overlay(alignment: .topTrailing) {
                            quickAddButton(item)
                        }
                    }
                }
            } else {
                LazyVGrid(columns: columns, spacing: Theme.Spacing.lg) {
                    ForEach(libraryResults) { item in
                        MediaCard(item: library.item(id: item.id) ?? item, artworkScope: .ai) { playerItem = item }
                            .contextMenu {
                                Button("Edit Details", systemImage: "pencil") { editItem = item }
                            }
                    }
                }
            }
        }
    }

    private func savedCollectionCard(_ collection: MediaCollection, suggested: Int) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Label("Saved to Library → Collections", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.Colors.accent)
            Text(collection.name).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            Text("\(collection.count) catalog matches, in watch order.")
                .foregroundStyle(Theme.Colors.textSecondary)
            if collection.count < suggested {
                Text("Some suggestions couldn’t be matched and weren’t added.")
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            Text("Each build can add up to 24 titles. Check your collection for gaps.")
                .font(.footnote).foregroundStyle(Theme.Colors.textSecondary)
            NavigationLink(value: collection) {
                Label("Open Collection", systemImage: "rectangle.stack")
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.lg)
        .background(Theme.Colors.card, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .accessibilityIdentifier("nova.ai.savedCollection")
    }

    private var setupBanner: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Label(setupTitle, systemImage: safeMode ? "shield" : "sparkles")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.Colors.textPrimary)
            Text(setupMessage)
                .font(.footnote)
                .foregroundStyle(Theme.Colors.textSecondary)
            Button("AI & Family", systemImage: "gearshape") { opensAISettings = true }
                .font(.appFont(15, weight: .semibold))
                .buttonStyle(NovaChipButtonStyle(providesSurface: true))
        }
        .padding(Theme.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Colors.card, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
    }

    private var setupTitle: String {
        if safeMode { return "Cloud AI is paused" }
        if !suggestedProviderRaw.isEmpty { return "Review your restored AI setup" }
        return "Search your library locally"
    }

    private var setupMessage: String {
        if safeMode { return "Safe Mode keeps searches on this device." }
        if !suggestedProviderRaw.isEmpty { return "Review the suggested provider before changing your setup." }
        return "For AI picks and collections, enter your family code in Settings → AI & Family."
    }

    // MARK: - Cards

    /// A poster + title card for an AI-suggested catalog item (shared component).
    private func catalogCard(_ item: CatalogItem) -> some View {
        CatalogPosterCard(item: item)
    }

    /// One-tap add for a single AI result, without opening its detail screen.
    private func quickAddButton(_ item: CatalogItem) -> some View {
        Button {
            library.add(item.asLibraryItem())
            ToastCenter.shared.show("Added “\(item.title)”")
        } label: {
            Image(systemName: "plus")
                .font(.appFont(20, weight: .semibold))
        }
        .buttonStyle(NovaIconButtonStyle())
        .padding(6)
        .accessibilityLabel("Add \(item.title) to library")
    }

    // MARK: - Actions

    private func resetResults(clearPrompt: Bool = true) {
        requestID = UUID()
        catalogResults = []; libraryResults = []; collectionSuggestions = []
        savedBuild = nil
        state = .idle; lastPrompt = ""
        if clearPrompt { prompt = "" }
    }

    private func run() {
        let q = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state != .working else { return }
        let task = capability
        guard aiIsConfigured || task.searchesLibrary else { return }
        // Surprise Me can run with no text; everything else needs a prompt.
        guard !q.isEmpty || task == .surpriseMe else { return }
        promptFocused = false
        savedBuild = nil
        lastPrompt = q
        state = .working
        let id = UUID()
        requestID = id
        Task {
            guard requestID == id else { return }
            if task.searchesLibrary {
                let items = await env.aiSearch.searchLibrary(q, in: library.collapseToShow(library.items))
                guard requestID == id else { return }
                libraryResults = library.collapseToShow(items)
                state = libraryResults.isEmpty ? .empty : .results
            } else {
                do {
                    let requestedCollections = AISearchService.requestedCollectionCount(in: q)
                    if task == .buildCollection, requestedCollections > 1 {
                        let suggestions = try await env.aiSearch.buildCollections(
                            for: q,
                            count: requestedCollections
                        )
                        guard requestID == id else { return }
                        collectionSuggestions = suggestions
                        catalogResults = []
                        state = suggestions.isEmpty ? .empty : .results
                    } else if task == .buildCollection {
                        let built = try await env.aiSearch.buildCollection(for: q)
                        guard requestID == id else { return }
                        collectionSuggestions = []
                        catalogResults = []
                        guard !built.items.isEmpty else { state = .empty; return }
                        let proposed = built.items.map { $0.asLibraryItem() }
                        guard let saved = library.saveBuiltCollection(name: built.name, items: proposed) else {
                            state = .saveError(library.lastPersistenceError ?? "Check available storage and try again.")
                            return
                        }
                        savedBuild = (saved, built.suggestedCount)
                        state = .results
                        ToastCenter.shared.show("Saved to Library → Collections")
                    } else {
                        let items = try await env.aiSearch.run(task, userText: q, limit: 24)
                        guard requestID == id else { return }
                        catalogResults = items
                        collectionSuggestions = []
                        state = items.isEmpty ? .empty : .results
                    }
                } catch {
                    guard requestID == id else { return }
                    let msg = (error as? LocalizedError)?.errorDescription
                        ?? "Set up Nova AI in Settings → AI & Family."
                    state = .error(msg)
                }
            }
        }
    }

    private var collectionProposalSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Text("\(collectionSuggestions.count) collection previews")
                .font(.appFont(18, weight: .semibold))
                .foregroundStyle(Theme.Colors.textSecondary)
            ForEach(collectionSuggestions) { suggestion in
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.name)
                                .font(.appFont(20, weight: .semibold))
                                .foregroundStyle(Theme.Colors.textPrimary)
                            Text("\(suggestion.items.count) titles")
                                .font(.appFont(14))
                                .foregroundStyle(Theme.Colors.textSecondary)
                        }
                        Spacer()
                        Button("Dismiss") { dismissCollectionSuggestion(suggestion.id) }
                            .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                        if !library.collections.isEmpty {
                            Menu("Add to Collection") {
                                ForEach(library.collections) { collection in
                                    Button(collection.name) { saveCollectionSuggestion(suggestion, to: collection) }
                                }
                            }
                        }
                        Button("Save") { saveCollectionSuggestion(suggestion) }
                            .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Theme.Spacing.sm) {
                            ForEach(suggestion.items.prefix(6)) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    CachedAsyncImage(url: item.posterURL, maxPixel: 360) { image in
                                        image.resizable().aspectRatio(contentMode: .fill)
                                    } placeholder: {
                                        RoundedRectangle(cornerRadius: Theme.Radius.card)
                                            .fill(Theme.Colors.backgroundElevated)
                                    }
                                    .frame(width: 84, height: 126)
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
                                    Text(item.title)
                                        .font(.appFont(12, weight: .medium))
                                        .foregroundStyle(Theme.Colors.textSecondary)
                                        .lineLimit(1)
                                        .frame(width: 84, alignment: .leading)
                                }
                            }
                        }
                    }
                }
                .padding(Theme.Spacing.md)
                .background(Theme.Colors.card,
                            in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            }
        }
    }

    private func saveCollectionSuggestion(_ suggestion: AISearchService.CollectionSuggestion,
                                          to existing: MediaCollection? = nil) {
        guard let collection = existing ?? library.createCollection(name: suggestion.name, systemImage: capability.systemImage) else {
            ToastCenter.shared.show(library.lastPersistenceError ?? "Could not save collection")
            return
        }
        let items = suggestion.items.map { $0.asLibraryItem() }
        if add(items, to: collection) {
            collectionSuggestions.removeAll { $0.id == suggestion.id }
        }
    }

    @discardableResult
    private func add(_ items: [MediaItem], to collection: MediaCollection) -> Bool {
        library.add(contentsOf: items)
        let libraryKeys = Set(library.items.map(\.contentKey))
        let available = items.filter { libraryKeys.contains($0.contentKey) }
        library.addToCollection(collection.id, items: available)
        guard available.count == items.count,
              let saved = library.collections.first(where: { $0.id == collection.id }),
              Set(items.map(\.contentKey)).isSubset(of: Set(saved.contentKeys)) else {
            ToastCenter.shared.show(library.lastPersistenceError ?? "Could not save all titles")
            return false
        }
        ToastCenter.shared.show("Saved to “\(saved.name)”")
        return true
    }

    private func dismissCollectionSuggestion(_ id: UUID) {
        collectionSuggestions.removeAll { $0.id == id }
        if collectionSuggestions.isEmpty { state = .idle }
    }

    // MARK: - Save actions (build / add)

    /// Actions that turn AI results into things in the app: pin them to Home as a
    /// living AI shelf, save them as a collection, add every result to the library,
    /// or queue them all up. Building shelves and collections is one tap from here.
    @ViewBuilder private var saveActions: some View {
        if capability.producesCollection, !catalogResults.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.sm) {
                    Button {
                        saveAsShelf()
                    } label: {
                        Label("Add as Home Shelf", systemImage: "rectangle.grid.1x2")
                            .font(.appFont(15, weight: .semibold))
                    }
                    .buttonStyle(NovaChipButtonStyle(providesSurface: true))

                    Button {
                        saveAsCollection()
                    } label: {
                        Label("Save as Collection", systemImage: "rectangle.stack.badge.plus")
                            .font(.appFont(15, weight: .semibold))
                    }
                    .buttonStyle(NovaChipButtonStyle(providesSurface: true))

                    if !library.collections.isEmpty {
                        Menu("Add to Collection") {
                            ForEach(library.collections) { collection in
                                Button(collection.name) { add(resultItems(), to: collection) }
                            }
                        }
                    }

                    Button {
                        addAllToLibrary()
                    } label: {
                        Label("Add All to Library", systemImage: "plus.square.on.square")
                            .font(.appFont(15, weight: .semibold))
                    }
                    .buttonStyle(NovaChipButtonStyle(providesSurface: true))

                    Button {
                        queueAll()
                    } label: {
                        Label("Add All to Queue", systemImage: "text.badge.plus")
                            .font(.appFont(15, weight: .semibold))
                    }
                    .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                }
            }
            .padding(.bottom, Theme.Spacing.xs)
        }
    }

    /// Converts the current catalog results to library items (metadata only; a source
    /// is resolved when the user plays them).
    private func resultItems() -> [MediaItem] {
        catalogResults.map { $0.asLibraryItem() }
    }

    /// Pins the current prompt to Home as a living AI shelf. The shelf stores the
    /// specialized instruction, so it reloads fresh picks for the same idea over time.
    private func saveAsShelf() {
        let name = (lastPrompt.isEmpty ? capability.rawValue : lastPrompt).capitalized
        let shelfPrompt = capability.instruction(for: lastPrompt)
        HomeShelfStore.shared.shelves.append(
            ShelfConfig(kind: .aiShelf(prompt: shelfPrompt), title: name)
        )
        ToastCenter.shared.show("Added “\(name)” to Home")
    }

    private func saveAsCollection() {
        let name = lastPrompt.isEmpty ? capability.rawValue : lastPrompt
        guard let collection = library.createCollection(name: name, systemImage: capability.systemImage) else {
            ToastCenter.shared.show(library.lastPersistenceError ?? "Could not save collection")
            return
        }
        add(resultItems(), to: collection)
    }

    private func addAllToLibrary() {
        let items = resultItems()
        for item in items { library.add(item) }
        ToastCenter.shared.show("Added \(items.count) to your library")
    }

    private func queueAll() {
        let items = resultItems()
        for item in items {
            library.add(item)
            library.addToQueue(item)
        }
        ToastCenter.shared.show("Queued \(items.count) title\(items.count == 1 ? "" : "s")")
    }
}

// MARK: - New & Hot

/// Nova's editorial catalog destination, reached from Search now that the dedicated
/// tab once again exposes the complete AI feature directory.
struct NewAndHotView: View {
    @Binding var path: NavigationPath
    @AppStorage(AISearchService.providerKey) private var providerRaw = AISearchService.provider.rawValue
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var nav: NavigationCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var reminders = CatalogReminderStore.shared
    @StateObject private var network = NetworkConditionMonitor.shared

    @State private var trending: [CatalogItem] = []
    @State private var newThisWeek: [CatalogItem] = []
    @State private var comingSoon: [CatalogItem] = []
    @State private var popular: [CatalogItem] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var filter: NewHotFilter = .all

    private enum NewHotFilter: String, CaseIterable, Identifiable {
        case all = "Everything", movies = "Movies", shows = "TV Shows", reminders = "Reminders"
        var id: Self { self }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                Theme.Colors.appBackground.ignoresSafeArea()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.rowGap) {
                        header
                        if !network.isOnline { offlineBanner }
                        content
                    }
                    .padding(.bottom, Theme.Spacing.xl)
                }
                #if os(iOS)
                .refreshable { await load() }
                #endif
            }
            .navigationDestination(for: CatalogItem.self) { ContentDetailView(item: $0) }
        }
        .task { if trending.isEmpty { await load() } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("New & Hot")
                        .font(Theme.Font.screenTitle())
                        .screenTitleStyle()
                    Text("The titles everyone is talking about.")
                        .font(.appFont(17))
                        .foregroundStyle(Theme.Colors.textSecondary)
                }
                Spacer()
                Image(systemName: "sparkles")
                    .font(.appFont(22, weight: .bold))
                    .foregroundStyle(Theme.Colors.accent)
                    .accessibilityHidden(true)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.sm) {
                    ForEach(NewHotFilter.allCases) { option in
                        Button(option.rawValue) { withAnimation(reduceMotion ? nil : Theme.Motion.quick) { filter = option } }
                            .buttonStyle(NewHotFilterButtonStyle(selected: filter == option))
                    }
                }
            }
            .scrollClipDisabled()
        }
        .padding(.horizontal, Theme.Spacing.edge)
        .padding(.top, Theme.Spacing.lg)
    }

    @ViewBuilder private var content: some View {
        if !env.tmdb.hasKey {
            setupState
        } else if loading && trending.isEmpty {
            newHotSkeleton
        } else if let errorMessage, trending.isEmpty {
            retryState(errorMessage)
        } else if filter == .reminders {
            let saved = filtered((trending + newThisWeek + comingSoon + popular).uniquedCatalog)
                .filter { reminders.contains($0) }
            if saved.isEmpty {
                EmptyStateView(systemImage: "bell", title: "No reminders yet",
                               message: "Choose Remind Me on a coming-soon title and it will appear here.")
            } else {
                posterGrid(title: "My Reminders", items: saved)
            }
        } else {
            if let hero = filtered(trending).first { editorialHero(hero) }
            rankedRow(Array(filtered(trending).prefix(10)))
            reminderRow(title: "Coming Soon", items: filtered(comingSoon))
            posterRow(title: "New This Week", items: filtered(newThisWeek))
            posterRow(title: "Popular on Nova", items: filtered(popular))
        }
    }

    private var offlineBanner: some View {
        Label("You're offline — showing the catalog already loaded on this device.", systemImage: "wifi.slash")
            .font(.appFont(15, weight: .semibold))
            .foregroundStyle(.white)
            .padding(Theme.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Colors.iconGraphite.opacity(0.8), in: RoundedRectangle(cornerRadius: Theme.Radius.button))
            .padding(.horizontal, Theme.Spacing.edge)
    }

    private var setupState: some View {
        EmptyStateView(systemImage: "film.stack", title: "Unlock New & Hot",
                       message: "Add a free TMDB key in Settings to load current movies, shows, artwork, and release picks.",
                       actionTitle: "Open Settings", actionSystemImage: "gearshape") {
            nav.selection = .settings
        }
    }

    private var newHotSkeleton: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            RoundedRectangle(cornerRadius: Theme.Radius.largeCard)
                .fill(Theme.Colors.card).frame(height: Theme.isCompact ? 330 : 460).shimmering()
            ForEach(0..<2, id: \.self) { _ in
                HStack(spacing: Theme.Spacing.md) {
                    ForEach(0..<4, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: Theme.Radius.card)
                            .fill(Theme.Colors.card)
                            .frame(width: Theme.CardSize.posterWidth * 0.78,
                                   height: Theme.CardSize.posterHeight * 0.78)
                    }
                }.shimmering()
            }
        }.padding(.horizontal, Theme.Spacing.edge)
    }

    private func retryState(_ message: String) -> some View {
        EmptyStateView(systemImage: "exclamationmark.arrow.triangle.2.circlepath", title: "Couldn't refresh",
                       message: message, actionTitle: "Try Again", actionSystemImage: "arrow.clockwise") {
            Task { await load() }
        }
    }

    private func editorialHero(_ item: CatalogItem) -> some View {
        ZStack(alignment: .bottomLeading) {
            CachedAsyncImage(url: item.backdropURL ?? item.posterURL, maxPixel: 1600) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: { Rectangle().fill(Theme.Colors.card).shimmering() }
            .frame(maxWidth: .infinity).frame(height: Theme.isCompact ? 360 : 500).clipped()
            LinearGradient(colors: [.clear, Theme.Colors.background.opacity(0.47), Theme.Colors.background], startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .leading, endPoint: .trailing)
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                Text("TOP PICK IN NEW & HOT").font(.appFont(13, weight: .black)).tracking(1.1).foregroundStyle(Theme.Colors.accent)
                Text(item.title).font(.appFont(42, weight: .black)).lineLimit(2).minimumScaleFactor(0.65)
                Text(item.overview ?? "A standout pick for your next watch.")
                    .font(.appFont(16)).foregroundStyle(Theme.Colors.textSecondary).lineLimit(3)
                NavigationLink(value: item) {
                    Label("More Info", systemImage: "info.circle.fill")
                        .font(.appFont(17, weight: .bold))
                }.buttonStyle(FocusableButtonStyle(prominent: true))
            }
            .frame(maxWidth: Theme.isCompact ? .infinity : 620, alignment: .leading)
            .padding(Theme.Spacing.edge)
        }
        .frame(height: Theme.isCompact ? 360 : 500)
        .clipped()
    }

    private func rankedRow(_ items: [CatalogItem]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            sectionTitle("Top 10 Today")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        NavigationLink(value: item) {
                            HStack(alignment: .bottom, spacing: -18) {
                                Text("\(index + 1)")
                                    .font(.system(size: Theme.CardSize.posterHeight * 0.62, weight: .black, design: .rounded))
                                    .foregroundStyle(.black)
                                    .overlay(Text("\(index + 1)").font(.system(size: Theme.CardSize.posterHeight * 0.62, weight: .black, design: .rounded)).strokeText(color: .white.opacity(0.72), width: 1.5))
                                CatalogPosterCard(item: item, scale: 0.82)
                            }
                        }.buttonStyle(NovaArtworkButtonStyle()).accessibilityLabel("Number \(index + 1), \(item.title)")
                    }
                }.padding(.horizontal, Theme.Spacing.edge)
            }.scrollClipDisabled()
        }
    }

    private func posterRow(title: String, items: [CatalogItem]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            sectionTitle(title)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Theme.Spacing.md) {
                    ForEach(items) { item in
                        NavigationLink(value: item) { CatalogPosterCard(item: item, scale: 0.82) }
                            .buttonStyle(NovaArtworkButtonStyle())
                    }
                }.padding(.horizontal, Theme.Spacing.edge)
            }.scrollClipDisabled()
        }
    }

    private func reminderRow(title: String, items: [CatalogItem]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            sectionTitle(title)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Spacing.md) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                            NavigationLink(value: item) { CatalogPosterCard(item: item, scale: 0.82) }
                                .buttonStyle(NovaArtworkButtonStyle())
                            Button { reminders.toggle(item); Haptics.selection() } label: {
                                Label(reminders.contains(item) ? "Reminder Set" : "Remind Me",
                                      systemImage: reminders.contains(item) ? "bell.fill" : "bell")
                                    .font(.appFont(14, weight: .bold))
                            }.buttonStyle(NewHotFilterButtonStyle(selected: reminders.contains(item)))
                        }
                    }
                }.padding(.horizontal, Theme.Spacing.edge)
            }.scrollClipDisabled()
        }
    }

    private func posterGrid(title: String, items: [CatalogItem]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            sectionTitle(title)
            LazyVGrid(columns: Theme.posterGridColumns, spacing: Theme.Spacing.lg) {
                ForEach(items) { item in
                    NavigationLink(value: item) { CatalogPosterCard(item: item, scale: 0.82) }
                        .buttonStyle(NovaArtworkButtonStyle())
                }
            }.padding(.horizontal, Theme.Spacing.edge)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(Theme.Font.sectionTitle()).foregroundStyle(.white)
            .padding(.horizontal, Theme.Spacing.edge)
            .accessibilityAddTraits(.isHeader)
    }

    private func filtered(_ items: [CatalogItem]) -> [CatalogItem] {
        switch filter {
        case .movies: return items.filter { $0.contentID.type == .movie }
        case .shows: return items.filter { $0.contentID.type == .series }
        case .all, .reminders: return items
        }
    }

    @MainActor private func load() async {
        guard env.tmdb.hasKey else { loading = false; return }
        loading = true
        errorMessage = nil
        do {
            async let movies = env.tmdb.trendingMovies()
            async let shows = env.tmdb.trendingShows()
            async let currentMovies = env.tmdb.nowPlayingMovies()
            async let currentShows = env.tmdb.airingTodayShows()
            async let upcomingMovies = env.tmdb.upcomingMovies()
            async let upcomingShows = env.tmdb.onTheAirShows()
            async let popularMovies = env.tmdb.popularMovies()
            async let popularShows = env.tmdb.popularShows()
            trending = try await (movies + shows).uniquedCatalog
            newThisWeek = try await (currentMovies + currentShows).uniquedCatalog
            comingSoon = try await (upcomingMovies + upcomingShows).uniquedCatalog
            popular = try await (popularMovies + popularShows).uniquedCatalog
        } catch {
            errorMessage = error.localizedDescription
        }
        loading = false
    }
}

@MainActor
private final class CatalogReminderStore: ObservableObject {
    static let shared = CatalogReminderStore()
    @Published private(set) var keys: Set<String>
    private let defaultsKey = "nova.catalog.reminders"
    private init() { keys = Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []) }
    func contains(_ item: CatalogItem) -> Bool { keys.contains(item.id) }
    func toggle(_ item: CatalogItem) {
        if keys.contains(item.id) { keys.remove(item.id) } else { keys.insert(item.id) }
        UserDefaults.standard.set(Array(keys).sorted(), forKey: defaultsKey)
    }
}

private struct NewHotFilterButtonStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        NovaChipButtonStyle(selected: selected, providesSurface: true)
            .makeBody(configuration: configuration)
            .font(.appFont(15, weight: .bold))
    }
}

private extension Array where Element == CatalogItem {
    var uniquedCatalog: [CatalogItem] {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }
}

private extension View {
    func strokeText(color: Color, width: CGFloat) -> some View {
        self.shadow(color: color, radius: 0, x: width, y: 0)
            .shadow(color: color, radius: 0, x: -width, y: 0)
            .shadow(color: color, radius: 0, x: 0, y: width)
            .shadow(color: color, radius: 0, x: 0, y: -width)
    }
}
