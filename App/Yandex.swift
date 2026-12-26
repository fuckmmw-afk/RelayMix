import Foundation

private func identifier(_ value: Any?) -> String? {
    guard let text = (value as? String) ?? (value as? NSNumber)?.stringValue,
          !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isNumber || $0.isLetter || $0 == "-") }) else { return nil }
    return text
}

private func normalized(_ value: String) -> String {
    value.lowercased().replacingOccurrences(of: "ё", with: "е")
        .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
}

private func names(_ row: JSON, _ field: String = "artists") -> [String] {
    (row[field] as? [JSON] ?? []).compactMap { $0["name"] as? String }
}

struct CatalogItem: Hashable {
    let kind: Category
    let title: String
    let artist: String
    let duration: Int?
    let isrc: String?

    init(_ row: JSON, kind: Category) {
        self.kind = kind
        let base = (row[kind == .artist ? "name" : "title"] as? String) ?? ""
        let version = row["version"] as? String ?? ""
        title = version.isEmpty || normalized(base).hasSuffix(normalized(version)) ? base : base + " " + version
        artist = names(row).first ?? ""
        duration = row["durationMs"] as? Int
        isrc = row["isrc"] as? String
    }

    var label: String { artist.isEmpty ? title : artist + " — " + title }

    func match(_ candidates: [JSON]) -> String? {
        var best: (value: String, distance: Int)?
        var ambiguous = false
        for row in candidates {
            guard let value = uri(row, types: [kind.rawValue]), row["is_playable"] as? Bool != false,
                  let name = row["name"] as? String, normalized(name) == normalized(title) else { continue }
            if kind == .track || kind == .album {
                guard !artist.isEmpty, names(row).map(normalized).contains(normalized(artist)) else { continue }
            }
            if kind == .audiobook, !artist.isEmpty, !names(row, "authors").map(normalized).contains(normalized(artist)) { continue }
            var distance = 0
            if let expected = duration, let actual = row["duration_ms"] as? Int {
                distance = abs(actual - expected)
                if distance > 4000 { continue }
            }
            if let current = best, distance >= current.distance {
                if distance == current.distance && value != current.value { ambiguous = true }
                continue
            }
            best = (value, distance)
            ambiguous = false
        }
        return ambiguous && kind != .track ? nil : best?.value
    }
}

@MainActor
final class Yandex: LibrarySource {
    private let session: URLSession
    private let token: String
    private(set) var uid = ""
    private(set) var name = ""
    var key: String { uid.isEmpty ? "" : "yandex:" + uid }
    private var matched = [CatalogItem: String]()
    private var cacheOwner = ""
    private var missing = Set<CatalogItem>()

    init(token: String, session: URLSession = URLSession(configuration: .ephemeral)) {
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
    }

