// MARK: - CodexUsageFetcher.swift
// Fetches usage data from ChatGPT Codex via JavaScript injection.
// Uses access token from session API to authenticate usage endpoint.

import Foundation
import WebKit

// MARK: - API Response Models

/// Response structure from ChatGPT Codex usage API
struct CodexUsageResponse: Codable {
    struct RateLimit: Codable {
        struct Window: Codable {
            let used_percent: Double?
            let limit_window_seconds: Double?
            let reset_at: TimeInterval?
        }

        let primary_window: Window?
        let secondary_window: Window?
    }

    let plan_type: String?
    let rate_limit: RateLimit?
}

extension CodexUsageResponse {
    /// APIの週次ウィンドウ期間を判定するときに許容する秒数差。
    private static let windowDurationTolerance: TimeInterval = 1

    func toSnapshot(fetchedAt: Date) -> UsageSnapshot {
        let sourcePrimary = makeWindow(
            kind: .primary,
            source: rate_limit?.primary_window
        )
        let sourceSecondary = sourcePrimary?.isLongerThanWeeklyWindow == true
            ? nil
            : makeWindow(
                kind: .secondary,
                source: rate_limit?.secondary_window
            )
        let windows = normalizeWindows(
            primary: sourcePrimary,
            secondary: sourceSecondary
        )

        return UsageSnapshot(
            provider: .chatgptCodex,
            fetchedAt: fetchedAt,
            primaryWindow: windows.primary,
            secondaryWindow: windows.secondary
        )
    }

    /// APIが週次枠をprimaryとして返した場合に、保存先を週次スロットへ正規化します。
    private func normalizeWindows(
        primary: UsageWindow?,
        secondary: UsageWindow?
    ) -> (primary: UsageWindow?, secondary: UsageWindow?) {
        guard secondary == nil,
              let primary,
              abs(primary.limitWindowSeconds - UsageLimitDuration.sevenDays)
                <= Self.windowDurationTolerance else {
            return (primary, secondary)
        }
        return (
            nil,
            UsageWindow(
                kind: .secondary,
                usedPercent: primary.usedPercent,
                resetAt: primary.resetAt,
                limitWindowSeconds: primary.limitWindowSeconds
            )
        )
    }

    private func makeWindow(
        kind: UsageWindowKind,
        source: RateLimit.Window?
    ) -> UsageWindow? {
        guard let source,
              let usedPercent = source.used_percent,
              let limitSeconds = source.limit_window_seconds else {
            return nil
        }
        let resetAt = source.reset_at.map { Date(timeIntervalSince1970: $0) }
        return UsageWindow(
            kind: kind,
            usedPercent: usedPercent,
            resetAt: resetAt,
            limitWindowSeconds: limitSeconds
        )
    }
}

// MARK: - Error Types

/// Errors that can occur when fetching Codex usage data
enum CodexUsageFetcherError: LocalizedError {
    case pageNotReady
    case scriptFailed(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .pageNotReady:
            return "error.loginNotLoaded".localized()
        case .scriptFailed(let message):
            return "error.fetchFailed".localized(message)
        case .invalidResponse:
            return "error.parseFailed".localized()
        }
    }
}

// MARK: - Codex Usage Fetcher

/// Fetches usage data from ChatGPT Codex by executing JavaScript in WebView.
/// Authenticates via session API to get access token for usage endpoint.
final class CodexUsageFetcher {
    private let session = URLSession(configuration: .ephemeral)
    private let scriptRunner: WebViewScriptRunner

    init(scriptRunner: WebViewScriptRunner = WebViewScriptRunner()) {
        self.scriptRunner = scriptRunner
    }

    /// Use the CLI account when available, including when the embedded login has expired.
    private func localSnapshot() async throws -> UsageSnapshot {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        let authURL = home.appendingPathComponent("auth.json")
        var tokens = try Self.readTokens(authURL)
        var (data, status) = try await usageRequest(tokens)
        if status == 401 {
            // The CLI refreshes its token only when it runs, so an idle CLI leaves an expired token behind.
            tokens = try await refreshTokens(authURL)
            (data, status) = try await usageRequest(tokens)
        }
        guard status == 200 else { throw CodexUsageFetcherError.invalidResponse }
        return try JSONDecoder().decode(CodexUsageResponse.self, from: data).toSnapshot(fetchedAt: Date())
    }

