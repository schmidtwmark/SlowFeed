import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct SavedPostsView: View {
    @Environment(AppState.self) private var appState
    @Namespace private var imageNamespace
    @State private var viewerImages: [PostMedia] = []
    @State private var viewerIndex: Int = 0
    @State private var showViewer = false
    @State private var readerPost: DigestPost?
    @State private var showAddLinkSheet = false

    private func openImageViewer(images: [PostMedia], index: Int) {
        viewerImages = images
        viewerIndex = index
        #if os(iOS)
        showViewer = true
        #else
        withAnimation(.easeOut(duration: 0.22)) { showViewer = true }
        #endif
    }

    var body: some View {
        ZStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("Saved Posts")
                            .font(.title2)
                            .fontWeight(.semibold)
                        Spacer()
                        Text("\(totalCount) saved")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding()

                    Divider()

                    if appState.savedPostGroups.isEmpty {
                        ContentUnavailableView(
                            "No Saved Posts",
                            systemImage: "bookmark",
                            description: Text("Long-press or right-click a post to save it, use the Share Sheet from another app, or tap the link button above to paste a URL.")
                        )
                        .padding(.top, 40)
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(chronologicalPosts) { saved in
                                HStack {
                                    SourceBadge(source: saved.source)
                                    Spacer()
                                    if let savedAt = saved.post.savedAt {
                                        Text("Saved \(savedAt.formatted(.relative(presentation: .named)))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal)
                                .padding(.top, 8)

                                if saved.source == .bluesky || saved.source == .mastodon {
                                    // Includes its own trailing Divider
                                    BlueskyThreadedView(posts: [saved.post], source: saved.source, digestId: nil, imageNamespace: imageNamespace, onSelectImage: openImageViewer)
                                } else {
                                    PostView(
                                        post: saved.post,
                                        source: saved.source,
                                        digestId: nil,
                                        imageNamespace: imageNamespace,
                                        onSelectImage: openImageViewer,
                                        quotedPost: saved.post.quotedPost,
                                        onOpenReader: saved.source == .rss ? { readerPost = $0 } : nil
                                    )
                                    Divider()
                                }
                            }
                        }
                    }
                }
            }
            .refreshable {
                await appState.loadSavedPosts()
            }
            .allowsHitTesting(!showViewer && readerPost == nil)

            #if os(macOS)
            if showViewer {
                ImageViewerOverlay(
                    images: viewerImages,
                    currentIndex: $viewerIndex,
                    namespace: imageNamespace,
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.18)) { showViewer = false }
                    }
                )
            }

            // macOS: full-pane overlay (never push WKWebView onto NavigationStack).
            if let readerPost {
                RSSReaderView(post: readerPost, onBack: {
                    withAnimation(.easeOut(duration: 0.18)) { self.readerPost = nil }
                })
                .transition(.move(edge: .trailing))
                .zIndex(2)
            }
            #endif
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showViewer) {
            ImageViewerOverlay(
                images: viewerImages,
                currentIndex: $viewerIndex,
                namespace: imageNamespace,
                onDismiss: { showViewer = false }
            )
        }
        .sheet(item: $readerPost) { post in
            NavigationStack {
                RSSReaderView(post: post)
            }
        }
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showAddLinkSheet = true
                } label: {
                    Label("Save Link", systemImage: "link.badge.plus")
                }
                .help("Paste a link to save")
            }
        }
        .sheet(isPresented: $showAddLinkSheet) {
            SaveLinkSheet()
        }
        .task {
            await appState.loadSavedPosts()
        }
    }

    private struct SavedPost: Identifiable {
        let source: SourceType
        let post: DigestPost
        var id: String { post.postId }
    }

    /// All saved posts across sources, most recently saved first. The server
    /// groups by source (each group already newest-first), so merge and re-sort.
    private var chronologicalPosts: [SavedPost] {
        appState.savedPostGroups
            .flatMap { group in group.posts.map { SavedPost(source: group.source, post: $0) } }
            .sorted { ($0.post.savedAt ?? .distantPast) > ($1.post.savedAt ?? .distantPast) }
    }

    private var totalCount: Int {
        appState.savedPostGroups.reduce(0) { $0 + $1.posts.count }
    }
}

// MARK: - Save Link Sheet

private struct SaveLinkSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var titleText = ""
    @State private var isSaving = false
    @State private var errorMessage: String?
    @FocusState private var urlFocused: Bool

    private var canSubmit: Bool {
        !isSaving && AppState.normalizeLinkInput(urlText) != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        TextField("https://example.com/article", text: $urlText)
                            #if os(iOS)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                            .focused($urlFocused)
                            .onSubmit {
                                if canSubmit { submit() }
                            }

                        #if os(iOS)
                        PasteButton(payloadType: String.self) { strings in
                            if let pasted = strings.first {
                                applyPastedText(pasted)
                            }
                        }
                        .labelStyle(.iconOnly)
                        #else
                        Button {
                            if let pasted = NSPasteboard.general.string(forType: .string) {
                                applyPastedText(pasted)
                            }
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                        }
                        .help("Paste from clipboard")
                        #endif
                    }

                    TextField("Title (optional — fetched automatically)", text: $titleText)
                        .onSubmit {
                            if canSubmit { submit() }
                        }
                } header: {
                    Text("Link")
                } footer: {
                    Text("Slowfeed fetches the page title, summary, and preview image automatically.")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Save Link")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save") { submit() }
                            .disabled(!canSubmit)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 220)
        #else
        .presentationDetents([.medium])
        #endif
        .onAppear {
            #if os(macOS)
            if urlText.isEmpty,
               let pasted = NSPasteboard.general.string(forType: .string),
               let normalized = AppState.normalizeLinkInput(pasted) {
                urlText = normalized
            }
            #endif
            urlFocused = true
        }
    }

    private func applyPastedText(_ pasted: String) {
        errorMessage = nil
        if let normalized = AppState.normalizeLinkInput(pasted) {
            urlText = normalized
        } else {
            urlText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func submit() {
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        let link = urlText
        let title = titleText
        Task {
            do {
                _ = try await appState.saveLink(url: link, title: title)
                await MainActor.run {
                    isSaving = false
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    isSaving = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
