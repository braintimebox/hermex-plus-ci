import Foundation

/// The launcher layout the Home Screen widget draws.
///
/// One owner, two readers: the app owns the arrangement and writes this file
/// into the App Group after every change; the widget only reads it. Before this
/// existed the widget carried its own hard-coded catalogue, so the two surfaces
/// could disagree and the same section could appear twice (once in the dock,
/// once on the panel).
///
/// The grid is fixed at 4 × 3 = 12 cells. A cell that the owner has not filled
/// is `nil` and is drawn as *nothing* — an empty cell must read as empty, not as
/// a broken tile.
struct LauncherSnapshot: Codable, Equatable, Sendable {
    static let columns = 4
    static let rows = 3
    static let slotCount = columns * rows
    /// Legacy single-file name. Kept only so a build that predates per-server
    /// layouts can still read something sensible.
    static let fileName = "launcher.json"
    /// Points at the layout of the server that owns the Home Screen right now.
    static let activePointerFileName = "launcher-active.json"
    /// Kinds the widget extension registers; the app reloads exactly these.
    static let widgetKinds = ["LauncherSmallWidget", "LauncherGridWidget", "LauncherFullWidget"]
    /// Small enough that a corrupt or hostile file can never bloat the App Group;
    /// twelve tiles with short titles sit far below this.
    static let byteLimit = 8 * 1024

    struct Slot: Codable, Equatable, Sendable, Identifiable {
        /// Stable identity of what the tile points at (`bot:<id>`, `chat:<id>`).
        var id: String
        var title: String
        var systemImage: String
        /// Section name from `HermesDeepLink.sectionNames`, used to build the tap URL.
        var section: String
        /// Palette name the owner picked for this tile's accent, if any.
        var tint: String?
        /// Server this tile's object belongs to (`ServerAccount.id` — the normalized
        /// absolute URL). Optional because a layout written by an older build has no
        /// such field, and because a single-server install would only repeat itself.
        ///
        /// Without it a tap carried only `kind` and `id`, so on a two-server device the
        /// app opened whatever object happened to share that id on the *active*
        /// server — the exact mixing the layout is stored per host to prevent.
        var server: String?

        init(id: String, title: String, systemImage: String, section: String,
             tint: String? = nil, server: String? = nil) {
            self.id = id
            self.title = title
            self.systemImage = systemImage
            self.section = section
            self.tint = tint
            self.server = server
        }
    }

    var slots: [Slot?]

    init(slots: [Slot?] = []) {
        self.slots = Self.normalized(slots)
    }

