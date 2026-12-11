import SwiftUI

struct SettingsView: View {
    @Environment(AppState.self) private var appState

    #if os(macOS)
    @State private var selectedSection: MacSettingsSection? = .general
    #endif

    var body: some View {
        #if os(macOS)
        // Sidebar, not tabs: 12 tab items overflow the toolbar of a
        // settings-sized window into a ">>" spillover menu whose entries
        // don't reliably activate — several sections were effectively
        // unreachable. A sidebar list scales to any number of sections.
        NavigationSplitView {
            List(selection: $selectedSection) {
                Section {
                    ForEach([MacSettingsSection.general], id: \.self) { section in
                        Label(section.title, systemImage: section.icon).tag(section)
                    }
                }
                Section("Sources") {
                    ForEach(MacSettingsSection.sources, id: \.self) { section in
                        Label(section.title, systemImage: section.icon).tag(section)
                    }
                }
                Section("Server") {
                    ForEach(MacSettingsSection.server, id: \.self) { section in
                        Label(section.title, systemImage: section.icon).tag(section)
                    }
                }
                Section("Client") {
                    ForEach(MacSettingsSection.client, id: \.self) { section in
                        Label(section.title, systemImage: section.icon).tag(section)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 185)
        } detail: {
            (selectedSection ?? .general).destination
        }
        .frame(minWidth: 720, minHeight: 520)
        .task {
            await appState.loadConfig()
        }
        #else
        List {
                Section {
                    NavigationLink {
                        GeneralSettingsView()
                    } label: {
                        Label("General", systemImage: "gear")
                    }
                }

                Section("Sources") {
                    NavigationLink {
                        SourceSettingsView(source: .reddit)
                    } label: {
                        Label("Reddit", systemImage: "bubble.left.and.bubble.right")
                    }

                    NavigationLink {
                        SourceSettingsView(source: .bluesky)
                    } label: {
                        Label("Bluesky", systemImage: "cloud")
                    }

                    NavigationLink {
                        SourceSettingsView(source: .youtube)
                    } label: {
                        Label("YouTube", systemImage: "play.rectangle")
                    }

                    NavigationLink {
                        SourceSettingsView(source: .discord)
                    } label: {
                        Label("Discord", systemImage: "message")
                    }

                    NavigationLink {
                        SourceSettingsView(source: .mastodon)
                    } label: {
                        Label("Mastodon", systemImage: "at")
                    }

                    NavigationLink {
                        RSSSettingsView()
                    } label: {
                        Label("RSS", systemImage: "dot.radiowaves.left.and.right")
                    }
                }

                Section("Server") {
                    NavigationLink {
                        ScheduleSettingsView()
                    } label: {
                        Label("Schedules", systemImage: "calendar.badge.clock")
                    }

                    NavigationLink {
                        ServerLogsView()
                    } label: {
                        Label("Server Logs", systemImage: "doc.text")
                    }
                }

                Section {
                    NavigationLink {
                        PasskeySettingsView()
                    } label: {
                        Label("Passkeys", systemImage: "key")
                    }

                    NavigationLink {
                        AccountSettingsView()
                    } label: {
                        Label("Account", systemImage: "person")
                    }
                }

                Section {
                    NavigationLink {
                        AppSettingsView()
                    } label: {
                        Label("App", systemImage: "wrench")
                    }
                }
            }
            .navigationTitle("Settings")
            .task {
                await appState.loadConfig()
            }
        #endif
    }
}

#if os(macOS)
/// Sections of the macOS settings sidebar. Grouped: sources, server-side
/// management, client-side app settings.
enum MacSettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general, reddit, bluesky, youtube, discord, mastodon, rss
    case schedules, logs, passkeys, account, app

    var id: String { rawValue }

    static let sources: [MacSettingsSection] = [.reddit, .bluesky, .youtube, .discord, .mastodon, .rss]
    static let server: [MacSettingsSection] = [.schedules, .logs, .passkeys, .account]
    static let client: [MacSettingsSection] = [.app]

    var title: String {
        switch self {
        case .general: return "General"
        case .reddit: return "Reddit"
        case .bluesky: return "Bluesky"
        case .youtube: return "YouTube"
        case .discord: return "Discord"
        case .mastodon: return "Mastodon"
        case .rss: return "RSS"
        case .schedules: return "Schedules"
        case .logs: return "Logs"
        case .passkeys: return "Passkeys"
        case .account: return "Account"
        case .app: return "App"
        }
    }

    var icon: String {
        switch self {
        case .general: return "gear"
        case .reddit: return "bubble.left.and.bubble.right"
        case .bluesky: return "cloud"
        case .youtube: return "play.rectangle"
        case .discord: return "message"
        case .mastodon: return "at"
        case .rss: return "dot.radiowaves.left.and.right"
        case .schedules: return "calendar.badge.clock"
        case .logs: return "doc.text"
        case .passkeys: return "key"
        case .account: return "person"
        case .app: return "wrench"
        }
    }

    @ViewBuilder
    var destination: some View {
        switch self {
        case .general: GeneralSettingsView()
        case .reddit: SourceSettingsView(source: .reddit)
        case .bluesky: SourceSettingsView(source: .bluesky)
        case .youtube: SourceSettingsView(source: .youtube)
        case .discord: SourceSettingsView(source: .discord)
        case .mastodon: SourceSettingsView(source: .mastodon)
        case .rss: RSSSettingsView()
        case .schedules: ScheduleSettingsView()
        case .logs: ServerLogsView()
        case .passkeys: PasskeySettingsView()
        case .account: AccountSettingsView()
        case .app: AppSettingsView()
        }
    }
}
#endif

// MARK: - General Settings

struct GeneralSettingsView: View {
    @Environment(AppState.self) private var appState