    private static func readTokens(_ authURL: URL) throws -> [String: Any] {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: authURL)) as? [String: Any]
        guard let tokens = json?["tokens"] as? [String: Any], tokens["access_token"] is String else {
            throw CodexUsageFetcherError.invalidResponse
        }
        return tokens
    }

    private func usageRequest(_ tokens: [String: Any]) async throws -> (Data, Int) {
        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer " + (tokens["access_token"] as? String ?? ""), forHTTPHeaderField: "Authorization")
        request.setValue(tokens["account_id"] as? String, forHTTPHeaderField: "ChatGPT-Account-Id")
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Mirrors the Codex CLI token refresh and writes the rotated tokens back,
    /// because the old refresh token stops working once it has been used.
    private func refreshTokens(_ authURL: URL) async throws -> [String: Any] {
        guard var auth = try JSONSerialization.jsonObject(with: Data(contentsOf: authURL)) as? [String: Any],
              var tokens = auth["tokens"] as? [String: Any],
              let refreshToken = tokens["refresh_token"] as? String else {
            throw CodexUsageFetcherError.invalidResponse
        }
        var request = URLRequest(url: URL(string: "https://auth.openai.com/oauth/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_id": "app_EMoamEEZ73f0CkXaXp7hrann",
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "scope": "openid profile email",
        ])
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let refreshed = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              refreshed["access_token"] is String else {
            throw CodexUsageFetcherError.invalidResponse
        }
        for key in ["id_token", "access_token", "refresh_token"] {
            if let value = refreshed[key] as? String { tokens[key] = value }
        }
        auth["tokens"] = tokens
        auth["last_refresh"] = ISO8601DateFormatter().string(from: Date())
        let output = try JSONSerialization.data(withJSONObject: auth, options: [.prettyPrinted, .sortedKeys])
        // Write a 0600 temp file and swap it in so the credentials are never world-readable or half-written.
        let temp = authURL.deletingLastPathComponent().appendingPathComponent(".auth.json.agentlimits.tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: output, attributes: [.posixPermissions: 0o600]) else {
            throw CodexUsageFetcherError.invalidResponse
        }
        _ = try FileManager.default.replaceItemAt(authURL, withItemAt: temp)
        return tokens
    }

    /// Fetches current usage snapshot by executing JavaScript in the WebView
    @MainActor
    func fetchUsageSnapshot(using webView: WKWebView?) async throws -> UsageSnapshot {
        if let snapshot = try? await localSnapshot() { return snapshot }
        guard let webView, webView.url?.scheme == "https", webView.url?.host == "chatgpt.com" else {
            throw CodexUsageFetcherError.pageNotReady
        }
        let response: CodexUsageResponse
        do {
            // Execute usage API script and decode JSON response.
            response = try await scriptRunner.decodeJSONScript(
                CodexUsageResponse.self,
                script: Self.usageScript,
                webView: webView
            )
        } catch let error as WebViewScriptRunnerError {
            // Map script runner errors to domain errors.
            throw mapScriptError(error)
        }
        return response.toSnapshot(fetchedAt: Date())
    }

    /// Checks if user is logged in by verifying access token exists
    @MainActor
    func hasValidSession(using webView: WKWebView) async -> Bool {
        do {
            // Check if session token is present in web context.
            return try await scriptRunner.runBooleanScript(Self.loginCheckScript, webView: webView)
        } catch {
            return false
        }
    }

    private func mapScriptError(_ error: WebViewScriptRunnerError) -> CodexUsageFetcherError {
        // Translate script errors into user-facing fetcher errors.
        switch error {
        case .invalidResponse:
            return .invalidResponse
        case .scriptFailed(let message):
            return .scriptFailed(message)
        }
    }

    // MARK: - JavaScript Scripts

    /// Shared JavaScript function to fetch session from ChatGPT API.
    /// Tries both `/api/auth/session` and `/backend-api/auth/session` endpoints.
    /// Returns the session object containing the access token, or null if not authenticated.
    private static let fetchSessionScript = """
        async function fetchSession() {
          let response = await fetch("/api/auth/session", { credentials: "include" });
          if (response.ok) {
            return await response.json();
          }
          response = await fetch("/backend-api/auth/session", { credentials: "include" });
          if (response.ok) {
            return await response.json();
          }
          return null;
        }
    """

    /// Script to fetch usage data: gets session token, then calls usage API.
    /// Uses the shared fetchSession function to obtain authentication credentials.
    private static let usageScript = """
    return (async () => {
      try {
        \(fetchSessionScript)

        const session = await fetchSession();
        const accessToken = session && (session.accessToken || session.access_token);
        if (!accessToken) {
          throw new Error("Missing access token");
        }

        const response = await fetch("https://chatgpt.com/backend-api/wham/usage", {
          method: "GET",
          credentials: "include",
          headers: {
            "Accept": "application/json",
            "Authorization": "Bearer " + accessToken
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

    /// Script to check login status by verifying access token exists.
    /// Uses the shared fetchSession function to check authentication state.
    private static let loginCheckScript = """
    return (async () => {
      try {
        \(fetchSessionScript)

        const session = await fetchSession();
        const accessToken = session && (session.accessToken || session.access_token);
        return !!accessToken;
      } catch (error) {
        return false;
      }
    })();
    """
}
