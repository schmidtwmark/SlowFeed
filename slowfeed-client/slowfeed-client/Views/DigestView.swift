import SwiftUI
import AVKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Conditional View Modifier

extension View {
    /// Applies `transform` only when `condition` is true. Used by thumbnail
    /// views to conditionally attach `matchedGeometryEffect`.
    @ViewBuilder
    func `if`<Content: View>(_ condition: Bool, transform: (Self) -> Content) -> some View {
        if condition { transform(self) } else { self }
    }
}

// MARK: - Cached Image Loader (replaces AsyncImage for reliability)

#if os(macOS)
typealias PlatformImage = NSImage
#else
typealias PlatformImage = UIImage
#endif

/// Lightweight, never-evicted session cache of measured media aspect ratios
/// (`width / height`). Decoded bitmaps in `ImageCache` can be evicted under
/// memory pressure and `LazyVStack` resets local `@State` when rows scroll
/// off-screen; keeping the 8-byte aspect ratio here ensures scrolling back up
/// renders every image, video, and link card at its exact height on frame 0.
final class MediaAspectCache: @unchecked Sendable {
    static let shared = MediaAspectCache()

    private let lock = NSLock()
    private var ratios: [URL: CGFloat] = [:]

    func aspectRatio(for url: URL) -> CGFloat? {
        lock.lock()
        defer { lock.unlock() }
        return ratios[url]
    }

    func store(_ ratio: CGFloat, for url: URL) {
        guard ratio.isFinite, ratio > 0 else { return }
        lock.lock()
        ratios[url] = ratio
        lock.unlock()
    }

    func store(size: CGSize, for url: URL) {
        guard size.width > 0, size.height > 0 else { return }
        store(size.width / size.height, for: url)
    }
}

final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSURL, PlatformImage>()

    init() {
        cache.countLimit = 300
    }

    func image(for url: URL) -> PlatformImage? {
        cache.object(forKey: url as NSURL)
    }

    func store(_ image: PlatformImage, for url: URL) {
        cache.setObject(image, forKey: url as NSURL)
        MediaAspectCache.shared.store(size: image.size, for: url)
    }
}

struct CachedImage<Placeholder: View>: View {
    let url: URL?
    let placeholder: () -> Placeholder

    @State private var image: PlatformImage?

    init(url: URL?, @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.url = url
        self.placeholder = placeholder
        // Seed synchronously from the in-memory NSCache so returning to an
        // already-viewed feed renders every cached image at its true aspect
        // ratio on frame 0 instead of flashing a 4/3 placeholder and shifting
        // scroll height after restore.
        _image = State(initialValue: url.flatMap { ImageCache.shared.image(for: $0) })
    }

    var body: some View {
        Group {
            if let image {
                #if os(macOS)
                Image(nsImage: image)
                    .resizable()
                #else
                Image(uiImage: image)
                    .resizable()
                #endif
            } else {
                // Wrap the placeholder in a ZStack with a zero-size clear view
                // so SwiftUI always mounts a concrete node and fires `.task(id: url)`.
                // Without this, callers passing `{ EmptyView() }` (like LinkCardView
                // and EmbedView.linkCardView) never trigger `.task` because `Group`
                // drops modifiers when its body is `EmptyView`.
                ZStack {
                    Color.clear.frame(width: 0, height: 0)
                    placeholder()
                }
            }
        }
        // .task(id: url) reruns whenever the URL prop changes (e.g. the
        // gallery viewer swapping pages). The download itself is owned by
        // the shared ImageLoader actor, NOT this task — so if SwiftUI
        // cancels this .task (scrolling a long thread, body re-eval), the
        // fetch keeps going and caches, and a later re-task picks it up.
        // There's deliberately no permanent "failed" state: a nil result
        // just leaves the placeholder. While the view stays on screen we
        // retry on a slow cadence (the loader's failure TTL gates actual
        // network attempts); Task.sleep throws on cancellation, so the
        // loop dies with the row.
        .task(id: url) {
            guard let url else { return }
            image = ImageCache.shared.image(for: url)
            var attempt = 0
            while image == nil, !Task.isCancelled, attempt < 4 {
                image = await ImageLoader.shared.image(for: url)
                if image != nil { break }
                attempt += 1
                do {
                    try await Task.sleep(for: .seconds(20))
                } catch { return }
            }
        }
    }
}

enum DigestInitialScrollState: Equatable {
    case top
    case bottom
    case offsetY(CGFloat)
    case postId(String)
}

struct DigestView: View {
    let digest: Digest
    let initialScrollState: DigestInitialScrollState

    @Environment(AppState.self) private var appState
    @Environment(\.openURL) private var openURL
    @FocusState private var isFocused: Bool
    @Namespace private var imageNamespace
    @State private var viewerImages: [PostMedia] = []
    @State private var viewerIndex: Int = 0
    @State private var showViewer = false
    @State private var debugJSON: String?

    private struct ScrollMetrics: Equatable {
        let progress: Double
        let isAtBottom: Bool
        let isScrollable: Bool
        let distanceFromBottom: CGFloat
        let offsetFromTop: CGFloat
    }

    @State private var scrollPosition: ScrollPosition
    /// Remains true while a finished digest is being held flush at the bottom
    /// on open (including through any lazy row / image layout growth) until
    /// the user actually interacts with the scroll view or keyboard nav.
    @State private var pinnedToBottom: Bool
    /// False until the user drags/scrolls or navigates via keyboard/buttons,
    /// preventing initial layout callbacks from clobbering saved state.
    @State private var hasUserInteracted = false
    /// Tracks whether the viewport is currently sitting at the bottom edge so
    /// top-anchored `viewID` updates don't overwrite the saved bottom state.
    @State private var isCurrentlyAtBottom: Bool
    /// Identifier-only navigation target for the RSS reader. Holding the
    /// post ID (not the class) keeps Hashable conformance trivial and
    /// avoids re-pushing on view re-evaluation.
    @State private var readerPostId: String?
    /// Group IDs of previously-seen Bluesky/Mastodon reply runs that the user
    /// has tapped to expand. Owned here (outside `ScrollView`/`LazyVStack`) so
    /// expanding a group updates the top-level `ForEach` data array directly
    /// instead of toggling a nested `ForEach` inside a lazy stack.
    @State private var expandedCollapsedGroupIds: Set<String> = []

    init(digest: Digest, initialScrollState: DigestInitialScrollState = .top) {
        self.digest = digest
        self.initialScrollState = initialScrollState
        switch initialScrollState {
        case .top:
            _scrollPosition = State(initialValue: ScrollPosition(idType: String.self))
            _pinnedToBottom = State(initialValue: false)
            _isCurrentlyAtBottom = State(initialValue: false)
        case .bottom:
            _scrollPosition = State(initialValue: ScrollPosition(idType: String.self, edge: .bottom))
            _pinnedToBottom = State(initialValue: true)
            _isCurrentlyAtBottom = State(initialValue: true)
        case .offsetY(let y):
            _scrollPosition = State(initialValue: ScrollPosition(idType: String.self, y: y))
            _pinnedToBottom = State(initialValue: false)
            _isCurrentlyAtBottom = State(initialValue: false)
        case .postId(let id):
            _scrollPosition = State(initialValue: ScrollPosition(id: id, anchor: .top))
            _pinnedToBottom = State(initialValue: false)
            _isCurrentlyAtBottom = State(initialValue: false)
        }
    }

