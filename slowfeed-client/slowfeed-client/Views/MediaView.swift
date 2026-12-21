import SwiftUI
import AVKit
import AVFoundation
import UniformTypeIdentifiers
import Photos
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Media Operations (Copy / Share)

/// Cross-platform copy / share / save for any `PostMedia`. Lives at module
/// scope so both the inline `MediaView` thumbnails and the
/// `ImageViewerOverlay` fullscreen gallery can present the same
/// long-press / right-click context menu.
///
/// Images are always re-encoded to JPEG (or PNG when they have
/// transparency) before copy/save. Source images are often HEIC / WebP,
/// and the system pasteboard otherwise writes a TIFF representation —
/// both behave badly when sent to Android / other platforms. Re-encoding
/// to a single, universally-supported type fixes that.
enum MediaOperations {

    // MARK: Copy

    static func copy(_ media: PostMedia) async {
        if media.type == "image" {
            guard let data = await download(media), let norm = normalizedImage(from: data) else { return }
            await MainActor.run {
                #if os(macOS)
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setData(norm.data, forType: NSPasteboard.PasteboardType(norm.utType.identifier))
                #else
                // Write a single, explicitly-typed representation (jpeg/png)
                // rather than UIPasteboard.image, which adds a TIFF rep.
                UIPasteboard.general.setData(norm.data, forPasteboardType: norm.utType.identifier)
                #endif
            }
            return
        }

        // Non-image (video / file): copy the file URL.
        guard let tempFileURL = await shareableFileURL(for: media) else { return }
        await MainActor.run {
            #if os(macOS)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([tempFileURL as NSURL])
            #else
            UIPasteboard.general.url = tempFileURL
            #endif
        }
    }

    // MARK: Share

    static func share(_ media: PostMedia) async {
        guard let shareURL = await shareableFileURL(for: media) else { return }

        await MainActor.run {
            #if os(macOS)
            let picker = NSSharingServicePicker(items: [shareURL])
            if let window = NSApp.keyWindow, let contentView = window.contentView {
                picker.show(relativeTo: contentView.bounds, of: contentView, preferredEdge: .minY)
            }
            #else
            let activityVC = UIActivityViewController(activityItems: [shareURL], applicationActivities: nil)
            let top = topViewController()
            activityVC.popoverPresentationController?.sourceView = top?.view
            top?.present(activityVC, animated: true)
            #endif
        }
    }

    // MARK: Save to Files

    static func saveToFiles(_ media: PostMedia) async {
        guard let fileURL = await shareableFileURL(for: media) else { return }

        await MainActor.run {
            #if os(macOS)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = fileURL.lastPathComponent
            if panel.runModal() == .OK, let dest = panel.url {
                // Requires the user-selected-files entitlement to be
                // readwrite — with the (previous) readonly grant this copy
                // failed silently and "Save to Files" appeared to do nothing.
                try? FileManager.default.removeItem(at: dest)
                try? FileManager.default.copyItem(at: fileURL, to: dest)
            }
            #else
            let picker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
            topViewController()?.present(picker, animated: true)
            #endif
        }
    }

    // MARK: Save to Photos