    /// Декодирование тоже нормализует. Синтезированный декодер пишет `slots` мимо
    /// `init(slots:)`, поэтому файл с одной ячейкой иначе давал бы массив из одной
    /// ячейки — и `ForEach(0..<rows)` рисовал бы не то число плиток, чем в файле.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        slots = Self.normalized(try container.decode([Slot?].self, forKey: .slots))
    }

    private enum CodingKeys: String, CodingKey {
        case slots
    }

    /// Exactly `slotCount` entries, in slot order — a short file cannot shift the
    /// grid and a long one cannot overflow it.
    static func normalized(_ slots: [Slot?]) -> [Slot?] {
        var result = Array(slots.prefix(slotCount))
        if result.count < slotCount {
            result.append(contentsOf: Array(repeating: nil, count: slotCount - result.count))
        }
        return result
    }

    // MARK: - App Group storage

    /// One layout per server. The tiles themselves are already stored per host;
    /// a single shared file let the server touched last overwrite the Home Screen
    /// of every other one.
    struct ActivePointer: Codable, Equatable, Sendable {
        var serverKey: String
    }

    static func layoutFileName(for serverKey: String) -> String {
        let safe = serverKey
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        return "launcher-\(safe).json"
    }

    /// Группы приложений, которые реально выдала подпись.
    ///
    /// `SecTaskCopyValueForEntitlement` — приватный API и в сборке недоступен.
    /// Публичный путь: подписант (Feather/SideStore/Xcode) кладёт в бандл
    /// `embedded.mobileprovision`, а внутри него — те же entitlements, включая
    /// `com.apple.security.application-groups`. Профиль — CMS-контейнер, поэтому
    /// из него извлекается встроенный plist.
    static func grantedAppGroups(in bundle: Bundle = .main) -> [String] {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: url),
              let plist = Self.embeddedPlist(in: raw),
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String]
        else { return [] }
        return groups
    }

    /// Достать вложенный plist из CMS-обёртки профиля.
    static func embeddedPlist(in data: Data) -> [String: Any]? {
        guard let startRange = data.range(of: Data("<?xml".utf8)),
              let endRange = data.range(of: Data("</plist>".utf8), options: [], in: startRange.lowerBound..<data.endIndex)
        else { return nil }
        let slice = data[startRange.lowerBound..<endRange.upperBound]
        return (try? PropertyListSerialization.propertyList(from: slice, format: nil)) as? [String: Any]
    }

    /// Контейнер первой доступной группы: сначала ожидаемая из Info.plist,
    /// затем выданные подписью. Возвращается первая, к которой есть доступ —
    /// приложение и виджет обязаны сойтись на одном каталоге.
    static func containerURL(in bundle: Bundle = .main) -> URL? {
        containerURLs(in: bundle).first
    }

    /// Все группы, к которым реально есть доступ.
    ///
    /// Одна группа — не гарантия. При установке через sideload приложение и
    /// расширение подписываются разными профилями, и выданные им группы могут
    /// не совпасть: телеметрия показала, что приложение писало в
    /// `group.08934d3c544485a4.1` (сгенерированная Apple), хотя в Info.plist
    /// заявлена `group.com.braintimebox.hermexplus`. Расширение в такой
    /// конфигурации читает пустоту — отсюда «No options available».
    /// Поэтому пишем во ВСЕ доступные группы, а читаем из той, где файл есть.
    static func containerURLs(in bundle: Bundle = .main) -> [URL] {
        #if canImport(Darwin)
        var candidates: [String] = []
        if let declared = bundle.object(forInfoDictionaryKey: "HermesAppGroupIdentifier") as? String,
           !declared.isEmpty {
            candidates.append(declared)
        }
        candidates.append(contentsOf: grantedAppGroups(in: bundle).sorted())
        var urls: [URL] = []
        var seen = Set<String>()
        for group in candidates where seen.insert(group).inserted {
            if let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: group
            ) {
                urls.append(container)
            }
        }
        return urls
        #else
        // App Group containers exist only on Apple platforms. Off-Darwin the model
        // still compiles and behaves (normalisation, coding) — it simply has nowhere
        // to store the file, which is exactly what the unit tests need.
        return []
        #endif
    }

    /// Имя группы, к которой реально есть доступ. Нужно телеметрии: без него
    /// «снапшот не записался» не отличить от «записался, но виджет не читает».
    static func resolvedGroupIdentifier(in bundle: Bundle = .main) -> String? {
        #if canImport(Darwin)
        var candidates: [String] = []
        if let declared = bundle.object(forInfoDictionaryKey: "HermesAppGroupIdentifier") as? String,
           !declared.isEmpty {
            candidates.append(declared)
        }
        candidates.append(contentsOf: grantedAppGroups(in: bundle).sorted())
        return candidates.first {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
        }
        #else
        return nil
        #endif
    }

    static func fileURL(for serverKey: String, in bundle: Bundle = .main) -> URL? {
        containerURL(in: bundle)?.appendingPathComponent(layoutFileName(for: serverKey), isDirectory: false)
    }

    static func legacyFileURL(in bundle: Bundle = .main) -> URL? {
        containerURL(in: bundle)?.appendingPathComponent(fileName, isDirectory: false)
    }

    static func pointerURL(in bundle: Bundle = .main) -> URL? {
        containerURL(in: bundle)?.appendingPathComponent(activePointerFileName, isDirectory: false)
    }

    /// Reads the layout of the server the pointer names; falls back to the legacy
    /// single file so an upgrade does not show an empty Home Screen.
    static func read(in bundle: Bundle = .main) -> LauncherSnapshot {
        for container in containerURLs(in: bundle) {
            let pointerURL = container.appendingPathComponent(activePointerFileName, isDirectory: false)
            if let pointerData = try? Data(contentsOf: pointerURL),
               let pointer = try? JSONDecoder().decode(ActivePointer.self, from: pointerData) {
                let layoutURL = container.appendingPathComponent(layoutFileName(for: pointer.serverKey), isDirectory: false)
                if let data = try? Data(contentsOf: layoutURL),
                   let decoded = try? JSONDecoder().decode(LauncherSnapshot.self, from: data) {
                    return LauncherSnapshot(slots: decoded.slots)
                }
            }

            let legacy = container.appendingPathComponent(fileName, isDirectory: false)
            if let data = try? Data(contentsOf: legacy),
               let decoded = try? JSONDecoder().decode(LauncherSnapshot.self, from: data) {
                return LauncherSnapshot(slots: decoded.slots)
            }
        }

        return LauncherSnapshot()
    }

    // MARK: - Idempotent publish

    /// Байты раскладки, которые читатель увидит прямо сейчас, или nil — файла нет.
    static func persistedLayoutData(serverKey: String?, in bundle: Bundle = .main) -> Data? {
        guard let container = containerURL(in: bundle) else { return nil }
        let trimmed = serverKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = trimmed.isEmpty ? fileName : layoutFileName(for: trimmed)
        return try? Data(contentsOf: container.appendingPathComponent(name, isDirectory: false))
    }

    static func persistedPointerData(in bundle: Bundle = .main) -> Data? {
        guard let url = pointerURL(in: bundle) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Нужна ли перепубликация.
    ///
    /// `false` означает «в контейнере уже лежат те же байты и тот же указатель
    /// активного сервера»: писать файл заново и дёргать `reloadTimelines` в этом
    /// случае — расход бюджета WidgetKit без изменения данных. Бюджет общий на
    /// приложение, поэтому лишние перезагрузки отнимают его у настоящих обновлений.
    static func requiresPublish(_ snapshot: LauncherSnapshot, serverKey: String) -> Bool {
        guard let data = try? JSONEncoder().encode(snapshot),
              persistedLayoutData(serverKey: serverKey) == data,
              let pointer = try? JSONEncoder().encode(ActivePointer(serverKey: serverKey)),
              persistedPointerData() == pointer
        else { return true }
        return false
    }

    // MARK: - Server context

    /// Совпадает ли серверный контекст ссылки с текущим.
    ///
    /// Ссылка без сервера разрешена всегда: так работают раскладки, записанные
    /// сборкой до появления этого поля, и односерверная установка. Ссылка с
    /// сервером требует подтверждения — при неизвестном активном сервере (`nil`)
    /// контекст не подтверждён, и открывать объект нельзя: у чатов и ботов id не
    /// глобальны, поэтому тот же id на другом сервере — другой объект.
    static func serverMatches(target: String?, active: String?) -> Bool {
        let wanted = target?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !wanted.isEmpty else { return true }
        guard let active = active?.trimmingCharacters(in: .whitespacesAndNewlines), !active.isEmpty else {
            return false
        }
        return wanted == active
    }

    // MARK: - Read receipt (диагностика со стороны расширения)

    /// Чем расширение ответило на чтение раскладки.
    ///
    /// Расширение не имеет доступа к `HermexLogger` (он живёт в приложении), поэтому
    /// единственный канал — общий контейнер. Без этой квитанции «виджет пустой»
    /// неотличимо от «снапшот не записался», и оба случая выглядят одинаково:
    /// пустая сетка на рабочем столе.
    struct WidgetReadReceipt: Codable, Equatable, Sendable {
        var at: Date
        var slots: Int
        var group: String
        var family: String
    }

    static let readReceiptFileName = "launcher-widget-read.json"

    /// Пишет квитанцию всем доступным контейнерам: расширение может видеть не тот,
    /// в который пишет приложение, и наоборот.
    static func recordWidgetRead(slots: Int, family: String, in bundle: Bundle = .main) {
        let receipt = WidgetReadReceipt(
            at: Date(), slots: slots,
            group: resolvedGroupIdentifier(in: bundle) ?? "none",
            family: family
        )
        guard let data = try? JSONEncoder().encode(receipt) else { return }
        for container in containerURLs(in: bundle) {
            let url = container.appendingPathComponent(readReceiptFileName, isDirectory: false)
            _ = try? data.write(to: url, options: .atomic)
        }
    }

    /// Читает и удаляет квитанцию: одно событие — одна запись в логе, а не одна на
    /// каждый запуск.
    static func consumeWidgetReadReceipt(in bundle: Bundle = .main) -> WidgetReadReceipt? {
        for container in containerURLs(in: bundle) {
            let url = container.appendingPathComponent(readReceiptFileName, isDirectory: false)
            if let data = try? Data(contentsOf: url),
               let receipt = try? JSONDecoder().decode(WidgetReadReceipt.self, from: data) {
                try? FileManager.default.removeItem(at: url)
                return receipt
            }
        }
        return nil
    }

    /// Layout without a server context (tests, previews).
    @discardableResult
    func write() -> Bool { write(serverKey: nil) }

    /// Writes this layout for `serverKey` and marks that server as the active one,
    /// so the widget always draws the workspace the owner last arranged.
    ///
    /// Writes to EVERY granted group: the extension may have been signed with a
    /// different profile, so a single group is not guaranteed to be the one it
    /// reads. Success means at least one copy landed.
    @discardableResult
    func write(serverKey: String?, in bundle: Bundle = .main) -> Bool {
        guard let data = try? JSONEncoder().encode(self), data.count <= Self.byteLimit else {
            return false
        }
        let containers = Self.containerURLs(in: bundle)
        guard !containers.isEmpty else { return false }

        guard let key = serverKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            var wroteAny = false
            for container in containers {
                let legacy = container.appendingPathComponent(Self.fileName, isDirectory: false)
                if (try? data.write(to: legacy, options: .atomic)) != nil { wroteAny = true }
            }
            return wroteAny
        }

        guard let pointerData = try? JSONEncoder().encode(ActivePointer(serverKey: key)) else {
            return false
        }
        var wroteAny = false
        for container in containers {
            let url = container.appendingPathComponent(Self.layoutFileName(for: key), isDirectory: false)
            let pointerURL = container.appendingPathComponent(Self.activePointerFileName, isDirectory: false)
            if (try? data.write(to: url, options: .atomic)) != nil,
               (try? pointerData.write(to: pointerURL, options: .atomic)) != nil {
                wroteAny = true
            }
        }
        return wroteAny
    }
}