    /// Compute the initial scroll target synchronously before `DigestView`
    /// mounts so `ScrollPosition` and `.defaultScrollAnchor` take effect on
    /// frame 0 with zero jump from the top.
    static func initialScrollState(for digest: Digest, appState: AppState) -> DigestInitialScrollState {
        let ids = orderedPostIds(for: digest)
        guard !ids.isEmpty else { return .top }

        if let pending = appState.pendingScrollPostId, ids.contains(pending) {
            return .postId(pending)
        }
        if appState.shouldRestoreToBottom(for: digest, lastPostId: ids.last) {
            return .bottom
        }
        if let savedY = appState.savedScrollOffsetY(for: digest), savedY > 1 {
            return .offsetY(savedY)
        }
        if let savedPostId = resolvePostId(appState.savedScrollPostId(for: digest), in: ids) {
            return .postId(savedPostId)
        }
        return .top
    }

    private static func orderedPostIds(for digest: Digest) -> [String] {
        guard let posts = digest.posts else { return [] }
        if digest.source == .bluesky || digest.source == .mastodon {
            var seen = Set<String>()
            return posts
                .flatMap { flattenThread($0) }
                .map(\.post.postId)
                .filter { seen.insert($0).inserted }
        } else if digest.source == .reddit || digest.source == .discord {
            return GroupedPostsView.orderedGroups(posts: posts, source: digest.source)
                .flatMap(\.posts)
                .map(\.postId)
        } else {
            return posts.map(\.postId)
        }
    }

    private static func resolvePostId(_ raw: String?, in ids: [String]) -> String? {
        guard let raw else { return nil }
        if ids.contains(raw) { return raw }
        if let idx = raw.lastIndex(of: "_"),
           raw[raw.index(after: idx)...].allSatisfy(\.isNumber) {
            let stripped = String(raw[..<idx])
            if ids.contains(stripped) { return stripped }
        }
        return nil
    }

    private var scrolledPostId: String? {
        scrollPosition.viewID(type: String.self)
    }

    /// Whether this source carries threaded replies (Bluesky + Mastodon).
    private var isThreadedSource: Bool {
        digest.source == .bluesky || digest.source == .mastodon
    }

    /// Posts ordered the same way `GroupedPostsView` renders them (by subreddit
    /// on Reddit, by channel + publishedAt on Discord) so j/k and skip move in
    /// visual order.
    private var visualGroupedPosts: [DigestPost] {
        guard let posts = digest.posts else { return [] }
        guard digest.source == .reddit || digest.source == .discord else { return posts }
        return GroupedPostsView.orderedGroups(posts: posts, source: digest.source).flatMap(\.posts)
    }

    /// All post IDs in visual order (including thread replies for threaded sources).
    private var allPostIds: [String] {
        guard let posts = digest.posts else { return [] }
        if isThreadedSource {
            return posts.flatMap { flattenThread($0) }.map(\.post.postId)
        } else {
            return visualGroupedPosts.map(\.postId)
        }
    }

    /// Top-level post IDs only (skips thread replies). Used for shift+nav and iOS skip button.
    private var topLevelPostIds: [String] {
        guard let posts = digest.posts else { return [] }
        if isThreadedSource {
            return posts.flatMap { flattenThread($0) }.filter(\.isThreadRoot).map(\.post.postId)
        } else {
            return visualGroupedPosts.map(\.postId)
        }
    }

    private func openImageViewer(images: [PostMedia], index: Int) {
        viewerImages = images
        viewerIndex = index
        #if os(iOS)
        // fullScreenCover animates its own presentation.
        showViewer = true
        #else
        // Plain ease, no bounce — see the onDismiss note: bouncy springs
        // wobble every co-transacted layout change, not just the overlay.
        withAnimation(.easeOut(duration: 0.22)) { showViewer = true }
        #endif
    }

    /// Trigger the RSS reader push for a given post. Wired into RSS
    /// `PostView` instances so the navigation destination registered on
    /// `DigestView` (and not inside the ForEach) does the actual push.
    private func openRSSReader(for post: DigestPost) {
        #if os(macOS)
        // Overlay-page presentation — animate the slide-in.
        withAnimation(.easeOut(duration: 0.18)) { readerPostId = post.postId }
        #else
        readerPostId = post.postId
        #endif
    }