    static func saveToPhotos(_ media: PostMedia) async {
        let granted = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                cont.resume(returning: status == .authorized || status == .limited)
            }
        }
        guard granted else { return }

        do {
            if media.type == "video" {
                guard let url = await localVideoFile(for: media) else { return }
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
                }
            } else {
                guard let data = await download(media) else { return }
                // Save normalized JPEG/PNG bytes so the camera roll asset
                // isn't a stray HEIC/WebP/TIFF.
                let bytes = normalizedImage(from: data)?.data ?? data
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, data: bytes, options: nil)
                }
            }
        } catch {
            // Best-effort; matches the silent behavior of copy/share.
        }
    }

    // MARK: Video files (HLS-aware)

    /// True when the playable URL is a streaming manifest, not a file.
    private static func isStreamingManifest(_ urlString: String) -> Bool {
        urlString.lowercased().contains(".m3u8")
    }

    /// File extensions we're willing to hand to AVFoundation / Photos.
    /// AVURLAsset infers a file's type from its EXTENSION, so a temp file
    /// saved under the wrong one decodes as zero tracks and the save
    /// silently does nothing.
    private static let videoFileExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv"]

    /// Bluesky plays video from an HLS playlist and its posts carry no
    /// `downloadUrl`, so saving had nothing to download and failed silently.
    /// The original uploaded file is still retrievable: the playlist URL
    /// embeds the author's DID and the video's CID —
    /// `/watch/<did>/<cid>/playlist.m3u8` — which is exactly what
    /// `com.atproto.sync.getBlob` takes. That returns the source MP4, audio
    /// included. Requested from bsky.social, which proxies for accounts
    /// hosted on other PDSs (verified against a puffball.us-east account).
    ///
    /// Derived on the client rather than stored by the server so it also
    /// rescues videos in digests polled before this existed.
    static func blueskyBlobURL(forPlaylist urlString: String) -> URL? {
        guard let url = URL(string: urlString),
              url.host?.hasSuffix("video.bsky.app") == true else { return nil }
        // pathComponents drops the leading "/" and percent-decodes, so the
        // encoded `did%3Aplc%3A…` arrives as a plain `did:plc:…`.
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 3, parts[0] == "watch" else { return nil }
        let did = parts[1].removingPercentEncoding ?? parts[1]
        let cid = parts[2]
        guard did.hasPrefix("did:"), !cid.isEmpty else { return nil }
        var comps = URLComponents(string: "https://bsky.social/xrpc/com.atproto.sync.getBlob")
        comps?.queryItems = [
            URLQueryItem(name: "did", value: did),
            URLQueryItem(name: "cid", value: cid),
        ]
        return comps?.url
    }

    /// Inverse of `blueskyBlobURL`: Bluesky `com.atproto.sync.getBlob`
    /// responses don't support HTTP byte-range requests (`206 Partial Content`),
    /// so `AVPlayer` rejects them with `OSStatus -12939` ("Operation Stopped").
    /// Discord's `@Embedded` bot posts Bluesky videos as `getBlob` URLs, so
    /// rewrite them to Bluesky's HLS playlist for streaming playback.
    static func blueskyPlaylistURL(forBlob urlString: String) -> URL? {
        guard let comps = URLComponents(string: urlString),
              comps.path.hasSuffix("/com.atproto.sync.getBlob"),
              let did = comps.queryItems?.first(where: { $0.name == "did" })?.value,
              let cid = comps.queryItems?.first(where: { $0.name == "cid" })?.value,
              did.hasPrefix("did:"), !cid.isEmpty else { return nil }
        let encodedDid = did.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)?
            .replacingOccurrences(of: ":", with: "%3A") ?? did
        return URL(string: "https://video.bsky.app/watch/\(encodedDid)/\(cid)/playlist.m3u8")
    }

    /// Normalize a stored `PostMedia.url` into a URL `AVPlayer` can stream:
    /// decodes leftover `&amp;` HTML entities (older Reddit `hls_url` payloads)
    /// and rewrites Bluesky `getBlob` URLs to their HLS playlists.
    static func playableVideoURL(for urlString: String) -> URL? {
        let decoded = urlString.replacingOccurrences(of: "&amp;", with: "&")
        if let playlist = blueskyPlaylistURL(forBlob: decoded) {
            return playlist
        }
        return URL(string: decoded)
    }

    /// Async version of `playableVideoURL(for:)` that also resolves Discord
    /// embed-mirror URLs (e.g. `kkinstagram.com`, `ddinstagram.com`,
    /// `vxtwitter.com`, `fxtwitter.com`). Those mirrors check `User-Agent` and
    /// only redirect to the direct MP4 for `Discordbot`; `AVPlayer`'s
    /// `AppleCoreMedia` UA gets an HTML webpage instead and fails to play.
    /// Resolved at playback/save time (not poll time) because upstream CDN
    /// links (`fbcdn.net`) expire after ~9 hours.
    static func resolvePlayableVideoURL(for urlString: String) async -> URL? {
        guard let url = playableVideoURL(for: urlString) else { return nil }
        return await VideoMirrorResolver.shared.resolve(url)
    }

    /// True when `media` plays from a streaming manifest (`.m3u8`) and has
    /// an alternate direct-file source (`downloadUrl`, Reddit `v.redd.it`
    /// DASH manifest, or Bluesky `getBlob`) that `localVideoFile(for:)` can
    /// download/mux if the HLS playlist fails (e.g. Reddit's Fastly CDN
    /// caching an S3 403 on `HLSPlaylist.m3u8`, or an expired `?a=` token
    /// on an older saved post).
    static func hasLocalFallback(for media: PostMedia) -> Bool {
        guard isStreamingManifest(media.url) else { return false }
        if let downloadUrl = media.downloadUrl, playableVideoURL(for: downloadUrl) != nil {
            return true
        }
        if blueskyBlobURL(forPlaylist: media.url) != nil {
            return true
        }
        if let url = playableVideoURL(for: media.url),
           url.host?.contains("v.redd.it") == true {
            return true
        }
        return false
    }

    /// Produce a local, saveable video FILE for `media`.
    ///
    /// Reddit videos play from an HLS manifest — downloading that URL yields
    /// playlist text, which is why saving videos "did nothing". For those we
    /// download the direct fallback MP4 (`downloadUrl`, video-only) and mux
    /// in Reddit's separate audio track when one exists. Direct-file video
    /// URLs (Discord, Tenor, GIFs) download as-is.
    static func localVideoFile(for media: PostMedia) async -> URL? {
        var sourceURL: URL?
        var prefetchedDashFiles: [String]?
        if isStreamingManifest(media.url) {
            // Prefer an explicit direct file (Reddit sends one); otherwise try
            // to recover from Reddit's DASH manifest (older digests) or
            // Bluesky's blob endpoint.
            if let downloadUrl = media.downloadUrl, let url = playableVideoURL(for: downloadUrl) {
                sourceURL = url
            } else if let url = playableVideoURL(for: media.url),
                      url.host?.contains("v.redd.it") == true {
                let base = url.deletingLastPathComponent()
                let files = await redditDashBaseURLs(base: base)
                prefetchedDashFiles = files
                if let bestVideo = files
                    .filter({ !$0.localizedCaseInsensitiveContains("audio") })
                    .sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending })
                    .first {
                    sourceURL = base.appendingPathComponent(bestVideo)
                }
            } else {
                sourceURL = blueskyBlobURL(forPlaylist: media.url)
            }
        } else {
            sourceURL = await resolvePlayableVideoURL(for: media.url)
        }
        guard let sourceURL, !Task.isCancelled else { return nil }
        guard let videoData = await download(from: sourceURL), !Task.isCancelled else { return nil }
        // Never take the extension from the URL blindly: the blob endpoint's
        // path ends in `com.atproto.sync.getBlob`, whose "extension" would be
        // `getBlob` — enough to make AVFoundation read zero tracks.
        let urlExt = sourceURL.pathExtension.lowercased()
        let ext = videoFileExtensions.contains(urlExt) ? urlExt : "mp4"
        let videoFile = writeTempFile(data: videoData, ext: ext)

        // Reddit hosts audio as a sibling file next to the video file.
        guard sourceURL.host?.contains("v.redd.it") == true else { return videoFile }
        let base = sourceURL.deletingLastPathComponent()
        let audioCandidates: [String]
        if let files = prefetchedDashFiles, !files.isEmpty {
            audioCandidates = files
                .filter { $0.localizedCaseInsensitiveContains("audio") }
                .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        } else {
            audioCandidates = await redditAudioFileNames(base: base)
        }
        for name in audioCandidates {
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: videoFile)
                return nil
            }
            guard let audioData = await download(from: base.appendingPathComponent(name)),
                  !audioData.isEmpty else { continue }
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: videoFile)
                return nil
            }
            let audioFile = writeTempFile(data: audioData, ext: "mp4")
            defer { try? FileManager.default.removeItem(at: audioFile) }
            if let muxed = await muxVideoAudio(videoFile: videoFile, audioFile: audioFile) {
                try? FileManager.default.removeItem(at: videoFile)
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: muxed)
                    return nil
                }
                return muxed
            }
            break // audio existed but mux failed — fall back to silent video
        }
        return videoFile
    }

    /// Read `<BaseURL>` entries from a `v.redd.it` DASH manifest.
    private static func redditDashBaseURLs(base: URL) async -> [String] {
        guard let data = await download(from: base.appendingPathComponent("DASHPlaylist.mpd")),
              let manifest = String(data: data, encoding: .utf8) else { return [] }
        return manifest.matches(of: #/<BaseURL>([^<]+)</BaseURL>/#).map { String($0.1) }
    }

    /// Audio files for the Reddit video at `base`, best quality first. Reddit
    /// has renamed these before (`DASH_audio` → `DASH_AUDIO_128` → `CMAF_AUDIO_128`),
    /// and a wrong guess just saves a silent video, so go by what the video's
    /// DASH manifest lists. A video with no sound lists none. The fixed names
    /// are only for when the manifest can't be read.
    private static func redditAudioFileNames(base: URL) async -> [String] {
        let files = await redditDashBaseURLs(base: base)
        if !files.isEmpty {
            return files
                .filter { $0.localizedCaseInsensitiveContains("audio") }
                .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        }
        return ["CMAF_AUDIO_128.mp4", "CMAF_AUDIO_64.mp4",
                "DASH_AUDIO_128.mp4", "DASH_AUDIO_64.mp4", "DASH_audio.mp4"]
    }

    /// Combine a video-only MP4 and an audio-only MP4 into one playable
    /// file via AVMutableComposition + passthrough export (no re-encode).
    private static func muxVideoAudio(videoFile: URL, audioFile: URL) async -> URL? {
        let videoAsset = AVURLAsset(url: videoFile)
        let audioAsset = AVURLAsset(url: audioFile)
        let composition = AVMutableComposition()
        do {
            guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first,
                  let compVideo = composition.addMutableTrack(withMediaType: .video,
                                                              preferredTrackID: kCMPersistentTrackID_Invalid)
            else { return nil }
            let duration = try await videoAsset.load(.duration)
            let range = CMTimeRange(start: .zero, duration: duration)
            try compVideo.insertTimeRange(range, of: videoTrack, at: .zero)
            compVideo.preferredTransform = try await videoTrack.load(.preferredTransform)

            if let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first,
               let compAudio = composition.addMutableTrack(withMediaType: .audio,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid) {
                // Clamp to the video duration; Reddit's audio track can run
                // a hair longer and passthrough export rejects overhang.
                let audioDuration = try await audioAsset.load(.duration)
                let audioRange = CMTimeRange(start: .zero, duration: CMTimeMinimum(duration, audioDuration))
                try compAudio.insertTimeRange(audioRange, of: audioTrack, at: .zero)
            }

            guard let export = AVAssetExportSession(asset: composition,
                                                    presetName: AVAssetExportPresetPassthrough)
            else { return nil }
            let outURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("slowfeed_video_\(UUID().uuidString.prefix(8)).mp4")
            try await export.export(to: outURL, as: .mp4)
            return outURL
        } catch {
            return nil
        }
    }

    // MARK: - Helpers

    private static func download(_ media: PostMedia) async -> Data? {
        guard let url = URL(string: media.url) else { return nil }
        return await download(from: url)
    }

    /// Status-checked download. The audio-track probing in
    /// `localVideoFile` depends on this: v.redd.it answers missing files
    /// with a 403/404 XML body that must not be mistaken for media bytes.
    private static func download(from url: URL) async -> Data? {
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) { return nil }
            return data
        } catch {
            return nil
        }
    }

    /// Local temp file ready for share / save / copy-as-file:
    /// normalized JPEG/PNG for images, a real playable file for videos
    /// (HLS-aware — see `localVideoFile`), raw bytes otherwise.
    private static func shareableFileURL(for media: PostMedia) async -> URL? {
        if media.type == "video" {
            return await localVideoFile(for: media)
        }
        guard let data = await download(media) else { return nil }
        if media.type == "image", let norm = normalizedImage(from: data) {
            return writeTempFile(data: norm.data, ext: norm.ext)
        }
        return writeTempFile(data: data, ext: fileExtension(for: media))
    }

    /// Re-encode image bytes to a portable type: PNG when the image has
    /// an alpha channel (to preserve transparency), JPEG otherwise.
    /// Returns nil if the data isn't a decodable image.
    static func normalizedImage(from data: Data) -> (data: Data, utType: UTType, ext: String)? {
        #if os(macOS)
        guard let nsImage = NSImage(data: data),
              let tiff = nsImage.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        if rep.hasAlpha, let png = rep.representation(using: .png, properties: [:]) {
            return (png, .png, "png")
        }
        if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.95]) {
            return (jpeg, .jpeg, "jpg")
        }
        return nil
        #else
        guard let image = UIImage(data: data) else { return nil }
        if imageHasAlpha(image), let png = image.pngData() {
            return (png, .png, "png")
        }
        if let jpeg = image.jpegData(compressionQuality: 0.95) {
            return (jpeg, .jpeg, "jpg")
        }
        return nil
        #endif
    }

    #if !os(macOS)
    private static func imageHasAlpha(_ image: UIImage) -> Bool {
        guard let alpha = image.cgImage?.alphaInfo else { return false }
        switch alpha {
        case .first, .last, .premultipliedFirst, .premultipliedLast:
            return true
        default:
            return false
        }
    }
    #endif

    private static func fileExtension(for media: PostMedia) -> String {
        let urlExt = URL(string: media.url)?.pathExtension ?? ""
        if !urlExt.isEmpty { return urlExt }
        switch media.type {
        case "video": return "mp4"
        case "image": return "jpg"
        default: return "bin"
        }
    }

    private static func writeTempFile(data: Data, ext: String) -> URL {
        let filename = "slowfeed_media_\(UUID().uuidString.prefix(8)).\(ext)"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try? data.write(to: tempURL)
        return tempURL
    }

    #if !os(macOS)
    /// Topmost presented view controller, so we present over the gallery
    /// overlay / any open sheet rather than the bare root.
    @MainActor
    static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .first { $0.activationState == .foregroundActive } as? UIWindowScene
            ?? UIApplication.shared.connectedScenes.first as? UIWindowScene
        var top = scene?.keyWindow?.rootViewController
            ?? scene?.windows.first?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
    #endif
}

