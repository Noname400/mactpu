import SwiftUI
import AppKit
import Darwin
import ServiceManagement

enum ServiceAccess: String {
    case absent = "Служба не установлена"
    case blocked = "Нет разрешения macOS"
    case offline = "Нет связи со службой"
    case incompatible = "Подпись или версия не подтверждена"
    case ready = "Служба 3.1 · Подпись проверена"

    static func resolve(present: Bool, authorized: Bool, connected: Bool, incompatible: Bool = false) -> Self {
        guard present else { return .absent }
        guard authorized else { return .blocked }
        if incompatible { return .incompatible }
        return connected ? .ready : .offline
    }
    static func check() -> Self {
        let plist = URL(fileURLWithPath: "/Library/LaunchDaemons/local.mactpu.control.plist")
        let present = FileManager.default.fileExists(atPath: plist.path)
        let authorized = present && SMAppService.statusForLegacyPlist(at: plist) == .enabled
        let result = authorized ? controlOpen(0) : -1
        return resolve(present: present, authorized: authorized, connected: result == 0, incompatible: result == -2)
    }
}

enum Cooling: Equatable {
    case chill, turbo, maximum, heat, fixed(Int)
    var title: String {
        switch self {
        case .chill: "Остудить"
        case .turbo: "Турбо"
        case .maximum: "MAX"
        case .heat: "Умный · MAX"
        case .fixed(let rpm): "Тихий · \(rpm) об/мин"
        }
    }
    var underlyingProfile: Profile? {
        switch self {
        case .heat: .smart
        case .fixed: .quiet
        default: nil
        }
    }
    var command: Int32 {
        switch self {
        case .chill: 120
        case .turbo: 300
        case .maximum, .heat: -1
        case .fixed(let rpm): Int32(rpm)
        }
    }
}

