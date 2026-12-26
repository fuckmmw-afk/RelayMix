import Foundation

enum Category: String, CaseIterable {
    case track, artist, album, playlist, follow, show, episode, audiobook
    var title: String {
        switch self {
        case .track: return "Любимые треки"
        case .artist: return "Подписки на артистов"
        case .album: return "Альбомы"
        case .playlist: return "Свои плейлисты"
        case .follow: return "Чужие плейлисты"
        case .show: return "Подкасты"
        case .episode: return "Эпизоды"
        case .audiobook: return "Аудиокниги"
        }
    }
}

struct Plan {
    var library = [Category: [String]]()
    var playlists = [JSON]()
    var skipped = 0
    var importedLists = [String: [String]]()
    var importedCounts = [Category: Int]()
    var warnings = [String]()
    var total: Int { playlists.count + library.values.reduce(0) { $0 + $1.count } }
}

struct Report {
    var added = 0, existing = 0, created = 0, appended = 0, skipped = 0
    var warnings = [String]()
    var summary: String {
        """
        Добавлено в библиотеку · \(added)
        Уже сохранено · \(existing)
        Создано плейлистов · \(created)
        Добавлено в плейлисты · \(appended)
        Пропущено недоступных · \(skipped)
        """
    }
}

func uri(_ item: JSON, types: [String]) -> String? {
    guard item["is_local"] as? Bool != true, let value = item["uri"] as? String else { return nil }
    let parts = value.components(separatedBy: ":")
    guard parts.count == 3, parts[0] == "spotify", types.contains(parts[1]),
          !parts[2].isEmpty, parts[2].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
    return value
}

@MainActor
protocol LibrarySource: AnyObject {
    var name: String { get }
    var key: String { get }
    func scan(_ selected: Set<Category>, target: Spotify) async -> Plan
}

extension Spotify: LibrarySource {
    func scan(_ selected: Set<Category>, target: Spotify) async -> Plan {
        var plan = Plan()
        var lists: [JSON]?
        for kind in Category.allCases where selected.contains(kind) {
            status("Чтение · " + kind.title)
            do {
                if kind == .playlist || kind == .follow {
                    if lists == nil {
                        lists = try await pages("me/playlists?limit=50")
                        let count = lists?.filter { ($0["owner"] as? JSON)?["id"] as? String == nil }.count ?? 0
                        plan.skipped += count
                    }
                    var followed = [String]()
                    for row in lists ?? [] {
                        guard let owner = (row["owner"] as? JSON)?["id"] as? String,
                              (owner == self.id) == (kind == .playlist) else { continue }
                        guard let value = uri(row, types: ["playlist"]), let id = row["id"] as? String,
                              value == "spotify:playlist:" + id else { plan.skipped += 1; continue }
                        if kind == .playlist { plan.playlists.append(row) }
                        else { followed.append(value) }
                    }
                    if kind == .follow { plan.library[kind] = followed }
                } else {
                    let path = kind == .artist ? "me/following?type=artist&limit=50" : "me/\(kind.rawValue)s?limit=50"
                    let rows = try await pages(path, artists: kind == .artist)
                    var seen = Set<String>()
                    let items = rows.compactMap { uri($0[kind.rawValue] as? JSON ?? $0, types: [kind.rawValue]) }
                    plan.skipped += rows.count - items.count
                    plan.library[kind] = items.filter { seen.insert($0).inserted }
                }
            } catch {
                plan.warnings.append(kind.title + " · " + error.localizedDescription)
                if (error as? Failure)?.code == 429 { break }
            }
        }
        return plan
    }

}

@MainActor
final class Transfer {
    let source: LibrarySource
    let target: Spotify
    let defaults: UserDefaults
    var report = Report()

    init(_ source: LibrarySource, _ target: Spotify, defaults: UserDefaults = .standard) throws {
        guard !source.key.isEmpty, !target.key.isEmpty, source.key != target.key, target.writable else { throw Failure("Выберите два разных аккаунта.") }
        if let spotify = source as? Spotify, spotify.writable || spotify.id == target.id {
            throw Failure("Выберите два разных аккаунта.")
        }
        self.source = source
        self.target = target
        self.defaults = defaults
    }

    func scan(_ selected: Set<Category>) async -> Plan {
        await source.scan(selected, target: target)
    }

