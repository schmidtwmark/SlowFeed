import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
typealias PlatformViewController = NSViewController
#else
import UIKit
typealias PlatformViewController = UIViewController
#endif

/// Share Sheet entry point for saving links from Safari, Messages, Reddit,
/// Bluesky, YouTube, and other apps directly to Slowfeed's Saved Posts.
final class ShareViewController: PlatformViewController {
    override func viewDidLoad() {
        super.viewDidLoad()

        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let rootView = ShareExtensionView(
            extensionItems: items,
            onComplete: { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            },
            onCancel: { [weak self] in
                let err = NSError(domain: "com.markschmidt.slowfeed-client.ShareExtension", code: NSUserCancelledError)
                self?.extensionContext?.cancelRequest(withError: err)
            }
        )

        #if os(macOS)
        let host = NSHostingController(rootView: rootView)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        preferredContentSize = NSSize(width: 340, height: 190)
        #else
        view.backgroundColor = .clear
        let host = UIHostingController(rootView: rootView)
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)
        #endif
    }
}

// MARK: - SwiftUI Share Card

private struct ShareExtensionView: View {
    let extensionItems: [NSExtensionItem]
    let onComplete: () -> Void
    let onCancel: () -> Void

    enum Phase {
        case extracting
        case saving(url: String)
        case saved(title: String, host: String, alreadySaved: Bool)
        case failed(message: String, retryableURL: String?, retryableTitle: String?)
    }

    @State private var phase: Phase = .extracting

    var body: some View {
        ZStack {
            #if !os(macOS)
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture {
                    if case .saving = phase { return }
                    onCancel()
                }
            #endif

            card
                .frame(maxWidth: 340)
                .padding(24)
        }
        .task {
            await extractAndSave()
        }
    }

    private var card: some View {
        VStack(spacing: 14) {
            switch phase {
            case .extracting:
                ProgressView()
                    .controlSize(.large)
                Text("Reading link…")
                    .font(.headline)

            case .saving(let urlString):
                ProgressView()
                    .controlSize(.large)
                Text("Saving to Slowfeed…")
                    .font(.headline)
                Text(cleanHost(urlString))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

            case .saved(let title, let host, let alreadySaved):
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.green)
                Text(alreadySaved ? "Already in Saved Posts" : "Saved to Slowfeed")
                    .font(.headline)
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                if !host.isEmpty && host != title {
                    Text(host)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Button("Done") { onComplete() }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 2)

            case .failed(let message, let retryURL, let retryTitle):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.orange)
                Text("Couldn’t Save Link")
                    .font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button("Close") { onCancel() }
                        .buttonStyle(.bordered)
                    if let retryURL {
                        Button("Try Again") {
                            Task { await performSave(urlString: retryURL, title: retryTitle) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
    }

    // MARK: - Extraction & Networking

    private func extractAndSave() async {
        guard let extracted = await ShareLinkExtractor.extract(from: extensionItems) else {
            phase = .failed(
                message: "No web link was found in the shared item.",
                retryableURL: nil,
                retryableTitle: nil
            )
            return
        }
        await performSave(urlString: extracted.url, title: extracted.title)
    }

    private func performSave(urlString: String, title: String?) async {
        guard let serverURL = SharedCredentials.serverURL,
              let sessionId = SharedCredentials.sessionId,
              let base = normalizedBaseURL(serverURL),
              let endpoint = URL(string: "/api/saved-posts/link", relativeTo: base) else {
            phase = .failed(
                message: "Open Slowfeed once to sign in and enable Share Sheet saving.",
                retryableURL: nil,
                retryableTitle: nil
            )
            return
        }

        phase = .saving(url: urlString)

        do {
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.timeoutInterval = 12
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(sessionId, forHTTPHeaderField: "X-Session-Id")

            var payload: [String: String] = ["url": urlString]
            if let title, !title.isEmpty {
                payload["title"] = title
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)

            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw ShareError.message("Invalid server response.")
            }

            if http.statusCode == 401 {
                throw ShareError.message("Your Slowfeed session expired. Open Slowfeed to sign in again.")
            }

            if http.statusCode >= 400 {
                if let errObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let msg = errObj["error"] as? String {
                    throw ShareError.message(msg)
                }
                throw ShareError.message("Server returned HTTP \(http.statusCode).")
            }

            var resolvedTitle = title ?? cleanHost(urlString)
            var resolvedHost = cleanHost(urlString)
            var alreadySaved = false

            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                alreadySaved = (obj["alreadySaved"] as? Bool) ?? false
                if let post = obj["post"] as? [String: Any] {
                    if let t = post["title"] as? String, !t.isEmpty {
                        resolvedTitle = t
                    }
                    if let u = post["url"] as? String, !u.isEmpty {
                        resolvedHost = cleanHost(u)
                    }
                }
            }

            phase = .saved(title: resolvedTitle, host: resolvedHost, alreadySaved: alreadySaved)

            // Auto-dismiss smoothly so sharing feels effortless.
            try? await Task.sleep(for: .milliseconds(1100))
            if !Task.isCancelled {
                onComplete()
            }
        } catch {
            phase = .failed(
                message: error.localizedDescription,
                retryableURL: urlString,
                retryableTitle: title
            )
        }
    }

    private func normalizedBaseURL(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") {
            s = "https://\(s)"
        }
        while s.hasSuffix("/") { s.removeLast() }
        return URL(string: s)
    }

    private func cleanHost(_ urlString: String) -> String {
        guard let host = URL(string: urlString)?.host else { return urlString }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

private enum ShareError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

// MARK: - Link Extraction from NSExtensionItem

private enum ShareLinkExtractor {
    struct ExtractedLink {
        let url: String
        let title: String?
    }

    static func extract(from items: [NSExtensionItem]) async -> ExtractedLink? {
        var fallbackTitle: String?

        for item in items {
            if fallbackTitle == nil,
               let t = item.attributedTitle?.string.trimmingCharacters(in: .whitespacesAndNewlines),
               !t.isEmpty, !t.hasPrefix("http://"), !t.hasPrefix("https://") {
                fallbackTitle = t
            }

            guard let providers = item.attachments else { continue }

            // Pass 1: explicit URL attachments (Safari, Chrome, Mail, etc.)
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                if let url = await loadURL(from: provider, typeIdentifier: UTType.url.identifier) {
                    return ExtractedLink(url: url, title: fallbackTitle)
                }
            }

            // Pass 2: plain text containing a URL (Messages, Reddit, YouTube, Bluesky, etc.)
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                if let url = await loadURL(from: provider, typeIdentifier: UTType.plainText.identifier) {
                    return ExtractedLink(url: url, title: fallbackTitle)
                }
            }
        }
        return nil
    }

    private static func loadURL(from provider: NSItemProvider, typeIdentifier: String) async -> String? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, _ in
                if let url = item as? URL, isHTTP(url) {
                    cont.resume(returning: url.absoluteString)
                } else if let str = item as? String, let found = firstHTTPURL(in: str) {
                    cont.resume(returning: found)
                } else if let data = item as? Data,
                          let str = String(data: data, encoding: .utf8),
                          let found = firstHTTPURL(in: str) {
                    cont.resume(returning: found)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private static func isHTTP(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    private static func firstHTTPURL(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), isHTTP(url), url.host != nil {
            return url.absoluteString
        }
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        for match in detector.matches(in: trimmed, range: range) {
            if let url = match.url, isHTTP(url) {
                return url.absoluteString
            }
        }
        return nil
    }
}
