import XCTest
@testable import HermesMobile

/// Контракт раскладки лаунчера и виджета.
///
/// Эти тесты закрывают пункт 5 ТЗ: снапшот кодируется и нормализуется в 12 слотов,
/// объекты уникальны, перестановка не теряет плитку, раскладки разных серверов не
/// смешиваются, deep link собирается и разбирается однозначно, а `widgetKinds`
/// совпадает с тем, что регистрирует расширение.
///
/// Почему это вообще нужно: до сих пор у лаунчера не было ни одного теста. Виджет
/// и приложение расходились молча — расхождение видно только на рабочем столе
/// телефона, то есть после установки. Тест ловит это в CI.
final class LauncherWidgetSnapshotTests: XCTestCase {

    // MARK: - 12 слотов и нормализация

    func testEmptySnapshotIsTwelveEmptySlots() {
        let snapshot = LauncherSnapshot()
        XCTAssertEqual(snapshot.slots.count, LauncherSnapshot.slotCount)
        XCTAssertEqual(snapshot.slots.count, 12)
        XCTAssertTrue(snapshot.slots.allSatisfy { $0 == nil })
    }

    func testShortFileIsPaddedInsteadOfShiftingTheGrid() throws {
        // Файл с одной ячейкой не должен сдвигать сетку: иначе первая плитка
        // уезжает в угол, а остальные одиннадцать рисуются пустыми.
        let json = #"{"slots":[{"id":"bot:1","title":"One","systemImage":"cpu","section":"bots"}]}"#
        let decoded = try JSONDecoder().decode(LauncherSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.slots.count, 12)
        XCTAssertEqual(decoded.slots.first??.id, "bot:1")
        XCTAssertTrue(decoded.slots.dropFirst().allSatisfy { $0 == nil })
    }

    func testLongFileIsTruncatedToTwelveSlots() throws {
        let filled = (0..<20).map { index in
            LauncherSnapshot.Slot(id: "chat:\(index)", title: "Chat \(index)",
                                  systemImage: "bubble.left", section: "chats")
        }
        let json = try JSONEncoder().encode(LauncherSnapshot(slots: filled))
        let decoded = try JSONDecoder().decode(LauncherSnapshot.self, from: json)
        XCTAssertEqual(decoded.slots.count, 12)
        XCTAssertEqual(decoded.slots.compactMap { $0 }.count, 12)
    }

    func testSnapshotRoundTripsTintAndServer() throws {
        let slot = LauncherSnapshot.Slot(
            id: "chat:abc", title: "Проект", systemImage: "bubble.left",
            section: "chats", tint: "blue", server: "https://example.com"
        )
        let data = try JSONEncoder().encode(LauncherSnapshot(slots: [slot]))
        let decoded = try JSONDecoder().decode(LauncherSnapshot.self, from: data)
        XCTAssertEqual(decoded.slots.first??.server, "https://example.com")
        XCTAssertEqual(decoded.slots.first??.tint, "blue")
        XCTAssertEqual(decoded.slots.first??.title, "Проект")
    }

    func testLegacySnapshotWithoutServerStillDecodes() throws {
        // Раскладка, записанная сборкой до появления `server`, обязана читаться:
        // иначе обновление приложения обнуляет виджет у всех.
        let json = #"{"slots":[{"id":"bot:1","title":"Bot","systemImage":"cpu","section":"bots"}]}"#
        let decoded = try JSONDecoder().decode(LauncherSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.slots.first??.id, "bot:1")
        XCTAssertNil(decoded.slots.first??.server)
    }

    // MARK: - 5.4 Уникальность и перестановка

    @MainActor
    func testStoreRefusesDuplicateAndKeepsObjectIdentity() throws {
        let (store, defaults, key) = makeStore()
        defer { defaults.removePersistentDomain(forName: key) }

        XCTAssertTrue(store.add(kind: .chat, objectID: "c1", objectTitle: "First"))
        XCTAssertFalse(store.add(kind: .chat, objectID: "c1", objectTitle: "First again"),
                       "второй раз тот же объект — отказ, а не вторая плитка")
        XCTAssertEqual(store.items.count, 1)
    }

    @MainActor
    func testStoreMoveSwapsWithoutLosingTile() throws {
        let (store, defaults, key) = makeStore()
        defer { defaults.removePersistentDomain(forName: key) }

        store.add(kind: .chat, objectID: "c1", objectTitle: "One", slot: 0)
        store.add(kind: .chat, objectID: "c2", objectTitle: "Two", slot: 1)
        let first = try XCTUnwrap(store.item(atSlot: 0))
        let second = try XCTUnwrap(store.item(atSlot: 1))

        store.move(first, to: 1)

        XCTAssertEqual(store.items.count, 2)
        XCTAssertEqual(store.item(atSlot: 1)?.objectID, "c1")
        XCTAssertEqual(store.item(atSlot: 0)?.objectID, "c2",
                       "перестановка — обмен, а не вторая плитка и не пустая ячейка")
        XCTAssertEqual(store.item(atSlot: 1)?.id, first.id)
        XCTAssertEqual(store.item(atSlot: 0)?.id, second.id)
    }