    var body: some View {
        ZStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    DigestHeader(digest: digest)
                        .padding()
                        .contextMenu {
                            Button {
                                debugJSON = prettyJSON(digest)
                            } label: {
                                Label("Show Raw JSON", systemImage: "curlybraces")
                            }
                        }

                    Divider()

                    if let posts = digest.posts, !posts.isEmpty {
                        // .scrollTargetLayout() lets .scrollPosition($scrollPosition)
                        // on the ScrollView read the topmost visible post's ID
                        // into `scrollPosition.viewID(type: String.self)` as
                        // the user scrolls.
                        //
                        // LazyVStack, not VStack: lazy rows materialize near
                        // the viewport and avoid re-diffing the entire tree on
                        // image loads / scroll boundaries.
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if digest.source == .bluesky || digest.source == .mastodon {
                                // Threaded rendering: flattened post tree
                                // with depth indicators. Mastodon uses the
                                // same shape since `buildThreadTree` on
                                // the server produces `replies` chains.
                                BlueskyThreadedView(
                                    posts: posts,
                                    source: digest.source,
                                    digestId: digest.id,
                                    imageNamespace: imageNamespace,
                                    onSelectImage: openImageViewer,
                                    collapsePreviouslySeen: true,
                                    expandedGroupIds: expandedCollapsedGroupIds,
                                    autoExpandPostId: appState.pendingScrollPostId ?? appState.focusedPostId,
                                    onExpandGroup: { groupId in
                                        hasUserInteracted = true
                                        pinnedToBottom = false
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            _ = expandedCollapsedGroupIds.insert(groupId)
                                        }
                                    }
                                )
                            } else if digest.source == .rss {
                                // RSS items are already in reverse-chron
                                // order from the server. Flat list, no
                                // grouping by feed (every post's header
                                // chip already shows the feed title).
                                ForEach(posts) { post in
                                    DigestPostRow(
                                        post: post,
                                        source: digest.source,
                                        digestId: digest.id,
                                        imageNamespace: imageNamespace,
                                        onSelectImage: openImageViewer,
                                        onOpenReader: openRSSReader
                                    )
                                    .equatable()
                                    .id(post.postId)
                                }
                            } else if digest.source == .reddit || digest.source == .discord {
                                GroupedPostsView(posts: posts, source: digest.source, digestId: digest.id, imageNamespace: imageNamespace, onSelectImage: openImageViewer)
                            } else {
                                ForEach(posts) { post in
                                    DigestPostRow(
                                        post: post,
                                        source: digest.source,
                                        digestId: digest.id,
                                        imageNamespace: imageNamespace,
                                        onSelectImage: openImageViewer
                                    )
                                    .equatable()
                                    .id(post.postId)
                                }
                            }
                        }
                        .scrollTargetLayout()
                    } else {
                        ContentUnavailableView(
                            "No Posts",
                            systemImage: "doc.text",
                            description: Text("This digest has no posts.")
                        )
                        .padding(.top, 40)
                    }
                }
            }
            .defaultScrollAnchor(initialScrollState == .bottom ? .bottom : .top, for: .initialOffset)
            .scrollPosition($scrollPosition, anchor: .top)
            .scrollIndicators(.hidden)
            .onScrollPhaseChange { _, newPhase in
                if newPhase == .tracking || newPhase == .interacting {
                    hasUserInteracted = true
                    pinnedToBottom = false
                }
            }
            // Track how far through the digest the user has scrolled.
            // In SwiftUI's ScrollGeometry, `visibleRect` is already in content
            // coordinates with safe-area/contentInsets applied: `minY == 0` at
            // the top and `maxY == contentSize.height` at the exact bottom.
            .onScrollGeometryChange(for: ScrollMetrics.self) { geo in
                let h = geo.contentSize.height
                let scrollableHeight = h - geo.visibleRect.height
                guard h > 1, scrollableHeight > 8 else {
                    return ScrollMetrics(progress: 1.0, isAtBottom: false, isScrollable: false, distanceFromBottom: 0, offsetFromTop: 0)
                }
                let offsetFromTop = max(0, geo.visibleRect.minY)
                let distanceFromBottom = h - geo.visibleRect.maxY
                let atBottom = distanceFromBottom <= 24
                let fraction = distanceFromBottom <= 8 ? 1.0 : min(max(geo.visibleRect.maxY / h, 0), 1)
                return ScrollMetrics(
                    progress: fraction,
                    isAtBottom: atBottom,
                    isScrollable: true,
                    distanceFromBottom: distanceFromBottom,
                    offsetFromTop: offsetFromTop
                )
            } action: { oldMetrics, metrics in
                appState.recordReadProgress(digestId: digest.id, progress: metrics.progress)
                guard metrics.isScrollable else { return }

                // While restoring a finished digest to the bottom, keep it
                // flush against the bottom edge even if uncached images or
                // lazy rows expand contentSize.height after mount.
                if pinnedToBottom && !hasUserInteracted && !scrollPosition.isPositionedByUser {
                    if metrics.distanceFromBottom > 2 {
                        var t = Transaction()
                        t.disablesAnimations = true
                        withTransaction(t) {
                            scrollPosition.scrollTo(edge: .bottom)
                        }
                    }
                    return
                }

                guard hasUserInteracted || scrollPosition.isPositionedByUser else { return }
                let wasAtBottom = isCurrentlyAtBottom
                if metrics.isAtBottom {
                    isCurrentlyAtBottom = true
                    if !wasAtBottom {
                        appState.recordAtBottom(digestId: digest.id, atBottom: true, lastPostId: allPostIds.last)
                    }
                } else if wasAtBottom && metrics.offsetFromTop < oldMetrics.offsetFromTop - 4 {
                    // Only leave the "at bottom" state when the viewport actually
                    // scrolled upward — async image loads growing contentSize.height
                    // shouldn't clear it.
                    isCurrentlyAtBottom = false
                    appState.recordAtBottom(digestId: digest.id, atBottom: false)
                    appState.recordScrollOffset(digestId: digest.id, y: metrics.offsetFromTop)
                    if let current = scrolledPostId {
                        appState.saveScrollPosition(digestId: digest.id, postId: current)
                    }
                } else if !isCurrentlyAtBottom {
                    appState.recordScrollOffset(digestId: digest.id, y: metrics.offsetFromTop)
                }
            }
            .onChange(of: appState.focusedPostId) { _, newId in
                guard let newId, appState.keyboardFocusPane == .posts else { return }
                hasUserInteracted = true
                pinnedToBottom = false
                if isThreadedSource, let posts = digest.posts,
                   let groupId = BlueskyThreadedView.collapsedGroupId(containing: newId, in: posts) {
                    expandedCollapsedGroupIds.insert(groupId)
                }
                if isCurrentlyAtBottom && newId != allPostIds.last {
                    isCurrentlyAtBottom = false
                    appState.recordAtBottom(digestId: digest.id, atBottom: false)
                }
                withAnimation(.easeInOut(duration: 0.2)) {
                    scrollPosition.scrollTo(id: newId, anchor: .top)
                }
                appState.saveScrollPosition(digestId: digest.id, postId: newId)
            }
            .onAppear {
                appState.focusedPostId = nil
                if consumePendingScrollTarget() {
                    pinnedToBottom = false
                    isCurrentlyAtBottom = false
                    appState.recordAtBottom(digestId: digest.id, atBottom: false)
                }
            }
            // Posts load asynchronously after navigation — when arriving
            // from a search tap, onAppear can run while digest.posts is
            // still nil, so allPostIds is empty and the pending target
            // silently never matched. Re-check when posts land.
            .onChange(of: digest.posts?.count ?? 0) { _, _ in
                if consumePendingScrollTarget() {
                    pinnedToBottom = false
                    isCurrentlyAtBottom = false
                    appState.recordAtBottom(digestId: digest.id, atBottom: false)
                }
            }
            .allowsHitTesting(!showViewer)

            // Floating skip button (iOS).
            //
            // Tap = next root post (relative to currently-visible scroll
            // position, not the stale keyboard focus).
            // Long press = jump up — to the top of the current root if a
            // reply is on screen, else to the previous root.
            //
            // Implemented as a label + composed gesture rather than a Button
            // so we can use `LongPressGesture.exclusively(before: TapGesture)`.
            // A Button + simultaneousGesture(LongPress) fires both the tap
            // and long-press handlers on release, which produced MAR-58's
            // "snaps back forward" behavior.
            #if os(iOS)
            if !showViewer, let posts = digest.posts, !posts.isEmpty {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.title3)
                            .fontWeight(.semibold)
                            .foregroundStyle(.white)
                            .frame(width: 48, height: 48)
                            .background(.thinMaterial.opacity(0.9), in: Circle())
                            .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                            .contentShape(Circle())
                            .gesture(
                                LongPressGesture(minimumDuration: 0.4)
                                    .onEnded { _ in jumpUp() }
                                    .exclusively(before:
                                        TapGesture()
                                            .onEnded { navigateTopLevelPost(direction: 1) }
                                    )
                            )
                    }
                    .padding(.trailing, 20)
                    .padding(.bottom, 20)
                }
            }
            #endif

            // iOS presents the viewer via .fullScreenCover (below) instead of
            // an in-ZStack overlay: as a ZStack sibling, the viewer SHARES
            // layout with the post list, and its per-frame dismiss-drag kept
            // re-insetting the list (visible shake). A cover is its own
            // window-level presentation — the drag can't touch the list's
            // layout at all.
            #if os(macOS)
            if showViewer {
                ImageViewerOverlay(
                    images: viewerImages,
                    currentIndex: $viewerIndex,
                    namespace: imageNamespace,
                    onDismiss: {
                        // No bounce: a bouncy spring transaction animates every
                        // co-transacted layout change, not just the overlay.
                        withAnimation(.easeOut(duration: 0.22)) { showViewer = false }
                    }
                )
                // Fade only — and keep the overlay on top while it leaves so
                // the departing viewer never z-swaps under the list mid-fade.
                .transition(.opacity)
                .zIndex(1)
            }
            #endif

            // macOS RSS reader page — overlay, not nav push (see the
            // presentation comment below for why).
            #if os(macOS)
            if let postId = readerPostId,
               let post = digest.posts?.first(where: { $0.postId == postId }) {
                RSSReaderView(post: post, onBack: {
                    withAnimation(.easeOut(duration: 0.18)) { readerPostId = nil }
                })
                .transition(.move(edge: .trailing).combined(with: .opacity))
                .zIndex(2)
            }
            #endif
        }
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        #if os(macOS)
        .onKeyPress { keyPress in
            if showViewer { return .ignored }
            return handleKeyPress(keyPress)
        }
        #endif
        .onAppear { isFocused = true }
        // Sync scroll position → saved position when user scrolls
        .onChange(of: scrolledPostId) { _, newId in
            handleScrollChange(newId)
        }
        .sheet(item: $debugJSON) { json in
            DebugJSONView(title: "Digest JSON", json: json)
        }
        #if os(iOS)
        // See the note at the macOS overlay: a cover is layout-isolated from
        // the post list, so the swipe-to-dismiss drag can't shake it. Clear
        // presentation background keeps the fade-to-list look — the viewer's
        // own dimmed backdrop thins as you drag, revealing the list through
        // the (static) clear cover.
        .fullScreenCover(isPresented: $showViewer) {
            ImageViewerOverlay(
                images: viewerImages,
                currentIndex: $viewerIndex,
                namespace: imageNamespace,
                onDismiss: { showViewer = false }
            )
            .presentationBackground(.clear)
        }
        #endif
        // RSS reader presentation.
        //
        // iOS: pushed onto the NavigationStack (back button / swipe).
        //
        // macOS: full-pane overlay INSIDE this view (see the ZStack) — NOT
        // a navigationDestination push. Pushing a WKWebView-hosting view
        // through the nav stack inserts extra constraint-hosting
        // boundaries that ping-pong with the web view's internal Auto
        // Layout until AppKit throws (confirmed crash: recursive
        // _postWindowNeedsUpdateConstraints under
        // NSHostingView.updateConstraints, days after shipping the push).
        // The overlay keeps a single hosting boundary — the topology that
        // was stable when the reader lived in a sheet — while still
        // reading as a page with a Back button.
        #if !os(macOS)
        .navigationDestination(item: $readerPostId) { postId in
            if let post = digest.posts?.first(where: { $0.postId == postId }) {
                RSSReaderView(post: post)
            } else {
                Text("Post not found").foregroundStyle(.secondary)
            }
        }
        #endif
        .navigationTitle(digest.source.displayName)
        #if os(macOS)
        .navigationSubtitle(digest.publishedAt.formatted(date: .abbreviated, time: .shortened))
        #else
        .navigationBarTitleDisplayMode(.inline)
        // Hide the nav bar while the fullscreen image viewer is up so
        // the gallery actually fills the screen (MAR-68). The main
        // app tab bar stays visible the whole time — the SourceTabBar
        // floats above it inside the bottom safe-area inset.
        .toolbar(showViewer ? .hidden : .visible, for: .navigationBar)
        .statusBarHidden(showViewer)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            let siblings = appState.siblingDigestsInGroup
            if siblings.count > 1, !showViewer {
                SourceTabBar(siblings: siblings, currentId: digest.id) { id in
                    Task { await appState.navigateToDigest(id: id) }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
        #endif
        // Source nav pills are macOS-only — iOS handles source
        // switching via the bottom-accessory SourceTabBar on MainView.
        #if os(macOS)
        .toolbar { sourceNavToolbar }
        #endif
    }

    #if os(macOS)
    @ToolbarContentBuilder
    private var sourceNavToolbar: some ToolbarContent {
        let siblings = appState.siblingDigests
        ToolbarItem(placement: .primaryAction) {
            if let prev = siblings.prev {
                SourceNavButton(direction: .previous, sibling: prev) {
                    Task { await appState.navigateToDigest(id: prev.id) }
                }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            if let next = siblings.next {
                SourceNavButton(direction: .next, sibling: next) {
                    Task { await appState.navigateToDigest(id: next.id) }
                }
            }
        }
    }
    #endif

    #if os(macOS)
    private func handleKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        let shift = keyPress.modifiers.contains(.shift)

        switch keyPress.key {
        case .downArrow, "j":
            if appState.keyboardFocusPane == .posts {
                // Shift: skip to next top-level post (skip thread replies)
                // Normal: navigate all posts including replies
                return navigatePost(direction: 1, skipThreadReplies: shift)
            } else {
                // Shift: skip to next digest group
                if shift {
                    Task { await appState.navigateToNextRenderedGroup() }
                } else {
                    Task { await appState.navigateToNextRenderedDigest() }
                }
                return .handled
            }
        case .upArrow, "k":
            if appState.keyboardFocusPane == .posts {
                return navigatePost(direction: -1, skipThreadReplies: shift)
            } else {
                if shift {
                    Task { await appState.navigateToPreviousRenderedGroup() }
                } else {
                    Task { await appState.navigateToPreviousRenderedDigest() }
                }
                return .handled
            }
        case .leftArrow, "h":
            appState.keyboardFocusPane = .digests
            return .handled
        case .rightArrow, "l":
            appState.keyboardFocusPane = .posts
            if appState.focusedPostId == nil, let first = allPostIds.first {
                appState.focusedPostId = first
            }
            return .handled
        default:
            return .ignored
        }
    }

    private func navigatePost(direction: Int, skipThreadReplies: Bool) -> KeyPress.Result {
        let ids = skipThreadReplies ? topLevelPostIds : allPostIds
        guard !ids.isEmpty else { return .ignored }

        // Prefer the currently-visible post over the previously focused
        // one — scroll is the most recent user signal, so j/k should
        // advance from what's on screen, not from a stale keyboard
        // cursor the user has since scrolled past.
        guard let currentId = scrolledPostId ?? appState.focusedPostId else {
            appState.focusedPostId = direction > 0 ? ids.first : ids.last
            return .handled
        }

        // Find current position in the target list
        if let currentIdx = ids.firstIndex(of: currentId) {
            let newIdx = currentIdx + direction
            guard newIdx >= 0, newIdx < ids.count else { return .ignored }
            appState.focusedPostId = ids[newIdx]
        } else {
            // Current post is a reply and we're in skip mode — find the nearest top-level post
            let all = allPostIds
            guard let allIdx = all.firstIndex(of: currentId) else { return .ignored }
            if direction > 0 {
                // Find next top-level post after current position
                if let next = ids.first(where: { topId in
                    guard let topIdx = all.firstIndex(of: topId) else { return false }
                    return topIdx > allIdx
                }) {
                    appState.focusedPostId = next
                } else { return .ignored }
            } else {
                // Find previous top-level post before current position
                if let prev = ids.last(where: { topId in
                    guard let topIdx = all.firstIndex(of: topId) else { return false }
                    return topIdx < allIdx
                }) {
                    appState.focusedPostId = prev
                } else { return .ignored }
            }
        }
        return .handled
    }
    #endif

    /// Navigate to next/previous top-level post (used by iOS floating button).
    /// Prefers `scrolledPostId` over `focusedPostId` — scroll is the most
    /// recent user signal, so tapping the down-arrow after scrolling should
    /// advance from what's on screen, not from a stale keyboard focus.
    func navigateTopLevelPost(direction: Int) {
        let ids = topLevelPostIds
        guard !ids.isEmpty else { return }

        guard let currentId = scrolledPostId ?? appState.focusedPostId else {
            appState.focusedPostId = direction > 0 ? ids.first : ids.last
            return
        }

        let all = allPostIds
        if let currentIdx = all.firstIndex(of: currentId) {
            if direction > 0 {
                if let next = ids.first(where: { topId in
                    guard let topIdx = all.firstIndex(of: topId) else { return false }
                    return topIdx > currentIdx
                }) {
                    appState.focusedPostId = next
                }
            } else {
                if let prev = ids.last(where: { topId in
                    guard let topIdx = all.firstIndex(of: topId) else { return false }
                    return topIdx < currentIdx
                }) {
                    appState.focusedPostId = prev
                }
            }
        } else {
            appState.focusedPostId = direction > 0 ? ids.first : ids.last
        }
    }

    /// Long-press behavior on the floating skip button:
    /// - If the visible post is a reply (not a root), scroll to the root of
    ///   the thread it belongs to.
    /// - Otherwise, scroll to the previous root post.
    /// Matches the spec in MAR-58.
    func jumpUp() {
        let roots = topLevelPostIds
        guard !roots.isEmpty else { return }

        let currentId = scrolledPostId ?? appState.focusedPostId
        let all = allPostIds

        guard let currentId,
              let currentIdx = all.firstIndex(of: currentId) else {
            appState.focusedPostId = roots.first
            return
        }

        if !roots.contains(currentId) {
            // We're sitting on a reply. Find the most recent root at or
            // before this index — that's the root of the current thread.
            let rootBefore = roots.last(where: { rootId in
                guard let rootIdx = all.firstIndex(of: rootId) else { return false }
                return rootIdx <= currentIdx
            })
            if let rootBefore {
                appState.focusedPostId = rootBefore
                return
            }
        }

        // Already on (or above) a root — go to the previous root.
        if let prev = roots.last(where: { rootId in
            guard let rootIdx = all.firstIndex(of: rootId) else { return false }
            return rootIdx < currentIdx
        }) {
            appState.focusedPostId = prev
        }
    }

    /// Consume `appState.pendingScrollPostId` (a search-result deep-link)
    /// if it targets a post in THIS digest. Returns true when consumed.
    /// Callable from multiple triggers (appear, posts finished loading)
    /// because the target can only match once the async post load has landed.
    private func consumePendingScrollTarget() -> Bool {
        guard let target = appState.pendingScrollPostId, allPostIds.contains(target) else {
            return false
        }
        if isThreadedSource, let posts = digest.posts,
           let groupId = BlueskyThreadedView.collapsedGroupId(containing: target, in: posts) {
            expandedCollapsedGroupIds.insert(groupId)
        }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            scrollPosition.scrollTo(id: target, anchor: .top)
        }
        appState.focusedPostId = target
        appState.pendingScrollPostId = nil
        return true
    }

    /// Persist the topmost visible post for cross-launch scroll restore.
    /// Does NOT touch `appState.focusedPostId` — updating focus mid-scroll
    /// triggers the `.onChange(of: focusedPostId)` handler, which yanks the
    /// scroll view mid-gesture and feels broken.
    private func handleScrollChange(_ newId: String?) {
        guard (hasUserInteracted || scrollPosition.isPositionedByUser),
              !isCurrentlyAtBottom,
              let newId else { return }
        appState.saveScrollPosition(digestId: digest.id, postId: newId)
    }
}