/// Resolves Discord embed-mirror URLs (like `kkinstagram.com`) to their direct
/// video stream URLs using a `Discordbot` User-Agent without downloading the
/// video body. Results are cached for 1 hour so repeat plays/saves/aspect loads
/// reuse the same CDN URL while still staying well within `fbcdn.net` TTLs.
private actor VideoMirrorResolver {
    static let shared = VideoMirrorResolver()

    private static let mirrorDomains = [
        "kkinstagram.com", "ddinstagram.com", "eeinstagram.com",
        "vxinstagram.com", "instagramez.com", "zzinstagram.com",
        "vxtwitter.com", "fxtwitter.com", "fixupx.com",
        "vxtiktok.com",
    ]
    private static let discordBotUA = "Mozilla/5.0 (compatible; Discordbot/2.0; +https://discordapp.com)"
    private static let cacheTTL: TimeInterval = 3600

    private var cache: [URL: (resolved: URL, expiresAt: Date)] = [:]

    private static func isMirror(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return mirrorDomains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    func resolve(_ url: URL) async -> URL {
        guard Self.isMirror(url) else { return url }
        let now = Date()
        if let hit = cache[url], hit.expiresAt > now {
            return hit.resolved
        }

        let resolved = await Self.followWithDiscordBotUA(url) ?? url
        if resolved != url {
            cache[url] = (resolved, now.addingTimeInterval(Self.cacheTTL))
        }
        return resolved
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static func followWithDiscordBotUA(_ initialURL: URL) async -> URL? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var current = initialURL
        for _ in 0..<3 {
            var req = URLRequest(url: current)
            req.httpMethod = "GET"
            req.setValue(discordBotUA, forHTTPHeaderField: "User-Agent")
            // Limit body bytes in case a mirror returns a direct 200 MP4.
            req.setValue("bytes=0-16383", forHTTPHeaderField: "Range")
            do {
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse else { return nil }
                if (300..<400).contains(http.statusCode),
                   let loc = http.value(forHTTPHeaderField: "Location"),
                   let next = URL(string: loc, relativeTo: current)?.absoluteURL {
                    if !isMirror(next) {
                        return next
                    }
                    current = next
                    continue
                }
                let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                if contentType.contains("video/") {
                    return current
                }
                if contentType.contains("text/html"),
                   let html = String(data: data, encoding: .utf8),
                   let ogVideo = extractOgVideo(from: html),
                   let videoURL = URL(string: ogVideo, relativeTo: current)?.absoluteURL {
                    return videoURL
                }
                return nil
            } catch {
                return nil
            }
        }
        return nil
    }

    private static func extractOgVideo(from html: String) -> String? {
        let patterns = [
            #"<meta[^>]+property\s*=\s*["']og:video:secure_url["'][^>]*content\s*=\s*["']([^"']+)["']"#,
            #"<meta[^>]+content\s*=\s*["']([^"']+)["'][^>]*property\s*=\s*["']og:video:secure_url["']"#,
            #"<meta[^>]+property\s*=\s*["']og:video["'][^>]*content\s*=\s*["']([^"']+)["']"#,
            #"<meta[^>]+content\s*=\s*["']([^"']+)["'][^>]*property\s*=\s*["']og:video["']"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let range = Range(match.range(at: 1), in: html) {
                return String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
            }
        }
        return nil
    }
}

/// Reusable copy / save / share menu items for a single `PostMedia`.
/// Used by both the inline thumbnails and the fullscreen gallery viewer.
@ViewBuilder
func MediaContextMenuItems(_ media: PostMedia) -> some View {
    Button {
        Task { await MediaOperations.copy(media) }
    } label: {
        Label("Copy", systemImage: "doc.on.doc")
    }
    Button {
        Task { await MediaOperations.saveToPhotos(media) }
    } label: {
        Label("Save to Photos", systemImage: "photo.badge.arrow.down")
    }
    Button {
        Task { await MediaOperations.saveToFiles(media) }
    } label: {
        Label("Save to Files", systemImage: "folder.badge.plus")
    }
    Button {
        Task { await MediaOperations.share(media) }
    } label: {
        Label("Share", systemImage: "square.and.arrow.up")
    }
}

// MARK: - Media View

/// Renders a post's images and videos. One image → centered thumb; 2+ →
/// horizontal carousel. Tapping any image calls `onSelectImage` with the
/// full `[PostMedia]` array so the caller can open ``ImageViewerOverlay``
/// with alt text preserved.
struct MediaView: View {
    let media: [PostMedia]
    let postTitle: String
    var imageNamespace: Namespace.ID?
    var onSelectImage: (([PostMedia], Int) -> Void)?
    /// True when the parent post is flagged NSFW. Combined with
    /// `appState.blurNSFW` this drives the per-post blur. Defaults to
    /// `false` so non-NSFW posts (and callers that don't care) never blur.
    var isNSFW: Bool = false

