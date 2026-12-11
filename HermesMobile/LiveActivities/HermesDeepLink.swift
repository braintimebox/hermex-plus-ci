import Foundation

extension Notification.Name {
    /// Смена раздела по ссылке из виджета. Отправляется из `ContentView` при
    /// получении `…://section?tab=…`, слушается списком сессий — он владеет
    /// выбранной вкладкой. Уведомление вместо прямого вызова: у виджета нет
    /// доступа к состоянию навигации, а протаскивать биндинг через весь дерево
    /// ради одной ссылки — лишняя связность.
    static let hermesOpenSection = Notification.Name("hermes.openSection")
}

enum HermesDeepLink {
    static var scheme: String {
        Bundle.main.object(forInfoDictionaryKey: "HermesURLScheme") as? String
            ?? "hermes-agent"
    }

    static let sessionHost = "session"

    /// Host for the one bot route (#554): `hermes-agent://bot?server=…&connection=…&profile=…`.
    /// The builder, parser and typed `BotDestination` live in `Features/Bots/BotDeepLink.swift`,
    /// which is main-app only; this file is shared with the Live Activity widget.
    static let botHost = "bot"

    /// Host for the parameter-less "open the New Chat composer" deep link used by the
    /// New Chat App Intent (issue #337). Mirrors the share extension's host-based routing
    /// so the intent can reuse `ContentView.handleOpenURL` rather than inventing a new path.
    static let newChatHost = "new-chat"