// MARK: - Digest Header

struct DigestHeader: View {
    let digest: Digest

    var body: some View {
        Text(digest.publishedAt.formatted(date: .abbreviated, time: .shortened))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Compact pill button shown in the digest navigation toolbar that
/// jumps to the previous / next sibling source in the same poll-run
/// group. Icon is the sibling's source icon (so the user knows where
/// they're going); color is the source color when that sibling is
/// unread, .secondary (grayscale) when read.
struct SourceNavButton: View {
    enum Direction { case previous, next }
    let direction: Direction
    let sibling: DigestSummary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 2) {
                if direction == .previous {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                }
                Image(systemName: sourceIcon)
                    .font(.subheadline)
                if direction == .next {
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.semibold))
                }
            }
            .foregroundStyle(sibling.isRead ? Color.secondary : sourceColor)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Go to \(sibling.source.displayName)")
    }

    private var sourceIcon: String {
        switch sibling.source {
        case .reddit: return "bubble.left.and.bubble.right.fill"
        case .bluesky: return "cloud.fill"
        case .youtube: return "play.rectangle.fill"
        case .discord: return "message.fill"
        case .mastodon: return "at"
        case .rss: return "dot.radiowaves.left.and.right"
        case .link: return "link"
        }
    }

    private var sourceColor: Color {
        switch sibling.source {
        case .reddit: return .orange
        case .bluesky: return .blue
        case .youtube: return .red
        case .discord: return .purple
        case .mastodon: return .indigo
        case .rss: return .yellow
        case .link: return .teal
        }
    }
}