// MARK: - Bot avatars for launcher tiles

/// Имя PNG-аватара для плитки-бота.
///
/// Сам файл рендерит приложение, и имя кодирует серверный ключ (SHA-256 от URL
/// сервера), соединение и ревизию внешнего вида. Расширение ничего из этого не
/// вычислит — у него нет ни ключа, ни профиля, — поэтому карта «профиль → имя
/// файла» публикуется в общий контейнер рядом с раскладкой.
///
/// Ключ карты — `Slot.server`, то есть абсолютный URL: ровно то, что плитка
/// несёт в ссылке. Так аватар не может приехать с другого сервера.
struct LauncherAvatarIndex: Codable, Equatable, Sendable {
    static let fileName = "launcher-avatars.json"
    /// 200 профилей по короткому имени укладываются с большим запасом.
    static let byteLimit = 64 * 1024

    var byServer: [String: [String: String]] = [:]

    init(byServer: [String: [String: String]] = [:]) {
        self.byServer = byServer
    }

    func avatarName(server: String?, profile: String) -> String? {
        let key = server?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty, !profile.isEmpty else { return nil }
        return byServer[key]?[profile]
    }

    static func read(in bundle: Bundle = .main) -> LauncherAvatarIndex {
        for container in LauncherSnapshot.containerURLs(in: bundle) {
            let url = container.appendingPathComponent(fileName, isDirectory: false)
            if let data = try? Data(contentsOf: url),
               data.count <= byteLimit,
               let decoded = try? JSONDecoder().decode(LauncherAvatarIndex.self, from: data) {
                return decoded
            }
        }
        return LauncherAvatarIndex()
    }

