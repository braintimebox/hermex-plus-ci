import Foundation
import MetricKit

/// Receives the reports iOS builds for this app and forwards them into the
/// existing telemetry channel, so they reach the Linux host over the network
/// that happens to be available — Wi-Fi or cellular — without a cable, a Mac or
/// a manual export.
///
/// WHY THIS EXISTS
/// Crash, hang and jetsam (`JetsamEvent`) records live in Analytics Data, which
/// no third-party app can read: the directory is outside the sandbox and
/// `OSLogStoreStoreSystem` is `API_UNAVAILABLE(ios)` (OSLog/Store.h). MetricKit
/// is Apple's sanctioned channel for the same content about *this* process. Each
/// diagnostic carries a `CallStackTree` whose frames name their binary by UUID,
/// so a host-side symbolicator can resolve them against the build's dSYM.
///
/// DELIVERY
/// Reports arrive asynchronously — usually on a later launch, sometimes hours
/// after the incident — so nothing here runs on the launch path beyond the
/// subscription itself. Encoding and handing off happen in a detached task;
/// `HermexLogger`'s on-disk queue already provides offline buffering, bounded
/// retry and de-duplication, which is exactly what a delayed report needs.
///
/// SIZE
/// `HermexLoggerQueue` refuses a single event above 256 KB, so a report whose
/// JSON exceeds `payloadLimit` is archived in full on disk and announced with a
/// metadata-only event. Truncating a call stack in place would silently destroy
/// the frames that identify the bug, which is the one thing worth keeping.
#if HERMES_METRICKIT_V27
@available(iOS 27.0, *)
final class MetricKitBridge {
    static let shared = MetricKitBridge()