// MARK: - Source Badge

struct SourceBadge: View {
    let source: SourceType

    var body: some View {
        Label(source.displayName, systemImage: source.iconName)
            .font(.caption)
            .fontWeight(.medium)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(sourceColor.opacity(0.2))
            .foregroundStyle(sourceColor)
            .clipShape(Capsule())
    }

    private var sourceColor: Color {
        switch source {
        case .reddit: return .orange
        case .bluesky: return .blue
        case .youtube: return .red
        case .discord: return .purple
        case .mastodon: return .indigo
        case .rss: return .yellow
        case .link: return .teal
        }
    }
}

// MARK: - Grouped Posts View (Reddit by subreddit, Discord by channel)

private struct PostGroup: Identifiable {
    let name: String
    let posts: [DigestPost]
    var id: String { name }
}

/// Single-element `Equatable` wrapper for a post card + its trailing divider.
///
/// Wrapping both into one view gives `.scrollTargetLayout()` a clean 1-to-1
/// mapping of children to post IDs (no bare untagged `Divider()` views between
/// rows), and `Equatable` skips re-evaluating unchanged rows when `$scrollPosition`
/// crosses a post boundary while scrolling.
private struct DigestPostRow: View, Equatable {
    let post: DigestPost
    let source: SourceType
    let digestId: String?
    var imageNamespace: Namespace.ID?
    var onSelectImage: (([PostMedia], Int) -> Void)?
    var onOpenReader: ((DigestPost) -> Void)?