@MainActor final class TurboSession: ObservableObject {
    static var package: URL? { Bundle.main.url(forResource: "mactpu-turbo", withExtension: "pkg") }
    static var removalPackage: URL? { Bundle.main.url(forResource: "mactpu-remove", withExtension: "pkg") }
    static var installed: Bool { ServiceAccess.check() == .ready }
    static func supports(model: String, build: String?) -> Bool { model == "Mac16,5" && build == "26B131" }
    private let build: String?
    private let checkAccess: () -> ServiceAccess
    private let now: () -> ContinuousClock.Instant
    @Published private(set) var access: ServiceAccess
    private var nextCheck: ContinuousClock.Instant
    private func refreshAccess() {
        let checked = checkAccess()
        if access != checked { access = checked }
        nextCheck = now().advanced(by: .seconds(checked == .ready ? 10 : 3))
    }
    @Published private(set) var mode: Cooling?
    @Published private(set) var until: Date?
    @Published private(set) var message = ""
    @Published private(set) var stopping = false
    private(set) var quitting = false
    var pending: Bool { mode != nil }
    private var releaseNote = ""
    private var verified = false
    private var pressureHandoff = false
    private var fd: Int32 = -1
    private var smc: UInt32 = 0
    private var heat = HeatTrigger()
    private var next: Cooling?
    private var retryAfter: ContinuousClock.Instant?
    private var rollback = ReturnCheck()
    private var serviceFinished = false
    private func sessionClosed() -> Bool {
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return n == 0 || (n < 0 && (errno == ECONNRESET || errno == ENOTCONN))
    }
    private var observer: NSObjectProtocol?
    private let allowWrites: Bool
    init(allowWrites: Bool = true, build: String? = sysString("kern.osversion"),
         checkAccess: @escaping () -> ServiceAccess = ServiceAccess.check,
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.allowWrites = allowWrites
        self.build = build
        self.checkAccess = checkAccess
        self.now = now
        self.access = checkAccess()
        self.nextCheck = now()
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.cancel() }
        }
    }
    func manageService(remove: Bool = false) {
        guard allowWrites, !pending, let pkg = remove ? Self.removalPackage : Self.package else { return }
        let alert = NSAlert()
        alert.messageText = remove ? "Удалить службу mactpu?" : "Установить службу mactpu 3.1?"
        alert.informativeText = (remove
            ? "Управление вентиляторами станет недоступно. Приложение и его настройки сохранятся."
            : "Служба будет запускаться вместе с macOS. Команды доступны подписанному приложению текущей учётной записи.") + " Приложение закроется. Подтвердите действие в установщике macOS и откройте mactpu снова."
        alert.addButton(withTitle: "Отмена")
        alert.addButton(withTitle: "Продолжить")
        guard alert.runModal() == .alertSecondButtonReturn, !pending else { return }
        if NSWorkspace.shared.open(pkg) { NSApp.terminate(nil) }
        else { message = "Не удалось открыть установщик." }
    }
    private func value(_ key: String) -> Double { mactpu_smc_read(smc, key) }
    private var automatic: Bool { FanMode.read(value) == .automatic }
    func compatible(_ r: Report) -> Bool { Self.supports(model: r.model, build: build) }
    enum Owner: String {
        case system = "Управляет macOS"
        case app = "Управляет mactpu"
        case external = "Нештатный режим · авто не подтверждено"
        case checking = "Проверяем управление…"
        case returning = "Возврат macOS…"
        case unknown = "Управление не подтверждено"
    }
    func owner(_ r: Report) -> Owner {
        guard compatible(r), r.smcConnected, r.fanCount == 2, r.fresh else { return .unknown }
        if stopping { return rollback.queueExpired ? .unknown : .returning }
        if pending { return verified && r.fanMode == .manual ? .app : .checking }
        switch r.fanMode {
        case .automatic: return .system
        case .manual: return .external
        case .unknown: return .unknown
        }
    }
    func safe(_ r: Report) -> Bool {
        compatible(r) && r.fresh && r.fanCount == 2 && r.fans.count == 2 && r.smcConnected &&
        r.fans.allSatisfy { $0.max == 5777 && (0...5777 * 1.05).contains(Double($0.rpm ?? -1)) } &&
        ["CPU", "GPU"].allSatisfy { name in r.zones.contains { $0.name == name && validTemperature.contains($0.celsius) } } &&
        (r.thermal == "nominal" || r.thermal == "fair" || r.highPressure)
    }
    func start(_ r: Report, _ request: Cooling) {
        guard !quitting, !stopping else { return }
        guard !r.highPressure || (request == .heat && !pressureHandoff) else { return }
        refreshAccess()
        guard allowWrites, access == .ready, safe(r) else { message = "Проверьте службу, модель и датчики."; return }
        if pending {
            if mode != request { cancel(); next = request }
            return
        }
        if case .fixed(let rpm) = request {
            guard quietRange(r.fans)?.contains(rpm) == true, r.permitsQuiet else {
                message = "Фиксация недоступна: проверьте скорость, нагрев и актуальность данных."; return
            }
        }
        smc = mactpu_smc_open()
        defer { if !pending { mactpu_smc_close(smc); smc = 0 } }
        guard smc != 0, automatic else { message = "Контроллер занят или недоступен."; return }
        if case .fixed(let rpm) = request {
            guard [value("F0Tg"), value("F1Tg")].allSatisfy({ $0 >= 0 && $0 <= Double(rpm) }) else {
                message = "Выберите скорость не ниже запроса macOS."; return
            }
        }
        fd = controlOpen(request.command)
        guard fd >= 0 else { access = .offline; message = "Нет связи со службой."; return }
        verified = false
        mode = request
        until = request.command < 0 ? nil : Date().addingTimeInterval(request.command > 300 ? 3600 : Double(request.command))
        message = "\(request.title) · Проверяем обороты…"
    }
    func profileChanged(from old: Profile, to profile: Profile) {
        // Re-selecting the active profile must not cancel its own request.
        // A temporary override or a queued request is still cancellable.
        if profile == old, profile != .off, !stopping, (!pending || mode?.underlyingProfile == profile) { return }
        if !pending { message = "" }
        cancel()
    }
    func cancel(reason: String = "") {
        next = nil; heat = HeatTrigger()
        guard pending, !stopping else { return }
        releaseNote = reason
        stopping = true; until = nil
        rollback = ReturnCheck(start: now()); serviceFinished = false
        shutdown(fd, SHUT_WR)
        message = reason
    }
    func prepareToQuit() {
        quitting = true
        cancel()
    }
    enum Release { case waiting, confirmed, timeout }
    func retryRelease() {
        if quitting && stopping { rollback = ReturnCheck(start: now()) }
    }
    func pollRelease() -> Release {
        guard pending else { return .confirmed }
        serviceFinished = serviceFinished || sessionClosed()
        let isAutomatic = automatic
        let restored = rollback.observe(closed: serviceFinished, automatic: isAutomatic, now: now())
        if rollback.queueExpired, next != nil {
            next = nil
            releaseNote = "Следующий режим отменён: возврат занял 12 с или больше."
        }
        guard restored else {
            guard rollback.queueExpired else { return .waiting }
            message = "Возврат macOS не подтверждён. Новые запросы заблокированы. Проверьте вентиляторы."
            return .timeout
        }
        close(fd); fd = -1; mactpu_smc_close(smc); smc = 0
        stopping = false; mode = nil
        message = releaseNote
        return .confirmed
    }
    private func connectionLost(_ current: Cooling) {
        retryAfter = now().advanced(by: .seconds(15))
        cancel(reason: "\(current.title): связь прервана. Пауза автоматики — 15 с.")
    }
    func update(_ r: Report) {
        guard !quitting else { return }
        if now() >= nextCheck { refreshAccess() }
        if r.fresh && (r.thermal == "nominal" || r.thermal == "fair") { pressureHandoff = false }
        if let current = mode {
            // Detect a lost session before a concurrent safety cancellation
            // can hide it. An expected EOF during release is not a failure.
            if !stopping && (access != .ready || sessionClosed()) { connectionLost(current) }
            if r.highPressure && (current != .heat || next != nil) {
                pressureHandoff = true
                cancel(reason: "Ручное управление отменено из-за нагрева.")
            }
            if access != .ready || !safe(r) {
                cancel(reason: "Режим прерван: проверьте службу и показания датчиков.")
            } else if let until, until <= Date() { cancel() }
            if !stopping, case .fixed = current, !r.permitsQuiet { cancel(reason: "Фиксация снята для защиты от нагрева.") }
            if !stopping && controlPulse(fd) == 0 { connectionLost(current) }
            if stopping {
                guard pollRelease() == .confirmed else { return }
                let queued = next; next = nil
                if let queued { start(r, queued) }
                return
            }
            let target = current.command > 300 ? Double(current.command) : 5777
            verified = value("Ftst") == 1 && r.fans.allSatisfy { fan in
                value("F\(fan.id)Md") == 1 && value("F\(fan.id)Tg") == target && abs(Double(fan.rpm ?? 0) - target) <= target * 0.05
            }
            message = current.title + (verified ? " · Обороты подтверждены" : " · Проверяем обороты…")
            if current != .heat { return }
        }
        if let retryAfter {
            guard now() >= retryAfter else { heat = HeatTrigger(); return }
            self.retryAfter = nil
            if !pending { message = "" }
        }
        guard allowWrites, r.profile == Profile.smart.rawValue, access == .ready, safe(r), !pressureHandoff else {
            heat = HeatTrigger(); return
        }
        let peak = r.zones.filter { $0.name == "CPU" || $0.name == "GPU" }.map(\.celsius).max()
        let hot = heat.update(peak, urgent: r.highPressure)
        if hot && !pending {
            start(r, .heat)
            if !pending { heat = HeatTrigger() }
        } else if !hot && mode == .heat { cancel() }
    }
}

