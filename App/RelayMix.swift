import SwiftUI

@main
struct RelayMix: App {
    var body: some Scene {
        WindowGroup {
            LibraryView().preferredColorScheme(.dark).tint(.mint)
        }
    }
}

@MainActor
final class LibraryModel: ObservableObject {
    @Published var client = ""
    @Published var source: LibrarySource?
    @Published var useYandex = false
    @Published var yandexToken = ""
    @Published var target: Spotify?
    @Published var selected = Set(Category.allCases)
    @Published var status = ""
    @Published var profileDenied = false
    @Published var busy = false
    @Published var plan: Plan?
    @Published var report: Report?
    @Published var expanded = true
    let login = Login()

    var clientID: String { client.trimmingCharacters(in: .whitespacesAndNewlines) }
    var valid: Bool { clientID.count == 32 && clientID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }

    func resetPreview() {
        profileDenied = false
        plan = nil
        report = nil
        status = ""
    }

    func logout() {
        resetPreview()
        source = nil
        target = nil
        yandexToken = ""
        client = ""
        expanded = true
    }

    func switchSource(_ value: Bool) {
        resetPreview()
        source = nil
        yandexToken = ""
        useYandex = value
    }

    func connectYandex() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        resetPreview()
        let account = Yandex(token: yandexToken)
        do {
            try await account.login()
            source = account
            yandexToken = ""
        } catch { status = error.localizedDescription }
    }

    func connect(_ writable: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        resetPreview()
        let account = Spotify(client: clientID, writable: writable) { [weak self] in self?.status = $0 }
        do {
            try await login.connect(account)
            if let other = writable ? (source as? Spotify) : target, other.key == account.key || other.id == account.id {
                throw Failure("Войдите в другой аккаунт Spotify.")
            }
            if writable { target = account } else { source = account }
            expanded = false
            status = ""
        } catch {
            profileDenied = (error as? Failure)?.code == 403
            status = error.localizedDescription
        }
    }

    func proceed() async {
        guard let source = source, let target = target, !busy else { return }
        busy = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            busy = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
        do {
            let engine = try Transfer(source, target)
            if let preview = plan, preview.total > 0 {
                plan = nil
                report = await engine.run(preview)
                status = ""
            } else {
                resetPreview()
                let result = await engine.scan(selected)
                plan = result
                status = result.total > 0 ? "" : "Нет доступных объектов для переноса."
            }
        } catch { status = error.localizedDescription }
    }
}

@MainActor
struct LibraryView: View {
    @StateObject private var model = LibraryModel()
    @State private var confirm = false

    private var ready: Bool { (model.plan?.total ?? 0) > 0 }
    private var direction: String { (model.source?.name ?? "") + " → " + (model.target?.name ?? "") }

