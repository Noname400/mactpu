import SwiftUI
import Charts
import Combine
import AppKit
import UserNotifications

private enum SectionID: String, CaseIterable, Identifiable {
    case overview = "Обзор", history = "История", cooling = "Охлаждение", sensors = "Датчики", diagnostics = "Диагностика"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .overview: "waveform.path.ecg"
        case .history: "clock.arrow.circlepath"
        case .cooling: "fanblades"
        case .sensors: "cpu"
        case .diagnostics: "stethoscope"
        }
    }
}

private struct Sample: Identifiable {
    let id = Date()
    let report: Report
}

private extension Report {
    var hottest: Zone? { zones.max { $0.celsius < $1.celsius } }
    var status: String {
        switch thermal {
        case "nominal": "В норме"
        case "fair": "Повышенная нагрузка"
        case "serious": "Сильный нагрев"
        case "critical": "Критический нагрев"
        default: "Статус неизвестен"
        }
    }
    var tint: Color {
        switch thermal {
        case "nominal": .green
        case "fair": .orange
        case "serious", "critical": .red
        default: .secondary
        }
    }
}

private actor Reader {
    private let monitor = Monitor()
    func read(_ profile: Profile) -> Sample { Sample(report: monitor.sample(profile)) }
}

@MainActor private final class Dashboard: ObservableObject {
    @Published var page = SectionID.overview
    let turbo = TurboSession(allowWrites: !CommandLine.arguments.contains("--smoke-ui"))
    private let defaults: UserDefaults
    private var sessionUpdates: AnyCancellable?
    @Published var profile: Profile {
        didSet {
            defaults.set(profile.rawValue, forKey: "coolingProfile")
            turbo.profileChanged(from: oldValue, to: profile)
        }
    }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        profile = defaults.string(forKey: "coolingProfile").flatMap(Profile.init(rawValue:)) ?? .smart
        sessionUpdates = turbo.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    func stopControl() { profile = .off }
    func windowClosed() {
        if !turbo.quitting { stopControl() }
    }
    @Published private(set) var samples: [Sample] = []
    private let reader = Reader()
    private var alerts = ThermalAlerts()
    private(set) var statistics: [UsageWindow.Row] = []
    var advice: String? {
        guard profile != .off, let r = latest, let first = statistics.first, first.sustained else { return nil }
        return loadAdvice(r.thermal, cpu: r.zones.first { $0.name == "CPU" }?.celsius,
                          gpu: r.zones.first { $0.name == "GPU" }?.celsius, leader: first.name)
    }
    private func notify(_ report: Report) {
        guard !CommandLine.arguments.contains("--smoke-ui"), defaults.bool(forKey: "heatAlerts") else {
            alerts = ThermalAlerts(); return
        }
        guard alerts.trigger(report.thermal) else { return }
        let content = UNMutableNotificationContent()
        content.title = "mactpu · " + report.status
        content.body = safetyWarning(report.thermal, []) ?? report.status
        let request = UNNotificationRequest(identifier: "mactpu.heat", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if error != nil { NSLog("mactpu: не удалось отправить уведомление о нагреве") }
        }
    }
    private var worker: Task<Void, Never>?
    var latest: Report? { samples.last?.report }

