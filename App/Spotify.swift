import Foundation

typealias JSON = [String: Any]
typealias ProgressText = (String) -> Void

struct Failure: LocalizedError {
    let message: String
    let code: Int
    init(_ message: String, _ code: Int = 0) {
        self.message = message
        self.code = code
    }
    var errorDescription: String? { message }
}

func query(_ values: [String: String]) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
    return values.map { key, value in
        key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }.joined(separator: "&")
}

enum SpotifyDenial {
    case registration, scope, premium, other(String)

    init(data: Data, challenge: String?) {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? JSON
        let detail = json?["error"] as? JSON
        let message = (detail?["message"] as? String) ?? (json?["message"] as? String)
        let reason = (detail?["reason"] as? String) ?? (json?["reason"] as? String)
        let text = json == nil ? String(decoding: data.prefix(2048), as: UTF8.self) : ""
        let fields = [message, reason, json?["error"] as? String, challenge, text]
        let value = fields.compactMap { $0 }.joined(separator: " ").lowercased()
        if value.contains("user may not be registered") || value.contains("allowlist") || value.contains("not registered") {
            self = .registration
        } else if value.contains("insufficient_scope") || value.contains("insufficient client scope") || value.contains("insufficient scope") {
            self = .scope
        } else if value.contains("premium") {
            self = .premium
        } else {
            let raw = (message ?? reason ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
            let safe = raw.range(of: #"^[a-zA-Z0-9 .,()_:'/-]{1,140}$"#, options: .regularExpression) != nil
                && raw.range(of: #"(?i)bearer|token|[a-z0-9_-]{24,}"#, options: .regularExpression) == nil
            self = .other(safe ? raw : "")
        }
    }

    func failure(profile: Bool) -> Failure {
        let prefix = profile ? "Spotify 403 · Профиль (/me). " : "Spotify 403 · "
        let message: String
        switch self {
        case .registration:
            message = "Spotify не подтвердил доступ аккаунта. Сверьте почту профиля с User Management для этого Client ID."
        case .premium:
            message = profile ? "Spotify требует Premium. Проверьте подписку владельца приложения в Dashboard." : "Spotify требует Premium для этой операции."
        case .scope:
            message = "Недостаточно разрешений. Войдите заново и подтвердите запрошенный доступ."
        case .other(let detail):
            message = detail.isEmpty ? "Сервер отклонил запрос без пояснения." : detail
        }
        return Failure(prefix + message, 403)
    }
}

enum SpotifyCallback {
    static func code(from url: URL, state: String) throws -> String {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "relaymix-ios",
              parts.host?.lowercased() == "callback",
              parts.port == nil, parts.user == nil, parts.password == nil,
              ["", "/"].contains(parts.percentEncodedPath) else {
            throw Failure("Неверный адрес возврата. Проверьте Redirect URI в Spotify.")
        }
        let items = parts.queryItems ?? []
        let errors = items.filter { $0.name == "error" }
        let states = items.filter { $0.name == "state" }
        guard states.count == 1, states.first?.value == state, !state.isEmpty else {
            if states.isEmpty, !errors.isEmpty {
                throw Failure("Spotify вернул ошибку без идентификатора сессии. Повторите вход.")
            }
            throw Failure(states.isEmpty
                ? "В ответе Spotify отсутствует state. Повторите вход."
                : "Ответ Spotify относится к другой сессии. Начните вход заново.")
        }
        if let error = errors.first {
            switch error.value {
            case "access_denied":
                throw Failure("Spotify отклонил доступ (access_denied). Повторите вход и разрешите доступ.")
            case "invalid_scope":
                throw Failure("Spotify отклонил права приложения (invalid_scope). Проверьте App scopes.")
            case "invalid_client", "unauthorized_client":
                throw Failure("Spotify отклонил приложение. Проверьте Client ID и статус приложения.")
            case "invalid_request":
                throw Failure("Spotify отклонил запрос (invalid_request). Проверьте Redirect URI.")
            case "temporarily_unavailable", "server_error":
                throw Failure("Сервис входа Spotify временно недоступен. Повторите позже.")
            default:
                throw Failure("Spotify вернул ошибку авторизации. Повторите вход.")
            }
        }
        let codes = items.filter { $0.name == "code" }
        guard codes.count == 1, let code = codes.first?.value, !code.isEmpty else {
            throw Failure("Ответ Spotify не содержит единственного кода авторизации. Повторите вход.")
        }
        return code
    }
}

@MainActor
final class Spotify {
    static let root = "https://api.spotify.com/v1/"
    static let redirect = "relaymix-ios://callback"
    let client: String
    let writable: Bool
    let status: ProgressText
    let session: URLSession
    private var access = ""
    private var refresh = ""
    private(set) var id = ""
    private(set) var key = ""
    private(set) var name = ""

    init(client: String, writable: Bool, session: URLSession = URLSession(configuration: .ephemeral),
         status: @escaping ProgressText) {
        self.client = client
        self.writable = writable
        self.session = session
        self.status = status
    }

    private func token(_ fields: [String: String]) async throws {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(query(fields.merging(["client_id": client]) { $1 }).utf8)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? JSON,
              let value = json["access_token"] as? String else {
            throw Failure("Проверьте Client ID и Redirect URI и войдите заново.", 401)
        }
        access = value
        refresh = json["refresh_token"] as? String ?? refresh
    }

    func login(code: String, verifier: String) async throws {
        try await token(["grant_type": "authorization_code", "code": code,
                         "code_verifier": verifier, "redirect_uri": Self.redirect])
        guard let me = try await request("me") as? JSON, let user = me["id"] as? String else {
            throw Failure("Spotify не вернул профиль.")
        }
        id = user
        key = me["account_id"] as? String ?? user
        name = me["display_name"] as? String ?? user
    }

    @discardableResult
    func request(_ path: String, _ method: String = "GET", _ body: JSON? = nil) async throws -> Any {
        guard method == "GET" || writable else { throw Failure("Источник доступен только для чтения.") }
        let address = path.hasPrefix(Self.root) ? path : Self.root + path
        guard let url = URL(string: address), url.host == "api.spotify.com" else {
            throw Failure("Некорректный адрес Spotify.")
        }
        var refreshed = false
        var retries = 0
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = method
            request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
            if let body = body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure("Сбой связи со Spotify.") }
            let code = http.statusCode
            if (200..<300).contains(code) {
                if data.isEmpty { return JSON() }
                return try JSONSerialization.jsonObject(with: data)
            }
            if code == 401 && !refresh.isEmpty && !refreshed {
                refreshed = true
                try await token(["grant_type": "refresh_token", "refresh_token": refresh])
                continue
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? JSON
            let detail = json?["error"] as? JSON
            let delay = max(1, Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 5)
            if code == 429 && detail?["reason"] == nil && json?["reason"] == nil && retries < 4 && delay <= 90 {
                retries += 1
                status("Лимит Spotify. Пауза \(delay) с")
                try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
                continue
            }
            if code == 403 {
                let denial = SpotifyDenial(data: data, challenge: http.value(forHTTPHeaderField: "WWW-Authenticate"))
                throw denial.failure(profile: path == "me")
            }
            let hints = [401: "Войдите заново", 429: "Повторите позже"]
            let message = hints[code] ?? (detail?["message"] as? String) ?? "Запрос отклонён"
            throw Failure("Spotify \(code) · \(message)", code)
        }
    }

    func pages(_ path: String, artists: Bool = false) async throws -> [JSON] {
        var next: String? = path
        var seen = Set<String>()
        var result = [JSON]()
        while let address = next {
            guard seen.insert(address).inserted else { throw Failure("Повтор страницы Spotify.") }
            let data = try await request(address) as? JSON
            let page = artists ? data?["artists"] as? JSON : data
            guard let items = page?["items"] as? [Any] else { throw Failure("Ошибка чтения медиатеки.") }
            result += items.map { $0 as? JSON ?? [:] }
            next = page?["next"] as? String
            if let next = next {
                guard next.hasPrefix(Self.root) else { throw Failure("Некорректная ссылка Spotify.") }
                status("Прочитано объектов · \(result.count)")
            }
        }
        return result
    }
}