    var body: some View {
        NavigationView {
            List {
                Section("Источник медиатеки") {
                    Picker("Сервис", selection: Binding(get: { model.useYandex }, set: model.switchSource)) {
                        Text("Spotify").tag(false)
                        Text("Яндекс Музыка").tag(true)
                    }.pickerStyle(.segmented)
                }
                Section {
                    DisclosureGroup("Подключение Spotify", isExpanded: $model.expanded) {
                        Link("Spotify Developer Dashboard", destination: URL(string: "https://developer.spotify.com/dashboard")!)
                        Text("Владельцу приложения нужен Premium. В User Management добавьте каждый другой аккаунт по точному адресу почты Spotify. Укажите Redirect URI.")
                            .font(.subheadline)
                        Text(Spotify.redirect).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        TextField("Client ID", text: $model.client)
                            .textInputAutocapitalization(.never).disableAutocorrection(true)
                            .disabled(model.source is Spotify || model.target != nil)
                    }
                }
                Section("Аккаунты") {
                    if model.useYandex { yandexRow } else { accountRow(false) }
                    accountRow(true)
                }
                Section {
                    ForEach(Category.allCases, id: \.self) { kind in
                        Toggle(isOn: Binding(get: { model.selected.contains(kind) }, set: { enabled in
                            model.resetPreview()
                            if enabled { model.selected.insert(kind) } else { model.selected.remove(kind) }
                        })) {
                            HStack {
                                Text(kind.title)
                                Spacer()
                                if let plan = model.plan, model.selected.contains(kind) {
                                    let count = model.useYandex ? (plan.importedCounts[kind] ?? plan.library[kind]?.count) : (kind == .playlist ? plan.playlists.count : plan.library[kind]?.count)
                                    Text(count.map { String($0) } ?? "—").foregroundColor(.mint)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Что скопировать")
                } footer: {
                    Text(model.useYandex ? "Свои и сохранённые плейлисты станут приватными копиями. Числа показывают найденные совпадения. Оставьте приложение открытым." : "Свои плейлисты станут приватными копиями. Чужие сохранятся как подписки. При переносе держите приложение открытым.")
                }
                if let report = model.report {
                    Section(report.warnings.isEmpty && report.skipped == 0 ? "Готово" : "Отчёт о переносе") {
                        Text(report.summary)
                    }
                }
                let warnings = model.report?.warnings ?? model.plan?.warnings ?? []
                if !warnings.isEmpty {
                    Section("Замечания") {
                        ForEach(warnings.indices, id: \.self) { Text(warnings[$0]).foregroundColor(.orange) }
                    }
                }
            }
            .disabled(model.busy)
            .navigationTitle("RelayMix")
            .toolbar {
                Button("Выйти") { model.logout() }.disabled(model.busy)
            }
            .safeAreaInset(edge: .bottom) { controls }
            .confirmationDialog("Перенести медиатеку?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Начать перенос") { Task { await model.proceed() } }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text(direction + "\nОбъектов к переносу · \(model.plan?.total ?? 0)")
            }
        }.navigationViewStyle(.stack)
    }

    @ViewBuilder private var yandexRow: some View {
        if let source = model.source as? Yandex {
            HStack {
                VStack(alignment: .leading) {
                    Text("Откуда · Яндекс Музыка").font(.caption).foregroundColor(.secondary)
                    Text(source.name).font(.headline)
                    Text(source.uid).font(.caption2).foregroundColor(.secondary)
                }
                Spacer()
                Button("Сменить") { model.switchSource(true) }.buttonStyle(.bordered)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("Яндекс Музыка").font(.headline)
                SecureField("Личный OAuth-токен", text: $model.yandexToken)
                    .textInputAutocapitalization(.never).disableAutocorrection(true)
                    .textFieldStyle(.roundedBorder)
                Text("Токен хранится в памяти до выхода и отправляется только Яндекс Музыке. Пароль здесь не нужен.")
                    .font(.caption).foregroundColor(.secondary)
                Link("Как получить токен", destination: URL(string: "https://github.com/MarshalX/yandex-music-api/blob/main/docs/source/token.md")!)
                Button("Подключить Яндекс Музыку") { Task { await model.connectYandex() } }
                    .buttonStyle(.bordered).disabled(model.yandexToken.isEmpty)
            }.buttonStyle(.borderless)
        }
    }

    private func accountRow(_ writable: Bool) -> some View {
        let account = writable ? model.target : (model.source as? Spotify)
        return HStack {
            Image(systemName: writable ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                .font(.title2).foregroundColor(.mint)
            VStack(alignment: .leading) {
                Text(writable ? "Куда · Spotify" : "Откуда · Spotify").font(.caption).foregroundColor(.secondary)
                Text(account?.name ?? (writable ? "Получатель" : "Источник")).font(.headline)
                if let id = account?.id { Text(id).font(.caption2).foregroundColor(.secondary) }
            }
            Spacer()
            Button(account == nil ? "Войти" : "Сменить") {
                Task { await model.connect(writable) }
            }.buttonStyle(.bordered).disabled(!model.valid)
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if model.busy { ProgressView() }
            if !model.status.isEmpty { Text(model.status).font(.subheadline).textSelection(.enabled) }
            if model.profileDenied {
                HStack {
                    Link("Профиль Spotify", destination: URL(string: "https://www.spotify.com/account/profile/")!)
                    Spacer()
                    Link("Dashboard", destination: URL(string: "https://developer.spotify.com/dashboard")!)
                }.font(.subheadline)
            }
            if ready {
                Text(direction).font(.headline)
                if model.plan?.warnings.isEmpty == false { Text("Доступна часть данных").foregroundColor(.orange) }
            }
            if !model.busy {
                Button {
                    if ready { confirm = true } else { Task { await model.proceed() } }
                } label: {
                    Text(ready ? "Перенести медиатеку" : "Проверить медиатеку")
                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.source == nil || model.target == nil || model.selected.isEmpty)
            }
        }.padding().frame(maxWidth: .infinity).background(.ultraThinMaterial)
    }
}
