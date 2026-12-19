import Foundation
import os.log

private let logger = Logger(subsystem: "com.markschmidt.slowfeed-client", category: "APIClient")

enum APIError: LocalizedError {
    case invalidURL
    case noData
    case decodingError(Error)
    case serverError(String)
    case unauthorized
    case networkError(Error)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid server URL"
        case .noData:
            return "No data received from server"
        case .decodingError(let error):
            return "Failed to parse response: \(error.localizedDescription)"
        case .serverError(let message):
            return message
        case .unauthorized:
            return "Authentication required"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        }
    }
}

@Observable
final class APIClient {
    private(set) var baseURL: URL?
    private(set) var sessionId: String?

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let dateString = try container.decode(String.self)

            // Try ISO8601 with fractional seconds
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: dateString) {
                return date
            }

            // Try without fractional seconds
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: dateString) {
                return date
            }

            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date format")
        }
        return decoder
    }()

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    // MARK: - Configuration

    func configure(serverURL: String) throws {
        guard let url = URL(string: serverURL) else {
            throw APIError.invalidURL
        }
        self.baseURL = url
    }

    /// Called when any API request receives a 401 response
    var onUnauthorized: (() -> Void)?

    func setSession(_ sessionId: String?) {
        self.sessionId = sessionId
    }

    var isConfigured: Bool {
        baseURL != nil
    }

    var isAuthenticated: Bool {
        sessionId != nil
    }

    // MARK: - Generic Request

    private func request<T: Decodable>(
        _ endpoint: String,
        method: String = "GET",
        body: Data? = nil
    ) async throws -> T {
        guard let baseURL else {
            throw APIError.invalidURL
        }

        guard let url = URL(string: endpoint, relativeTo: baseURL) else {
            throw APIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if let sessionId {
            request.setValue(sessionId, forHTTPHeaderField: "X-Session-Id")
        }

        if let body {
            request.httpBody = body
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        var loggedResponse = false
        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw APIError.networkError(NSError(domain: "Invalid response", code: 0))
            }

            let duration = CFAbsoluteTimeGetCurrent() - startTime

            // Log if enabled
            if HTTPLogger.shared.isEnabled {
                loggedResponse = true
                HTTPLogger.shared.log(
                    method: request.httpMethod ?? "GET",
                    url: url,
                    requestHeaders: request.allHTTPHeaderFields ?? [:],
                    requestBody: request.httpBody,
                    responseStatus: httpResponse.statusCode,
                    responseHeaders: httpResponse.allHeaderFields,
                    responseBody: data,
                    duration: duration
                )
            }

            if httpResponse.statusCode == 401 {
                Task { @MainActor in self.onUnauthorized?() }
                throw APIError.unauthorized
            }

            if httpResponse.statusCode >= 400 {
                if let errorResponse = try? decoder.decode(ErrorResponse.self, from: data) {
                    throw APIError.serverError(errorResponse.error)
                }
                throw APIError.serverError("Server error: \(httpResponse.statusCode)")
            }

            do {
                return try decoder.decode(T.self, from: data)
            } catch {
                throw APIError.decodingError(error)
            }
        } catch let error as APIError {
            // Only log if we didn't already log the HTTP response above.
            if !loggedResponse && HTTPLogger.shared.isEnabled {
                let duration = CFAbsoluteTimeGetCurrent() - startTime
                HTTPLogger.shared.log(
                    method: request.httpMethod ?? "GET",
                    url: url,
                    requestHeaders: request.allHTTPHeaderFields ?? [:],
                    requestBody: request.httpBody,
                    responseStatus: 0,
                    responseHeaders: [:],
                    responseBody: nil,
                    duration: duration,
                    error: error.localizedDescription
                )
            }
            throw error
        } catch {
            if HTTPLogger.shared.isEnabled {
                let duration = CFAbsoluteTimeGetCurrent() - startTime
                HTTPLogger.shared.log(
                    method: request.httpMethod ?? "GET",
                    url: url,
                    requestHeaders: request.allHTTPHeaderFields ?? [:],
                    requestBody: request.httpBody,
                    responseStatus: 0,
                    responseHeaders: [:],
                    responseBody: nil,
                    duration: duration,
                    error: error.localizedDescription
                )
            }
            throw APIError.networkError(error)
        }
    }

    private func requestVoid(
        _ endpoint: String,
        method: String = "GET",
        body: Data? = nil
    ) async throws {
        let _: SuccessResponse = try await request(endpoint, method: method, body: body)
    }

    // MARK: - Auth Endpoints

    func checkSetupStatus() async throws -> SetupStatus {
        try await request("/api/auth/setup-status")
    }

    func checkAuthStatus() async throws -> Bool {
        struct AuthStatus: Decodable {
            let authenticated: Bool
        }
        let status: AuthStatus = try await request("/api/auth/status")
        return status.authenticated
    }

    // MARK: - Digest Endpoints

    func getDigests(source: SourceType? = nil) async throws -> [DigestSummary] {
        var endpoint = "/api/digests"
        if let source {
            endpoint += "?source=\(source.rawValue)"
        }
        return try await request(endpoint)
    }

    func getDigest(id: String) async throws -> Digest {
        try await request("/api/digests/\(id)?format=json")
    }

    func markAsRead(digestId: String) async throws {
        try await requestVoid("/api/digests/\(digestId)/read", method: "POST")
    }

    func markAsUnread(digestId: String) async throws {
        try await requestVoid("/api/digests/\(digestId)/read", method: "DELETE")
    }

    func updateScrollPosition(digestId: String, postId: String) async throws {
        let body = try encoder.encode(["postId": postId])
        try await requestVoid("/api/digests/\(digestId)/scroll-position", method: "PUT", body: body)
    }

    func updateReadProgress(digestId: String, progress: Double) async throws {
        let body = try encoder.encode(["progress": progress])
        try await requestVoid("/api/digests/\(digestId)/read-progress", method: "PUT", body: body)
    }

    // MARK: - Source Endpoints

    func getSources() async throws -> [SourceInfo] {
        try await request("/api/sources")
    }

    // MARK: - Config Endpoints

    func getConfig() async throws -> AppConfig {
        guard let baseURL else {
            throw APIError.invalidURL
        }

        guard let url = URL(string: "/api/config", relativeTo: baseURL) else {
            throw APIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if let sessionId {
            request.setValue(sessionId, forHTTPHeaderField: "X-Session-Id")
        }

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.networkError(NSError(domain: "Invalid response", code: 0))
        }

        if httpResponse.statusCode == 401 {
            throw APIError.unauthorized
        }

        if httpResponse.statusCode >= 400 {
            if let errorResponse = try? decoder.decode(ErrorResponse.self, from: data) {
                throw APIError.serverError(errorResponse.error)
            }
            throw APIError.serverError("Server error: \(httpResponse.statusCode)")
        }

        // Log the raw response for debugging
        if let jsonString = String(data: data, encoding: .utf8) {
            logger.debug("Config response: \(jsonString)")
        }

        do {
            return try decoder.decode(AppConfig.self, from: data)
        } catch {
            logger.error("Failed to decode config: \(error.localizedDescription)")
            throw APIError.decodingError(error)
        }
    }

    func updateConfig(_ updates: [String: Any]) async throws {
        let jsonData = try JSONSerialization.data(withJSONObject: updates)
        try await requestVoid("/api/config", method: "POST", body: jsonData)
    }

    // MARK: - Schedule Endpoints

    func getSchedules() async throws -> [PollSchedule] {
        try await request("/api/schedules")
    }

    func createSchedule(_ input: ScheduleInput) async throws -> PollSchedule {
        let body = try encoder.encode(input)
        return try await request("/api/schedules", method: "POST", body: body)
    }

    func updateSchedule(id: Int, _ input: ScheduleInput) async throws -> PollSchedule {
        let body = try encoder.encode(input)
        return try await request("/api/schedules/\(id)", method: "PUT", body: body)
    }

    func deleteSchedule(id: Int) async throws {
        try await requestVoid("/api/schedules/\(id)", method: "DELETE")
    }

    func runSchedule(id: Int) async throws {
        try await requestVoid("/api/schedules/\(id)/run", method: "POST")
    }

    // MARK: - Log Endpoints

    func getLogs(limit: Int? = nil) async throws -> [LogEntry] {
        var endpoint = "/api/logs"
        if let limit { endpoint += "?limit=\(limit)" }
        return try await request(endpoint)
    }

    func clearLogs() async throws {
        try await requestVoid("/api/logs/clear", method: "POST")
    }

    // MARK: - Passkey Endpoints

    func getPasskeys() async throws -> [PasskeyCredential] {
        try await request("/api/passkeys")
    }

    func deletePasskey(id: String) async throws {
        try await requestVoid("/api/passkeys/\(id)", method: "DELETE")
    }

    func renamePasskey(id: String, name: String) async throws {
        let body = try encoder.encode(["name": name])
        try await requestVoid("/api/passkeys/\(id)", method: "PATCH", body: body)
    }

    // MARK: - Saved Posts

    func getSavedPosts(source: SourceType? = nil) async throws -> [SavedPostGroup] {
        var endpoint = "/api/saved-posts"
        if let source { endpoint += "?source=\(source.rawValue)" }
        return try await request(endpoint)
    }

    func getSavedPostIds() async throws -> Set<String> {
        let response: SavedPostIdsResponse = try await request("/api/saved-posts/ids")
        return Set(response.ids)
    }

    struct SavePostBody: Encodable {
        let postId: String
        let source: String
        let digestId: String?
        let post: DigestPost
    }

    struct SaveLinkBody: Encodable {
        let url: String
        let title: String?
    }

    struct SaveLinkResponse: Decodable {
        let success: Bool
        let alreadySaved: Bool?
        let post: DigestPost
    }

    func savePost(_ post: DigestPost, source: SourceType, digestId: String?) async throws {
        let body = try encoder.encode(SavePostBody(
            postId: post.postId,
            source: source.rawValue,
            digestId: digestId,
            post: post
        ))
        try await requestVoid("/api/saved-posts", method: "POST", body: body)
    }

    func saveLink(url: String, title: String? = nil) async throws -> SaveLinkResponse {
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = try encoder.encode(SaveLinkBody(
            url: url,
            title: trimmedTitle?.isEmpty == false ? trimmedTitle : nil
        ))
        return try await request("/api/saved-posts/link", method: "POST", body: body)
    }

    func unsavePost(postId: String) async throws {
        // Send postId in the query string so RSS URL GUIDs containing `/` don't
        // break Express path routing or URL construction.
        var components = URLComponents()
        components.path = "/api/saved-posts"
        components.queryItems = [URLQueryItem(name: "postId", value: postId)]
        guard let endpoint = components.string else {
            throw APIError.invalidURL
        }
        try await requestVoid(endpoint, method: "DELETE")
    }

    // MARK: - Poll Endpoints

    func triggerPoll(source: SourceType? = nil) async throws {
        var endpoint = "/api/poll"
        var body: Data? = nil
        if let source {
            endpoint += "?source=\(source.rawValue)"
            body = try JSONSerialization.data(withJSONObject: ["source": source.rawValue])
        }
        try await requestVoid(endpoint, method: "POST", body: body)
    }

    func testPoll(source: SourceType) async throws -> TestPollResponse {
        try await request("/api/poll/test?source=\(source.rawValue)", method: "POST")
    }

    // MARK: - Stats

    func getStats() async throws -> [String: Any] {
        // Return raw JSON for flexibility
        guard let baseURL else {
            throw APIError.invalidURL
        }

        guard let url = URL(string: "/api/stats", relativeTo: baseURL) else {
            throw APIError.invalidURL
        }

        var request = URLRequest(url: url)
        if let sessionId {
            request.setValue(sessionId, forHTTPHeaderField: "X-Session-Id")
        }

        let (data, _) = try await URLSession.shared.data(for: request)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.decodingError(NSError(domain: "Invalid JSON", code: 0))
        }
        return json
    }

    // MARK: - RSS

    func listRSSFeeds() async throws -> [RSSFeed] {
        try await request("/api/rss/feeds")
    }

    /// Full-text search across every post in every digest. Returns
    /// up to 100 most-recent matches; `source` scopes to a single
    /// source, `nil` searches all.
    func searchPosts(query: String, source: SourceType? = nil) async throws -> [PostSearchResult] {
        var components = URLComponents()
        components.path = "/api/posts/search"
        var items: [URLQueryItem] = [URLQueryItem(name: "q", value: query)]
        if let source {
            items.append(URLQueryItem(name: "source", value: source.rawValue))
        }
        components.queryItems = items
        let endpoint = components.url?.absoluteString ?? "/api/posts/search?q=\(query)"
        let response: PostSearchResponse = try await request(endpoint)
        return response.results
    }

    func addRSSFeed(url: String, title: String? = nil) async throws -> RSSFeed {
        var payload: [String: String] = ["url": url]
        if let title, !title.isEmpty { payload["title"] = title }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request("/api/rss/feeds", method: "POST", body: body)
    }

    /// Dry-run a feed URL — fetches and parses without persisting anything,
    /// returning the feed title and a preview of its latest items so the
    /// user can decide whether to actually subscribe.
    func testRSSFeed(url: String) async throws -> RSSFeedTestResult {
        let payload = ["url": url]
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request("/api/rss/feeds/test", method: "POST", body: body)
    }

    func deleteRSSFeed(id: Int) async throws {
        try await requestVoid("/api/rss/feeds/\(id)", method: "DELETE")
    }

    func updateRSSFeed(id: Int, enabled: Bool? = nil, title: String? = nil) async throws -> RSSFeed {
        var payload: [String: Any] = [:]
        if let enabled { payload["enabled"] = enabled }
        if let title { payload["title"] = title }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request("/api/rss/feeds/\(id)", method: "PATCH", body: body)
    }

    /// Upload OPML XML. The server accepts either `application/xml` raw or a
    /// JSON `{ opml: "..." }` envelope; we use raw XML so we don't have to
    /// escape the file contents into a JSON string.
    func importOPML(_ opmlData: Data) async throws -> OPMLImportResult {
        guard let baseURL else { throw APIError.invalidURL }
        guard let url = URL(string: "/api/rss/feeds/import-opml", relativeTo: baseURL) else {
            throw APIError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        if let sessionId { req.setValue(sessionId, forHTTPHeaderField: "X-Session-Id") }
        req.httpBody = opmlData

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let httpResp = response as? HTTPURLResponse else {
            throw APIError.networkError(NSError(domain: "Invalid response", code: 0))
        }
        if httpResp.statusCode >= 400 {
            if let err = try? decoder.decode(ErrorResponse.self, from: data) {
                throw APIError.serverError(err.error)
            }
            throw APIError.serverError("Server error: \(httpResp.statusCode)")
        }
        do {
            return try decoder.decode(OPMLImportResult.self, from: data)
        } catch {
            throw APIError.decodingError(error)
        }
    }
}