    @Environment(\.openURL) private var openURL
    @Environment(AppState.self) private var appState
    /// Per-MediaView (i.e. per-post) reveal flag. Tap-to-reveal lasts only as
    /// long as this view stays in memory; revisiting the post re-blurs.
    @State private var nsfwRevealed: Bool = false

    /// True iff blur should currently be applied. Encapsulates the AppState
    /// preference + the per-post reveal toggle so callsites stay terse.
    private var shouldBlurNSFW: Bool {
        isNSFW && appState.blurNSFW && !nsfwRevealed
    }

    private var images: [PostMedia] { media.filter { $0.type == "image" } }
    private var videos: [PostMedia] { media.filter { $0.type == "video" } }
    private var files: [PostMedia] { media.filter { $0.type == "file" } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if images.count == 1, let img = images.first, let url = URL(string: img.url) {
                imageThumb(url: url, media: img, index: 0)
                    // maxHeight too: without it a very tall image (or a
                    // degenerate intrinsic size from a failed load) can
                    // inflate the row into a screen-sized blank block.
                    // The image keeps its aspect ratio (.fit inside
                    // imageThumb) — tall images just render smaller; the
                    // gallery viewer still shows them full size.
                    .frame(maxWidth: 600, maxHeight: 700, alignment: .topLeading)
                    .contextMenu { mediaContextMenu(for: img) }
            } else if images.count > 1 {
                GeometryReader { geo in
                    let itemWidth = min(geo.size.width - 24, 600.0)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 12) {
                            ForEach(Array(images.enumerated()), id: \.offset) { index, img in
                                if let url = URL(string: img.url) {
                                    imageThumb(url: url, media: img, index: index, galleryPosition: (index + 1, images.count))
                                        .frame(width: itemWidth, height: min(itemWidth * 0.75, 400))
                                        .contextMenu { mediaContextMenu(for: img) }
                                }
                            }
                        }
                        .scrollTargetLayout()
                        .padding(.horizontal, 12)
                    }
                    .scrollTargetBehavior(.viewAligned)
                }
                // Pin width to the parent so the GeometryReader doesn't try
                // to take its parent's intrinsic content width on iPhone.
                .frame(maxWidth: .infinity)
                .frame(height: min(400, 300))
            }

            ForEach(videos, id: \.url) { vid in
                InlineVideoPlayer(media: vid)
                    // 600pt cap on both axes: landscape videos fill the width,
                    // vertical (9:16) videos cap at 600 tall instead of bloating
                    // up to 1000+pt.
                    .frame(maxWidth: 600, maxHeight: 600)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .blur(radius: shouldBlurNSFW ? 32 : 0)
                    .overlay {
                        if shouldBlurNSFW {
                            NSFWRevealOverlay { nsfwRevealed = true }
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .contextMenu { mediaContextMenu(for: vid) }
            }

            ForEach(files, id: \.url) { file in
                if let url = URL(string: file.url) {
                    Button {
                        openURL(url)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.fill")
                                .foregroundStyle(.secondary)
                            Text(file.filename ?? url.lastPathComponent)
                                .font(.subheadline)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.right.square")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .contextMenu { mediaContextMenu(for: file) }
                }
            }
        }
    }

    @ViewBuilder
    private func imageThumb(
        url: URL,
        media: PostMedia,
        index: Int,
        galleryPosition: (current: Int, total: Int)? = nil
    ) -> some View {
        let altText = (media.alt?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        // Load the smaller thumbnail for the inline card, not the
        // full-resolution image. A long Bluesky thread renders many
        // images at once; decoding ~25 feed_fullsize bitmaps (2000px+,
        // ~12MB each decoded) at once blows the memory budget. The
        // fullsize URL is still what the gallery viewer loads (via
        // onSelectImage → `images`).
        let displayURL = media.thumbnailUrl.flatMap(URL.init(string:)) ?? url
        let placeholderRatio = media.aspectRatio
            ?? MediaAspectCache.shared.aspectRatio(for: displayURL)
            ?? MediaAspectCache.shared.aspectRatio(for: url)
            ?? (4.0 / 3.0)
        CachedImage(url: displayURL) {
            RoundedRectangle(cornerRadius: 8)
                .fill(.quaternary)
                .aspectRatio(placeholderRatio, contentMode: .fit)
        }
        .aspectRatio(contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        // NOTE: deliberately NO matchedGeometryEffect here. A thread
        // renders many image thumbnails into one shared namespace, and
        // the same fullsize URL recurs as a matched-geometry *source*
        // across re-renders → SwiftUI logs "Multiple inserted views ...
        // have isSource: true, results are undefined" and gives those
        // views zero/garbage geometry, so every image past the first
        // collapsed and appeared not to load. The open-into-gallery
        // hero animation isn't worth that; the viewer just cross-fades.
        .blur(radius: shouldBlurNSFW ? 32 : 0)
        // Pin a click region the size of the image so the reveal overlay
        // and the open-fullscreen tap don't both fire.
        .overlay {
            if shouldBlurNSFW {
                NSFWRevealOverlay { nsfwRevealed = true }
            }
        }
        .overlay(alignment: .bottomLeading) {
            if altText != nil, !shouldBlurNSFW {
                AltBadge()
                    .padding(8)
            }
        }
        .overlay(alignment: .topTrailing) {
            if let pos = galleryPosition, !shouldBlurNSFW {
                GalleryIndexBadge(current: pos.current, total: pos.total)
                    .padding(8)
            }
        }
        .accessibilityLabel(altText ?? "Image")
        .onTapGesture {
            // When blurred, the overlay handles taps. Otherwise open viewer.
            guard !shouldBlurNSFW else { return }
            onSelectImage?(images, index)
        }
    }

    @ViewBuilder
    private func mediaContextMenu(for media: PostMedia) -> some View {
        MediaContextMenuItems(media)
    }
}

// MARK: - Alt Badge

/// The small "ALT" overlay we stamp on image thumbnails when they have alt text.
struct AltBadge: View {
    var body: some View {
        Text("ALT")
            .font(.caption2)
            .fontWeight(.semibold)
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityHidden(true)
    }
}

// MARK: - Gallery Index Badge

/// "1 / 3"-style pill shown in the top-right corner of each image in an
/// inline gallery. Replaces the old "N images" text below the gallery.
struct GalleryIndexBadge: View {
    let current: Int
    let total: Int

    var body: some View {
        Text("\(current) / \(total)")
            .font(.caption2)
            .fontWeight(.semibold)
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.black.opacity(0.55), in: Capsule())
            .accessibilityLabel("Image \(current) of \(total)")
    }
}

// MARK: - NSFW Reveal Overlay

/// Center-stamped "Show NSFW Content" affordance shown over a blurred image
/// or video thumbnail. Tapping anywhere on the overlay reveals the media for
/// the rest of this view's lifetime (no persisted reveal — privacy default).
struct NSFWRevealOverlay: View {
    var onReveal: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.15)
            VStack(spacing: 8) {
                Image(systemName: "eye.slash.fill")
                    .font(.title)
                Text("Sensitive Content")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text("Tap to show")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
        }
        .contentShape(Rectangle())
        .onTapGesture { onReveal() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Sensitive content. Tap to reveal.")
    }
}

// MARK: - Inline Video Player

#if os(macOS)
struct NativePlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}
#endif

/// Inline video player. Hands the URL straight to `AVPlayer`, which natively
/// plays HLS (`.m3u8`) and progressive MP4 — including Reddit videos via
/// `hls_url`, since AVPlayer handles the muxed video+audio itself.
///
/// The player's frame uses the video's natural aspect ratio loaded from the
/// asset (honoring `preferredTransform`) rather than a hardcoded 16:9, so
/// vertical videos render without letterboxing.
/// In-feed video preview. Renders a tappable thumbnail (poster image
/// with a play overlay) and opens the video in a fullscreen player on
/// tap — videos no longer play inline (MAR-70). The thumbnail's aspect
/// ratio is loaded from the asset itself so vertical videos preview
/// correctly even before the player opens.
struct InlineVideoPlayer: View {
    let media: PostMedia