    private func save(_ items: [String]) async throws {
        let parameter = query(["uris": items.joined(separator: ",")])
        do {
            guard let flags = try await target.request("me/library/contains?" + parameter) as? [Bool],
                  flags.count == items.count else { throw Failure("Ошибка сверки библиотеки.") }
            let missing = items.indices.filter { !flags[$0] }.map { items[$0] }
            if !missing.isEmpty {
                try await target.request("me/library?" + query(["uris": missing.joined(separator: ",")]), "PUT")
            }
            report.existing += items.count - missing.count
            report.added += missing.count
        } catch let error as Failure where [400, 404].contains(error.code) {
            if items.count == 1 {
                report.skipped += 1
                report.warnings.append(items[0] + " · " + error.message)
                return
            }
            let mid = items.count / 2
            try await save(Array(items.prefix(mid)))
            try await save(Array(items.dropFirst(mid)))
        }
    }

    private func contents(_ account: Spotify, _ id: String) async throws -> [String?] {
        let rows = try await account.pages("playlists/\(id)/items?limit=50&additional_types=track%2Cepisode")
        return rows.map { row in
            guard row["is_local"] as? Bool != true,
                  let item = (row["item"] ?? row["track"]) as? JSON else { return nil }
            return uri(item, types: ["track", "episode"])
        }
    }

    private func copy(_ playlist: JSON, name: String, plan: Plan) async throws {
        guard let id = playlist["id"] as? String else { throw Failure("Нет ID плейлиста.") }
        let tracks: [String]
        if let spotify = source as? Spotify {
            let rows = try await contents(spotify, id)
            tracks = rows.compactMap { $0 }
            report.skipped += rows.count - tracks.count
        } else if let matched = plan.importedLists[id] {
            tracks = matched
        } else {
            throw Failure("Повторите проверку плейлиста.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let link = String(decoding: try encoder.encode([source.key, target.key, id]), as: UTF8.self)
        let data = Data((defaults.string(forKey: "progress") ?? "{}").utf8)
        var memo = try JSONDecoder().decode([String: String].self, from: data)
        let destination: String
        var offset = 0
        if let saved = memo[link] {
            destination = saved
            let existing = try await contents(target, saved)
            guard existing.count <= tracks.count, zip(existing, tracks).allSatisfy({ $0.0 == $0.1 }) else {
                throw Failure("Копия изменена, пропускаю.", 409)
            }
            offset = existing.count
        } else {
            let body: JSON = ["name": name, "description": playlist["description"] as? String ?? "", "public": false]
            let result = try await target.request("me/playlists", "POST", body) as? JSON
            guard let value = result?["id"] as? String else { throw Failure("Нет ID новой копии.") }
            destination = value
            memo[link] = value
            defaults.set(String(decoding: try encoder.encode(memo), as: UTF8.self), forKey: "progress")
            report.created += 1
        }
        while offset < tracks.count {
            let batch = Array(tracks.dropFirst(offset).prefix(100))
            target.status("\(name) · \(offset + batch.count) / \(tracks.count)")
            try await target.request("playlists/\(destination)/items", "POST", ["uris": batch])
            offset += batch.count
            report.appended += batch.count
        }
    }

    func run(_ plan: Plan) async -> Report {
        report = Report(skipped: plan.skipped, warnings: plan.warnings)
        var current = ""
        do {
            for kind in Category.allCases {
                guard let values = plan.library[kind] else { continue }
                current = kind.title
                let items = Array(values.reversed())
                for start in stride(from: 0, to: items.count, by: 40) {
                    let batch = Array(items.dropFirst(start).prefix(40))
                    target.status("\(current) · \(start + batch.count) / \(items.count)")
                    do { try await save(batch) }
                    catch let error as Failure where error.code == 403 {
                        report.warnings.append(current + " · " + error.message)
                        break
                    }
                }
            }
            for (index, playlist) in plan.playlists.enumerated() {
                current = playlist["name"] as? String ?? "Плейлист"
                target.status("\(index + 1) / \(plan.playlists.count) · \(current)")
                do { try await copy(playlist, name: current, plan: plan) }
                catch let error as Failure where [400, 403, 404, 409].contains(error.code) {
                    report.warnings.append(current + " · " + error.message)
                }
            }
        } catch {
            report.warnings.append("Перенос прерван · \(current) · \(error.localizedDescription)")
        }
        return report
    }
}
