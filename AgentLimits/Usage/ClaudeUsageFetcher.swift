// MARK: - ClaudeUsageFetcher.swift
// Fetches usage data from Claude.ai via JavaScript injection.
// Extracts organization ID from cookies or page content to call usage API.

import Foundation
import WebKit

// MARK: - API Response Models

/// Response structure from Claude.ai usage API
struct ClaudeUsageResponse: Codable {
    struct Window: Codable {
        let utilization: Double?
        let resets_at: String?
    }

    let five_hour: Window?
    let seven_day: Window?
    let seven_day_oauth_apps: Window?
    let seven_day_opus: Window?
    let seven_day_sonnet: Window?
    let iguana_necktie: Window?
    let extra_usage: Window?
    let limits: [Limit]?

    /// Entry of the `limits` array; per-model weekly quotas arrive as `weekly_scoped` with a model name.
    struct Limit: Codable {
        struct Scope: Codable {
            struct Model: Codable { let display_name: String? }
            let model: Model?
        }
        let kind: String?
        let percent_precise: Double?
        let percent: Double?
        let resets_at: String?
        let scope: Scope?
    }
}

extension ClaudeUsageResponse {
    /// Converts API response to a UsageSnapshot for persistence and display.
    /// - Parameters:
    ///   - fetchedAt: The timestamp when this data was fetched
    ///   - parseResetDate: Function to parse ISO8601 date strings from the API
    /// - Returns: A UsageSnapshot containing primary (5h) and secondary (7d) windows
    func toSnapshot(fetchedAt: Date, parseResetDate: (String) -> Date?) -> UsageSnapshot {
        // With a Fable quota, show overall weekly + Fable weekly; Fable is the limit that binds in practice.
        if let fable = limits?.first(where: { $0.kind == "weekly_scoped" && $0.scope?.model?.display_name == "Fable" }),
           let fableUsed = fable.percent_precise ?? fable.percent,
           let fableReset = fable.resets_at.flatMap(parseResetDate),
           let overall = makeWindow(kind: .primary, source: seven_day,
                                    limitSeconds: UsageLimitDuration.sevenDays, parseResetDate: parseResetDate) {
            var all = overall
            all.label = "All"
            return UsageSnapshot(
                provider: .claudeCode,
                fetchedAt: fetchedAt,
                primaryWindow: all,
                secondaryWindow: UsageWindow(kind: .secondary, usedPercent: fableUsed, resetAt: fableReset,
                                             limitWindowSeconds: UsageLimitDuration.sevenDays,
                                             usedCount: nil, limitCount: nil, label: "Fable")
            )
        }
        let primary = makeWindow(
            kind: .primary,
            source: five_hour,
            limitSeconds: UsageLimitDuration.fiveHours,
            parseResetDate: parseResetDate
        )
        let secondary = makeWindow(
            kind: .secondary,
            source: seven_day,
            limitSeconds: UsageLimitDuration.sevenDays,
            parseResetDate: parseResetDate
        )
        return UsageSnapshot(
            provider: .claudeCode,
            fetchedAt: fetchedAt,
            primaryWindow: primary,
            secondaryWindow: secondary
        )
    }

    private func makeWindow(
        kind: UsageWindowKind,
        source: Window?,
        limitSeconds: TimeInterval,
        parseResetDate: (String) -> Date?
    ) -> UsageWindow? {
        guard let source, let usedPercent = source.utilization else {
            return nil
        }
        // resets_at が null の場合は初期状態として扱い、UsageWindow を作らない
        guard let resetAtString = source.resets_at,
              let resetAt = parseResetDate(resetAtString) else {
            return nil
        }
        return UsageWindow(
            kind: kind,
            usedPercent: usedPercent,
            resetAt: resetAt,
            limitWindowSeconds: limitSeconds
        )
    }
}

// MARK: - Error Types

/// Errors that can occur when fetching Claude usage data
enum ClaudeUsageFetcherError: LocalizedError {
    case pageNotReady
    case scriptFailed(String)
    case invalidResponse
    case missingOrganization

    var errorDescription: String? {
        switch self {
        case .pageNotReady:
            return "error.loginNotLoaded".localized()
        case .scriptFailed(let message):
            return "error.fetchFailed".localized(message)
        case .invalidResponse:
            return "error.parseFailed".localized()
        case .missingOrganization:
            return "error.missingOrg".localized()
        }
    }
}

// MARK: - Claude Usage Fetcher

