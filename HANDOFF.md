# Slowfeed — Agent Handoff

Written 2026-11-29 for the move from Claude Code on the MacBook Air to Orca on the Mac Mini.
It covers where the project stands, how it got here, the working rules Mark has set for agents,
and what is still open. Read it together with [CLAUDE.md](CLAUDE.md), which holds the architecture
reference and dev commands.

- **Repo:** `git@github.com:schmidtwmark/SlowFeed.git` (branch `main`). The repo is public.
- **Last commit at handoff:** `270e754` (2026-11-04), "Keep audio when saving Reddit videos". The working tree was clean and in sync with `origin/main`.
- **Production server:** `https://slowfeed-production.up.railway.app` (Railway project `comfortable-wisdom`, environment `production`, service `SlowFeed`, with its own Postgres service). Railway deploys every push to `main`.

---

## 1. What Slowfeed is, in one paragraph

Slowfeed is a self-hosted "slow" feed reader. It doesn't scroll forever. On fixed schedules
(for example 7 AM, noon, 5 PM, 8 PM) it polls Reddit, Bluesky, YouTube, Discord, Mastodon and RSS,
drops posts it has already seen, and turns each poll run into a **digest** that Mark reads in a
native SwiftUI app on macOS and iOS. The Node/TypeScript + Postgres server on Railway is a JSON API
only. All UI, settings, schedules, logs and passkey management live in the Swift app. A companion
**Slowfeed Blocker** extension for Safari and Chrome hides the infinite-feed parts of Reddit,
Bluesky and YouTube in the browser, so Slowfeed stays the only way in.

---

## 2. Working agreements

These rules came from Mark during Claude Code sessions. They lived in Claude's per-machine memory,
which **does not move to the new machine**, so they are copied here. Treat them as standing
instructions unless Mark changes them.

1. **"The app" means the Swift client** in `slowfeed-client/`. It never means a web UI. The server has no web UI anymore. Mark got frustrated when early changes went into server-rendered HTML instead of the Swift views.
2. **Always ship.** When a change is done:
   - Commit and push `main`. The push is the deploy, because Railway auto-deploys. Then watch `railway deployment list` until the new deployment reports `SUCCESS`, and check `curl https://slowfeed-production.up.railway.app/health`.
   - Install the Mac app with `./scripts/install-macos.sh` (a Release build into `/Applications/Slowfeed.app` that quits the running copy), then `open /Applications/Slowfeed.app`.
   - Install on the iPhone, but only on the device named **"Mark's iPhone 17 Pro"**. Other iPhones paired to the Mac must not get the build.
     ```bash
     P=slowfeed-client/slowfeed-client.xcodeproj
     xcodebuild -project "$P" -scheme slowfeed-client -configuration Release \
       -destination 'generic/platform=iOS' -allowProvisioningUpdates build
     DIR=$(xcodebuild -project "$P" -scheme slowfeed-client -configuration Release \
       -destination 'generic/platform=iOS' -showBuildSettings 2>/dev/null \
       | awk -F' = ' '/ BUILT_PRODUCTS_DIR = /{print $2; exit}')
     xcrun devicectl list devices            # find the UDID of "Mark's iPhone 17 Pro"
     xcrun devicectl device install app --device <UDID> "$DIR/Slowfeed.app"
     ```
     Don't run the iOS build at the same time as the Mac build. If the phone shows as `unavailable`, ask Mark to unlock or connect it.
   - Server-only changes still get pushed, and the client still gets installed, so all three stay current. If other uncommitted work is in the tree, Mark has said to commit that too.
3. **Work on `main` in the main checkout.** Claude Code's desktop app used to start sessions in `.claude/worktrees/*`. Pushing from there left Mark's local `main` behind, so the rule became "edit, build and commit directly in the main checkout". **Orca also runs agents in worktrees**, so this rule needs a fresh decision on the new machine. Whatever the workflow, `main` must end up pushed, and Mark's own checkout must not silently fall behind.
4. **Never push a `WKWebView` view onto a `NavigationStack` on macOS.** `RSSReaderView` hosts a `WKWebView`. A navigation push crashes AppKit in production through a recursive `_postWindowNeedsUpdateConstraints` loop under `NSHostingView.updateConstraints`. This mistake was made twice: sheet → push → crash. On macOS, use a single-hosting-boundary presentation: the current full-pane overlay with a Back header, or a sheet or window. Navigation pushes are fine on iOS. Keep the frame-based `WebViewContainerView`.
5. **Poll failures show up in the feed.** When a source fails, the server writes an *error digest* that the app shows inline. Mark said "I DO want to have errors appear in the post feed". He also said no silent fallback URLs: if Reddit cookies are rejected, raise an error instead of quietly digesting the logged-out front page.
6. **Plain-language summaries, verified claims.** Mark reports bugs by pasting JSON from the app's debug views, crash reports and screenshots. He expects root causes, not guesses. Several bugs took multiple rounds, such as search taps and gallery shake. A fix wasn't called done until the real cause was found.

