import AuthenticationServices
import CryptoKit
import UIKit

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

@MainActor
final class Login: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var anchor: UIWindow?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor ?? UIWindow()
    }

    func connect(_ account: Spotify) async throws {
        anchor = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }.first(where: { $0.isKeyWindow })
        guard anchor != nil else { throw Failure("Откройте приложение и повторите вход.") }
        defer {
            session = nil
            anchor = nil
        }
        let state = UUID().uuidString
        let verifier = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) }).base64URL
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let read = "user-library-read user-follow-read playlist-read-private"
        let scope = read + (account.writable
            ? " user-library-modify user-follow-modify playlist-modify-private playlist-modify-public"
            : " playlist-read-collaborative")
        let params = query(["client_id": account.client, "response_type": "code", "state": state,
                            "scope": scope, "redirect_uri": Spotify.redirect, "show_dialog": "true",
                            "code_challenge": challenge, "code_challenge_method": "S256"])
        guard let url = URL(string: "https://accounts.spotify.com/authorize?" + params) else {
            throw Failure("Ошибка адреса авторизации.")
        }
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let auth = ASWebAuthenticationSession(url: url, callbackURLScheme: "relaymix-ios") { value, _ in
                if let value = value { continuation.resume(returning: value) }
                else { continuation.resume(throwing: Failure("Вход отменён.")) }
            }
            session = auth
            auth.presentationContextProvider = self
            auth.prefersEphemeralWebBrowserSession = true
            if !auth.start() { continuation.resume(throwing: Failure("Не удалось открыть вход.")) }
        }
        guard callback.scheme == "relaymix-ios", callback.host == "callback", callback.path.isEmpty,
              let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
              items.first(where: { $0.name == "state" })?.value == state,
              let code = items.first(where: { $0.name == "code" })?.value else {
            throw Failure("Spotify не подтвердил вход.")
        }
        try await account.login(code: code, verifier: verifier)
    }
}