    @discardableResult
    func write(in bundle: Bundle = .main) -> Bool {
        guard let data = try? JSONEncoder().encode(self), data.count <= Self.byteLimit else { return false }
        var wroteAny = false
        for container in LauncherSnapshot.containerURLs(in: bundle) {
            let url = container.appendingPathComponent(Self.fileName, isDirectory: false)
            if (try? data.write(to: url, options: .atomic)) != nil { wroteAny = true }
        }
        return wroteAny
    }

    /// Список профилей одного сервера заменяется целиком, остальные серверы не
    /// трогаются: их карты приходят от своих соединений.
    static func publish(server: String, avatars: [String: String], in bundle: Bundle = .main) {
        let key = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        var index = read(in: bundle)
        if index.byServer[key] == avatars { return }
        index.byServer[key] = avatars
        index.write(in: bundle)
    }

    /// Первый контейнер, где этот PNG реально лежит, или nil — аватара нет.
    ///
    /// Путь повторяет `BotWidgetSnapshotFile` (`Widgets/BotAvatars`): файлы
    /// общие для обоих виджетов, второй каталог не заводится.
    static func fileURL(_ name: String, dark: Bool, in bundle: Bundle = .main) -> URL? {
        let file = "\(name)-\(dark ? "dark" : "light").png"
        for container in LauncherSnapshot.containerURLs(in: bundle) {
            let url = container
                .appendingPathComponent("Widgets", isDirectory: true)
                .appendingPathComponent("BotAvatars", isDirectory: true)
                .appendingPathComponent(file, isDirectory: false)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }
}

// MARK: - Catalogue for the system picker

/// Объекты, которые можно положить в плитку, в том виде, в каком их видит
/// системный выбор («Edit Widget»).
///
/// Приложение пишет каталог в App Group, расширение читает его в `EntityQuery`.
/// Без каталога системный список был бы пустым: расширение не умеет ходить на
/// сервер и не знает ни одного бота или чата.
struct LauncherCatalog: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable, Identifiable {
        /// `bot:<id>`, `chat:<id>` — тот же вид, что у `LauncherSnapshot.Slot.id`.
        var id: String
        var title: String
        /// Владелец объекта — `ServerAccount.id` (нормализованный абсолютный URL).
        ///
        /// Без него системный выбор («Изменить виджет») возвращал только вид и id,
        /// плитка теряла сервер, и на двухсерверной установке тап открывал объект
        /// с тем же id на активном сервере — то есть чужой чат.
        var server: String?