    private func read(_ path: String, ids: [String] = []) async throws -> Any {
        guard let url = URL(string: "https://api.music.yandex.net/" + path) else {
            throw Failure("Некорректный адрес Яндекс Музыки.")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("OAuth " + token, forHTTPHeaderField: "Authorization")
        if !ids.isEmpty {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(ids.map { query(["track-ids": $0]) }.joined(separator: "&").utf8)
        }
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 {
            throw Failure("Яндекс Музыка \(code) · Проверьте токен и доступ к медиатеке.", code)
        }
        guard code == 200, let json = (try? JSONSerialization.jsonObject(with: data)) as? JSON,
              let result = json["result"], !(result is NSNull) else {
            throw Failure("Яндекс Музыка · Ошибка чтения (\(code)).", code)
        }
        return result
    }

    func login() async throws {
        guard !token.isEmpty, token.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !token.contains("://") else { throw Failure("Введите только OAuth-токен Яндекс Музыки.") }
        guard let result = try await read("account/status") as? JSON,
              let account = result["account"] as? JSON, let id = identifier(account["uid"]), id != "0" else {
            throw Failure("Яндекс Музыка не вернула профиль.")
        }
        uid = id
        name = account["displayName"] as? String ?? account["login"] as? String ?? id
    }

    private func search(_ item: CatalogItem, target: Spotify) async throws -> String? {
        guard !normalized(item.title).isEmpty else { return nil }
        if let value = matched[item] { return value }
        if missing.contains(item) { return nil }
        let type = item.kind.rawValue
        func find(_ text: String) async throws -> [JSON] {
            let params = query(["q": String(text.prefix(200)), "type": type, "limit": "10"])
            let result = try await target.request("search?" + params) as? JSON
            guard let page = result?[type + "s"] as? JSON, let rows = page["items"] as? [Any] else {
                throw Failure("Некорректный ответ поиска Spotify.")
            }
            return rows.compactMap { $0 as? JSON }
        }
        if item.kind == .track, let isrc = item.isrc, isrc.count == 12, identifier(isrc) != nil {
            let rows = try await find("isrc:" + isrc)
            for row in rows where row["is_playable"] as? Bool != false {
                let returned = (row["external_ids"] as? JSON)?["isrc"] as? String
                if returned?.uppercased() == isrc.uppercased(), let value = uri(row, types: ["track"]) {
                    matched[item] = value
                    return value
                }
            }
        }
        let text = item.kind == .track || item.kind == .album ? "\(type):\(item.title) artist:\(item.artist)" : item.title
        if let value = item.match(try await find(text)) {
            matched[item] = value
            return value
        }
        missing.insert(item)
        return nil
    }

    private func hydrate(_ rows: [JSON]) async throws -> [JSON] {
        let objects = rows.map { $0["track"] as? JSON ?? $0 }
        var seen = Set<String>()
        let ids = objects.filter { $0["title"] == nil }.compactMap { identifier($0["id"]) }.filter { seen.insert($0).inserted }
        var index = [String: JSON]()
        for start in stride(from: 0, to: ids.count, by: 100) {
            let batch = Array(ids.dropFirst(start).prefix(100))
            guard let tracks = try await read("tracks", ids: batch) as? [Any] else {
                throw Failure("Яндекс Музыка не вернула данные треков.")
            }
            for case let track as JSON in tracks {
                if let id = identifier(track["id"]) { index[id] = track }
            }
        }
        return objects.map { row in
            if let id = identifier(row["id"]), let track = index[id] { return track }
            return row
        }
    }

    private func list(_ path: String) async throws -> [JSON] {
        let result = try await read("users/\(uid)/" + path)
        let library = (result as? JSON)?["library"] as? JSON
        guard let rows = (library?["tracks"] ?? result) as? [Any] else {
            throw Failure("Яндекс Музыка вернула неизвестный формат списка.")
        }
        return rows.map { $0 as? JSON ?? [:] }
    }

    private func resolve(_ rows: [JSON], kind: Category, title: String, target: Spotify,
                         plan: inout Plan) async throws -> [String] {
        var values = [String]()
        for (index, row) in rows.enumerated() {
            try Task.checkCancellation()
            let item = CatalogItem(row, kind: kind)
            target.status("\(title) · \(index + 1) / \(rows.count)")
            if let value = try await search(item, target: target) {
                values.append(value)
            } else {
                plan.skipped += 1
                let label = item.title.isEmpty ? "Позиция \(index + 1)" : item.label
                plan.warnings.append("\(title) · Не найдено в Spotify · \(label)")
            }
        }
        return values
    }

    private func playlists(_ kind: Category, target: Spotify, plan: inout Plan) async throws {
        let rows = try await list(kind == .playlist ? "playlists/list" : "likes/playlists")
        plan.importedCounts[kind] = 0
        for row in rows {
            let item = row["playlist"] as? JSON ?? row
            let title = item["title"] as? String ?? "Плейлист"
            let owner = identifier((item["owner"] as? JSON)?["uid"]) ?? identifier(item["uid"])
            guard let user = owner ?? (kind == .playlist ? uid : nil), let number = identifier(item["kind"]) else {
                plan.warnings.append("Нет адреса плейлиста · " + title)
                plan.skipped += 1
                continue
            }
            let id = user + ":" + number
            if plan.importedLists[id] != nil { continue }
            target.status("Чтение · " + title)
            do {
                guard let detail = try await read("users/\(user)/playlists/\(number)") as? JSON,
                      let tracks = detail["tracks"] as? [Any] else { throw Failure("Нет списка треков.") }
                if let count = detail["trackCount"] as? Int, count > tracks.count {
                    throw Failure("Яндекс Музыка вернула неполный плейлист.")
                }
                let objects = try await hydrate(tracks.map { $0 as? JSON ?? [:] })
                let values = try await resolve(objects, kind: .track, title: title, target: target, plan: &plan)
                if values.isEmpty && !tracks.isEmpty {
                    plan.warnings.append("Плейлист пропущен · " + title)
                    continue
                }
                plan.importedLists[id] = values
                plan.playlists.append(["id": id, "name": detail["title"] as? String ?? title,
                                       "description": detail["description"] as? String ?? ""])
                plan.importedCounts[kind, default: 0] += 1
            } catch let error as Failure where ![401, 429].contains(error.code) {
                plan.skipped += 1
                plan.warnings.append(title + " · " + error.message)
            }
        }
    }

    static let categories: [Category] = [.track, .artist, .album, .playlist, .follow, .show, .episode, .audiobook]

    func scan(_ selected: Set<Category>, target: Spotify) async -> Plan {
        var plan = Plan()
        if cacheOwner != target.key {
            matched.removeAll()
            cacheOwner = target.key
        }
        missing.removeAll()
        var tracks: [JSON]?
        var albums: [JSON]?
        for kind in Self.categories where selected.contains(kind) {
            target.status("Яндекс Музыка · " + kind.title)
            do {
                let rows: [JSON]
                switch kind {
                case .playlist, .follow:
                    try await playlists(kind, target: target, plan: &plan)
                    continue
                case .track, .episode:
                    if tracks == nil {
                        let likes = try await list("likes/tracks?if-modified-since-revision=0")
                        tracks = try await hydrate(likes)
                    }
                    rows = (tracks ?? []).filter {
                        let episode = $0["podcastEpisodeType"] is String || ["podcast-episode", "episode"].contains($0["type"] as? String ?? "")
                        return episode == (kind == .episode)
                    }
                case .artist:
                    rows = try await list("likes/artists?with-timestamps=true").map { $0["artist"] as? JSON ?? $0 }
                case .album, .show, .audiobook:
                    if albums == nil {
                        albums = try await list("likes/albums?rich=true").map { $0["album"] as? JSON ?? $0 }
                    }
                    rows = (albums ?? []).filter { row in
                        let type = (row["type"] as? String ?? row["metaType"] as? String ?? "").lowercased()
                        let category: Category = type.contains("podcast") ? .show : type.contains("book") ? .audiobook : .album
                        return category == kind
                    }
                }
                let values = try await resolve(rows, kind: kind, title: kind.title, target: target, plan: &plan)
                var seen = Set<String>()
                plan.library[kind] = values.filter { seen.insert($0).inserted }
            } catch {
                plan.warnings.append(kind.title + " · " + error.localizedDescription)
                if let failure = error as? Failure, ![401, 429].contains(failure.code) { continue }
                break
            }
        }
        return plan
    }
}