    func refresh() async {
        let requested = profile
        let value = await reader.read(requested)
        guard requested == profile else { return }
        turbo.update(value.report)
        notify(value.report)
        samples.append(value)
        let cutoff = value.id.addingTimeInterval(-900)
        while let first = samples.first, first.id < cutoff || samples.count > 451 { samples.removeFirst() }
        var window = UsageWindow()
        for sample in samples { window.add(sample.report.applications, at: sample.id.timeIntervalSinceReferenceDate) }
        statistics = window.rows
    }
    func start() {
        guard worker == nil else { return }
        worker = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

private func degrees(_ n: Double?) -> String { n.map { String(format: "%.1f °C", $0) } ?? "—" }

private enum MenuReading: String, CaseIterable {
    case peak = "Самая горячая зона", cpu = "CPU", gpu = "GPU", fans = "Обороты", icon = "Только значок"

    func text(_ report: Report?) -> String {
        if self == .icon { return "" }
        guard let report else { return "—" }
        if self == .fans { return report.fans.compactMap(\.rpm).max().map { "\($0) RPM" } ?? "—" }
        let zone = self == .peak ? report.hottest : report.zones.first { $0.name == rawValue }
        return zone.map { String(format: "%.0f°", $0.celsius) } ?? "—"
    }
}

private struct Preferences: View {
    @AppStorage("menuReading") private var reading = MenuReading.peak
    @AppStorage("historyMinutes") private var minutes = 15
    @AppStorage("showKeys") private var keys = false
    @AppStorage("heatAlerts") private var enabled = false
    @State private var requesting = false
    @State private var notice = ""
    private func configure(_ on: Bool) {
        guard on else { enabled = false; notice = ""; return }
        requesting = true
        Task { @MainActor in
            defer { requesting = false }
            do {
                enabled = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                notice = enabled ? "" : "Разрешите уведомления для mactpu в настройках macOS."
            } catch { enabled = false; notice = "Не удалось запросить разрешение macOS." }
        }
    }
    var body: some View {
        Form {
            Section("Строка меню") {
                Picker("Показатель", selection: $reading) {
                    ForEach(MenuReading.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if reading == .fans { Text("Показываются наибольшие фактические обороты.").foregroundStyle(.secondary) }
            }
            Section("Уведомления") {
                Toggle("Сильный и критический нагрев по данным macOS", isOn: Binding(get: { enabled }, set: configure)).disabled(requesting)
                if !notice.isEmpty { Text(notice).foregroundStyle(.orange) }
            }
            Section("Мониторинг") {
                Picker("Интервал истории", selection: $minutes) {
                    ForEach([1, 5, 15], id: \.self) { Text("\($0) мин").tag($0) }
                }.pickerStyle(.segmented)
                Toggle("Показывать ключи SMC в датчиках", isOn: $keys)
                Text("Последние 15 минут хранятся в памяти до выхода из приложения.").foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).frame(width: 480, height: 440)
    }
}

private struct TrendChart: View {
    let samples: [Sample]
    @Binding var cursor: Date?
    var rpm = false
    struct Point: Identifiable {
        let time: Date, name: String, segment: String, value: Double
        var id: String { "\(time.timeIntervalSinceReferenceDate):\(name)" }
    }
    var points: [Point] {
        var result: [Point] = []
        var segments = PlotSegments()
        for sample in samples {
            let readings: [(String, Double)] = rpm ? sample.report.fans.compactMap { fan in
                fan.rpm.map { ("№ \(fan.id + 1)", Double($0)) }
            } : sample.report.zones.map { ($0.name, $0.celsius) }
            for (name, value) in readings {
                let key = segments.next(name, at: sample.id.timeIntervalSinceReferenceDate)
                result.append(Point(time: sample.id, name: name, segment: key, value: value))
            }
            segments.endFrame()
        }
        return result
    }
    var body: some View {
        let data = points
        let domain = plotDomain(samples.map { $0.id.timeIntervalSinceReferenceDate })
        let start = Date(timeIntervalSinceReferenceDate: domain.lowerBound)
        let end = Date(timeIntervalSinceReferenceDate: domain.upperBound)
        if data.isEmpty { Text("Нет показаний за этот период").foregroundStyle(.secondary) }
        else {
            Chart {
                ForEach(data) { p in
                    LineMark(x: .value("Время", p.time), y: .value(rpm ? "об/мин" : "°C", p.value), series: .value("Участок", p.segment))
                        .foregroundStyle(by: .value("Датчик", p.name))
                        .symbol(by: .value("Датчик", p.name))
                        .symbolSize(samples.count < 8 ? 22 : 7)
                        .lineStyle(StrokeStyle(lineWidth: 1.8, dash: p.name == "GPU" || p.name == "№ 2" ? [6, 3] : p.name == "NAND" ? [2, 3] : []))
                }
                if let cursor { RuleMark(x: .value("Выбрано", cursor)).foregroundStyle(.secondary) }
            }
            .chartForegroundStyleScale(domain: rpm ? Array(Set(data.map(\.name))).sorted() : ["CPU", "GPU", "NAND"], range: [Color.teal, .indigo, .orange])
            .chartXScale(domain: start...end)
            .chartYScale(domain: .automatic(includesZero: false))
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) }
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine(); AxisValueLabel(format: .dateTime.hour().minute().second())
            } }
            .chartXSelection(value: $cursor)
        }
    }
}

private struct FanList: View {
    let r: Report
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Вентиляторы").font(.headline)
            if r.fans.isEmpty { Text(r.fanCount == 0 ? "Нет вентиляторов" : "Нет данных об оборотах").foregroundStyle(.secondary) }
            ForEach(r.fans, id: \.id) { fan in
                HStack(spacing: 10) {
                    if let rpm = fan.rpm, let limit = fan.max, limit > 0 {
                        Gauge(value: Double(max(0, min(rpm, limit))), in: 0...Double(limit)) {
                            Image(systemName: "fanblades")
                        } currentValueLabel: {
                            Text(Double(rpm) / Double(limit), format: .percent.precision(.fractionLength(0)))
                        }.gaugeStyle(.accessoryCircular).tint(fan.id == 0 ? Color.teal : Color.indigo)
                            .accessibilityHidden(true)
                    } else { Image(systemName: "fanblades").font(.title2).foregroundStyle(.secondary) }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("№ \(fan.id + 1)")
                            Spacer()
                            Text((fan.rpm.map(String.init) ?? "—") + " об/мин").monospacedDigit().bold()
                        }
                        if let limit = fan.max {
                            Text("Максимум \(String(limit)) об/мин").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

private struct QuietControl: View {
    @ObservedObject var session: TurboSession
    let report: Report
    @State private var supervised = false
    @AppStorage("quietRPM") private var saved = 1800

    var body: some View {
        if session.compatible(report), report.fans.count == 2, let range = quietRange(report.fans) {
            let rpm = min(range.upperBound, max(range.lowerBound, saved))
            let binding = Binding<Double>(get: { Double(rpm) }, set: { saved = Int($0.rounded()) })
            HStack {
                Text("Все вентиляторы")
                Spacer()
                Text("\(String(rpm)) об/мин").monospacedDigit().bold()
            }
            Slider(value: binding, in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
                .accessibilityLabel("Общие обороты вентиляторов")
                .accessibilityValue("\(String(rpm)) об/мин")
                .disabled(session.pending)
            HStack {
                Text(String(range.lowerBound)); Spacer(); Text(String(range.upperBound))
            }.font(.caption).foregroundStyle(.secondary)
            if !session.pending {
                if session.access == .ready && session.safe(report) {
                    Toggle("Я буду следить за нагревом", isOn: $supervised)
                    Button("Зафиксировать на 1 час") {
                        supervised = false
                        session.start(report, .fixed(rpm))
                    }.buttonStyle(.borderedProminent).disabled(!supervised || !report.permitsQuiet)
                }
                Text("При фиксации запрос macOS не виден. Быстрый нагрев от 70 °C, 75 °C, потеря данных или статус выше нормы отменяют фиксацию.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Text("Общая скорость недоступна для этой конфигурации.")
        }
    }
}

private struct Profiles: View {
    @ObservedObject var model: Dashboard
    let r: Report
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            TurboControl(turbo: model.turbo, report: r, stop: model.stopControl)
            HStack {
                ForEach(Profile.allCases, id: \.self) { mode in
                    let selected = model.profile == mode && (!model.turbo.pending || model.turbo.mode?.underlyingProfile == mode)
                    Button { model.profile = mode } label: {
                        HStack(spacing: 3) {
                            if selected { Image(systemName: "checkmark") }
                            Text(mode.title).lineLimit(1)
                        }.frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).tint(selected ? Color.accentColor : Color.gray)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            if model.profile == .quiet && (!model.turbo.pending || model.turbo.mode?.underlyingProfile == .quiet) {
                QuietControl(session: model.turbo, report: r)
            } else if model.turbo.pending {
                Text("Смена режима отменяет текущий запрос.").foregroundStyle(.secondary)
            } else if model.profile == .off {
                Text("Автоматика mactpu выключена. Мониторинг продолжается.")
            } else if r.profile != model.profile.rawValue {
                Text("Обновляем рекомендации…")
            } else if let target = r.recommendedRPM, safetyWarning(r.thermal, r.zones.map(\.name)) == nil {
                Text("Расчёт, не применяется: " + target.map(String.init).joined(separator: " / ") + " об/мин").bold()
                if let advice = r.recommendation, advice != "Оставьте управление вентиляторами macOS." { Text(advice) }
            } else if let advice = r.recommendation, safetyWarning(r.thermal, r.zones.map(\.name)) == nil { Text(advice) }
        }.fixedSize(horizontal: false, vertical: true)
    }
}

private struct Summary: View {
    let r: Report
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(r.status, systemImage: "circle.fill").foregroundStyle(r.tint).font(.headline)
            HStack(alignment: .firstTextBaseline) {
                Text(degrees(r.hottest?.celsius)).font(.system(size: 34, weight: .medium, design: .rounded)).monospacedDigit()
                Text(r.hottest?.name ?? "").foregroundStyle(.secondary)
            }
            Text(r.zones.isEmpty ? "Нет данных о температуре" : r.zones.filter { $0.name != r.hottest?.name }.map { "\($0.name) \(degrees($0.celsius))" }.joined(separator: "   "))
                .foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

private struct Processes: View {
    let report: Report
    var body: some View {
        VStack(spacing: 9) {
            HStack { Text("Нагрузка на CPU").font(.headline); Spacer(); Text("100% = одно ядро").foregroundStyle(.secondary) }
            Text("Высокая нагрузка может объяснить нагрев, но не доказывает его причину.")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            if report.processes.isEmpty { Text(collectProcesses(report.thermal) ? "Нет данных о процессах" : "Опрос процессов приостановлен для снижения нагрузки.") }
            ForEach(report.processes, id: \.pid) { job in
                HStack {
                    Text(job.name).lineLimit(1).truncationMode(.middle)
                    Text("PID \(String(job.pid))").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.1f %%", job.cpu)).monospacedDigit()
                }
            }
        }
    }
}

private struct Diagnostics: View {
    @ObservedObject var model: Dashboard
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Нагрузка приложений · до 15 минут").font(.headline)
            if let advice = model.advice { Label(advice, systemImage: "lightbulb") }
            else if !model.statistics.contains(where: \.sustained) {
                Text("Сейчас нет подтверждённой нагрузки от 60 % одного ядра в течение 30 секунд.")
            }
            if model.statistics.isEmpty { Text("Нет данных о приложениях").foregroundStyle(.secondary) }
            else {
                Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 10) {
                    GridRow {
                        Text("Программа").gridColumnAlignment(.leading)
                        Text("Средняя"); Text("Пик"); Text("Сейчас ≥60 %"); Text("Рекорд")
                    }.font(.caption).foregroundStyle(.secondary)
                    ForEach(model.statistics.prefix(12), id: \.name) { row in
                        GridRow {
                            Text(row.name).lineLimit(1).truncationMode(.middle).help(row.name)
                            Text(String(format: "%.1f %%", row.average))
                            Text(String(format: "%.1f %%", row.peak))
                            Text(row.previousHigh == nil ? "—" : "\(Int(row.streak)) с").bold(row.sustained)
                            Text("\(Int(row.longest)) с")
                        }.monospacedDigit()
                    }
                }
            }
            Text("100 % — одно ядро. Группируем по имени приложения или команды. Средняя и пик учитывают только попадания в десятку лидеров CPU. Пропуск прерывает серию. Это не измерение тепла от программы.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct Workspace: View {
    @ObservedObject var model: Dashboard
    @State private var cursor: Date?
    @AppStorage("showKeys") private var showKeys = false
    @AppStorage("historyMinutes") private var minutes = 15
    private var visible: [Sample] {
        guard let end = model.samples.last?.id else { return [] }
        return model.samples.filter { end.timeIntervalSince($0.id) <= Double(minutes * 60) }
    }
    @State private var query = ""
    private var chosen: Sample? {
        guard let cursor else { return model.samples.last }
        let nearest = visible.min { abs($0.id.timeIntervalSince(cursor)) < abs($1.id.timeIntervalSince(cursor)) }
        guard let nearest, abs(nearest.id.timeIntervalSince(cursor)) < 3 else { return nil }
        return nearest
    }
    var body: some View {
        NavigationSplitView {
            List(SectionID.allCases, selection: $model.page) { item in
                Label(item.rawValue, systemImage: item.symbol).tag(item)
            }.navigationSplitViewColumnWidth(min: 150, ideal: 175, max: 220)
            .safeAreaInset(edge: .bottom) {
                if let r = model.latest {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(r.chip).bold(); Text(r.model).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding()
                }
            }
        } detail: {
            if let r = model.latest {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack {
                            Label("Профиль: \(model.profile.title)", systemImage: "eye").foregroundStyle(.secondary)
                            Spacer()
                            if let date = model.samples.last?.id { Text(date, style: .time).foregroundStyle(.secondary) }
                        }
                        if model.page == .history || model.page == .sensors || model.page == .diagnostics {
                            TurboControl(turbo: model.turbo, report: r, stop: model.stopControl)
                        }
                        content(r)
                    }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                }.navigationTitle(model.page.rawValue)
            } else { ProgressView("Читаем датчики…") }
        }.frame(minWidth: 740, minHeight: 550)
    }
    @ViewBuilder private func content(_ r: Report) -> some View {
        switch model.page {
        case .overview:
            HStack(spacing: 24) {
                Summary(r: r).frame(maxWidth: .infinity, alignment: .leading)
                Divider(); FanList(r: r).frame(maxWidth: .infinity)
            }
            Profiles(model: model, r: r).padding(14).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            HStack { Text("Температура · °C").font(.headline); Spacer(); Button("История →") { model.page = .history }.buttonStyle(.link) }
            if !r.zones.isEmpty { TrendChart(samples: visible, cursor: $cursor).frame(height: 158) }
            if let advice = model.advice { Label(advice, systemImage: "lightbulb") }
            Divider(); Processes(report: r)
        case .diagnostics:
            Diagnostics(model: model)
            Divider(); Processes(report: r)
        case .history:
            HStack {
                Picker("Период", selection: $minutes) {
                    ForEach([1, 5, 15], id: \.self) { Text("\($0) мин").tag($0) }
                }.pickerStyle(.segmented).frame(width: 260).onChange(of: minutes) { cursor = nil }
                Spacer(); Button("Сейчас") { cursor = nil }.disabled(cursor == nil)
            }
            if model.samples.count < 2 { Text("Собираем историю…") }
            let window = visible
            Text("Температура · °C").font(.headline)
            TrendChart(samples: window, cursor: $cursor).frame(height: 155)
            Text("Вентиляторы · об/мин").font(.headline)
            TrendChart(samples: window, cursor: $cursor, rpm: true).frame(height: 135)
            if chosen == nil && cursor != nil { Text("Нет замера в выбранное время").foregroundStyle(.secondary) }
            if let s = chosen {
                HStack { Text(s.id, format: .dateTime.hour().minute().second()).bold(); Spacer(); Text(s.report.status) }
                Text(s.report.zones.map { "\($0.name) \(degrees($0.celsius))" }.joined(separator: "   ")).monospacedDigit()
                FanList(r: s.report); Divider(); Processes(report: s.report)
            }
        case .cooling:
            FanList(r: r); Divider()
            Text("Режим охлаждения").font(.headline)
            Profiles(model: model, r: r)
            ServicePanel(turbo: model.turbo)
            Text("Умный: максимум после двух замеров CPU/GPU от 85 °C, сразу от 90 °C или при сильном нагреве macOS. После пяти замеров до 75 °C включительно без сильного нагрева — возврат macOS. При сильном нагреве ручные режимы отменяются.").foregroundStyle(.secondary)
            ForEach(r.fans, id: \.id) { f in
                LabeledContent("Диапазон № \(f.id + 1)", value: "\(f.min.map(String.init) ?? "—") – \(f.max.map(String.init) ?? "—") об/мин")
            }
        case .sensors:
            Toggle("Показать ключи SMC", isOn: $showKeys)
            TextField("Поиск по зоне или ключу", text: $query).textFieldStyle(.roundedBorder)
            Text("Самая горячая точка каждой зоны").font(.headline)
            let zones = r.zones.filter { query.isEmpty || ($0.name + " " + $0.key).localizedCaseInsensitiveContains(query) }
            if zones.isEmpty { Text(r.zones.isEmpty ? "Нет данных датчиков" : "Ничего не найдено") }
            ForEach(zones, id: \.name) { z in
                HStack {
                    Text(z.name).bold(); if showKeys { Text(z.key).font(.body.monospaced()).foregroundStyle(.secondary) }
                    Spacer(); Text(degrees(z.celsius)).monospacedDigit()
                }; Divider()
            }
            LabeledContent("Соединение с SMC", value: r.smcConnected ? "Есть" : "Недоступно")
            FanList(r: r)
        }
    }
}

private struct Compact: View {
    @ObservedObject var model: Dashboard
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let r = model.latest {
                HStack { Text(r.chip).bold(); Spacer(); Text("Профиль: \(model.profile.title)").foregroundStyle(.secondary) }
                Summary(r: r); Divider(); FanList(r: r)
                ScrollView { Profiles(model: model, r: r).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: model.profile == .quiet ? 290 : 185)

            } else { ProgressView() }
            Divider()
            HStack {
                Button("Открыть mactpu") { openWindow(id: "dashboard"); NSApp.activate(ignoringOtherApps: true) }
                Spacer(); SettingsLink { Label("Настройки", systemImage: "gearshape").labelStyle(.iconOnly) }
                Button("Выход") { NSApp.terminate(nil) }
            }
        }.padding(18).frame(width: 380)
    }
}

@MainActor private final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var session: TurboSession?
    private var waiting = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session else { return .terminateNow }
        if waiting { return .terminateLater }
        session.prepareToQuit()
        guard session.pending else { return .terminateNow }
        waiting = true
        // AppKit switches to a modal run loop while waiting for the reply.
        let timer = Timer(timeInterval: 0.25, repeats: true) { timer in
            MainActor.assumeIsolated {
                let result = session.pollRelease()
                guard result != .waiting else { return }
                timer.invalidate()
                if result == .timeout {
                    let alert = NSAlert()
                    alert.alertStyle = .critical
                    alert.messageText = "Не удалось подтвердить возврат управления macOS"
                    alert.informativeText = "Проверьте вентиляторы. Если ручной режим сохраняется, перезагрузите Mac."
                    alert.addButton(withTitle: "Проверить ещё раз")
                    alert.addButton(withTitle: "Всё равно выйти")
                    if alert.runModal() == .alertFirstButtonReturn {
                        session.retryRelease()
                        self.waiting = false
                        _ = self.applicationShouldTerminate(sender)
                        return
                    }
                }
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        RunLoop.main.add(timer, forMode: .common)
        return .terminateLater
    }
}

@main private struct NativeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private static let menuIcon: NSImage? = {
        guard let icon = NSImage(named: "FanTemplate") else { return nil }
        icon.isTemplate = true
        return icon
    }()
    @StateObject private var model = Dashboard()
    @AppStorage("menuReading") private var reading = MenuReading.peak
    var body: some Scene {
        Window("mactpu", id: "dashboard") {
            Workspace(model: model)
                .onAppear { delegate.session = model.turbo; model.start() }
                .onDisappear { model.windowClosed() }
        }.defaultSize(width: 930, height: 720)
        Settings { Preferences() }
        MenuBarExtra {
            Compact(model: model).onAppear { delegate.session = model.turbo; model.start() }
        } label: {
            if let icon = Self.menuIcon {
                Image(nsImage: icon).renderingMode(.template).accessibilityLabel("mactpu")
            } else { Image(systemName: "fanblades").accessibilityLabel("mactpu") }
            if reading != .icon { Text(reading.text(model.latest)).monospacedDigit() }
        }.menuBarExtraStyle(.window)
    }

    init() {
        if CommandLine.arguments.contains("--turbo-status") {
            print(TurboSession.installed ? "helper-ready" : TurboSession.package != nil ? "installer-ready" : "installer-missing")
            exit(0)
        }

        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.contains("--smoke-ui") {
            _ = NSApplication.shared
            guard let icon = Self.menuIcon, icon.isTemplate, icon.size == NSSize(width: 18, height: 18),
                  Set(icon.representations.map(\.pixelsWide)) == [18, 36] else { exit(10) }
            let suite = "local.mactpu.tests." + UUID().uuidString
            let prefs = UserDefaults(suiteName: suite)!
            let state = Dashboard(defaults: prefs)
            Task { @MainActor in
                guard Cooling.chill.command == 120, Cooling.maximum.command == -1,
                      Cooling.heat.command == -1, Cooling.turbo.command == 300,
                      Cooling.fixed(1800).command == 1800 else { exit(3) }
                await state.refresh(); guard state.latest?.profile == "smart" else { exit(1) }
                guard ServiceAccess.resolve(present: false, authorized: false, connected: false) == .absent,
                      ServiceAccess.resolve(present: true, authorized: false, connected: true) == .blocked,
                      ServiceAccess.resolve(present: true, authorized: true, connected: false) == .offline,
                      ServiceAccess.resolve(present: true, authorized: true, connected: true) == .ready,
                      !TurboSession.supports(model: "Mac16,5", build: "other"),
                      !TurboSession.supports(model: "other", build: "26B131"),
                      TurboSession.supports(model: "Mac16,5", build: "26B131") else { exit(6) }
                guard ServiceAccess.resolve(present: true, authorized: true, connected: false, incompatible: true) == .incompatible,
                      TurboSession.removalPackage != nil else { exit(7) }
                state.stopControl()
                guard state.profile == .off, Dashboard(defaults: prefs).profile == .off else { exit(4) }
                state.profile = .quiet; await state.refresh()
                guard Dashboard(defaults: prefs).profile == .quiet else { exit(5) }
                prefs.removePersistentDomain(forName: suite)
                guard let report = state.latest, report.profile == "quiet", !report.hardwareWrites, !state.turbo.pending else { exit(1) }
                var panels = 0
                @MainActor func check<V: View>(_ view: V, width: CGFloat, height: CGFloat) {
                    let host = NSHostingView(rootView: view.defaultAppStorage(prefs))
                    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                    host.layoutSubtreeIfNeeded()
                    guard host.fittingSize.width > 0 else { exit(2) }
                    panels += 1
                }
                for page in SectionID.allCases { state.page = page; check(Workspace(model: state), width: 930, height: 720) }
                check(Compact(model: state), width: 380, height: 520)
                check(Preferences().defaultAppStorage(prefs), width: 480, height: 440)
                let temps = TrendChart(samples: state.samples, cursor: .constant(nil)).points
                let speeds = TrendChart(samples: state.samples, cursor: .constant(nil), rpm: true).points
                guard temps.map(\.value) == state.samples.flatMap({ $0.report.zones.map(\.celsius) }),
                      speeds.map(\.value) == state.samples.flatMap({ $0.report.fans.compactMap(\.rpm).map(Double.init) }),
                      MenuReading.icon.text(report).isEmpty, MenuReading.gpu.text(nil) == "—",
                      MenuReading.fans.text(report) == (report.fans.compactMap(\.rpm).max().map { "\($0) RPM" } ?? "—") else { exit(8) }
                guard !prefs.bool(forKey: "heatAlerts"),
                      Set(state.statistics.map(\.name)) == Set(state.samples.flatMap { $0.report.applications.map(\.name) }) else { exit(9) }
                state.windowClosed()
                let delegate = AppDelegate()
                delegate.session = state.turbo
                guard state.profile == .off, delegate.applicationShouldTerminate(NSApp) == .terminateNow,
                      state.turbo.quitting, state.turbo.pollRelease() == .confirmed else { exit(11) }
                state.turbo.start(report, .maximum)
                guard !state.turbo.pending, state.turbo.message.isEmpty else { exit(12) }
                let start = ContinuousClock.now
                var check = ReturnCheck(start: start)
                guard !check.observe(closed: false, automatic: true, now: start),
                      !check.observe(closed: true, automatic: true, now: start.advanced(by: .seconds(12))),
                      check.queueExpired,
                      check.observe(closed: true, automatic: true, now: start.advanced(by: .seconds(13))) else { exit(13) }
                prefs.removePersistentDomain(forName: suite)
                print("shutdown=idle,release,timeout window=off")
                print("diagnostics=ok notifications=off")
                print("history=temperature,rpm")
                print("native-panels=\(panels) samples=\(state.samples.count) model=\(report.model) fans=\(report.fans.compactMap(\.rpm)) zones=\(report.zones.map(\.name)) writes=\(report.hardwareWrites)")
                exit(0)
            }
            RunLoop.main.run()
        }
    }
}