/// Fetches usage data from Claude.ai by executing JavaScript in WebView.
/// Obtains organization ID from cookies or page content to authenticate.
final class ClaudeUsageFetcher {
    private let session = URLSession(configuration: .ephemeral)
    private let scriptRunner: WebViewScriptRunner

    init(scriptRunner: WebViewScriptRunner = WebViewScriptRunner()) {
        self.scriptRunner = scriptRunner
    }

    /// Uses the Claude Code CLI OAuth token so no background WebView is needed.
    /// `/usr/bin/security` is on the item's ACL (Claude Code writes it that way), so this does not prompt.
    private func localSnapshot() async throws -> UsageSnapshot {
        var credentials = try await Self.readCredentials()
        var (data, status) = try await usageRequest(credentials)
        if status == 401 {
            // Claude Code refreshes its token only while it runs, so an idle CLI leaves an expired token behind.
            credentials = try await refreshCredentials(credentials)
            (data, status) = try await usageRequest(credentials)
        }
        guard status == 200 else { throw ClaudeUsageFetcherError.invalidResponse }
        return try JSONDecoder().decode(ClaudeUsageResponse.self, from: data)
            .toSnapshot(fetchedAt: Date(), parseResetDate: parseResetDate)
    }

    private static let keychainService = "Claude Code-credentials"

    /// Returns the whole keychain JSON so a write-back keeps every field Claude Code stores there.
    private static func readCredentials() async throws -> [String: Any] {
        let keychainJSON = try await ShellExecutor(timeout: 10).execute(
            command: "/usr/bin/security find-generic-password -s '\(keychainService)' -w"
        )
        guard let json = try JSONSerialization.jsonObject(with: keychainJSON) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              oauth["accessToken"] is String else {
            throw ClaudeUsageFetcherError.invalidResponse
        }
        return json
    }