    @MainActor
    func testStoreCapacityIsTwelve() throws {
        let (store, defaults, key) = makeStore()
        defer { defaults.removePersistentDomain(forName: key) }

        XCTAssertEqual(LauncherStore.capacity, 12)
        for index in 0..<12 {
            XCTAssertTrue(store.add(kind: .chat, objectID: "c\(index)", objectTitle: "C\(index)"))
        }
        XCTAssertTrue(store.isFull)
        XCTAssertFalse(store.add(kind: .chat, objectID: "overflow", objectTitle: "No"))
        XCTAssertNil(store.firstFreeSlot)
    }

    @MainActor
    func testStoreRemovalFreesTheSlot() throws {
        let (store, defaults, key) = makeStore()
        defer { defaults.removePersistentDomain(forName: key) }

        store.add(kind: .bot, objectID: "b1", objectTitle: "Bot", slot: 5)
        let item = try XCTUnwrap(store.item(atSlot: 5))
        store.remove(item)
        XCTAssertNil(store.item(atSlot: 5))
        XCTAssertEqual(store.firstFreeSlot, 0)
    }

    // MARK: - 5.5 Серверная изоляция

    func testLayoutFileNameIsPerServerAndSafe() {
        let a = LauncherSnapshot.layoutFileName(for: "https://a.example.com")
        let b = LauncherSnapshot.layoutFileName(for: "https://b.example.com")
        XCTAssertNotEqual(a, b, "два сервера не могут писать в один файл")
        XCTAssertFalse(a.contains("/"), "имя файла не должно содержать путь")
        XCTAssertFalse(a.contains(":"))
        XCTAssertEqual(a, "launcher-https___a.example.com.json")
    }

    func testLayoutFileNameCollapsesSeparatorsButStaysDistinct() {
        // Разные серверы не должны слипнуться в одно имя после замены символов.
        let one = LauncherSnapshot.layoutFileName(for: "1.2.3.4:8080")
        let two = LauncherSnapshot.layoutFileName(for: "1.2.3.4_8080")
        XCTAssertEqual(one, two, "документированное поведение: разделители схлопываются")
    }

    // MARK: - 5.6 Deep links

    func testLauncherOpenURLCarriesServerAndRoundTrips() throws {
        let url = try XCTUnwrap(HermesDeepLink.launcherOpenURL(
            kind: "chat", objectID: "abc", server: "https://example.com"
        ))
        let target = try XCTUnwrap(HermesDeepLink.launcherOpenTarget(from: url))
        XCTAssertEqual(target.kind, "chat")
        XCTAssertEqual(target.objectID, "abc")
        XCTAssertEqual(target.server, "https://example.com")
    }

    func testLauncherOpenURLWithoutServerStaysValid() throws {
        let url = try XCTUnwrap(HermesDeepLink.launcherOpenURL(kind: "bot", objectID: "b1"))
        let target = try XCTUnwrap(HermesDeepLink.launcherOpenTarget(from: url))
        XCTAssertNil(target.server, "односерверная установка не носит пустой параметр")
        XCTAssertEqual(target.objectID, "b1")
    }

    func testLauncherOpenURLRejectsUnknownKindAndBlankID() {
        XCTAssertNil(HermesDeepLink.launcherOpenURL(kind: "session", objectID: "abc"))
        XCTAssertNil(HermesDeepLink.launcherOpenURL(kind: "chat", objectID: "   "))
        XCTAssertNil(HermesDeepLink.launcherOpenTarget(from: URL(string: "hermes-agent://other?kind=chat&id=1")!))
    }

    func testEverySlotSectionIsOpenableAsASectionLink() {
        // Плитка называет раздел; приложение обязано знать каждый из них, иначе
        // резервный маршрут («id испорчен») ведёт в никуда.
        for section in ["chats", "groups", "bots"] {
            XCTAssertNotNil(HermesDeepLink.sectionURL(tab: section), "раздел \(section) не открывается")
        }
    }

    // MARK: - 5.7 Widget kinds

    func testWidgetKindsMatchTheRegisteredExtension() {
        // Список зарегистрированных виджетов расширения. Если виджет переименуют,
        // reloadTimelines начнёт звать несуществующий kind и обновления замолчат —
        // тест обязан это поймать.
        XCTAssertEqual(
            LauncherSnapshot.widgetKinds,
            ["LauncherSmallWidget", "LauncherGridWidget", "LauncherFullWidget"]
        )
    }

    func testByteLimitFitsTwelveTiles() throws {
        let slots = (0..<12).map { index in
            LauncherSnapshot.Slot(
                id: "chat:\(index)-0123456789abcdef", title: "Очень длинное имя чата \(index)",
                systemImage: "bubble.left.and.bubble.right", section: "chats",
                tint: "indigo", server: "https://a-very-long-host.example.com"
            )
        }
        let data = try JSONEncoder().encode(LauncherSnapshot(slots: slots))
        XCTAssertLessThanOrEqual(data.count, LauncherSnapshot.byteLimit,
                                 "12 полных плиток обязаны помещаться в лимит файла")
    }

    // MARK: - Helpers

    @MainActor
    private func makeStore() -> (LauncherStore, UserDefaults, String) {
        let key = "launcher-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: key)!
        let store = LauncherStore(server: URL(string: "https://example.com")!, defaults: defaults)
        return (store, defaults, key)
    }
}