    /// `hermes-agent://new-chat` (scheme follows the active build, e.g. `-branch`).
    static var newChatURL: URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = newChatHost
        return components.url
    }

    static func isNewChatURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme
            && url.host?.lowercased() == newChatHost
    }

    /// Host for "open the New Chat composer *and* auto-start voice dictation", used by the
    /// "New Chat with Voice" App Intent (issue #338). A distinct host from `newChatHost`
    /// so the two intents never alias each other — `isNewChatURL` and `isNewChatVoiceURL`
    /// are mutually exclusive.
    static let newChatVoiceHost = "new-chat-voice"

    /// `hermes-agent://new-chat-voice` (scheme follows the active build, e.g. `-branch`).
    static var newChatVoiceURL: URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = newChatVoiceHost
        return components.url
    }

    static func isNewChatVoiceURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme
            && url.host?.lowercased() == newChatVoiceHost
    }

    /// Host for "open the New Chat composer pinned to a specific profile", used by the
    /// "New Chat in <Profile>" App Intent (issue #339). A distinct host from the other
    /// new-chat hosts so the three intents never alias; the profile name rides as a query
    /// item (like `sessionURL`'s `id`) rather than in the host, so it can carry spaces and
    /// non-ASCII safely via percent-encoding.
    static let newChatInProfileHost = "new-chat-profile"

    /// Query-item name carrying the profile's server name.
    static let profileQueryItem = "profile"

    /// Query-item name carrying the server base URL (upstream parity: the Home
    /// Screen widget and `sessionURL` both ride the server as `?server=`).
    static let serverQueryItem = "server"

    /// `hermes-agent://new-chat-profile?profile=<name>` (scheme follows the active build).
    /// Returns nil for a blank profile name so callers can pass it straight through.
    static func newChatInProfileURL(profileName: String) -> URL? {
        let trimmed = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var components = URLComponents()
        components.scheme = scheme
        components.host = newChatInProfileHost
        components.queryItems = [URLQueryItem(name: profileQueryItem, value: trimmed)]
        return components.url
    }

    static func isNewChatInProfileURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme
            && url.host?.lowercased() == newChatInProfileHost
    }

    /// Extracts the profile name from a "New Chat in <Profile>" URL, or nil when the URL is a
    /// different kind or carries no (non-blank) profile.
    static func profileName(fromNewChatInProfile url: URL) -> String? {
        guard isNewChatInProfileURL(url) else { return nil }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard let raw = components?.queryItems?.first(where: { $0.name == profileQueryItem })?.value
        else {
            return nil
        }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Host for switching a section rather than opening an object:
    /// `hermes-agent://section?tab=bots`. Used by the Home Screen launcher widget,
    /// which must stay credential-free — it carries a section name, nothing else.
    static let sectionHost = "section"
    static let sectionQueryItem = "tab"

    /// Разделы, к которым можно перейти ссылкой. Список закрытый: виджет не
    /// изобретает маршруты, а называет те, что приложение умеет открыть.
    static let sectionNames = ["chats", "groups", "bots", "kanban", "settings"]

    static func sectionURL(tab: String) -> URL? {
        guard sectionNames.contains(tab) else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = sectionHost
        components.queryItems = [URLQueryItem(name: sectionQueryItem, value: tab)]
        return components.url
    }

    static func sectionName(from url: URL) -> String? {
        guard url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == sectionHost
        else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard let raw = components?.queryItems?.first(where: { $0.name == sectionQueryItem })?.value
        else { return nil }
        let name = raw.lowercased()
        return sectionNames.contains(name) ? name : nil
    }

    // MARK: - Launcher tile

    /// `hermes-agent://launcher-open?kind=bot&id=<profile>` — открывает объект,
    /// на который указывает плитка. Виджет не носит токенов: он называет только
    /// то, что уже лежит в раскладке.
    static let launcherOpenHost = "launcher-open"
    static let launcherKindQueryItem = "kind"
    static let launcherIDQueryItem = "id"
    /// Kinds a tile can point at — `LauncherObjectKind`'s raw values.
    static let launcherKinds = ["bot", "group", "chat"]


    struct LauncherOpenTarget: Equatable, Sendable {
        let kind: String
        let objectID: String
        /// Server the object belongs to, when the layout recorded one. A tap must not
        /// resolve the same id on a different workspace.
        var server: String?

        init(kind: String, objectID: String, server: String? = nil) {
            self.kind = kind
            self.objectID = objectID
            self.server = server
        }
    }

    static func launcherOpenURL(kind: String, objectID: String, server: String? = nil) -> URL? {
        let kind = kind.lowercased()
        guard launcherKinds.contains(kind),
              !objectID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = launcherOpenHost
        var items = [
            URLQueryItem(name: launcherKindQueryItem, value: kind),
            URLQueryItem(name: launcherIDQueryItem, value: objectID)
        ]
        // Пустой сервер не пишем: ссылка без него остаётся валидной (односерверная
        // установка и раскладка от старой сборки), а разбор не плодит пустых значений.
        if let server = server?.trimmingCharacters(in: .whitespacesAndNewlines), !server.isEmpty {
            items.append(URLQueryItem(name: serverQueryItem, value: server))
        }
        components.queryItems = items
        return components.url
    }

    static func launcherOpenTarget(from url: URL) -> LauncherOpenTarget? {
        guard url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == launcherOpenHost
        else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let kind = items.first(where: { $0.name == launcherKindQueryItem })?.value?.lowercased(),
              launcherKinds.contains(kind),
              let id = items.first(where: { $0.name == launcherIDQueryItem })?.value,
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let server = items.first(where: { $0.name == serverQueryItem })?.value
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        return LauncherOpenTarget(kind: kind, objectID: id, server: server)
    }

    // MARK: - Пустая плитка: открыть выбор именно этой точки

    /// Панель 4.4.30 открывала лист выбора по «+». Виджет обязан вести туда же:
    /// иначе плюс — картинка, а настройка спрятана за три экрана.
    static let launcherEditHost = "launcher-edit"

    static func launcherEditURL(slot: Int) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = launcherEditHost
        components.queryItems = [URLQueryItem(name: "slot", value: String(slot))]
        return components.url
    }

    static func launcherEditSlot(from url: URL) -> Int? {
        guard url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == launcherEditHost
        else { return nil }
        let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "slot" })?.value
        guard let slot = raw.flatMap(Int.init), slot >= 0 else { return nil }
        return slot
    }

    /// Server-owned webui destination, shared by notification and Live Activity taps.
    /// The main app's WebuiPushDestination parses it and owns sign-in/server routing.
    static func webuiSessionURL(server: URL, sessionID: String) -> URL? {
        var components = URLComponents()
        components.scheme = HermesDeepLink.scheme
        components.host = "webui-push"
        components.queryItems = [
            URLQueryItem(name: "server", value: server.absoluteString),
            URLQueryItem(name: "id", value: sessionID)
        ]
        return components.url
    }

    static func sessionURL(sessionID: String) -> URL? {
        guard !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        var components = URLComponents()
        components.scheme = scheme
        components.host = sessionHost
        components.queryItems = [
            URLQueryItem(name: "id", value: sessionID)
        ]
        return components.url
    }

    static func sessionID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == sessionHost
        else {
            return nil
        }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if let id = components?.queryItems?.first(where: { item in
            item.name == "id" || item.name == "session_id"
        })?.value {
            return normalizedSessionID(id)
        }

        let pathID = url.pathComponents
            .filter { $0 != "/" }
            .first
        return normalizedSessionID(pathID)
    }

    private static func normalizedSessionID(_ rawValue: String?) -> String? {
        let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Shared by the Lock Screen and Dynamic Island, and exercised by main-app tests.
enum AgentRunTapTarget {
    static func url(attributes: AgentRunActivityAttributes, sessionID: String, activityID: String) -> URL? {
        let destination: URL?
        if let bot = attributes.bot {
            destination = bot.destinationURL
        } else if let server = attributes.server {
            destination = HermesDeepLink.webuiSessionURL(server: server, sessionID: sessionID)
        } else {
            // Activities persisted before server ownership was recorded keep their old route.
            destination = HermesDeepLink.sessionURL(sessionID: sessionID)
        }
        guard let destination,
              var components = URLComponents(url: destination, resolvingAgainstBaseURL: false) else { return nil }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "activity" }
        items.append(URLQueryItem(name: "activity", value: activityID))
        components.queryItems = items
        return components.url
    }

    static func activityID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == HermesDeepLink.scheme,
              [HermesDeepLink.sessionHost, HermesDeepLink.botHost, "webui-push"].contains(url.host?.lowercased() ?? "")
        else { return nil }
        let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "activity" })?.value
        return id?.isEmpty == false ? id : nil
    }

    /// The deep link a webui completion push opens: the host marks the route and
    /// both the server and the session travel as query items, so a signed-out app
    /// can switch servers instead of silently dropping the tap.
    ///
    /// Not in 1.9.0 — this fork's push layer links here, so it is kept when the
    /// rest of the file is taken from upstream.
    static func webuiSessionURL(server: URL, sessionID: String) -> URL? {
        var components = URLComponents()
        components.scheme = HermesDeepLink.scheme
        components.host = "webui-push"
        components.queryItems = [
            URLQueryItem(name: "server", value: server.absoluteString),
            URLQueryItem(name: "id", value: sessionID)
        ]
        return components.url
    }

}

