import SwiftUI
import Charts
import AppKit

private enum SectionID: String, CaseIterable, Identifiable {
    case overview = "Обзор", history = "История", cooling = "Охлаждение", sensors = "Датчики"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .overview: "waveform.path.ecg"
        case .history: "clock.arrow.circlepath"
        case .cooling: "fanblades"
        case .sensors: "cpu"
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
    @Published var profile = Profile.auto
    @Published private(set) var samples: [Sample] = []
    private let reader = Reader()
    private var worker: Task<Void, Never>?
    var latest: Report? { samples.last?.report }

    func refresh() async {
        let requested = profile
        let value = await reader.read(requested)
        guard requested == profile else { return }
        samples.append(value)
        let cutoff = value.id.addingTimeInterval(-900)
        while let first = samples.first, first.id < cutoff || samples.count > 451 { samples.removeFirst() }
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

private struct Temperatures: View {
    let samples: [Sample]
    @Binding var cursor: Date?
    var body: some View {
        Chart {
            ForEach(samples) { sample in
                ForEach(sample.report.zones, id: \.name) { zone in
                    LineMark(x: .value("Время", sample.id), y: .value("°C", zone.celsius))
                        .foregroundStyle(by: .value("Зона", zone.name))
                        .symbol(by: .value("Зона", zone.name))
                        .symbolSize(samples.count < 8 ? 22 : 0)
                }
            }
            if let cursor { RuleMark(x: .value("Выбрано", cursor)).foregroundStyle(.secondary) }
        }
        .chartForegroundStyleScale(["CPU": Color.teal, "GPU": Color.indigo, "NAND": Color.orange])
        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) }
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { _ in
            AxisGridLine(); AxisValueLabel(format: .dateTime.hour().minute().second())
        } }
        .chartXSelection(value: $cursor)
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
                    Image(systemName: "fanblades").font(.title2).foregroundStyle(Color.teal)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("№ \(fan.id + 1)")
                            Spacer()
                            Text((fan.rpm.map(String.init) ?? "—") + " об/мин").monospacedDigit().bold()
                        }
                        if let rpm = fan.rpm, let max = fan.max, max > 0 {
                            ProgressView(value: Double(min(rpm, max)), total: Double(max)).tint(.teal)
                        }
                    }
                }
            }
        }
    }
}

private struct Profiles: View {
    @ObservedObject var model: Dashboard
    let r: Report
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("Профиль рекомендаций", selection: $model.profile) {
                ForEach(Profile.allCases, id: \.self) { mode in
                    Text(mode == .smart ? "Умный" : mode.title).tag(mode)
                }
            }.pickerStyle(.segmented).labelsHidden()
            if model.profile == .off {
                Text("Советы выключены. Охлаждение продолжает работать.")
            } else if r.profile != model.profile.rawValue {
                Text("Обновляем рекомендации…")
            } else if let target = r.recommendedRPM {
                Text("Расчёт, не применяется: " + target.map(String.init).joined(separator: " / ") + " об/мин").bold()
                if let advice = r.recommendation, advice != "Оставьте управление вентиляторами macOS." { Text(advice) }
            } else if let advice = r.recommendation { Text(advice) }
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
            HStack { Text("Нагрузка процессов").font(.headline); Spacer(); Text("100% = одно ядро").foregroundStyle(.secondary) }
            if report.processes.isEmpty { Text("Нет данных о процессах") }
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

private struct Workspace: View {
    @ObservedObject var model: Dashboard
    @State private var cursor: Date?
    @State private var showKeys = false
    @State private var query = ""
    private var chosen: Sample? {
        guard let cursor else { return model.samples.last }
        return model.samples.min { abs($0.id.timeIntervalSince(cursor)) < abs($1.id.timeIntervalSince(cursor)) }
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
                            Label("Только наблюдение", systemImage: "eye").foregroundStyle(.secondary)
                            Spacer()
                            if let date = model.samples.last?.id { Text(date, style: .time).foregroundStyle(.secondary) }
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
            if !r.zones.isEmpty { Temperatures(samples: model.samples, cursor: $cursor).frame(height: 158) }
            Divider(); Processes(report: r)
        case .history:
            HStack {
                Text("Последние 15 минут · °C").font(.headline)
                Spacer(); Button("Сейчас") { cursor = nil }.disabled(cursor == nil)
            }
            if model.samples.count < 2 { Text("Собираем историю…") }
            Temperatures(samples: model.samples, cursor: $cursor).frame(height: 220)
            if let s = chosen {
                HStack { Text(s.id, format: .dateTime.hour().minute().second()).bold(); Spacer(); Text(s.report.status) }
                Text(s.report.zones.map { "\($0.name) \(degrees($0.celsius))" }.joined(separator: "   ")).monospacedDigit()
                FanList(r: s.report); Divider(); Processes(report: s.report)
            }
        case .cooling:
            FanList(r: r); Divider()
            Text("Профиль рекомендаций").font(.headline)
            Profiles(model: model, r: r)
            Text("Профили меняют только рекомендации. Приложение не записывает значения в SMC и не останавливает вентиляторы.").foregroundStyle(.secondary)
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
                HStack { Text(r.chip).bold(); Spacer(); Text("Только наблюдение").foregroundStyle(.secondary) }
                Summary(r: r); Divider(); FanList(r: r); Profiles(model: model, r: r)
                if !r.zones.isEmpty { Temperatures(samples: model.samples, cursor: .constant(nil)).frame(height: 100) }
            } else { ProgressView() }
            Divider()
            HStack {
                Button("Открыть mactpu") { openWindow(id: "dashboard"); NSApp.activate(ignoringOtherApps: true) }
                Spacer(); Button("Выход") { NSApp.terminate(nil) }
            }
        }.padding(18).frame(width: 380)
    }
}

@main private struct NativeApp: App {
    @StateObject private var model = Dashboard()
    var body: some Scene {
        Window("mactpu", id: "dashboard") {
            Workspace(model: model).onAppear { model.start() }
        }.defaultSize(width: 930, height: 720)
        MenuBarExtra {
            Compact(model: model)
        } label: {
            Image(systemName: "fanblades")
            Text(model.latest?.hottest.map { String(format: "%.0f°", $0.celsius) } ?? "—").monospacedDigit()
        }.menuBarExtraStyle(.window)
    }

    init() {
        if CommandLine.arguments.contains("--smoke-ui") {
            _ = NSApplication.shared
            let state = Dashboard()
            Task { @MainActor in
                await state.refresh(); state.profile = .smart; await state.refresh()
                guard let report = state.latest, report.profile == "smart", !report.hardwareWrites else { exit(1) }
                var panels = 0
                @MainActor func check<V: View>(_ view: V, width: CGFloat, height: CGFloat) {
                    let host = NSHostingView(rootView: view)
                    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                    host.layoutSubtreeIfNeeded()
                    guard host.fittingSize.width > 0 else { exit(2) }
                    panels += 1
                }
                for page in SectionID.allCases { state.page = page; check(Workspace(model: state), width: 930, height: 720) }
                check(Compact(model: state), width: 380, height: 520)
                print("native-panels=\(panels) samples=\(state.samples.count) model=\(report.model) fans=\(report.fans.compactMap(\.rpm)) zones=\(report.zones.map(\.name)) writes=\(report.hardwareWrites)")
                exit(0)
            }
            RunLoop.main.run()
        }
    }
}