    static func == (lhs: DigestPostRow, rhs: DigestPostRow) -> Bool {
        lhs.post.postId == rhs.post.postId
            && lhs.source == rhs.source
            && lhs.digestId == rhs.digestId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PostView(
                post: post,
                source: source,
                digestId: digestId,
                imageNamespace: imageNamespace,
                onSelectImage: onSelectImage,
                onOpenReader: onOpenReader
            )
            Divider()
        }
    }
}

struct GroupedPostsView: View {
    private let orderedPosts: [DigestPost]
    let source: SourceType
    var digestId: String?
    var imageNamespace: Namespace.ID?
    var onSelectImage: (([PostMedia], Int) -> Void)?

    init(
        posts: [DigestPost],
        source: SourceType,
        digestId: String? = nil,
        imageNamespace: Namespace.ID? = nil,
        onSelectImage: (([PostMedia], Int) -> Void)? = nil
    ) {
        // Precompute the flat grouped ordering once in init rather than
        // rendering nested `ForEach(groups) { ForEach(group.posts) }` inside
        // `LazyVStack`. Nested ForEach inside a lazy stack causes SwiftUI to
        // estimate/materialize entire subreddit groups at once when scrolling
        // up across group boundaries, producing big viewport jumps.
        self.orderedPosts = Self.orderedGroups(posts: posts, source: source).flatMap(\.posts)
        self.source = source
        self.digestId = digestId
        self.imageNamespace = imageNamespace
        self.onSelectImage = onSelectImage
    }

    fileprivate static func orderedGroups(posts: [DigestPost], source: SourceType) -> [PostGroup] {
        var groupMap: [(key: String, posts: [DigestPost])] = []
        var seen: [String: Int] = [:]

        for post in posts {
            let groupName: String
            if source == .reddit {
                groupName = post.metadata?.subreddit.map { "r/\($0)" } ?? "Other"
            } else {
                // Discord: group by channel name
                groupName = post.metadata?.channelName ?? "General"
            }

            if let idx = seen[groupName] {
                groupMap[idx].posts.append(post)
            } else {
                seen[groupName] = groupMap.count
                groupMap.append((key: groupName, posts: [post]))
            }
        }

        return groupMap.map { PostGroup(name: $0.key, posts: source == .discord ? $0.posts.sorted { ($0.publishedAt ?? .distantPast) < ($1.publishedAt ?? .distantPast) } : $0.posts) }
    }

    var body: some View {
        // The grouping still matters for ordering (posts from the same
        // subreddit/channel stay adjacent), rendered in a single flat ForEach
        // so LazyVStack tracks each post's height individually.
        ForEach(orderedPosts) { post in
            DigestPostRow(
                post: post,
                source: source,
                digestId: digestId,
                imageNamespace: imageNamespace,
                onSelectImage: onSelectImage
            )
            .equatable()
            .id(post.postId)
        }
    }
}

// MARK: - Bluesky Threaded View

/// A flattened entry from a post tree, carrying depth info for indentation.
private struct FlatThreadItem: Identifiable {
    let post: DigestPost
    let depth: Int
    let isThreadRoot: Bool  // true for top-level posts (depth 0)
    /// True when this post already appeared in an earlier digest AND is
    /// neither the thread root nor the direct parent of a new reply.
    let isCollapsibleSeen: Bool
    /// Matches `post.postId` so `.scrollPosition(id:)` emits the same IDs that
    /// `allPostIds`, `topLevelPostIds`, and `lastReadPostId` expect.
    var id: String { post.postId }
}

/// A display element in a flattened thread list: either a single visible post
/// or a contiguous run of previously-seen intermediate posts collapsed behind
/// a tap-to-expand disclosure row.
///
/// Collapsed groups use a distinct `"collapsed-<groupId>"` ID so they never
/// collide with the expanded posts' `postId`s inside `LazyVStack` /
/// `.scrollTargetLayout()`.
private enum ThreadDisplaySegment: Identifiable {
    case post(FlatThreadItem)
    case collapsedGroup(groupId: String, items: [FlatThreadItem], depth: Int)

    var id: String {
        switch self {
        case .post(let item): return item.id
        case .collapsedGroup(let groupId, _, _): return "collapsed-\(groupId)"
        }
    }
}

/// Flattens a post tree into an ordered list with depth markers.
/// `maxDepth` is a generous recursion guard against pathological / cyclic
/// data — real threads (e.g. a 25-post Bluesky transit live-blog) must
/// render in full, so it's set well above any plausible reply chain. The
/// visual indentation is capped separately at 4 bars in BlueskyFlatPostRow
/// so deep nesting doesn't run off-screen.
private func flattenThread(_ post: DigestPost, depth: Int = 0, maxDepth: Int = 100, isRoot: Bool = true) -> [FlatThreadItem] {
    guard depth <= maxDepth else { return [] }
    let hasDirectNewReply = (post.replies ?? []).contains { $0.metadata?.previouslySeen != true }
    let isPreviouslySeen = post.metadata?.previouslySeen == true
    let isCollapsibleSeen = isPreviouslySeen && !isRoot && !hasDirectNewReply
    var items = [FlatThreadItem(
        post: post,
        depth: depth,
        isThreadRoot: isRoot,
        isCollapsibleSeen: isCollapsibleSeen
    )]
    if let replies = post.replies {
        for reply in replies {
            items.append(contentsOf: flattenThread(reply, depth: depth + 1, maxDepth: maxDepth, isRoot: false))
        }
    }
    return items
}

/// Group consecutive `isCollapsibleSeen` items into collapsed runs so a thread
/// that gained new replies shows: root → [N earlier replies] → parent → new replies.
///
/// Groups that are expanded (in `expandedGroupIds` or containing
/// `autoExpandPostId`) are spliced directly into the flat segment list as
/// individual `.post` entries so `LazyVStack`'s top-level `ForEach` always
/// produces exactly one view per element with no nested `ForEach`.
private func buildThreadSegments(
    from items: [FlatThreadItem],
    collapsePreviouslySeen: Bool,
    expandedGroupIds: Set<String> = [],
    autoExpandPostId: String? = nil
) -> [ThreadDisplaySegment] {
    guard collapsePreviouslySeen else {
        return items.map { .post($0) }
    }
    var segments: [ThreadDisplaySegment] = []
    var run: [FlatThreadItem] = []

    func flushRun() {
        guard !run.isEmpty else { return }
        let groupId = run[0].id
        let isExpanded = expandedGroupIds.contains(groupId)
            || (autoExpandPostId != nil && run.contains(where: { $0.id == autoExpandPostId }))
        if isExpanded {
            segments.append(contentsOf: run.map { .post($0) })
        } else {
            segments.append(.collapsedGroup(groupId: groupId, items: run, depth: run[0].depth))
        }
        run.removeAll(keepingCapacity: true)
    }

    for item in items {
        if item.isCollapsibleSeen {
            run.append(item)
        } else {
            flushRun()
            segments.append(.post(item))
        }
    }
    flushRun()
    return segments
}