struct TurboControl: View {
    @ObservedObject var turbo: TurboSession
    let report: Report
    let stop: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let warning = safetyWarning(report.thermal, report.zones.map(\.name)) {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let owner = turbo.owner(report)
                Label(owner.rawValue, systemImage: "fanblades")
                    .font(.headline).foregroundStyle(owner == .external || owner == .unknown ? Color.orange : Color.primary)
            }
            HStack {
                Label(turbo.access.rawValue, systemImage: turbo.access == .ready ? "checkmark.shield" : "lock")
                    .font(.caption).foregroundStyle(turbo.access == .ready ? Color.green : Color.orange)
                Spacer()
                if let end = turbo.until { Text(end, style: .timer).monospacedDigit().fixedSize() }
                if turbo.pending { Button("Стоп") { stop() }.help("Выключить управление и вернуть его macOS") }
            }
            if !turbo.compatible(report) {
                Text("Только мониторинг: модель или сборка macOS не проверена.")
            } else if turbo.access == .absent {
                Button("Установить службу…") { turbo.manageService() }
            } else if turbo.access == .incompatible {
                Button("Обновить службу…") { turbo.manageService() }
            } else if turbo.access != .ready {
                Button("Настройки фоновых служб…") { SMAppService.openSystemSettingsLoginItems() }
            } else {
                HStack {
                    ForEach([Cooling.chill, .maximum, .turbo], id: \.title) { choice in
                        Button(choice.title + (choice == .chill ? " · 2 мин" : choice == .turbo ? " · 5 мин" : "")) {
                            turbo.start(report, choice)
                        }.buttonStyle(.borderedProminent).tint(turbo.mode == choice ? .orange : .accentColor)
                            .accessibilityAddTraits(turbo.mode == choice ? .isSelected : [])
                    }
                }.disabled(turbo.stopping || report.highPressure || !turbo.safe(report))
            }
            if !turbo.message.isEmpty {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if !turbo.pending || turbo.stopping || report.fresh {
                        Text(turbo.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

struct ServicePanel: View {
    @ObservedObject var turbo: TurboSession
    var body: some View {
        DisclosureGroup("Системная служба") {
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("Состояние", value: turbo.access.rawValue)
                Text("Версия в приложении: 3.1 · Проверка подписи в обе стороны")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Настройки macOS…") { SMAppService.openSystemSettingsLoginItems() }
                    if turbo.access != .absent {
                        Button("Переустановить…") { turbo.manageService() }.disabled(turbo.pending)
                        Button("Удалить…", role: .destructive) { turbo.manageService(remove: true) }.disabled(turbo.pending)
                    }
                }
                if turbo.pending { Text("Сначала остановите управление и дождитесь возврата macOS.") }
            }.padding(.top, 8)
        }
    }
}