    private func usageRequest(_ credentials: [String: Any]) async throws -> (Data, Int) {
        let token = (credentials["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String ?? ""
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Mirrors Claude Code's token refresh and writes the rotated tokens back,
    /// because the old refresh token stops working once it has been used.
    private func refreshCredentials(_ credentials: [String: Any]) async throws -> [String: Any] {
        guard var oauth = credentials["claudeAiOauth"] as? [String: Any],
              let refreshToken = oauth["refreshToken"] as? String else {
            throw ClaudeUsageFetcherError.invalidResponse
        }
        var request = URLRequest(url: URL(string: "https://platform.claude.com/v1/oauth/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
        ])
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let refreshed = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = refreshed["access_token"] as? String else {
            throw ClaudeUsageFetcherError.invalidResponse
        }
        oauth["accessToken"] = accessToken
        if let newRefreshToken = refreshed["refresh_token"] as? String { oauth["refreshToken"] = newRefreshToken }
        if let expiresIn = refreshed["expires_in"] as? Double {
            oauth["expiresAt"] = Int((Date().timeIntervalSince1970 + expiresIn) * 1000)
        }
        var updated = credentials
        updated["claudeAiOauth"] = oauth
        try Self.writeCredentials(updated)
        return updated
    }

    /// Updates the item through /usr/bin/security (already on its ACL, so no prompt).
    /// Not `security -i` over stdin: it truncates long lines and corrupted the multi-KB item in testing.
    /// The hex password is briefly visible in argv to the same user, who can read the keychain item anyway.
    private static func writeCredentials(_ credentials: [String: Any]) throws {
        let hex = try JSONSerialization.data(withJSONObject: credentials)
            .map { String(format: "%02x", $0) }.joined()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["add-generic-password", "-U", "-a", NSUserName(), "-s", keychainService, "-X", hex]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ClaudeUsageFetcherError.invalidResponse }
    }

    /// Fetches current usage snapshot, preferring the CLI token over the WebView
    @MainActor
    func fetchUsageSnapshot(using webView: WKWebView?) async throws -> UsageSnapshot {
        if let snapshot = try? await localSnapshot() { return snapshot }
        guard let webView, webView.url?.scheme == "https", webView.url?.host == "claude.ai" else {
            throw ClaudeUsageFetcherError.pageNotReady
        }
        let response: ClaudeUsageResponse
        do {
            response = try await scriptRunner.decodeJSONScript(
                ClaudeUsageResponse.self,
                script: Self.usageScript,
                webView: webView
            )
        } catch let error as WebViewScriptRunnerError {
            throw mapScriptError(error)
        } catch {
            throw ClaudeUsageFetcherError.invalidResponse
        }
        return response.toSnapshot(fetchedAt: Date(), parseResetDate: parseResetDate)
    }

    /// Checks if user is logged in by verifying the session cookie
    @MainActor
    func hasValidSession(using webView: WKWebView) async -> Bool {
        await hasValidSessionCookie(using: webView)
    }

    private func hasValidSessionCookie(using webView: WKWebView) async -> Bool {
        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        return await withCheckedContinuation { continuation in
            cookieStore.getAllCookies { cookies in
                let now = Date()
                // Look for a valid Claude session cookie scoped to claude.ai.
                let isValid = cookies.contains { cookie in
                    guard cookie.name == "sessionKey" else { return false }
                    guard cookie.domain.hasSuffix("claude.ai") else { return false }
                    if let expiresDate = cookie.expiresDate {
                        return expiresDate > now
                    }
                    return true
                }
                continuation.resume(returning: isValid)
            }
        }
    }

    private func mapScriptError(_ error: WebViewScriptRunnerError) -> ClaudeUsageFetcherError {
        // Map script errors to user-facing domain errors.
        switch error {
        case .invalidResponse:
            return .invalidResponse
        case .scriptFailed(let message):
            if message.contains("Missing organization id") {
                return .missingOrganization
            }
            return .scriptFailed(message)
        }
    }

    // MARK: - Date Parsing

    /// Parses ISO8601 date string with various fractional second formats
    private func parseResetDate(_ value: String) -> Date? {
        // Try full ISO8601 with fractional seconds first.
        if let date = Self.formatterWithFractionalSeconds.date(from: value) {
            return date
        }
        // Fallback to ISO8601 without fractional seconds.
        if let date = Self.formatterWithoutFractionalSeconds.date(from: value) {
            return date
        }
        // Normalize long fractional precision to milliseconds if needed.
        if let trimmed = trimFractionalSeconds(value),
           let date = Self.formatterWithFractionalSeconds.date(from: trimmed) {
            return date
        }
        return nil
    }

    private func trimFractionalSeconds(_ value: String) -> String? {
        guard let dotIndex = value.firstIndex(of: ".") else { return nil }
        let fractionStart = value.index(after: dotIndex)
        guard let suffixStart = value[fractionStart...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) else {
            return nil
        }
        let fraction = value[fractionStart..<suffixStart]
        if fraction.count <= 3 {
            return value
        }
        // Truncate to milliseconds precision.
        let trimmedFraction = fraction.prefix(3)
        return String(value[..<fractionStart]) + trimmedFraction + value[suffixStart...]
    }

    private static let formatterWithFractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let formatterWithoutFractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    // MARK: - JavaScript Scripts

    /// Script to fetch usage: finds org ID from cookie/resources/HTML, then calls API
    private static let usageScript = """
    return (async () => {
      try {
        function readCookieValue(name) {
          const pattern = new RegExp("(?:^|; )" + name + "=([^;]*)");
          const match = document.cookie.match(pattern);
          return match ? decodeURIComponent(match[1]) : null;
        }

        function findOrgIdFromResources() {
          const entries = performance.getEntriesByType("resource");
          for (const entry of entries) {
            if (!entry || !entry.name) { continue; }
            const match = entry.name.match(/\\/api\\/organizations\\/([a-f0-9-]{36})\\/usage/);
            if (match) { return match[1]; }
          }
          return null;
        }

        function findOrgIdFromHtml() {
          const html = document.documentElement ? document.documentElement.innerHTML : "";
          const match = html.match(/\\/api\\/organizations\\/([a-f0-9-]{36})\\/usage/);
          return match ? match[1] : null;
        }

        const orgId = readCookieValue("lastActiveOrg")
          || findOrgIdFromResources()
          || findOrgIdFromHtml();
        if (!orgId) {
          throw new Error("Missing organization id");
        }

        const response = await fetch("https://claude.ai/api/organizations/" + orgId + "/usage", {
          method: "GET",
          credentials: "include",
          headers: {
            "Accept": "application/json"
          }
        });
        if (!response.ok) {
          throw new Error("HTTP " + response.status);
        }
        const data = await response.json();
        return JSON.stringify(data);
      } catch (error) {
        const message = error && error.message ? error.message : String(error);
        return JSON.stringify({ "__error": message });
      }
    })();
    """

}