struct BlueskyThreadedView: View {
    private let segments: [ThreadDisplaySegment]
    private let firstPostId: String?
    var source: SourceType = .bluesky
    var digestId: String?
    var imageNamespace: Namespace.ID?
    var onSelectImage: (([PostMedia], Int) -> Void)?
    var onExpandGroup: ((String) -> Void)?

    init(
        posts: [DigestPost],
        source: SourceType = .bluesky,
        digestId: String? = nil,
        imageNamespace: Namespace.ID? = nil,
        onSelectImage: (([PostMedia], Int) -> Void)? = nil,
        collapsePreviouslySeen: Bool = false,
        expandedGroupIds: Set<String> = [],
        autoExpandPostId: String? = nil,
        onExpandGroup: ((String) -> Void)? = nil
    ) {
        let flat = Self.deduplicatedFlatItems(from: posts)
        self.segments = buildThreadSegments(
            from: flat,
            collapsePreviouslySeen: collapsePreviouslySeen,
            expandedGroupIds: expandedGroupIds,
            autoExpandPostId: autoExpandPostId
        )
        self.firstPostId = flat.first?.post.postId
        self.source = source
        self.digestId = digestId
        self.imageNamespace = imageNamespace
        self.onSelectImage = onSelectImage
        self.onExpandGroup = onExpandGroup
    }

    private static func deduplicatedFlatItems(from posts: [DigestPost]) -> [FlatThreadItem] {
        let rawFlat = posts.flatMap { flattenThread($0) }
        var seenIds = Set<String>()
        return rawFlat.filter { seenIds.insert($0.post.postId).inserted }
    }

    /// Returns the collapsed group ID containing `postId`, if `postId` belongs
    /// to a collapsible previously-seen run in `posts`.
    static func collapsedGroupId(containing postId: String, in posts: [DigestPost]) -> String? {
        let flat = deduplicatedFlatItems(from: posts)
        let baseSegments = buildThreadSegments(from: flat, collapsePreviouslySeen: true)
        for segment in baseSegments {
            if case .collapsedGroup(let groupId, let items, _) = segment,
               items.contains(where: { $0.id == postId }) {
                return groupId
            }
        }
        return nil
    }

    var body: some View {
        ForEach(segments) { segment in
            switch segment {
            case .post(let item):
                VStack(alignment: .leading, spacing: 0) {
                    if item.isThreadRoot && item.post.postId != firstPostId {
                        Divider()
                    }
                    BlueskyFlatPostRow(item: item, source: source, digestId: digestId, imageNamespace: imageNamespace, onSelectImage: onSelectImage)
                        .equatable()
                }
                .id(item.post.postId)

            case .collapsedGroup(let groupId, let groupItems, let depth):
                CollapsedThreadGroupRow(items: groupItems, depth: depth) {
                    onExpandGroup?(groupId)
                }
                .id(segment.id)
            }
        }
        Divider()
    }
}

/// Compact disclosure row replacing one or more previously-seen intermediate
/// replies in a thread that gained new replies. Keeps the thread's vertical
/// guide bars continuous and expands the hidden posts in place on tap.
private struct CollapsedThreadGroupRow: View {
    let items: [FlatThreadItem]
    let depth: Int
    let onExpand: () -> Void

    private var summaryText: String {
        if items.count == 1, let first = items.first {
            let trimmedDisplayName = first.post.metadata?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let author = (trimmedDisplayName?.isEmpty == false ? trimmedDisplayName : nil) ?? first.post.author
            if let author, !author.isEmpty {
                return "1 earlier reply · \(author)"
            }
            return "1 earlier reply"
        }
        return "\(items.count) earlier replies"
    }

    var body: some View {
        Button(action: onExpand) {
            HStack(alignment: .center, spacing: 0) {
                if depth > 0 {
                    ForEach(0..<min(depth, 4), id: \.self) { _ in
                        Rectangle()
                            .fill(Color.secondary.opacity(0.3))
                            .frame(width: 2)
                            .padding(.horizontal, 8)
                    }
                }
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                    Text(summaryText)
                        .font(.caption)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.6), in: Capsule())
                .padding(.vertical, 6)
                .padding(.leading, 12)
                Spacer(minLength: 8)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel("Show \(summaryText)")
    }
}

/// Renders a single post row with depth-based indentation (non-recursive).
///
/// Equatable so SwiftUI can skip re-evaluating an unchanged row when the
/// parent re-renders (e.g. on the per-scroll-boundary `scrolledPostId`
/// update). Post content is immutable, so identity is enough — the closures
/// (`onSelectImage`) are deliberately excluded from `==`, since they're
/// recreated every parent render and would otherwise force a re-evaluation
/// of every row (a measured scroll cost). Per-post state that *should*
/// re-render (focus highlight, NSFW reveal) comes from @Observable/@State
/// inside the row, which equatability doesn't suppress.
private struct BlueskyFlatPostRow: View, Equatable {
    let item: FlatThreadItem
    var source: SourceType = .bluesky
    var digestId: String?
    var imageNamespace: Namespace.ID?
    var onSelectImage: (([PostMedia], Int) -> Void)?

    static func == (lhs: BlueskyFlatPostRow, rhs: BlueskyFlatPostRow) -> Bool {
        lhs.item.id == rhs.item.id
            && lhs.item.depth == rhs.item.depth
            && lhs.source == rhs.source
            && lhs.digestId == rhs.digestId
    }