    @State private var digestRetentionDays = 14
    @State private var ocrEnabled = true
    @State private var isSaving = false
    @State private var message: String?
    @State private var hasLoaded = false

    var body: some View {
        Form {
            if appState.config == nil {
                Section {
                    ProgressView("Loading configuration...")
                }
            } else {
                Section {
                    Stepper("Keep digests for \(digestRetentionDays) days", value: $digestRetentionDays, in: 1...90)
                } header: {
                    Text("Digest Retention")
                } footer: {
                    Text("Digests older than this are automatically deleted.")
                }

                Section {
                    Toggle("Search text inside images", isOn: $ocrEnabled)
                } header: {
                    Text("Image Text (OCR)")
                } footer: {
                    Text("Reads text out of post images during a poll — meme captions, screenshots, video title cards — so search can find it. Adds a little time to each poll. Only affects newly polled posts.")
                }

                Section {
                    Toggle("Blur NSFW media", isOn: Binding(
                        get: { appState.blurNSFW },
                        set: { appState.blurNSFW = $0 }
                    ))
                } header: {
                    Text("Sensitive Content")
                } footer: {
                    Text("Posts marked NSFW (Reddit), sensitive (Mastodon), labelled (Bluesky), or in age-restricted Discord channels show a tap-to-reveal blur over their media.")
                }

                Section {
                    Button("Save") {
                        save()
                    }
                    .disabled(isSaving)

                    if let message {
                        Text(message)
                            .foregroundStyle(message.contains("Error") ? .red : .green)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
        .onChange(of: appState.config) { _, newConfig in
            if newConfig != nil && !hasLoaded {
                loadConfig()
                hasLoaded = true
            }
        }
        .onAppear {
            if appState.config != nil {
                loadConfig()
                hasLoaded = true
            }
        }
    }

    private func loadConfig() {
        guard let config = appState.config else { return }
        digestRetentionDays = config.feedTtlDays
        ocrEnabled = config.ocrEnabled
    }

    private func save() {
        isSaving = true
        message = nil

        Task {
            do {
                try await appState.saveConfig([
                    "feed_ttl_days": digestRetentionDays,
                    "ocr_enabled": ocrEnabled
                ])
                await MainActor.run {
                    message = "Saved!"
                    isSaving = false
                }
            } catch {
                await MainActor.run {
                    message = "Error: \(error.localizedDescription)"
                    isSaving = false
                }
            }
        }
    }
}

// MARK: - Source Settings

struct SourceSettingsView: View {
    let source: SourceType

    @Environment(AppState.self) private var appState

    @State private var enabled = false
    @State private var topN = 20
    @State private var handle = ""
    @State private var appPassword = ""
    @State private var cookies = ""
    @State private var includeComments = false
    @State private var commentDepth = 3
    @State private var mastodonInstanceURL = ""
    @State private var isSaving = false
    @State private var message: String?
    @State private var hasLoaded = false
    @State private var isTestRunning = false
    @State private var testRunResult: Digest?
    @State private var testRunError: String?
    @State private var testRunWarning: String?

    private var hasChromeDbscCookies: Bool {
        cookies.contains("__Secure-1PSIDRTS") || cookies.contains("__Secure-3PSIDRTS")
    }

    var body: some View {
        Form {
            if appState.config == nil {
                Section {
                    ProgressView("Loading configuration...")
                }
            } else {
                Section {
                    Toggle("Enabled", isOn: $enabled)
                }

                switch source {
                case .reddit:
                    redditSettings
                case .bluesky:
                    blueskySettings
                case .youtube:
                    youtubeSettings
                case .discord:
                    discordSettings
                case .mastodon:
                    mastodonSettings
                case .rss:
                    // RSS uses its own dedicated `RSSSettingsView` (feed list,
                    // OPML import) and is reached via a different navigation
                    // link in the main settings menu — this case is never
                    // hit, but Swift requires it for exhaustiveness.
                    EmptyView()
                }

                Section {
                    Button("Save") {
                        save()
                    }
                    .disabled(isSaving)

                    if let message {
                        Text(message)
                            .foregroundStyle(message.contains("Error") ? .red : .green)
                    }
                }

                Section {
                    Button {
                        runTestPoll()
                    } label: {
                        HStack {
                            Label("Test Run", systemImage: "play.circle")
                            Spacer()
                            if isTestRunning {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(isTestRunning)

                    if let testRunError {
                        Text(testRunError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if let testRunWarning {
                        Label(testRunWarning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } footer: {
                    Text("Polls this source and shows results without saving anything.")
                }
            }
        }
        .sheet(item: $testRunResult) { digest in
            NavigationStack {
                VStack(spacing: 0) {
                    if let testRunWarning {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(testRunWarning)
                                .font(.caption)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .background(Color.orange.opacity(0.14))
                    }
                    DigestView(digest: digest)
                        .environment(appState)
                }
                .navigationTitle("Test Run — \(source.displayName)")
                    #if os(macOS)
                    .navigationSubtitle("\(digest.postCount) posts")
                    #else
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { testRunResult = nil }
                        }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 700, minHeight: 500)
            #endif
        }
        .formStyle(.grouped)
        .navigationTitle(source.displayName)
        .onChange(of: appState.config) { _, newConfig in
            if newConfig != nil && !hasLoaded {
                loadConfig()
                hasLoaded = true
            }
        }
        .onAppear {
            if appState.config != nil {
                loadConfig()
                hasLoaded = true
            }
        }
    }

    @ViewBuilder
    private var redditSettings: some View {
        Section {
            Stepper("Top posts: \(topN)", value: $topN, in: 5...100, step: 5)
        } header: {
            Text("Options")
        }

        Section {
            TextEditor(text: $cookies)
                .frame(minHeight: 100)

            CookieGuide(
                summary: "How to get Reddit cookies",
                intro: "Without cookies, Slowfeed scrapes the public Reddit front page. With cookies, you get your personalized home feed based on your subscriptions.",
                steps: [
                    "Open old.reddit.com in Chrome/Firefox and make sure you're logged in.",
                    "Press F12 to open Developer Tools.",
                    "Go to the Network tab.",
                    "Refresh the page (F5).",
                    "Click the first request to old.reddit.com in the list.",
                    "In the right panel, scroll down to Request Headers.",
                    "Find the Cookie header and copy its entire value.",
                    "Paste the value here.",
                ],
                notes: [
                    "Important: Use old.reddit.com, not www.reddit.com — the cookie format is different.",
                    "If polling 403s, your session likely expired. Re-export the cookies the same way.",
                ]
            )
        } header: {
            Text("Cookies (Optional)")
        }
    }

    @ViewBuilder
    private var blueskySettings: some View {
        Section {
            TextField("Handle", text: $handle)
                .textContentType(.username)

            SecureField("App Password", text: $appPassword)

            Text("Generate an app password at bsky.app/settings/app-passwords")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("Authentication")
        }

        Section {
            Stepper("Top posts: \(topN)", value: $topN, in: 5...100, step: 5)
        } header: {
            Text("Options")
        }
    }

    @ViewBuilder
    private var youtubeSettings: some View {
        Section {
            TextEditor(text: $cookies)
                .frame(minHeight: 100)

            if hasChromeDbscCookies {
                Label(
                    "Chrome session-bound cookies detected (__Secure-1PSIDRTS). Chrome expires these after ~10 minutes — export from a Safari or Firefox Private Window instead.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }

            CookieGuide(
                summary: "How to get long-lasting YouTube cookies",
                intro: "Use a Safari or Firefox Private Window (avoid Chrome — Chrome’s DBSC binds sessions to your device and expires exported cookies after ~10 minutes):",
                steps: [
                    "In Safari, enable Web Inspector once: Settings → Advanced → Show features for web developers.",
                    "Open a New Private Window (⇧⌘N) and sign in at accounts.google.com.",
                    "Open Web Inspector (⌥⌘I) → Network tab, then go to youtube.com/robots.txt.",
                    "Right-click the robots.txt request → Copy as cURL (or copy the Cookie request header).",
                    "Immediately close the Private Window — do not browse YouTube.",
                    "Paste the copied cURL command or Cookie header here and tap Save.",
                ],
                notes: [
                    "Firefox works too: use a Private Window with the \"cookies.txt\" extension on youtube.com/robots.txt, then close the window immediately.",
                    "Why not Chrome? Chrome enables Device Bound Session Credentials (DBSC), which expires exported YouTube cookies after ~10 minutes.",
                    "Supported formats: Safari/Firefox \"Copy as cURL\", raw Cookie headers, and Netscape cookies.txt files.",
                ]
            )
        } header: {
            Text("Cookies")
        }
    }

    @ViewBuilder
    private var discordSettings: some View {
        Section {
            SecureField("Bot Token", text: $appPassword)

            CookieGuide(
                summary: "How to get your Discord token",
                intro: nil,
                steps: [
                    "Open discord.com/app in Chrome/Firefox (not the desktop app).",
                    "Press F12 to open Developer Tools.",
                    "Go to the Network tab.",
                    "In the Filter box, type \"api\" to filter requests.",
                    "Send a message in any channel, or switch channels.",
                    "Click any request to discord.com/api in the list.",
                    "In the right panel, scroll down to Request Headers.",
                    "Find the Authorization header and copy its value (do NOT include the word \"Authorization:\").",
                    "Paste the value here.",
                ],
                notes: [
                    "Security note: Your Discord token grants full access to your account. Keep it secret. Slowfeed stores it locally and only uses it to read messages from channels you select.",
                ]
            )
        } header: {
            Text("Authentication")
        }

        Section {
            Stepper("Messages per channel: \(topN)", value: $topN, in: 5...100, step: 5)
        } header: {
            Text("Options")
        }
    }

    @ViewBuilder
    private var mastodonSettings: some View {
        Section {
            TextField("Instance URL", text: $mastodonInstanceURL, prompt: Text("https://mastodon.social"))
                #if !os(macOS)
                .textContentType(.URL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif

            SecureField("Access Token", text: $appPassword)

            Text("Create a personal access token in Settings → Development → Your applications on your instance. The token needs the `read` scope.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("Authentication")
        }

        Section {
            Stepper("Top posts: \(topN)", value: $topN, in: 5...40, step: 5)
        } header: {
            Text("Options")
        }
    }

    private func loadConfig() {
        guard let config = appState.config else { return }

        switch source {
        case .reddit:
            enabled = config.redditEnabled
            topN = config.redditTopN
            cookies = config.redditCookies == "••••••••" ? "" : config.redditCookies
            includeComments = config.redditIncludeComments
            commentDepth = config.redditCommentDepth
        case .bluesky:
            enabled = config.blueskyEnabled
            handle = config.blueskyHandle
            appPassword = config.blueskyAppPassword == "••••••••" ? "" : config.blueskyAppPassword
            topN = config.blueskyTopN
        case .youtube:
            enabled = config.youtubeEnabled
            cookies = config.youtubeCookies == "••••••••" ? "" : config.youtubeCookies
        case .discord:
            enabled = config.discordEnabled
            appPassword = config.discordToken == "••••••••" ? "" : config.discordToken
            topN = config.discordTopN
        case .mastodon:
            enabled = config.mastodonEnabled
            mastodonInstanceURL = config.mastodonInstanceURL
            appPassword = config.mastodonAccessToken == "••••••••" ? "" : config.mastodonAccessToken
            topN = config.mastodonTopN
        case .rss:
            // Handled by RSSSettingsView — `SourceSettingsView` is never
            // instantiated for .rss.
            break
        }
    }

    private func save() {
        isSaving = true
        message = nil

        var updates: [String: Any] = [:]

        switch source {
        case .reddit:
            updates["reddit_enabled"] = enabled
            updates["reddit_top_n"] = topN
            updates["reddit_include_comments"] = includeComments
            updates["reddit_comment_depth"] = commentDepth
            if !cookies.isEmpty {
                updates["reddit_cookies"] = cookies
            }
        case .bluesky:
            updates["bluesky_enabled"] = enabled
            updates["bluesky_handle"] = handle
            updates["bluesky_top_n"] = topN
            if !appPassword.isEmpty {
                updates["bluesky_app_password"] = appPassword
            }
        case .youtube:
            updates["youtube_enabled"] = enabled
            if !cookies.isEmpty {
                updates["youtube_cookies"] = cookies
            }
        case .discord:
            updates["discord_enabled"] = enabled
            updates["discord_top_n"] = topN
            if !appPassword.isEmpty {
                updates["discord_token"] = appPassword
            }
        case .mastodon:
            updates["mastodon_enabled"] = enabled
            updates["mastodon_instance_url"] = mastodonInstanceURL
            updates["mastodon_top_n"] = topN
            if !appPassword.isEmpty {
                updates["mastodon_access_token"] = appPassword
            }
        case .rss:
            // Handled by RSSSettingsView.
            break
        }

        Task {
            do {
                try await appState.saveConfig(updates)
                await MainActor.run {
                    message = "Saved!"
                    isSaving = false
                }
            } catch {
                await MainActor.run {
                    message = "Error: \(error.localizedDescription)"
                    isSaving = false
                }
            }
        }
    }

    private func runTestPoll() {
        isTestRunning = true
        testRunError = nil
        testRunWarning = nil
        Task {
            do {
                let response = try await appState.apiClient.testPoll(source: source)
                let digest = Digest(
                    id: "test_\(source.rawValue)_\(Date().timeIntervalSince1970)",
                    source: source,
                    title: "Test Run",
                    postCount: response.postCount,
                    postIds: response.posts.map(\.postId),
                    publishedAt: Date(),
                    createdAt: Date(),
                    readAt: nil,
                    lastReadPostId: nil,
                    posts: response.posts
                )
                await MainActor.run {
                    testRunWarning = response.warning
                    testRunResult = digest
                    isTestRunning = false
                }
            } catch {
                await MainActor.run {
                    testRunError = error.localizedDescription
                    isTestRunning = false
                }
            }
        }
    }
}

// MARK: - Passkey Settings

struct PasskeySettingsView: View {
    @Environment(AppState.self) private var appState

    @State private var passkeys: [PasskeyCredential] = []
    @State private var isLoading = true
    @State private var newPasskeyName = ""
    @State private var isAddingPasskey = false

    var body: some View {
        Form {
            Section {
                if isLoading {
                    ProgressView()
                } else if passkeys.isEmpty {
                    Text("No passkeys registered")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(passkeys) { passkey in
                        PasskeyRow(passkey: passkey, canDelete: passkeys.count > 1) {
                            await loadPasskeys()
                        }
                    }
                }
            } header: {
                Text("Registered Passkeys")
            }

            Section {
                TextField("Passkey name (optional)", text: $newPasskeyName)

                Button {
                    addPasskey()
                } label: {
                    if isAddingPasskey {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Add Passkey")
                    }
                }
                .disabled(isAddingPasskey)
            } header: {
                Text("Add New Passkey")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Passkeys")
        .task {
            await loadPasskeys()
        }
    }

    private func loadPasskeys() async {
        do {
            let loaded = try await appState.apiClient.getPasskeys()
            await MainActor.run {
                passkeys = loaded
                isLoading = false
            }
        } catch {
            await MainActor.run {
                isLoading = false
            }
        }
    }

    private func addPasskey() {
        isAddingPasskey = true

        Task {
            do {
                try await appState.registerPasskey(name: newPasskeyName.isEmpty ? nil : newPasskeyName)
                await MainActor.run {
                    newPasskeyName = ""
                    isAddingPasskey = false
                }
                await loadPasskeys()
            } catch {
                await MainActor.run {
                    isAddingPasskey = false
                }
            }
        }
    }
}

struct PasskeyRow: View {
    let passkey: PasskeyCredential
    let canDelete: Bool
    let onUpdate: () async -> Void

    @Environment(AppState.self) private var appState

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(passkey.name ?? "Unnamed Passkey")
                    .fontWeight(.medium)

                HStack(spacing: 8) {
                    Text(passkey.deviceType == "multiDevice" ? "Synced" : "This device")

                    if let lastUsed = passkey.lastUsedAt {
                        Text("Last used: \(lastUsed.formatted(date: .abbreviated, time: .omitted))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if canDelete {
                Button(role: .destructive) {
                    Task {
                        try? await appState.apiClient.deletePasskey(id: passkey.id)
                        await onUpdate()
                    }
                } label: {
                    Image(systemName: "trash")
                }
            }
        }
    }
}

// MARK: - Account Settings

struct AccountSettingsView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Form {
            Section {
                LabeledContent("Server") {
                    Text(appState.serverURL)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button("Change Server") {
                    appState.currentScreen = .serverSetup
                }

                Button("Sign Out", role: .destructive) {
                    Task {
                        await appState.logout()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Account")
    }
}

// MARK: - App Settings

struct AppSettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var httpLogger = HTTPLogger.shared

    var body: some View {
        Form {
            #if os(iOS)
            Section {
                Picker("Open Links In", selection: Binding(
                    get: { appState.browserPreference },
                    set: { appState.browserPreference = $0 }
                )) {
                    ForEach(BrowserPreference.allCases) { pref in
                        Text(pref.displayName).tag(pref)
                    }
                }
            } header: {
                Text("Browser")
            } footer: {
                Text("Tap a post to open its link in your default browser. Long-press for both Open and Open in Safari options.")
            }
            #endif

            Section {
                Picker("RSS Header Image", selection: Binding(
                    get: { appState.rssImageStyle },
                    set: { appState.rssImageStyle = $0 }
                )) {
                    ForEach(RSSImageStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
            } header: {
                Text("RSS")
            } footer: {
                Text("How the first image from an RSS article renders on the post card: a compact thumbnail or a full-width hero.")
            }

            Section {
                Toggle("Network Logging", isOn: $httpLogger.isEnabled)

                if httpLogger.isEnabled {
                    HStack {
                        Text("Logged requests")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(httpLogger.entries.count)")
                            .foregroundStyle(.secondary)
                    }

                    Button("Clear Log", role: .destructive) {
                        httpLogger.clear()
                    }
                    .disabled(httpLogger.entries.isEmpty)
                }
            } header: {
                Text("Debugging")
            } footer: {
                Text("When enabled, all HTTP requests are logged and viewable in the Network tab. This may use additional memory.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("App Settings")
    }
}

// MARK: - Schedule Settings

struct ScheduleSettingsView: View {
    @Environment(AppState.self) private var appState

    @State private var schedules: [PollSchedule] = []
    @State private var isLoading = true
    @State private var editingSchedule: PollSchedule?
    @State private var isCreating = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                if isLoading {
                    ProgressView()
                } else if schedules.isEmpty {
                    Text("No schedules configured")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(schedules) { schedule in
                        ScheduleRow(schedule: schedule)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                editingSchedule = schedule
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    Task { await deleteSchedule(schedule) }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .leading) {
                                Button {
                                    Task { await runSchedule(schedule) }
                                } label: {
                                    Label("Run Now", systemImage: "play.fill")
                                }
                                .tint(.green)
                            }
                            .contextMenu {
                                Button {
                                    editingSchedule = schedule
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                }
                                Button {
                                    Task { await runSchedule(schedule) }
                                } label: {
                                    Label("Run Now", systemImage: "play.fill")
                                }
                                Button(role: .destructive) {
                                    Task { await deleteSchedule(schedule) }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                }
            } header: {
                Text("Poll Schedules")
            }

            if let error {
                Section {
                    Text(error)
                        .foregroundStyle(.red)
                }
            }

            Section {
                Button("New Schedule") {
                    isCreating = true
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Schedules")
        .task {
            await loadSchedules()
        }
        .sheet(isPresented: $isCreating) {
            ScheduleEditorView(schedule: nil) {
                await loadSchedules()
            }
        }
        .sheet(item: $editingSchedule) { schedule in
            ScheduleEditorView(schedule: schedule) {
                await loadSchedules()
            }
        }
    }

    private func loadSchedules() async {
        do {
            let loaded = try await appState.apiClient.getSchedules()
            await MainActor.run {
                schedules = loaded
                isLoading = false
                error = nil
            }
        } catch {
            await MainActor.run {
                self.error = error.localizedDescription
                isLoading = false
            }
        }
    }

    private func runSchedule(_ schedule: PollSchedule) async {
        do {
            try await appState.apiClient.runSchedule(id: schedule.id)
        } catch {
            await MainActor.run {
                self.error = error.localizedDescription
            }
        }
    }

    private func deleteSchedule(_ schedule: PollSchedule) async {
        do {
            try await appState.apiClient.deleteSchedule(id: schedule.id)
            await loadSchedules()
        } catch {
            await MainActor.run {
                self.error = error.localizedDescription
            }
        }
    }
}

struct ScheduleRow: View {
    let schedule: PollSchedule

    private static let dayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(schedule.name)
                    .fontWeight(.medium)

                Spacer()

                if schedule.enabled {
                    Text("Active")
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.green.opacity(0.2))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                } else {
                    Text("Disabled")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 4) {
                Text(schedule.daysOfWeek.sorted().map { Self.dayNames[$0] }.joined(separator: ", "))
                Text("at \(schedule.timeOfDay)")
                Text("(\(schedule.timezone))")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 4) {
                Text("Sources:")
                Text(schedule.sources.map(\.displayName).joined(separator: ", "))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

struct ScheduleEditorView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let schedule: PollSchedule?
    let onSave: () async -> Void

    @State private var name = ""
    @State private var time = Self.defaultTime
    @State private var timezone = TimeZone.current.identifier
    @State private var selectedDays: Set<Int> = [1, 2, 3, 4, 5] // Mon-Fri
    @State private var selectedSources: Set<SourceType> = [.reddit, .bluesky]
    @State private var enabled = true
    @State private var isSaving = false
    @State private var error: String?

    private static let dayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

    private static var defaultTime: Date {
        Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: Date()) ?? Date()
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let timeWithSecondsFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static func parseTime(_ string: String) -> Date {
        timeWithSecondsFormatter.date(from: string)
            ?? timeFormatter.date(from: string)
            ?? defaultTime
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
                    TextField("Timezone", text: $timezone)
                    Toggle("Enabled", isOn: $enabled)
                }

                Section("Days") {
                    ForEach(0..<7, id: \.self) { day in
                        Toggle(Self.dayNames[day], isOn: Binding(
                            get: { selectedDays.contains(day) },
                            set: { isOn in
                                if isOn { selectedDays.insert(day) }
                                else { selectedDays.remove(day) }
                            }
                        ))
                    }
                }

                Section("Sources") {
                    ForEach(SourceType.allCases) { source in
                        Toggle(source.displayName, isOn: Binding(
                            get: { selectedSources.contains(source) },
                            set: { isOn in
                                if isOn { selectedSources.insert(source) }
                                else { selectedSources.remove(source) }
                            }
                        ))
                    }
                }

                if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(schedule == nil ? "New Schedule" : "Edit Schedule")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(isSaving || name.isEmpty)
                }
            }
        }
        .onAppear {
            if let schedule {
                name = schedule.name
                time = Self.parseTime(schedule.timeOfDay)
                timezone = schedule.timezone
                selectedDays = Set(schedule.daysOfWeek)
                selectedSources = Set(schedule.sources)
                enabled = schedule.enabled
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 500)
        #endif
    }

    private func save() {
        isSaving = true
        error = nil

        let input = ScheduleInput(
            name: name,
            days_of_week: selectedDays.sorted(),
            time_of_day: Self.timeFormatter.string(from: time),
            timezone: timezone,
            sources: selectedSources.sorted { $0.rawValue < $1.rawValue },
            enabled: enabled
        )

        Task {
            do {
                if let schedule {
                    _ = try await appState.apiClient.updateSchedule(id: schedule.id, input)
                } else {
                    _ = try await appState.apiClient.createSchedule(input)
                }
                await onSave()
                await MainActor.run { dismiss() }
            } catch {
                await MainActor.run {
                    self.error = error.localizedDescription
                    isSaving = false
                }
            }
        }
    }
}

// MARK: - Server Logs

struct ServerLogsView: View {
    @Environment(AppState.self) private var appState

    @State private var logs: [LogEntry] = []
    @State private var isLoading = true
    @State private var autoRefresh = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Toggle("Auto-refresh", isOn: $autoRefresh)
                    .toggleStyle(.switch)
                    .controlSize(.small)

                Spacer()

                Button("Clear") {
                    Task {
                        try? await appState.apiClient.clearLogs()
                        await loadLogs()
                    }
                }
                .disabled(logs.isEmpty)

                Button {
                    Task { await loadLogs() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            Divider()

            if isLoading {
                Spacer()
                ProgressView()
                Spacer()
            } else if logs.isEmpty {
                Spacer()
                Text("No logs")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(logs) { entry in
                            LogEntryRow(entry: entry)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 4)
                }
                .font(.system(.caption, design: .monospaced))
            }
        }
        .navigationTitle("Server Logs")
        .task {
            await loadLogs()
        }
        .task(id: autoRefresh) {
            guard autoRefresh else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                await loadLogs()
            }
        }
    }

    private func loadLogs() async {
        do {
            let loaded = try await appState.apiClient.getLogs(limit: 200)
            await MainActor.run {
                logs = loaded
                isLoading = false
            }
        } catch {
            await MainActor.run {
                isLoading = false
            }
        }
    }
}

struct LogEntryRow: View {
    let entry: LogEntry

    private var levelColor: Color {
        switch entry.level.lowercased() {
        case "error": return .red
        case "warn": return .orange
        case "info": return .blue
        case "debug": return .secondary
        default: return .primary
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(entry.level.uppercased())
                .foregroundStyle(levelColor)
                .frame(width: 44, alignment: .leading)

            Text(formatTimestamp(entry.timestamp))
                .foregroundStyle(.secondary)
                .frame(width: 70, alignment: .leading)

            Text(entry.message)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
        .padding(.vertical, 1)
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        f.timeZone = .current
        return f
    }()

    private func formatTimestamp(_ ts: String) -> String {
        if let date = Self.isoFormatter.date(from: ts) {
            return Self.timeFormatter.string(from: date)
        }
        // Retry without fractional seconds
        let fallback = ISO8601DateFormatter()
        fallback.formatOptions = [.withInternetDateTime]
        if let date = fallback.date(from: ts) {
            return Self.timeFormatter.string(from: date)
        }
        return ts
    }
}

#Preview {
    SettingsView()
        .environment(AppState())
}