        var kind: String { String(id.split(separator: ":", maxSplits: 1).first ?? "") }

        /// Идентичность объекта в системном списке: вид + id + сервер.
        ///
        /// `AppEntity.id` обязан различать одинаковые объекты разных серверов,
        /// иначе в списке остаётся одна запись на два сервера и выбор всегда
        /// указывает не туда. Разделитель `|` не встречается ни в id, ни в URL.
        var identity: String {
            guard let server, !server.isEmpty else { return id }
            return "\(id)|\(server)"
        }

        /// Обратный разбор `identity` — нужен запросу сущностей и раскладке.
        init(identity: String, title: String) {
            let parts = identity.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            self.id = String(parts[0])
            self.title = title
            self.server = parts.count > 1 && !parts[1].isEmpty ? String(parts[1]) : nil
        }

        init(id: String, title: String, server: String? = nil) {
            self.id = id
            self.title = title
            self.server = server
        }
    }

    static let fileName = "launcher-catalog.json"
    /// Каталог — подсказка, а не состояние: 400 записей по короткому имени
    /// укладываются в этот предел с запасом.
    static let byteLimit = 64 * 1024

    var entries: [Entry]

    static func fileURL(in bundle: Bundle = .main) -> URL? {
        LauncherSnapshot.containerURL(in: bundle)?.appendingPathComponent(fileName, isDirectory: false)
    }

    static func read(in bundle: Bundle = .main) -> LauncherCatalog {
        for container in LauncherSnapshot.containerURLs(in: bundle) {
            let url = container.appendingPathComponent(fileName, isDirectory: false)
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode(LauncherCatalog.self, from: data) {
                return decoded
            }
        }
        return LauncherCatalog(entries: [])
    }

    /// Merge, not replace: different screens know different subsets (the session list
    /// knows chats, the add sheet knows bots and groups), and the last writer must not
    /// erase what the other just published. Existing order is kept, new ids are
    /// appended, and the byte limit still guards the file size.
    static func publish(_ entries: [Entry], in bundle: Bundle = .main) {
        guard !entries.isEmpty else { return }
        var merged = read(in: bundle).entries
        var seen = Set(merged.map(\.id))
        for entry in entries where !seen.contains(entry.id) {
            seen.insert(entry.id)
            merged.append(entry)
        }
        LauncherCatalog(entries: merged).write(in: bundle)
    }


    @discardableResult
    func write(in bundle: Bundle = .main) -> Bool {
        guard let data = try? JSONEncoder().encode(self), data.count <= Self.byteLimit else {
            return false
        }
        var wroteAny = false
        for container in LauncherSnapshot.containerURLs(in: bundle) {
            let url = container.appendingPathComponent(Self.fileName, isDirectory: false)
            if (try? data.write(to: url, options: .atomic)) != nil { wroteAny = true }
        }
        return wroteAny
    }
}