    @Environment(\.openURL) private var openURL
    /// Seeded synchronously from server dimensions or `MediaAspectCache` so
    /// recycling off-screen rows never resets a vertical video back to 16:9.
    @State private var aspectRatio: CGFloat
    @State private var generatedPoster: CGImage?
    @State private var showFullscreen = false

    init(media: PostMedia) {
        self.media = media
        let thumbURL = media.thumbnailUrl.flatMap(URL.init(string:))
        let videoURL = MediaOperations.playableVideoURL(for: media.url)
        let initialRatio = media.aspectRatio
            ?? thumbURL.flatMap { MediaAspectCache.shared.aspectRatio(for: $0) }
            ?? videoURL.flatMap { MediaAspectCache.shared.aspectRatio(for: $0) }
            ?? (16.0 / 9.0)
        _aspectRatio = State(initialValue: initialRatio)
    }

    /// True when we already know the video's true aspect ratio (server dims,
    /// cached thumbnail bitmap, or cached aspect ratio) and don't need to probe
    /// AVURLAsset tracks just for layout sizing.
    private var hasKnownAspectRatio: Bool {
        if media.aspectRatio != nil { return true }
        if let thumbURL = media.thumbnailUrl.flatMap(URL.init(string:)),
           ImageCache.shared.image(for: thumbURL) != nil || MediaAspectCache.shared.aspectRatio(for: thumbURL) != nil {
            return true
        }
        if let videoURL = MediaOperations.playableVideoURL(for: media.url),
           MediaAspectCache.shared.aspectRatio(for: videoURL) != nil {
            return true
        }
        return false
    }

    /// YouTube watch/shorts URLs are HTML pages, not direct streams that
    /// AVPlayer can play — open them in YouTube/Safari instead of a black player.
    private var externalVideoURL: URL? {
        guard let url = URL(string: media.url),
              let host = url.host?.lowercased(),
              host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com") else {
            return nil
        }
        return url
    }

    var body: some View {
        thumbnailPlaceholder
            .contentShape(Rectangle())
            .onTapGesture {
                if let ext = externalVideoURL {
                    openURL(ext)
                } else {
                    showFullscreen = true
                }
            }
            .task {
                guard externalVideoURL == nil else { return }
                let needsAspect = !hasKnownAspectRatio
                let needsPoster = media.thumbnailUrl == nil
                guard needsAspect || needsPoster,
                      let url = await MediaOperations.resolvePlayableVideoURL(for: media.url) else { return }
                let fallbackURL = media.downloadUrl.flatMap(MediaOperations.playableVideoURL(for:))
                if needsAspect {
                    var resolvedRatio: CGFloat?
                    if let ratio = await Self.loadAspectRatio(for: url), ratio > 0 {
                        resolvedRatio = ratio
                    } else if let fallbackURL, let ratio = await Self.loadAspectRatio(for: fallbackURL), ratio > 0 {
                        resolvedRatio = ratio
                    }
                    if let resolvedRatio {
                        aspectRatio = resolvedRatio
                        if let rawVideoURL = MediaOperations.playableVideoURL(for: media.url) {
                            MediaAspectCache.shared.store(resolvedRatio, for: rawVideoURL)
                        }
                        if let thumbURL = media.thumbnailUrl.flatMap(URL.init(string:)) {
                            MediaAspectCache.shared.store(resolvedRatio, for: thumbURL)
                        }
                    }
                }
                if needsPoster {
                    if let poster = await Self.generatePoster(for: url) {
                        generatedPoster = poster
                    } else if let fallbackURL {
                        generatedPoster = await Self.generatePoster(for: fallbackURL)
                    }
                }
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $showFullscreen) {
                FullscreenVideoView(media: media, onDismiss: { showFullscreen = false })
            }
            #else
            .sheet(isPresented: $showFullscreen) {
                FullscreenVideoView(media: media, onDismiss: { showFullscreen = false })
                    .frame(minWidth: 600, minHeight: 400)
            }
            #endif
    }

    private var thumbnailPlaceholder: some View {
        ZStack {
            if let thumbUrl = media.thumbnailUrl, let url = URL(string: thumbUrl) {
                // Thumbnail sizes itself to its own intrinsic ratio, so
                // vertical videos preview correctly without a pre-load.
                CachedImage(url: url) {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.quaternary)
                        .aspectRatio(aspectRatio, contentMode: .fit)
                }
                .aspectRatio(contentMode: .fit)
            } else if let generatedPoster {
                Image(decorative: generatedPoster, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.quaternary)
                    .aspectRatio(aspectRatio, contentMode: .fit)
            }

            Image(systemName: "play.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(.white.opacity(0.9))
                .shadow(radius: 4)
        }
    }

    /// Generate a first-frame poster for videos that didn't ship a thumbnailUrl
    /// (e.g. `kkinstagram.com` reels from Discord).
    static func generatePoster(for url: URL) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 720)
        return try? await generator.image(at: .zero).image
    }

    /// Load the asset's natural aspect ratio, honoring `preferredTransform` so
    /// portrait videos recorded sideways still present as portrait.
    static func loadAspectRatio(for url: URL) async -> CGFloat? {
        let asset = AVURLAsset(url: url)
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
            async let sizeLoad = track.load(.naturalSize)
            async let transformLoad = track.load(.preferredTransform)
            let size = try await sizeLoad
            let transform = try await transformLoad
            let oriented = size.applying(transform)
            let w = abs(oriented.width), h = abs(oriented.height)
            guard w > 0, h > 0 else { return nil }
            return w / h
        } catch {
            return nil
        }
    }
}

/// Fullscreen video player presented when the user taps an in-feed video
/// thumbnail. Loops, fills the screen, dismisses via the close button or
/// the player's own controls.
struct FullscreenVideoView: View {
    let media: PostMedia
    let onDismiss: () -> Void

    @State private var player: AVPlayer?
    @State private var loopObserver: NSObjectProtocol?
    @State private var tempVideoURL: URL?
    #if !os(macOS)
    @State private var dismissDrag: CGSize = .zero
    @State private var backgroundOpacity: Double = 1.0
    #endif

    var body: some View {
        ZStack {
            Color.black
                #if !os(macOS)
                .opacity(backgroundOpacity)
                #endif
                .ignoresSafeArea()

            if let player {
                #if os(macOS)
                NativePlayerView(player: player)
                    .ignoresSafeArea()
                #else
                VideoPlayer(player: player)
                    .ignoresSafeArea()
                    .offset(y: dismissDrag.height)
                    .scaleEffect(dismissScale)
                #endif
            } else {
                ProgressView().tint(.white)
            }

            VStack {
                HStack {
                    // Top-LEADING: the player's own volume control lives in
                    // the top-right corner, and the close button was sitting
                    // right on top of it.
                    Button(action: onDismiss) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white.opacity(0.85))
                            .padding()
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                Spacer()
            }
            #if !os(macOS)
            .opacity(backgroundOpacity)
            #endif
        }
        #if !os(macOS)
        // Swipe down (or up) anywhere on the video to dismiss, with
        // visual feedback as the user drags. Photos-app-style. (MAR-75)
        .simultaneousGesture(dismissDragGesture())
        #endif
        .task { await setupPlayer() }
        .onDisappear { teardownPlayer() }
    }

    #if !os(macOS)
    private var dismissScale: CGFloat {
        guard dismissDrag != .zero else { return 1.0 }
        return max(0.7, 1.0 - abs(dismissDrag.height) / 1000)
    }