    var body: some View {
        // .top alignment: the default (.center) vertically centers the post
        // inside the row, so any layout bug that inflates row height reads
        // as a giant blank gap ABOVE the post. Top-aligned, content stays
        // put and only trailing space can appear.
        HStack(alignment: .top, spacing: 0) {
            if item.depth > 0 {
                ForEach(0..<min(item.depth, 4), id: \.self) { _ in
                    Rectangle()
                        .fill(Color.secondary.opacity(0.3))
                        .frame(width: 2)
                        .padding(.horizontal, 8)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                PostView(post: item.post, source: source, digestId: digestId, imageNamespace: imageNamespace, onSelectImage: onSelectImage, quotedPost: item.post.quotedPost)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Inline quoted post rendered as a bubble
struct QuotedPostBubble: View {
    let post: DigestPost
    var depth: Int = 0
    var imageNamespace: Namespace.ID?
    var onSelectImage: (([PostMedia], Int) -> Void)?

    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Author
            HStack(spacing: 6) {
                if let avatarUrl = post.metadata?.avatarUrl, let url = URL(string: avatarUrl) {
                    CachedImage(url: url) { Circle().fill(.quaternary) }
                        .aspectRatio(contentMode: .fill)
                        .clipShape(Circle())
                        .frame(width: 20, height: 20)
                }
                if let displayName = post.metadata?.displayName, !displayName.isEmpty {
                    Text(displayName)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let author = post.author {
                        Text(author)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else if let author = post.author {
                    Text(author)
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer()
                if let date = post.publishedAt {
                    Text(date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            // Content
            if let content = post.content, !content.isEmpty {
                Text(content.linkified())
                    .font(.subheadline)
                    .foregroundStyle(.primary.opacity(0.8))
                    .lineLimit(8)
                    .tint(.accentColor)
            }

            // Media
            if let media = post.media, !media.isEmpty {
                MediaView(media: media, postTitle: post.title, imageNamespace: imageNamespace, onSelectImage: onSelectImage, isNSFW: post.metadata?.nsfw == true)
            }

            // Nested quoted post (cap at 2 levels)
            if let nested = post.quotedPost, depth < 2 {
                QuotedPostBubble(post: nested, depth: depth + 1, imageNamespace: imageNamespace, onSelectImage: onSelectImage)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .onTapGesture {
            if let urlStr = post.url, let url = URL(string: urlStr) {
                openURL(url)
            }
        }
    }
}


// MARK: - Link Card View

/// Preview image inside a link card / embed. Seeds synchronously from
/// `ImageCache`, reserves a stable placeholder height while loading (using
/// `MediaAspectCache` when previously measured) so cards above the viewport
/// don't pop from 0pt → 150pt during upward scrolling, and collapses cleanly
/// if the image fails to load.
private struct LinkCardImage: View {
    let url: URL
    let cornerRadius: CGFloat
    let maxHeight: CGFloat

    @State private var image: PlatformImage?
    @State private var resolved: Bool

    init(url: URL, cornerRadius: CGFloat = 6, maxHeight: CGFloat = 150) {
        self.url = url
        self.cornerRadius = cornerRadius
        self.maxHeight = maxHeight
        let cached = ImageCache.shared.image(for: url)
        _image = State(initialValue: cached)
        _resolved = State(initialValue: cached != nil)
    }

    var body: some View {
        Group {
            if let image {
                #if os(macOS)
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                    .frame(maxHeight: maxHeight)
                #else
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                    .frame(maxHeight: maxHeight)
                #endif
            } else if !resolved {
                let ratio = MediaAspectCache.shared.aspectRatio(for: url) ?? (16.0 / 9.0)
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(.quaternary)
                    .aspectRatio(ratio, contentMode: .fit)
                    .frame(maxHeight: maxHeight)
            }
        }
        .task(id: url) {
            if let cached = ImageCache.shared.image(for: url) {
                image = cached
                resolved = true
                return
            }
            image = await ImageLoader.shared.image(for: url)
            resolved = true
        }
    }
}

struct LinkCardView: View {
    let link: PostLink

    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = URL(string: link.url) { openURL(url) }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                if let imageUrl = link.imageUrl, let url = URL(string: imageUrl) {
                    LinkCardImage(url: url, cornerRadius: 6, maxHeight: 150)
                }

                Text(link.title ?? link.url)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(2)
                    .truncationMode(.middle)

                if let desc = link.description {
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Embed View

struct EmbedView: View {
    let embed: PostEmbed

    @Environment(\.openURL) private var openURL

    var body: some View {
        if embed.type == "quote" {
            quoteView
        } else {
            linkCardView
        }
    }

    private var providerColor: Color {
        switch embed.provider {
        case "Twitter": return .blue
        case "YouTube": return .red
        case "Instagram": return .pink
        case "Bluesky": return .blue
        case "Reddit": return .orange
        case "TikTok": return .primary
        default: return .secondary
        }
    }

    private var quoteView: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Provider + author row
            HStack(spacing: 6) {
                if let avatarUrl = embed.authorAvatarUrl, let url = URL(string: avatarUrl) {
                    CachedImage(url: url) { Circle().fill(.quaternary) }
                        .aspectRatio(contentMode: .fill)
                        .clipShape(Circle())
                        .frame(width: 20, height: 20)
                }

                if let author = embed.author {
                    Text(author)
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let date = embed.publishedAt {
                    Text(date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                if let provider = embed.provider {
                    Text(provider)
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(providerColor.opacity(0.15))
                        .foregroundStyle(providerColor)
                        .clipShape(Capsule())
                }
            }

            if let title = embed.title, embed.text != nil {
                Text(title)
                    .font(.caption)
                    .fontWeight(.medium)
            }

            if let text = embed.text {
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.primary.opacity(0.8))
                    .lineLimit(10)
            } else if let title = embed.title {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.medium)
            }

            if let imageUrl = embed.imageUrl, let url = URL(string: imageUrl) {
                let placeholderRatio = MediaAspectCache.shared.aspectRatio(for: url) ?? (16.0 / 9.0)
                CachedImage(url: url) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(.quaternary)
                        .aspectRatio(placeholderRatio, contentMode: .fit)
                }
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .frame(maxHeight: 300)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(providerColor.opacity(0.3), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .onTapGesture {
            if let urlStr = embed.url, let url = URL(string: urlStr) {
                openURL(url)
            }
        }
    }

    private var linkCardView: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title = embed.title {
                Text(title)
                    .font(.caption)
                    .fontWeight(.medium)
            }

            if let desc = embed.description {
                Text(desc)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            if let imageUrl = embed.imageUrl, let url = URL(string: imageUrl) {
                LinkCardImage(url: url, cornerRadius: 4, maxHeight: 150)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3))
        .overlay(
            Rectangle()
                .fill(Color.purple.opacity(0.4))
                .frame(width: 3),
            alignment: .leading
        )
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onTapGesture {
            if let urlStr = embed.url, let url = URL(string: urlStr) {
                openURL(url)
            }
        }
    }
}

// MARK: - Comments View

struct CommentsView: View {
    let comments: [PostComment]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Top Comments")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)

            ForEach(Array(comments.enumerated()), id: \.offset) { _, comment in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("u/\(comment.author)")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundStyle(.blue)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if comment.score != 0 {
                            Text("\(comment.score) pts")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(comment.body.linkified())
                        .font(.caption)
                        .lineLimit(4)
                        .tint(.accentColor)
                }
                .padding(.leading, 8)
                .overlay(
                    Rectangle()
                        .fill(.orange.opacity(0.5))
                        .frame(width: 2),
                    alignment: .leading
                )
            }
        }
    }
}

// MARK: - Debug JSON View

extension String: @retroactive Identifiable {
    public var id: String { self }
}

func prettyJSON<T: Encodable>(_ value: T) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(value),
          let string = String(data: data, encoding: .utf8) else {
        return "Failed to encode"
    }
    return string
}

struct DebugJSONView: View {
    let title: String
    let json: String

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(json)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(title)
            #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(json, forType: .string)
                        #else
                        UIPasteboard.general.string = json
                        #endif
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 400)
        #endif
    }
}

