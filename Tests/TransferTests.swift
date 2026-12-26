import Foundation

final class Mock: URLProtocol {
    static var searches = 0

    private func yandexResponse(_ url: URL) -> JSON {
        precondition(request.value(forHTTPHeaderField: "Authorization") == "OAuth demo")
        let track: JSON = ["id": 10, "title": "Сон", "artists": [["name": "Тест"]], "durationMs": 180000]
        let ref: JSON = ["id": "10"]
        switch url.path {
        case "/account/status": return ["account": ["uid": 12, "displayName": "Demo"] as JSON]
        case "/users/12/likes/tracks": return ["library": ["tracks": [ref, ["id": "11"]]]]
        case "/tracks":
            precondition(request.httpMethod == "POST")
            return ["tracks": [track, ["id": 11, "title": "Нет", "artists": [["name": "Тест"]]] as JSON]]
        case "/users/12/likes/albums": return ["rows": [["album": ["title": "Сон", "artists": [["name": "Тест"]]] as JSON]]]
        case "/users/12/likes/artists": return ["rows": [["artist": ["name": "Тест"]]]]
        case "/users/12/playlists/list": return ["rows": [["kind": 7, "title": "Список"] as JSON]]
        case "/users/12/likes/playlists": return ["rows": [["playlist": ["kind": 7, "owner": ["uid": 15]] as JSON]]]
        case "/users/12/playlists/7", "/users/15/playlists/7":
            return ["tracks": [["track": track], ["track": track]], "trackCount": 2]
        default: fatalError(url.path)
        }
    }
    static var tracks = [String]()
    static var writes = 0
    static var created = 0
    static var disconnect = true
    static let source = (0..<107).map { "spotify:track:\($0 % 100)" }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let user = request.value(forHTTPHeaderField: "Authorization") == "Bearer source" ? "source" : "target"
        let post = request.httpMethod == "POST"
        if user == "source" { precondition(request.httpMethod == "GET") }
        var result: Any = JSON()
        switch url.path {
        case _ where url.host == "api.music.yandex.net":
            let page = yandexResponse(url)
            let payload: Any = page["rows"] ?? (url.path == "/tracks" ? page["tracks"]! : page)
            result = ["result": payload]
        case "/v1/search":
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer target")
            Mock.searches += 1
            let params = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            let kind = params.first { $0.name == "type" }!.value!
            let name = kind == "artist" ? "Тест" : "Сон"
            let candidate: JSON = ["name": name, "artists": [["name": "Тест"]],
                                   "uri": "spotify:\(kind):ok", "duration_ms": 180001]
            let wrong: JSON = ["name": "Сон", "artists": [["name": "Другой"]], "uri": "spotify:track:wrong"]
            result = [kind + "s": ["items": [wrong, candidate]]]
        case "/api/token":
            Mock.writes += 1
            result = ["access_token": Mock.writes == 1 ? "source" : "target"]
        case "/v1/me": result = ["id": user]
        case "/v1/me/playlists" where post:
            Mock.created += 1
            result = ["id": "copy"]
        case "/v1/me/playlists":
            let row: JSON = ["owner": ["id": "source"], "id": "p", "uri": "spotify:playlist:p", "name": "P"]
            result = ["items": [row]]
        case "/v1/me/tracks":
            result = ["items": [["track": ["uri": "spotify:track:1"]]]]
        case "/v1/me/library/contains": result = [Mock.writes > 2]
        case "/v1/me/library":
            precondition(request.httpMethod == "PUT")
            Mock.writes += 1
        case "/v1/playlists/p/items":
            result = ["items": Mock.source.map { ["item": ["uri": $0]] }]
        case "/v1/playlists/copy/items" where post:
            let stream = request.httpBodyStream
            stream?.open()
            var data = request.httpBody ?? Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while let n = stream?.read(&buffer, maxLength: 4096), n > 0 { data.append(contentsOf: buffer.prefix(n)) }
            stream?.close()
            let body = try! JSONSerialization.jsonObject(with: data) as! JSON
            let batch = body["uris"] as! [String]
            precondition(batch.count <= 100)
            Mock.tracks += batch
            if Mock.disconnect {
                Mock.disconnect = false
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
        case "/v1/playlists/copy/items":
            result = ["items": Mock.tracks.map { ["item": ["uri": $0]] }]
        default: fatalError(url.path)
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: result))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
struct Tests {
    static func testDenials() {
        let cases = [
            ("Check settings on https://developer.spotify.com/dashboard, the user may not be registered.", "User Management"),
            (#"{"error":{"status":403,"message":"Insufficient client scope"}}"#, "разрешений"),
            (#"{"error":{"reason":"PREMIUM_REQUIRED"}}"#, "Premium"),
            (#"{"error":{"message":"Access restricted"}}"#, "Access restricted"),
            ("<html>private</html>", "без пояснения"),
            ("Bearer secret", "без пояснения")
        ]
        for (body, expected) in cases {
            let error = SpotifyDenial(data: Data(body.utf8), challenge: nil).failure(profile: true)
            precondition(error.code == 403 && error.message.contains(expected) && error.message.contains("/me"))
        }
        let header = SpotifyDenial(data: Data(), challenge: "Bearer error=insufficient_scope")
        precondition(header.failure(profile: false).message.contains("разрешений"))
        print("403 tests passed")
    }

    static func testCallback() throws {
        func parse(_ address: String) throws -> String {
            try SpotifyCallback.code(from: URL(string: address)!, state: "session")
        }
        for base in ["relaymix-ios://callback", "relaymix-ios://callback/", "RELAYMIX-IOS://CALLBACK/"] {
            let code = try parse(base + "?state=session&code=abc%2Bdef%3D")
            precondition(code == "abc+def=")
        }
        for invalid in [
            "relaymix-ios://other?code=a&state=session",
            "relaymix-ios://callback/path?code=a&state=session",
            "relaymix-ios://callback?code=a&state=other",
            "relaymix-ios://callback?code=a",
            "relaymix-ios://callback?state=session&state=other&code=a",
            "relaymix-ios://callback?state=session&code=a&code=b",
            "relaymix-ios://callback?state=session&code=",
            "relaymix-ios://callback?state=session&code=a&error=access_denied"
        ] {
            precondition((try? parse(invalid)) == nil)
        }
        for reason in ["access_denied", "invalid_scope", "invalid_request"] {
            do {
                _ = try parse("relaymix-ios://callback/?error=\(reason)&state=session")
                fatalError("Expected Spotify failure")
            } catch let error as Failure {
                precondition(error.message.contains(reason))
            }
        }
        print("OAuth callback tests passed")
    }

    @MainActor static func main() async throws {
        testDenials()
        try testCallback()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Mock.self]
        let session = URLSession(configuration: config)
        let a = Spotify(client: "test", writable: false, session: session) { _ in }
        let b = Spotify(client: "test", writable: true, session: session) { _ in }
        for account in [a, b] { try await account.login(code: "test", verifier: "test") }
        let store = UserDefaults(suiteName: UUID().uuidString)!
        let engine = try Transfer(a, b, defaults: store)
        let plan = await engine.scan([.playlist, .track])
        precondition(plan.total == 2 && Mock.writes == 2)
        let first = await engine.run(plan)
        precondition(!first.warnings.isEmpty && Mock.tracks.count == 100)
        let second = try await Transfer(a, b, defaults: store).run(plan)
        precondition(second.appended == 7 && Mock.tracks == Mock.source && Mock.created == 1)
        let third = await engine.run(plan)
        precondition(third.appended == 0 && third.existing == 1 && Mock.writes == 3)
        Mock.tracks[0] = "spotify:track:other"
        let fourth = await engine.run(plan)
        precondition(!fourth.warnings.isEmpty && Mock.tracks.count == 107)
        print("Transfer tests passed")
        let yandex = Yandex(token: "demo", session: session)
        try await yandex.login()
        let importer = try Transfer(yandex, b, defaults: store)
        let preview = await importer.scan(Set(Category.allCases))
        precondition(preview.library[.track] == ["spotify:track:ok"])
        precondition(preview.library[.artist] == ["spotify:artist:ok"])
        precondition(preview.library[.album] == ["spotify:album:ok"])
        precondition(preview.skipped == 1 && preview.playlists.count == 2)
        precondition(preview.importedLists["12:7"] == ["spotify:track:ok", "spotify:track:ok"])
        precondition(preview.importedLists["15:7"]?.count == 2 && Mock.searches == 4)
        precondition(Mock.created == 1 && Mock.writes == 3)
        Mock.tracks = []
        let imported = await importer.run(preview)
        precondition(imported.created == 2 && imported.appended == 4 && imported.existing == 3)
        precondition(Mock.tracks == Array(repeating: "spotify:track:ok", count: 4))
        print("Yandex import tests passed")

    }
}