    private func dismissDragGesture() -> some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                // Vertical-dominant drags only; horizontal pan should
                // pass through to the player's scrubber if it ever gets
                // recognized.
                guard abs(value.translation.height) > abs(value.translation.width) else { return }
                dismissDrag = value.translation
                let progress = min(abs(value.translation.height) / 300, 1.0)
                backgroundOpacity = Double(1.0 - progress * 0.6)
            }
            .onEnded { value in
                guard dismissDrag != .zero else { return }
                let vy = value.velocity.height
                if abs(dismissDrag.height) > 120 || abs(vy) > 800 {
                    onDismiss()
                } else {
                    withAnimation(.spring(duration: 0.3)) {
                        dismissDrag = .zero
                        backgroundOpacity = 1.0
                    }
                }
            }
    }
    #endif

    private func setupPlayer() async {
        guard let url = await MediaOperations.resolvePlayableVideoURL(for: media.url),
              !Task.isCancelled else { return }
        #if !os(macOS)
        // Default iOS audio session is `.soloAmbient`, which obeys the
        // hardware Silent Mode switch / Action Button and silences all
        // AVPlayer output on phone speakers. Switch to `.playback` so
        // explicitly-opened fullscreen videos play with sound, matching
        // Safari, Photos, Reddit, Discord, and Bluesky.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
        #endif

        let primaryItem = AVPlayerItem(url: url)
        let primaryPlayer = AVPlayer(playerItem: primaryItem)

        if MediaOperations.hasLocalFallback(for: media) {
            // Wait for the manifest to load before presenting the player so a
            // transient CDN 403 (e.g. Reddit Fastly caching an S3 AccessDenied
            // on HLSPlaylist.m3u8) or an expired signed token on a saved post
            // seamlessly falls back to the direct MP4 + muxed audio instead of
            // showing AVPlayer's broken-play error screen.
            let status = await Self.waitForStatus(of: primaryItem)
            guard !Task.isCancelled else { return }
            if status == .failed {
                primaryPlayer.pause()
                if let localURL = await MediaOperations.localVideoFile(for: media) {
                    if Task.isCancelled {
                        try? FileManager.default.removeItem(at: localURL)
                        return
                    }
                    tempVideoURL = localURL
                    startPlayback(AVPlayer(url: localURL))
                    return
                }
            }
        }

        startPlayback(primaryPlayer)
    }

    private func startPlayback(_ p: AVPlayer) {
        p.isMuted = false
        p.volume = 1.0
        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: p.currentItem,
            queue: .main
        ) { _ in
            p.seek(to: .zero)
            p.play()
        }
        p.play()
        player = p
    }

    /// Suspend until `item.status` leaves `.unknown`, or return `.unknown`
    /// immediately if the enclosing Swift task is cancelled.
    private static func waitForStatus(of item: AVPlayerItem) async -> AVPlayerItem.Status {
        if item.status != .unknown { return item.status }

        final class WaitState: @unchecked Sendable {
            let lock = NSLock()
            var observation: NSKeyValueObservation?
            var continuation: CheckedContinuation<AVPlayerItem.Status, Never>?
            var resumed = false

            func finish(_ status: AVPlayerItem.Status) {
                lock.lock()
                guard !resumed else { lock.unlock(); return }
                resumed = true
                let obs = observation
                let cont = continuation
                observation = nil
                continuation = nil
                lock.unlock()
                obs?.invalidate()
                cont?.resume(returning: status)
            }
        }

        let state = WaitState()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                state.lock.lock()
                if state.resumed {
                    state.lock.unlock()
                    cont.resume(returning: .unknown)
                    return
                }
                state.continuation = cont
                state.lock.unlock()

                let obs = item.observe(\.status, options: [.initial, .new]) { observed, _ in
                    if observed.status != .unknown {
                        state.finish(observed.status)
                    }
                }
                state.lock.lock()
                if state.resumed {
                    state.lock.unlock()
                    obs.invalidate()
                } else {
                    state.observation = obs
                    state.lock.unlock()
                }
                if Task.isCancelled {
                    state.finish(.unknown)
                }
            }
        } onCancel: {
            state.finish(.unknown)
        }
    }

    private func teardownPlayer() {
        player?.pause()
        if let observer = loopObserver {
            NotificationCenter.default.removeObserver(observer)
            loopObserver = nil
        }
        player = nil
        if let temp = tempVideoURL {
            try? FileManager.default.removeItem(at: temp)
            tempVideoURL = nil
        }
        #if !os(macOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

// MARK: - Zoomable Image (iOS)

#if !os(macOS)
/// Photos-app-style zoomable image backed by UIScrollView. Handles pinch
/// anchoring, pan within bounds with rubber-banding, bounce at zoom limits,
/// and double-tap-to-zoom-at-location natively — none of which are
/// reliable with SwiftUI's gesture primitives alone.
///
/// The parent owns the image view bounds; this representable fills them.
/// A `zoomScale` binding is exposed so the overlay can use it to gate
/// swipe-to-dismiss (only at 1x).
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage?
    @Binding var zoomScale: CGFloat
    var onSingleTap: (() -> Void)? = nil

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 6
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.bouncesZoom = true
        scroll.decelerationRate = .fast
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.backgroundColor = .clear

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(imageView)

        // Pin the image view to both the content and the frame guides so it
        // stays centered and resizes with the scroll view at 1x zoom.
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])

        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scroll

        let doubleTap = UITapGestureRecognizer(target: context.coordinator,
                                               action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: context.coordinator,
                                               action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scroll.addGestureRecognizer(singleTap)

        return scroll
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {
        if context.coordinator.imageView?.image != image {
            context.coordinator.imageView?.image = image
            uiView.setZoomScale(1, animated: false)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?
        var parent: ZoomableImage

        init(parent: ZoomableImage) { self.parent = parent }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            // Push the current zoom back up to SwiftUI so the overlay can
            // disable swipe-to-dismiss while zoomed in.
            let s = scrollView.zoomScale
            if abs(parent.zoomScale - s) > 0.001 {
                DispatchQueue.main.async { self.parent.zoomScale = s }
            }
        }

        @objc func handleDoubleTap(_ gr: UITapGestureRecognizer) {
            guard let scroll = scrollView, let imageView else { return }
            if scroll.zoomScale > scroll.minimumZoomScale + 0.001 {
                scroll.setZoomScale(scroll.minimumZoomScale, animated: true)
            } else {
                // Zoom to the tap location at 3x — matches Photos behavior.
                let targetScale: CGFloat = 3
                let location = gr.location(in: imageView)
                let w = scroll.bounds.width / targetScale
                let h = scroll.bounds.height / targetScale
                let rect = CGRect(x: location.x - w / 2, y: location.y - h / 2, width: w, height: h)
                scroll.zoom(to: rect, animated: true)
            }
        }

        @objc func handleSingleTap(_ gr: UITapGestureRecognizer) {
            parent.onSingleTap?()
        }
    }
}

/// One page inside the iOS image-viewer TabView: loads its own UIImage
/// (sharing the app's NSCache) and owns its own zoom state, so each image
/// in the gallery can be pinched independently and swiping resets to 1×
/// on each page.
///
/// `namespace` is retained for call-site compatibility but no longer
/// drives a matchedGeometryEffect — see the note in `imageThumb`. The
/// viewer cross-fades in instead of a hero zoom.
struct PagedZoomableImage: View {
    let url: URL
    var namespace: Namespace.ID?
    @Binding var activeZoomScale: CGFloat
    var onSingleTap: () -> Void

    @State private var image: UIImage?
    @State private var zoomScale: CGFloat = 1