    /// Per-event ceiling: 256 KB is the queue's hard limit; the rest is headroom
    /// for the envelope HermexLogger wraps around the payload.
    private static let payloadLimit = 200 * 1024
    /// `JetsamEvent`-style reports are rare; fifty is more history than any
    /// investigation has needed and bounds the disk cost to a few megabytes.
    private static let archiveLimit = 50

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static var archiveDirectory: URL? {
        guard let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let directory = base.appendingPathComponent("metrickit", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Held for the process lifetime: dropping it cancels the async sequences and
    /// the system stops delivering reports.
    private var manager: MetricManager?
    private var consumers: [Task<Void, Never>] = []

    private init() {}

    /// Subscribes once. Safe to call more than once — the second call is a no-op,
    /// which matters because SwiftUI may rebuild the App struct.
    func start() {
        guard manager == nil else { return }
        let manager = MetricManager()
        self.manager = manager

        consumers.append(Task { [weak self] in
            for await report in manager.diagnosticReports {
                self?.forwardDiagnostic(report)
            }
        })
        consumers.append(Task { [weak self] in
            for await report in manager.metricReports {
                self?.forwardMetric(report)
            }
        })

        HermexLogger.shared.log(type: "event", message: "metrickit.subscribed")
    }

    // MARK: - Diagnostics (crash, hang, jetsam, CPU, disk, launch)

    private func forwardDiagnostic(_ report: MetricKit.DiagnosticReport) {
        let kind = Self.kind(of: report.result)
        var extras: [String: Any] = [
            "metrickit": "diagnostic",
            "kind": kind,
            "reportCount": 1,
            "osVersion": report.environment.osVersion.number,
            "osBuild": report.environment.osVersion.buildNumber,
            "deviceType": report.environment.deviceType,
            "appBuild": report.environment.applicationBuildVersion,
            "appVersion": report.environment.applicationVersion,
            "lowPowerMode": report.environment.lowPowerModeEnabled,
            "isTestFlight": report.environment.isTestFlightApp,
            "timeRangeStart": report.timeRange.start.timeIntervalSince1970,
            "timeRangeEnd": report.timeRange.end.timeIntervalSince1970,
            "signpostData": report.environment.signpostData.map {
                ["subsystem": $0.subsystem, "category": $0.category,
                 "name": $0.name,
                 "start": $0.interval.start.timeIntervalSince1970,
                 "durationMs": $0.interval.duration * 1000]
            },
        ]

        if let durationMs = Self.durationMs(of: report.result) {
            extras["diagnosticDurationMs"] = durationMs
        }

        emit(json: Self.encode(report), type: "metrickit.diagnostic",
             message: "metrickit \(kind)", extras: extras,
             archiveName: "diagnostic-\(kind)")
    }

    // MARK: - Metrics (hang time, hitch time, CPU, memory, network, disk)

    private func forwardMetric(_ report: MetricKit.MetricReport) {
        // `MetricReport.environment` is optional in the iOS 27 interface: the
        // system can hand over an aggregated report that carries no per-build
        // metadata (e.g. one spanning several application versions).
        var extras: [String: Any] = [
            "metrickit": "metric",
            "kind": "metricReport",
        ]
        if let environment = report.environment {
            extras["appBuild"] = environment.applicationBuildVersion
            extras["appVersion"] = environment.latestApplicationVersion
            extras["includesMultipleApplicationVersions"] = environment.includesMultipleApplicationVersions
            extras["hasExceededStateLimit"] = environment.hasExceededStateLimit
            extras["osVersion"] = environment.osVersion.number
            extras["deviceType"] = environment.deviceType
        } else {
            extras["environmentMissing"] = true
        }
        emit(json: Self.encode(report), type: "metrickit.metric",
             message: "metrickit metricReport", extras: extras,
             archiveName: "metric")
    }

    // MARK: - Shared delivery

    private func emit(json: String, type: String, message: String,
                      extras: [String: Any], archiveName: String) {
        var extras = extras
        let bytes = json.utf8.count
        extras["payloadBytes"] = bytes

        if bytes <= Self.payloadLimit {
            extras["payload"] = json
        } else {
            // Too large for one event: keep the whole report on disk and say so,
            // rather than shipping a truncated stack that resolves to nothing.
            extras["payloadTruncated"] = true
            extras["archivedAs"] = Self.archive(json, name: archiveName) ?? "archive-failed"
        }

        HermexLogger.shared.log(type: type, screen: "metrickit",
                                message: message, extras: extras)
    }

    /// Writes the report next to the app's other diagnostics and trims the oldest
    /// files beyond `archiveLimit`.
    private static func archive(_ json: String, name: String) -> String? {
        guard let directory = archiveDirectory else { return nil }
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let url = directory.appendingPathComponent("\(name)-\(stamp).json")
        guard (try? json.write(to: url, atomically: true, encoding: .utf8)) != nil else { return nil }

        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let ordered = files.sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lhs > rhs
        }
        for stale in ordered.dropFirst(archiveLimit) {
            try? FileManager.default.removeItem(at: stale)
        }
        return url.lastPathComponent
    }

    private static func encode<T: Encodable>(_ value: T) -> String {
        guard let data = try? encoder.encode(value),
              let text = String(data: data, encoding: .utf8)
        else { return "{}" }
        return text
    }

    private static func kind(of result: MetricKit.DiagnosticResult) -> String {
        switch result {
        case .crash: return "crash"
        case .hang: return "hang"
        case .memoryException: return "memoryException"
        case .cpuException: return "cpuException"
        case .diskWriteException: return "diskWriteException"
        case .appLaunch: return "appLaunch"
        @unknown default: return "unknown"
        }
    }

    /// The one number each diagnostic type carries, in milliseconds, so the host
    /// can chart it without parsing the whole payload.
    private static func durationMs(of result: MetricKit.DiagnosticResult) -> Double? {
        switch result {
        case .hang(let diagnostic):
            return diagnostic.hangDuration.converted(to: .milliseconds).value
        case .appLaunch(let diagnostic):
            return diagnostic.launchDuration.converted(to: .milliseconds).value
        case .cpuException(let diagnostic):
            return diagnostic.totalCPUTime.converted(to: .milliseconds).value
        case .diskWriteException(let diagnostic):
            return diagnostic.totalBytesWritten.converted(to: .megabytes).value
        case .crash, .memoryException:
            return nil
        @unknown default:
            return nil
        }
    }
}

#else

/// The iOS 27 MetricKit surface (`MetricManager`, `MetricReport`,
/// `DiagnosticReport`, `DiagnosticResult`) does not exist in the SDK the CI
/// builds with, and referring to a missing type fails to compile even behind
/// `@available`. The flag is therefore opt-in: when the toolchain carries the
/// iOS 27 SDK, define `HERMES_METRICKIT_V27` and the real bridge comes back.
@available(iOS 27.0, *)
final class MetricKitBridge {
    static let shared = MetricKitBridge()
    func start() {}
}

#endif

// MARK: - Классический MetricKit (MX, iOS 14+)

/// Рабочий канал диагностики для текущей сборки.
///
/// WHY: новая поверхность (`MetricManager` / `DiagnosticReport`) существует только
/// в SDK iOS 27, а приложение собирается под iOS 18 и ставится на iOS 18.x.
/// Прежний мост целиком жил под `#if HERMES_METRICKIT_V27`, то есть на устройстве
/// не работал: краши, ханги и jetsam не доходили до хоста, и разбирать их
/// приходилось руками через sysdiagnose в 12 ГБ.
///
/// `MXMetricManager` доступен с iOS 13, а `MXDiagnosticPayload` (crash, hang,
/// CPU, disk-write) — с iOS 14. Этого достаточно: канал оживает без iOS 27 SDK,
/// и данные приходят сами, а не приезжают архивом по просьбе.
final class LegacyMetricKitBridge: NSObject, MXMetricManagerSubscriber {
    static let shared = LegacyMetricKitBridge()