extension Notification.Name {
    /// Тап по плитке виджета: несёт `kind` и `id`, чтобы приложение открыло объект,
    /// а не раздел. Отправляется из `ContentView`, слушается списком сессий.
    static let hermesOpenLauncherTarget = Notification.Name("hermes.openLauncherTarget")
}

/// Ссылка из виджета приходит раньше, чем экран, владеющий навигацией, успевает
/// подписаться на уведомление — и, что важнее, раньше, чем этот экран вообще
/// существует в своей окончательной форме. `NotificationCenter` не буферизует,
/// а буфер в памяти терялся вместе с заменённым экземпляром вида.
/// Поэтому запрос лежит в `UserDefaults` до момента, когда навигация его реально
/// применила: переживает и холодный старт, и пересоздание экрана.
@MainActor
final class DeepLinkInbox {
    static let shared = DeepLinkInbox()

    private let defaults: UserDefaults
    private let sectionKey = "deeplink.pending.section"
    private let targetKindKey = "deeplink.pending.kind"
    private let targetIDKey = "deeplink.pending.id"
    /// Сервер цели. Без него буфер терял контекст, и на холодном старте плитка
    /// открывала объект с тем же id на активном сервере — чужой объект.
    private let targetServerKey = "deeplink.pending.server"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func putSection(_ name: String) {
        defaults.set(name, forKey: sectionKey)
        NotificationCenter.default.post(
            name: .hermesOpenSection, object: nil, userInfo: ["tab": name]
        )
    }

    func putTarget(_ target: HermesDeepLink.LauncherOpenTarget) {
        defaults.set(target.kind, forKey: targetKindKey)
        defaults.set(target.objectID, forKey: targetIDKey)
        if let server = target.server?.trimmingCharacters(in: .whitespacesAndNewlines), !server.isEmpty {
            defaults.set(server, forKey: targetServerKey)
        } else {
            // Старая ссылка без сервера не должна наследовать сервер предыдущей цели.
            defaults.removeObject(forKey: targetServerKey)
        }
        NotificationCenter.default.post(
            name: .hermesOpenLauncherTarget,
            object: nil,
            userInfo: ["kind": target.kind, "id": target.objectID]
        )
    }

    /// Читает запрос, не снимая его: снять можно только после того, как навигация
    /// применила его в живом экране.
    func peekSection() -> String? {
        defaults.string(forKey: sectionKey)
    }

    func clearSection() {
        defaults.removeObject(forKey: sectionKey)
    }

    func peekTarget() -> HermesDeepLink.LauncherOpenTarget? {
        guard let kind = defaults.string(forKey: targetKindKey),
              let id = defaults.string(forKey: targetIDKey)
        else { return nil }
        return HermesDeepLink.LauncherOpenTarget(
            kind: kind,
            objectID: id,
            server: defaults.string(forKey: targetServerKey)
        )
    }

    func clearTarget() {
        defaults.removeObject(forKey: targetKindKey)
        defaults.removeObject(forKey: targetIDKey)
        defaults.removeObject(forKey: targetServerKey)
    }
}