    var body: some View {
        ZStack {
            Color.black
            if let image {
                ZoomableImage(image: image, zoomScale: $zoomScale, onSingleTap: onSingleTap)
            } else {
                ProgressView().tint(.white)
            }
        }
        .onChange(of: zoomScale) { _, newValue in
            activeZoomScale = newValue
        }
        .task(id: url) {
            if let cached = LoadedUIImage.cachedImage(for: url) {
                image = cached
                return
            }
            image = await LoadedUIImage.fetch(url: url)
        }
    }
}

/// Loads a `UIImage` for a URL (using the same NSCache the rest of the app
/// shares) and calls back once it's available. Sync return for cache hits.
struct LoadedUIImage {
    static func cachedImage(for url: URL) -> UIImage? {
        ImageCache.shared.image(for: url)
    }

    static func fetch(url: URL) async -> UIImage? {
        if let cached = ImageCache.shared.image(for: url) { return cached }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let image = UIImage(data: data) else { return nil }
            ImageCache.shared.store(image, for: url)
            return image
        } catch {
            return nil
        }
    }
}
#endif

// MARK: - Fullscreen Image Viewer Overlay

/// Full-screen image viewer with pinch-to-zoom, swipe-to-dismiss, and (when
/// present) an ALT caption that expands on tap.
struct ImageViewerOverlay: View {
    let images: [PostMedia]
    @Binding var currentIndex: Int
    let namespace: Namespace.ID
    let onDismiss: () -> Void

    @FocusState private var isFocused: Bool
    @State private var showAltText: Bool = false

    // macOS-specific zoom + swipe-to-dismiss state. iOS uses
    // TabView(.page) + per-page ZoomableImage and tracks its own
    // dismiss drag below.
    #if os(macOS)
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var dismissDrag: CGSize = .zero
    @State private var backgroundOpacity: Double = 1.0
    #else
    /// iOS swipe-down-to-dismiss state. The TabView only handles
    /// horizontal pan, so a `.simultaneousGesture` here can capture
    /// vertical pan without fighting the page swipe.
    @State private var dismissDrag: CGSize = .zero
    @State private var backgroundOpacity: Double = 1.0
    @State private var activeZoomScale: CGFloat = 1.0
    #endif

    private var imageURLs: [URL] { images.compactMap { URL(string: $0.url) } }
    private var safeIndex: Int {
        guard !imageURLs.isEmpty else { return 0 }
        return min(max(currentIndex, 0), imageURLs.count - 1)
    }
    private var currentURL: URL? {
        guard !imageURLs.isEmpty else { return nil }
        return imageURLs[safeIndex]
    }
    private var currentAlt: String? {
        guard !images.isEmpty, safeIndex < images.count else { return nil }
        let trimmed = images[safeIndex].alt?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }
    private var currentMedia: PostMedia? {
        guard !images.isEmpty, safeIndex < images.count else { return nil }
        return images[safeIndex]
    }

    #if os(macOS)
    /// True when the user is dragging-to-dismiss at minimum zoom.
    private var isDraggingToDismiss: Bool {
        scale <= 1.0 && dismissDrag != .zero
    }
    #endif

    var body: some View {
        #if os(macOS)
        macOSBody
        #else
        iOSBody
        #endif
    }

    #if os(macOS)
    private var macOSBody: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                    .opacity(backgroundOpacity)
                    .ignoresSafeArea()
                    .onTapGesture { onDismiss() }

                imageLayer(containerSize: geo.size)
                    .contextMenu {
                        if let media = currentMedia {
                            MediaContextMenuItems(media)
                        }
                    }

                // Gallery arrows
                if imageURLs.count > 1 {
                    HStack {
                        if currentIndex > 0 {
                            navButton(systemName: "chevron.left.circle.fill") {
                                stepGallery(-1)
                            }
                            .padding(.leading, 16)
                        }
                        Spacer()
                        if currentIndex < imageURLs.count - 1 {
                            navButton(systemName: "chevron.right.circle.fill") {
                                stepGallery(+1)
                            }
                            .padding(.trailing, 16)
                        }
                    }
                }