    /// Потолок одного события — тот же, что у очереди HermexLogger (256 КБ).
    private static let payloadLimit = 200 * 1024

    private var started = false

    func start() {
        guard !started else { return }
        started = true
        MXMetricManager.shared.add(self)
        HermexLogger.shared.log(type: "event", screen: "metrickit",
                                message: "metrickit.mx.subscribed")
    }

    /// Краши, ханги, исключения CPU/диска. Приходят пачками, обычно на следующем
    /// запуске: iOS собирает их сама, приложению остаётся доставить.
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let json = payload.jsonRepresentation()
            let text = String(data: json, encoding: .utf8) ?? "{}"
            // `timeStampBegin`/`timeStampEnd` — не опциональные `Date` (MX API), поэтому
            // ни `map`, ни `?.` здесь не компилируются.
            var extras: [String: Any] = [
                "timeBeginISO": ISO8601DateFormatter().string(from: payload.timeStampBegin),
                "crashCount": payload.crashDiagnostics?.count ?? 0,
                "hangCount": payload.hangDiagnostics?.count ?? 0,
                "cpuCount": payload.cpuExceptionDiagnostics?.count ?? 0,
                "diskWriteCount": payload.diskWriteExceptionDiagnostics?.count ?? 0,
                "timeBegin": payload.timeStampBegin.timeIntervalSince1970,
                "timeEnd": payload.timeStampEnd.timeIntervalSince1970,
            ]
            forward(text, extras: extras)
        }
    }

    /// Метрики: время запуска, подвисания, CPU, память, сеть, диск.
    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            let text = String(data: payload.jsonRepresentation(), encoding: .utf8) ?? "{}"
            var extras: [String: Any] = [
                "latestAppVersion": payload.latestApplicationVersion,
                "includesMultipleApplicationVersions": payload.includesMultipleApplicationVersions,
            ]
            forward(text, extras: extras, type: "metrickit.metric")
        }
    }

    private func forward(_ json: String, extras: [String: Any],
                         type: String = "metrickit.diagnostic") {
        var extras = extras
        let bytes = json.utf8.count
        extras["metrickit"] = "mx"
        extras["payloadBytes"] = bytes
        if bytes <= Self.payloadLimit {
            extras["payload"] = json
        } else {
            // Стек не режем: обрезанный кадр не резолвится в символ и не отвечает
            // на вопрос «где упало». Пусть событие будет метаданными, а полный
            // отчёт останется в архиве очереди.
            extras["payloadTruncated"] = true
        }
        HermexLogger.shared.log(type: type, screen: "metrickit",
                                message: "metrickit mx report", extras: extras)
    }
}