---

## 3. Moving to the Mac Mini

These steps assume a fresh machine. Nothing below is in git unless noted.

1. **Tools:** Xcode 26.1+ (deployment targets are iOS/macOS/visionOS 26.1), Node 20+, Docker (for local Postgres), `gh`, and the Railway CLI (`brew install railway`).
2. **Clone:** `gh repo clone schmidtwmark/SlowFeed` (or `git clone git@github.com:schmidtwmark/SlowFeed.git`), then `npm install && npm run build`.
3. **Files that are gitignored and must be copied by hand from the MacBook Air** (AirDrop or similar; don't commit them):
   - `.env`: local dev config (`DATABASE_URL`, `ENCRYPTION_KEY`, `PORT`, `NODE_ENV`, `LOG_LEVEL`, `BASE_URL`, `SKIP_INITIAL_POLL`). It can be rebuilt from `.env.example`. Production values live in Railway variables, not here.
   - `test.sh`: a manual poll-test script with **source cookies inline**. It's sensitive and optional.
   - Optionally, the old Claude transcripts in `~/.claude/projects/-Users-markschmidt-Documents-SlowFeed*/`, if you want the raw history.
4. **Railway:** run `railway login`, then `railway link` (project `comfortable-wisdom`, environment `production`, service `SlowFeed`). The production `ENCRYPTION_KEY` in Railway decrypts the stored source credentials (cookies, tokens, app passwords in the `config` table). **Never rotate it** without re-entering every credential.
5. **Xcode signing:** sign in with the Apple ID on team `C2UW47HS8X` and keep automatic signing. Pair "Mark's iPhone 17 Pro" with the Mac Mini (Xcode → Devices and Simulators) and make sure Developer Mode is on.
6. **Install the app** with `./scripts/install-macos.sh`, then pin it in the Dock. Passkeys come over through iCloud Keychain, so signing in on the new Mac should just work. The server serves `apple-app-site-association` for this.
7. **Browser blocker:** enable "Slowfeed Blocker" in Safari → Settings → Extensions, since it ships inside the app. For Chrome, load `chrome-extension/` unpacked.
8. **Linear (optional):** past work was tracked in Linear team `MAR`, project **Slowfeed**. The only open Slowfeed issue is `MAR-77` "Add Reddit sign in" (Backlog). Connect the Linear MCP in Orca if the agent should read or update issues.
9. **Leftovers on the MacBook Air that don't need to move:** a stash `wip: rss feature pre-rebase` (the RSS feature has since shipped), and local branches `claude/affectionate-hamilton` and `claude/blissful-clarke-f676f2`, plus a stale worktree. None of them has commits that aren't already in `main`.

---

## 4. How the project got here (timeline)

### Phase 0: Prototype (early March 2026, before git)
- First sessions on 2026-03-10 and 03-11 planned and built **Discord integration**, which uses Mark's Discord user token to read selected channels.
- On 2026-03-11 and 03-12, interval polling ("every X hours") was replaced with **named schedules** ("7 AM, 11 AM, 2 PM, 5 PM, 8 PM") and **consolidated digests**, one per source per poll run.

### Phase 1: Web + RSS-reader era (Mar 18–27)
- Initial commit 2026-03-18. The server rendered HTML digests and produced **RSS/Atom feeds** so digests could be read in an RSS reader. Work included thread grouping, repost labels, Discord channel grouping, avatars, inline Reddit galleries and video, and a rich interactive digest page with vim keys.
- PRs #1–#4 came from a Claude cloud branch (`claude/fix-rss-feed-display-NzVQH`). All are merged.

### Phase 2: Native app takes over (Mar 28 – Apr)
- 2026-03-28: "First pass at iOS app" and `apple-app-site-association` for passkeys.
- 2026-03-29/30: a JSON digest endpoint (`posts_json`, structured posts). The SwiftUI app became the only UI, and the web UI, HTML rendering and RSS output were removed. `CLAUDE.md` was written around 2026-04-10 to reflect that.
- April: saved posts, a run of polish fixes, polling rework, Reddit fixes, and a new **Mastodon** source (Apr 17–19).

### Phase 3: Linear-driven UI pass + RSS source (May)
- Linear issues `MAR-62…69`: a standard DatePicker and swipe actions for schedules, and linkified URLs in bodies and comments.
- **RSS as an input source** (May 9): feed list, test mode, OPML import, an in-app RSS reader, and a fix for its scroll.
- New flat sidebar, gallery and video full-screen, Reddit 403 fix (browser-like headers), and **error digests** for failed polls. Cookie and token how-to guides came back to source settings.
- First run-in with the **macOS RSS reader layout-loop crash**. It was patched several times and finally moved to a sheet (see rule 4).
- iOS navigation experiments: a glass nav pill, swipe between sources, and a per-source tab bar. One dynamic tab-swap attempt "broke the app" and was reverted on May 17.

### Phase 4: Media, search, performance, blocker (late May – June)
- Discord video thumbnails, Tenor and Instagram thumbnails, tap-to-profile, a gallery context menu.
- **Full-text post search** with a source filter (May 27).
- Thread images failed to load after the first one. The root cause was a duplicate `matchedGeometryEffect` source, which was removed. A shared `ImageLoader` actor was added along the way.
- **Save to Photos / Save to Files** with JPEG/PNG normalization, on macOS and iOS. Added `scripts/install-macos.sh`.
- **Partial read indicator**: digests track scroll progress (migration 011) instead of open = read.
- **Slowfeed Blocker** Safari Web Extension (Jun 25): MV3, hides infinite surfaces on Reddit, Bluesky and YouTube, handles SPA navigation by polling the location, and hides Shorts structurally. It covers `m.youtube.com`, which needs its own iOS per-host permission.
- **Bluesky scroll-jank investigation** using Mark's Instruments traces, in several rounds:
  1. Read progress was mutating `@Observable` state every frame. Now throttled to 5% buckets.
  2. Thread flattening was O(n²). Now flattened once in `init`.
  3. The biggest cause was `NSDataDetector` running per post per render. Fixed with a shared detector, an `NSCache`, and cache warming off the main thread.
  4. Rows are now `Equatable` to skip re-evaluation caused by closure churn.
- RSS feed auto-discovery from site URLs (Jun 26).

### Phase 5: Long-running polish session (Jun 27 – Oct 8)
This was one long Claude Code session, auto-compacted several times. Mark reported issues from daily use:
- **Morning Brew:** the podcast feed didn't work, so Mark used a Kill the Newsletter email-to-RSS feed. Polls were flaky, so fetches got timeouts, retries and better rendering.
- Right-click delete for RSS feeds on macOS. Big-thread scroll jank fixed with a `LazyVStack`. Bluesky threads that broke at different pseudo-roots are now unified (`thread-merge.ts`).
- RSS preview rendering fixes (CSS leakage, hard wraps, entities). **Reddit flair**. Long Reddit selftext expands in the app.
- The app product was renamed to **Slowfeed** (the Xcode target is still `slowfeed-client`).
- Worked around the iOS "ghost keyboard" inset after switching apps (`GhostKeyboardFix.swift`). Gallery keyboard nav fixed. The iOS gallery dismiss "shake" took three tries; the final fix was a `fullScreenCover`.
- Media saving fixes. Reddit HLS videos get a direct MP4 `downloadUrl`. The RSS reader opens as a page. Video close-button overlap fixed.
- macOS settings sidebar. **The macOS RSS reader crash came back after a navigation push → now a full-pane overlay** (rule 4).
- Thread nesting is capped so digests stay decodable by the client. Search taps finally navigate correctly. The real cause was that nothing ever set the selected tab; it was moved into `AppState.selectedTab`.
- **Bluesky links:** truncated display text is kept, the full URL is the target, sent as `[text](url)` and parsed by a narrow regex in `LinkifiedText.swift`.
- **2026-07-26/27: full codebase review.** Mark asked to catalog problems without fixing them. See §6.
- The blocker hides YouTube's "Most relevant" shelf. Search results render as real post cards.
- **Bluesky video playback** and **OCR of image text** for search (tesseract.js, migration 012) (Aug 1).
- **Chrome version of the blocker** (Aug 26), generated from the Safari resources by `scripts/build-chrome-extension.sh`. A single linked YouTube Short is allowed, but scrolling Shorts is still blocked.
- Saving Bluesky videos works. AVFoundation can't export HLS, so it fetches the original upload instead.
- **Reddit cookie rejection detection** (Sep 8): a stale cookie used to produce a logged-out r/popular digest. Now it raises an error digest instead.
- **Bluesky poll failures** (Oct 7): upgraded `@atproto/api` from 0.13 to 0.24 because of lexicon drift. Failures now log the SDK's `cause`. Settings → Bluesky → Test now also calls `getTimeline`.

### Phase 6: Short sessions (Sep – Nov)
- 2026-09-13: `opencode` was getting `killed` on launch on the MacBook Air. That was a local setup question; no repo change.
- 2026-09-19 → committed 10-22: **saved posts show as one list, most recently saved first**, instead of grouped by source.
- 2026-10-22: **Instagram previews for Discord links** (Open Graph fallback when embed mirrors send empty component embeds). The blocker's shelf hiding is debounced with `setTimeout`, because `rAF` fired before paint on mobile Safari. The "always ship" rule was added.
- 2026-11-04: **Discord Components V2 cards** (embed-fixing bots put everything in `components`; also forwards via `message_snapshots`). Messages that are still empty are skipped. **Reddit video audio** when saving: Reddit renamed audio tracks to `CMAF_AUDIO_*`, so names are now read from the DASH manifest. Both shipped to the Mac, the iPhone and Railway.

---

## 5. Current state of the code (as of `270e754`)

**Server (`src/`).** Express JSON API in `ui/routes.ts`. Scheduling with `node-cron` in `scheduler.ts` and `schedules.ts`. Digests in `digest.ts` with structured `posts_json`. Dedup in `dedup.ts` (`sha256(source:postId)` in `seen_posts`). Sources in `sources/{reddit,bluesky,youtube,discord,mastodon,rss}.ts`. Also `feeds.ts` (RSS feed list and OPML), `thread-merge.ts`, `link-preview.ts`, `ocr.ts` (tesseract.js), `saved-posts.ts`, `webauthn.ts` and `oauth.ts`. There are **12 migrations** (001–012), run on startup, all idempotent.

**Client (`slowfeed-client/`).** A pure-SwiftUI Xcode project with no packages. The central `@Observable AppState` sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`. Key views:
- `DigestView`: post list, Bluesky threads, read progress.
- `PostView` / `PostHeaderView`.
- `MediaView`: galleries, video, saving.
- `LinkifiedText`: link detection and cache.
- `ImageLoader`: an actor. Mark has hand-edited this file; don't revert his changes.
- `RSSReaderView` / `RSSSettingsView`.
- `SearchView`, `SavedPostsView`, `SettingsView` (sidebar on macOS), `HTTPLogView`, `SourceTabBar`, `SafariBrowser`, `CookieGuide`.

**Blocker.** `slowfeed-client/SlowfeedBlocker/` is the Safari app extension target, wired by hand into `project.pbxproj`. Its `Resources/` folder is the **single source of truth**. `chrome-extension/` is a generated copy, committed. Re-run `./scripts/build-chrome-extension.sh` after any change to `Resources/`; `--check` verifies the copy is in sync.

**Debugging tools Mark uses.**
- The app's HTTP log viewer, and copying a post's JSON from the app, which is how he reports bugs.
- Server logs in Settings → Logs (an in-memory Winston buffer).
- `railway logs`.
- Direct prod DB queries via `railway variables --service Postgres` (`DATABASE_PUBLIC_URL`) with `pg`.

---

## 6. Open work

### 6a. July 2026 code-review catalog (mostly not acted on)
On 2026-07-26/27 Mark asked for a full-codebase review that "catalog[s] issues and describe[s] a proposed fix, but do not fix anything yet." The catalog was delivered, and Mark didn't pick a tier to work on. **Only #1 has been fixed since** (search taps, 2026-07-31). At handoff, a spot-check confirmed #3, #5, #6, #7, #9 and #14 are still in the code. The rest have not been re-checked but nothing in the git log touches them.

The suggested order was: 1–3 for day-to-day improvement, then 4–7 (silent data loss or server crashes), then 10–12 before the server is ever multi-user.

**Day-to-day**
1. ~~Search taps do nothing on iOS~~ — fixed (`AppState.selectedTab`).
2. **New replies in an already-seen thread are permanently suppressed.** `filterNewPosts` and `createDigest` dedup on the top-level `postId`, which for Bluesky and Mastodon is the thread *root*. The `parentHeight: 1000` change made this worse by resolving true roots more consistently. Fix: dedup on the leaf or timeline-entry ID, or check every node in the tree.
3. **Every settings save runs a full poll of every source, inline.** `restartScheduler()` → `startScheduler()` → awaited initial poll, called from `POST /api/config` and the schedule CRUD routes. It blocks the HTTP response and produces a spurious digest. Fix: run the initial poll only on process start.

**Server stability / silent data loss**

4. `seen_posts` is written before the digest row, with no transaction. A failed insert burns those posts. Fix: one transaction, or insert the digest first.
5. Cron callbacks aren't awaited and have no `.catch`, and `runScheduledPoll` rethrows. An unhandled rejection kills Node 20.
6. The pg `Pool` has no `'error'` handler. An idle connection dying crashes the process. Fix: add `pool.on('error', …)`.
7. `pollRunLock` is set before `createPollRun()` but cleared in a later `try/finally`, so it can stick forever.
8. Manual polls bypass the lock, so the same post can land in two digests. A scheduled poll that hits the lock is dropped, not queued (`pendingPollSchedule` is declared but never used).
9. Reddit, YouTube, Mastodon and Bluesky fetches have no timeouts. Discord aborts after 10 s with an `AbortController`, and RSS sets a 20 s parser timeout. Fix: add the same bound to the others, for example `AbortSignal.timeout(10_000)`.

**Security / privacy**

10. First-passkey registration is unauthenticated when no passkeys exist, so a fresh or wiped deploy could be claimed. It isn't exploitable today. Fix: require a setup token.
11. The session token is stored in plaintext in `UserDefaults` and in `http_logs.json` (the `X-Session-Id` header). Fix: Keychain, plus redaction.
12. The HTTP log detail view shows and copies credentials unredacted.
13. `finishRegistration` doesn't send `X-Session-Id`, so adding a second passkey fails once the cookie expires.
14. The session cookie lacks `secure`. `POST /api/poll/test` returns stack traces. `cleanupExpiredSessions` and `cleanupExpiredChallenges` are never called, so those tables grow forever.

**Client correctness**
- Launching offline drops you to the server-setup screen, because `initialize()` treats any error as a config error.
- Read-progress and scroll-position saves share one debounce `Task` and mark "saved" before the PUT. Switching digests quickly loses saves.
- Reddit selftext is entity-decoded twice, which mangles text like `Vec<String>`. `&amp;` is decoded first. Reddit `data-url` isn't entity-decoded, so query params break.
- `SFSafariViewController` gets non-http(s) URLs and crashes. Fix: validate the scheme, fall back to `openURL`.
- macOS j/k keyboard navigation: the sidebar `onChange` resets focus on every programmatic selection.
- A failed saved-posts load looks like "No Saved Posts". `AppState.error` isn't shown anywhere.
- An older, failed search request can overwrite newer results. The RSS "Enabled" toggle sticks off when the list fetch fails.
- Saved Mastodon threads show only the root post. HTTP log rows can't be selected on iOS.
- **Long tail:**
  - RSS `guid` isn't namespaced per feed. Bluesky `postId` is the bare rkey.
  - The Bluesky and Mastodon thread caches never hit.
  - Discord ignores `Retry-After`. `getNextRunTime` ignores the schedule's timezone.
  - `POST /api/config` doesn't type-check values. `/api/test/:source` falsely reports success for mastodon and rss.
  - Search doesn't escape backslashes. `digestCache` is unbounded. Mastodon `rawJson` bloats stored digests.
  - Logout doesn't clear client state. `presentationAnchor` force-unwraps the first window.

### 6b. Other open threads
- **Linear `MAR-77`: Add Reddit sign-in** (Backlog). Reddit currently relies on browser cookies Mark pastes into settings, and they expire. Cookie rejection now surfaces as an error digest, which is the cue to re-export.
- **Morning Brew via Kill the Newsletter.** Mark once asked about the server hosting its own email inbox for newsletters. That was never built; the Kill the Newsletter feed is the workaround.
- **Docs drift.** `README.md` still describes the old web UI, RSS output and Docker quick start. It's stale and should be rewritten around the native app if it matters. `CLAUDE.md` was refreshed at handoff.

---

## 7. Gotchas worth knowing up front

- **`posts_json` shape is a contract with the Swift client.** Decoding failures blank whole digests. That's why thread nesting is capped server-side and lone UTF-16 surrogates are stripped (`digest.ts`). Check Swift `Models.swift` before changing the post shape.
- **Bluesky SDK drift** shows up as `XRPCInvalidResponseError`. The `cause` now names the field. Upgrading `@atproto/api` is the usual fix.
- **Reddit and YouTube are scraped with Mark's browser cookies.** When either "stops working", suspect expired cookies first. The Reddit poller now logs the detected username and the subreddit spread of each fetch.
- **Info.plist:** the target uses `GENERATE_INFOPLIST_FILE = YES` *plus* `INFOPLIST_FILE` (for the `slowfeed://` URL scheme). They do merge. An earlier session wasted time "proving" otherwise by reading a stale DerivedData folder.
- **The Xcode project is hand-edited** for the extension target (UUID prefix `5FA0…`). Be careful with `project.pbxproj`.
- **Every push to `main` deploys production**, including docs-only commits.