                chrome
            }
        }
        .focusable()
        .focused($isFocused)
        .onAppear { isFocused = true }
        .onKeyPress(.escape) { onDismiss(); return .handled }
        // Arrow keys reach us on TWO paths on macOS: AppKit's responder
        // chain usually translates them into move commands (moveLeft: /
        // moveRight:) before SwiftUI's key-press dispatch — and an upstream
        // moveLeft: handler (sidebar/list focus navigation) can swallow the
        // left arrow entirely, so .onKeyPress(.leftArrow) never fires while
        // the right arrow happens to fall through and work. Handle the
        // move-command form first and keep onKeyPress as the fallback so
        // both arrows work regardless of which path wins.
        .onMoveCommand { direction in
            switch direction {
            case .left: stepGallery(-1)
            case .right: stepGallery(+1)
            default: break
            }
        }
        .onKeyPress(.leftArrow) { stepGallery(-1); return .handled }
        .onKeyPress(.rightArrow) { stepGallery(+1); return .handled }
    }

    /// Step the gallery by ±1, clamped. Shared by arrow keys (both the
    /// move-command and key-press paths) so behavior stays identical:
    /// clears the ALT caption and zoom, then animates the page change.
    private func stepGallery(_ delta: Int) {
        let target = currentIndex + delta
        guard target >= 0, target < imageURLs.count else { return }
        showAltText = false
        resetZoom()
        withAnimation(.easeInOut(duration: 0.25)) { currentIndex = target }
    }
    #endif

    #if !os(macOS)
    /// iOS uses a paging TabView so swipes feel like the Photos app:
    /// finger-following with rubber-band and snap-to-page on release.
    /// Each page owns its own zoom state so you can pinch one image,
    /// swipe past it, and the next image starts at 1× — matching
    /// Photos. (MAR-67)
    ///
    /// Vertical drag dismisses the viewer (Photos-style) — the TabView
    /// only consumes horizontal pan, and each page's UIScrollView only
    /// pans vertically when zoomed in, so a top-level
    /// `simultaneousGesture` capturing vertical drags doesn't fight
    /// either of them.
    private var iOSBody: some View {
        ZStack {
            // Static full-bleed wrapper. The safe-area expansion MUST live
            // here — on a child that never moves — and not on the TabView:
            // offsetting a safe-area-ignoring child per drag frame makes the
            // parent ZStack's resolved safe-area expansion flap as the child
            // crosses the safe-area boundary, re-insetting every sibling —
            // the post list behind the viewer visibly shook up and down
            // during swipe-to-dismiss.
            ZStack {
                Color.black
                    .opacity(backgroundOpacity)

                TabView(selection: $currentIndex) {
                    ForEach(Array(imageURLs.enumerated()), id: \.offset) { idx, url in
                        PagedZoomableImage(
                            url: url,
                            namespace: idx == safeIndex ? namespace : nil,
                            activeZoomScale: idx == safeIndex ? $activeZoomScale : .constant(1.0),
                            onSingleTap: onDismiss
                        )
                        .tag(idx)
                        .contextMenu {
                            if idx < images.count {
                                MediaContextMenuItems(images[idx])
                            }
                        }
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .offset(y: dismissDrag.height)
                .scaleEffect(dismissScale)
                .simultaneousGesture(dismissDragGesture())
            }
            .ignoresSafeArea()

            chrome
                .opacity(backgroundOpacity)
        }
        .focusable()
        .focused($isFocused)
        .onAppear { isFocused = true }
        .onChange(of: currentIndex) { _, _ in
            showAltText = false
            activeZoomScale = 1.0
        }
    }

    private var dismissScale: CGFloat {
        guard dismissDrag != .zero else { return 1.0 }
        return max(0.7, 1.0 - abs(dismissDrag.height) / 1000)
    }

    private func dismissDragGesture() -> some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                // Never swipe-to-dismiss while zoomed in — let the UIScrollView pan vertically.
                guard activeZoomScale <= 1.01 else { return }
                // Only respond to vertical-dominant pans so we don't
                // hijack the TabView's horizontal page swipe.
                guard abs(value.translation.height) > abs(value.translation.width) else { return }
                dismissDrag = value.translation
                let progress = min(abs(value.translation.height) / 300, 1.0)
                backgroundOpacity = Double(1.0 - progress * 0.6)
            }
            .onEnded { value in
                guard dismissDrag != .zero else { return }
                let vy = value.velocity.height
                if abs(dismissDrag.height) > 120 || abs(vy) > 800 {
                    onDismiss()
                } else {
                    withAnimation(.spring(duration: 0.3)) {
                        dismissDrag = .zero
                        backgroundOpacity = 1.0
                    }
                }
            }
    }
    #endif

    /// Platform-split image layer: UIScrollView-backed on iOS for Photos-app
    /// fidelity (proper pinch anchoring, pan bounds, double-tap-at-location,
    /// bounce at limits) and the existing SwiftUI gesture approach on macOS
    /// (mouse input → the custom gesture code plays nicely enough there).
    #if os(macOS)
    /// macOS image layer: SwiftUI-based zoom/pan. The image is sized
    /// explicitly to the GeometryReader bounds and then aspect-fit
    /// inside — without the explicit frame, Image.resizable() +
    /// aspect-fit collapses around the image's intrinsic size.
    /// matchedGeometryEffect was previously here for the open-from-
    /// thumbnail animation but it locked the destination geometry to
    /// the (small) source thumbnail when the source had scrolled out
    /// of view, producing the "weird height" symptom — dropped on
    /// macOS until we have a more robust way to anchor it.
    @ViewBuilder
    private func imageLayer(containerSize: CGSize) -> some View {
        CachedImage(url: currentURL) {
            ProgressView().tint(.white)
        }
        .aspectRatio(contentMode: .fit)
        // Fill the GeometryReader's bounds so aspect-fit has a meaningful
        // proposal. Without an outer frame Image.resizable() + aspect-fit
        // collapses around the image's intrinsic size and the photo
        // renders much smaller than the available area.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scaleEffect(scale)
        .offset(x: offset.width, y: offset.height)
        .gesture(macOSZoomGesture(containerSize: containerSize))
        .onTapGesture(count: 2) { location in
            withAnimation(.spring(duration: 0.3)) {
                if scale > 1.5 {
                    resetZoom()
                } else {
                    let newScale: CGFloat = 3.0
                    let cx = containerSize.width / 2, cy = containerSize.height / 2
                    scale = newScale; lastScale = newScale
                    offset = CGSize(width: (cx - location.x) * (newScale - 1),
                                    height: (cy - location.y) * (newScale - 1))
                    lastOffset = offset
                }
            }
        }
    }
    #endif

    /// Close button + counter + tap-to-expand ALT caption.
    private var chrome: some View {
        VStack {
            HStack {
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title)
                        .foregroundStyle(.white.opacity(0.8))
                        .padding()
                }
                .buttonStyle(.plain)
            }
            Spacer()
            VStack(spacing: 8) {
                if let alt = currentAlt {
                    if showAltText {
                        Text(alt)
                            .font(.callout)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(maxWidth: 600, alignment: .leading)
                            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                            .padding(.horizontal, 12)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                            .onTapGesture {
                                withAnimation(.easeInOut(duration: 0.2)) { showAltText = false }
                            }
                    } else {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { showAltText = true }
                        } label: {
                            Text("ALT")
                                .font(.caption).fontWeight(.semibold)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(.black.opacity(0.55), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Show image description")
                    }
                }
                if imageURLs.count > 1 {
                    Text("\(currentIndex + 1) / \(imageURLs.count)")
                        .font(.caption).fontWeight(.medium)
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(.black.opacity(0.4), in: Capsule())
                }
            }
            .padding(.bottom, 12)
        }
        #if os(macOS)
        .opacity(backgroundOpacity)
        #endif
    }

    #if os(macOS)
    private func navButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.largeTitle)
                .foregroundStyle(.white.opacity(0.85))
                // Explicit hit target — without this the click-through area
                // is just the thin SF Symbol glyph, which competes with the
                // imageLayer's MagnifyGesture/DragGesture and often loses.
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func resetZoom() {
        scale = 1.0; lastScale = 1.0
        offset = .zero; lastOffset = .zero
    }

    /// Pinch + pan + swipe-to-dismiss for macOS (trackpad / mouse wheel).
    private func macOSZoomGesture(containerSize: CGSize) -> some Gesture {
        SimultaneousGesture(MagnifyGesture(), DragGesture())
            .onChanged { value in
                if let magnification = value.first?.magnification {
                    scale = max(0.5, min(lastScale * magnification, 10.0))
                }
                if let translation = value.second?.translation {
                    if scale > 1.01 {
                        offset = CGSize(
                            width: lastOffset.width + translation.width / scale,
                            height: lastOffset.height + translation.height / scale
                        )
                    } else if value.first == nil {
                        dismissDrag = translation
                        let progress = min(abs(translation.height) / 300, 1.0)
                        backgroundOpacity = Double(1.0 - progress * 0.6)
                    }
                }
            }
            .onEnded { value in
                lastScale = scale
                if scale < 1.0 {
                    withAnimation(.spring(duration: 0.3)) { resetZoom() }
                }
                if scale > 1.01 {
                    lastOffset = offset
                } else if dismissDrag != .zero {
                    let vy = value.second?.velocity.height ?? 0
                    if abs(dismissDrag.height) > 120 || abs(vy) > 800 {
                        onDismiss()
                    } else {
                        withAnimation(.spring(duration: 0.3)) {
                            dismissDrag = .zero
                            backgroundOpacity = 1.0
                        }
                    }
                }
            }
    }
    #endif
}

// MARK: - Previews

#if DEBUG
#Preview("Single image with alt") {
    MediaView(
        media: [PreviewPost.MediaSpec(
            url: "https://picsum.photos/seed/slowfeed1/800/600",
            alt: "Mountain landscape at sunset with alpenglow on the peaks"
        )].map(mediaSpecToPostMedia),
        postTitle: "Scenic shot"
    )
    .padding()
    .frame(width: 500)
}

#Preview("Gallery — 3 images, varied alt") {
    MediaView(
        media: [
            PreviewPost.MediaSpec(url: "https://picsum.photos/seed/slowfeed2/800/600",
                                  alt: "A red fox crossing a snowy field"),
            PreviewPost.MediaSpec(url: "https://picsum.photos/seed/slowfeed3/800/600",
                                  alt: "Bare maple trees silhouetted against a pink dawn sky"),
            PreviewPost.MediaSpec(url: "https://picsum.photos/seed/slowfeed4/800/600",
                                  alt: nil)
        ].map(mediaSpecToPostMedia),
        postTitle: "Gallery preview"
    )
    .padding()
    .frame(width: 500)
}

#Preview("Video thumbnail") {
    MediaView(
        media: [PreviewPost.MediaSpec(
            type: "video",
            url: "https://example.com/fake.m3u8",
            thumbnailUrl: "https://picsum.photos/seed/slowfeed5/800/450"
        )].map(mediaSpecToPostMedia),
        postTitle: "Video"
    )
    .padding()
    .frame(width: 500)
}

#Preview("AltBadge alone") {
    AltBadge()
        .padding()
}

// MARK: - Preview helpers

/// Build a real `PostMedia` from a preview spec by round-tripping through JSON,
/// so we don't need a memberwise init on the production struct.
private func mediaSpecToPostMedia(_ spec: PreviewPost.MediaSpec) -> PostMedia {
    let data = try! JSONSerialization.data(withJSONObject: spec.dictionary())
    return try! JSONDecoder().decode(PostMedia.self, from: data)
}
#endif