extension LauncherSnapshot.Slot {
    /// Плитка из выбранного в системном списке объекта.
    ///
    /// Сервер обязателен: он едет дальше в ссылку тапа, и без него плитка
    /// открывала объект с тем же id на активном сервере.
    init(catalogEntry entry: LauncherCatalog.Entry) {
        let kind = entry.kind
        let image: String
        let section: String
        switch kind {
        case "bot": image = "cpu"; section = "bots"
        case "group": image = "person.3"; section = "groups"
        default: image = "bubble.left.and.bubble.right"; section = "chats"
        }
        self.init(id: entry.id, title: entry.title, systemImage: image, section: section,
                  tint: nil, server: entry.server)
    }
}

#if canImport(AppIntents)
import AppIntents

/// Объект в системном выборе виджета.
struct LauncherSlotEntity: AppEntity, Hashable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Launcher tile"
    static let defaultQuery = LauncherSlotQuery()

    /// Идентичность объекта: вид + id + сервер (`LauncherCatalog.Entry.identity`).
    ///
    /// Именно она приходит из системного выбора обратно, поэтому сервер обязан
    /// ехать внутри неё — иначе плитка, добавленная через «Изменить виджет»,
    /// теряла владельца и открывала чужой объект с тем же id.
    var id: String
    var title: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)")
    }
}

struct LauncherSlotQuery: EntityQuery {
    /// Всё, что можно открыть: каталог приложения плюс уже занятые плитки.
    ///
    /// Второе — страховка. Каталог пишется только после того, как владелец
    /// открыл экран добавления; если этого ещё не было, системный список был бы
    /// пустым и после «загрузки» просто исчезал. Занятые плитки известны всегда.
    private func allEntries() -> [LauncherCatalog.Entry] {
        var result = LauncherCatalog.read().entries
        var seen = Set(result.map(\.identity))
        for slot in LauncherSnapshot.read().slots.compactMap({ $0 }) {
            let entry = LauncherCatalog.Entry(id: slot.id, title: slot.title, server: slot.server)
            guard !seen.contains(entry.identity) else { continue }
            seen.insert(entry.identity)
            result.append(entry)
        }
        return result
    }

    func entities(for identifiers: [String]) async throws -> [LauncherSlotEntity] {
        let known = Dictionary(allEntries().map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        return identifiers.compactMap { id in
            if let entry = known[id] {
                return LauncherSlotEntity(id: entry.identity, title: entry.title)
            }
            // Позиции из резервного списка: выбор не должен «исчезать» после
            // сохранения только потому, что каталог недоступен.
            if id.hasPrefix("slot:"), let index = Int(id.dropFirst("slot:".count)) {
                return LauncherSlotEntity(id: id, title: "Tile \(index + 1)")
            }
            return nil
        }
    }

    func suggestedEntities() async throws -> IntentItemCollection<LauncherSlotEntity> {
        let entries = allEntries()
        // Три секции вместо одного длинного списка: так выбор читается сразу.
        let titles = ["bot": "Bots", "group": "Groups", "chat": "Chats"]
        let sections: [IntentItemSection<LauncherSlotEntity>] = ["bot", "group", "chat"].compactMap { (kind: String) -> IntentItemSection<LauncherSlotEntity>? in
            let items = entries
                .filter { $0.kind == kind }
                .map { IntentItem(LauncherSlotEntity(id: $0.identity, title: $0.title)) }
            guard !items.isEmpty else { return nil }
            let title = LocalizedStringResource(stringLiteral: titles[kind] ?? kind)
            return IntentItemSection(title, items: items)
        }
        if !sections.isEmpty { return IntentItemCollection(sections: sections) }
        // Ни каталога, ни занятых плиток — значит расширение не видит общий
        // контейнер (sideload подписывает расширение своим профилем, и группа
        // может быть выдана приложению, но не ему). Показываем позиции: у
        // раскладки всегда есть слоты, и выбор не должен зависеть от файла.
        // Пустое меню — худший исход из возможных: оно выглядит как поломка
        // виджета, хотя ломается только чтение.
        let slots = (0..<LauncherSnapshot.slotCount).map { index in
            IntentItem(LauncherSlotEntity(id: "slot:\(index)", title: "Tile \(index + 1)"))
        }
        return IntentItemCollection(sections: [IntentItemSection(items: slots)])
    }

    func defaultResult() async -> LauncherSlotEntity? { nil }
}
#endif
