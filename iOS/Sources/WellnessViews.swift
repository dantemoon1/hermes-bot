import Charts
import HermesBotUI
import SwiftUI

private let wellnessExplanation = "Choose which activity, heart, sleep and nutrition records to share with your Hermes bots when you ask. Hermie only logs water, calories and nutrients."

struct WellnessCard: View {
    let request: WellnessRequest
    @State private var selected: WellnessMetric?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if request.phase != .cleared {
            VStack(alignment: .leading, spacing: 10) {
                switch request.phase {
                case .permission:
                    if case .log(let entry) = request.intent {
                        Text(entry.summary)
                        Text("Allow Hermie to log this entry in Health.").foregroundStyle(.secondary)
                        CardButton("Allow and log", isPrimary: true, theme: Theme(scheme)) { request.allow(all: false) }
                    } else {
                        let names = WellnessMetric.allCases.filter(request.newReads.contains).map {
                            $0 == .runs ? "workouts and distance" : $0.name.lowercased()
                        }
                        if request.offerBroad {
                            Text(request.sample ? "Choose which sample records to use." : wellnessExplanation)
                            CardButton("Connect Health", isPrimary: true, theme: Theme(scheme)) { request.allow(all: true) }
                            CardButton(names.count == 1 ? "Just \(names[0])" : "Just these records", theme: Theme(scheme)) {
                                request.allow(all: false)
                            }
                        } else {
                            Text("Allow Hermie to read \(names.formatted()) in Health.")
                            CardButton("Allow", isPrimary: true, theme: Theme(scheme)) { request.allow(all: false) }
                        }
                    }
                case .busy:
                    ProgressView(request.progress).controlSize(.small)
                case let .result(text, model):
                    if !request.comparison.isEmpty {
                        Text("Last 7 days vs. the week before").font(.subheadline.weight(.semibold))
                        ForEach(request.comparison) { row in
                            Button { selected = row.metric } label: { comparison(row) }
                                .buttonStyle(.plain)
                                .accessibilityLabel(row.sentence(.weeks) ?? row.metric.name)
                                .accessibilityHint("Shows daily records in Hermie")
                        }
                    } else if case .read(let metrics, let period) = request.intent, period == .weeks || period == .plan {
                        let title = metrics.contains(.runs) ? (metrics.count == 1 ? "Recent runs" : "Health") : "Last 7 full days"
                        Text(request.detail ? "Next week" : title).font(.subheadline.weight(.semibold))
                    }
                    if !text.isEmpty { Text(verbatim: text) }
                    if !request.sample {
                        Text(model ? "On-device AI" : "Health summary · On this device")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                case let .failure(message): Text(message)
                case .logged, .undoFailed:
                    HStack(spacing: 12) {
                        if case .log(let entry) = request.intent {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(request.phase == .logged ? "Logged" : "Couldn’t undo. Check Health.").font(.headline)
                                Text(entry.summary)
                            }
                        }
                        Button("Undo") { request.undo() }.buttonStyle(.glass).fixedSize()
                    }
                case .undone:
                    Label("Entry removed", systemImage: "checkmark")
                    if case .log(let entry) = request.intent { Text(entry.summary).strikethrough().foregroundStyle(.secondary) }
                case .cleared: EmptyView()
                }
            }
            .disabled(request.phase == .permission && request.connecting)
            .padding(14)
            .background(Theme(scheme).bubble, in: .rect(cornerRadius: 20))
            .privacySensitive()
            .sheet(isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
                if let center = request.center, let selected {
                    NavigationStack {
                        WellnessDetail(center: center, initialMetric: selected)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) { Button("Done") { self.selected = nil } }
                            }
                    }
                }
            }
        }
    }

    private func comparison(_ row: WellnessSeries) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(row.metric.name) · \(row.label)").font(.subheadline)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.medium))
            }
            .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { value(row); days(row).frame(minWidth: 108) }
                VStack(alignment: .leading) { value(row); days(row) }
            }
            if row.recent.count != 7 || row.previous.count != 7 {
                Text(row.coverage).font(.footnote).foregroundStyle(Theme(scheme).secondaryText)
            }
        }
        .contentShape(Rectangle())
    }

    private func value(_ row: WellnessSeries) -> some View {
        let detail: String
        if let summary = row.summary, let baseline = row.baseline {
            let change = row.metric.format(abs(summary - baseline))
            detail = row.metric.format(summary) == row.metric.format(baseline) ? "No change" :
                "\(summary > baseline ? "Up" : "Down") \(change) from \(row.metric.format(baseline))"
        } else {
            detail = row.comparison
        }
        return MetricSummary(row.summary.map(row.metric.format) ?? "—", detail: detail)
    }

    private func days(_ row: WellnessSeries) -> some View {
        ReplyBars(Array(row.values.prefix(14)), accent: .pink, previous: 7)
    }
}

struct WellnessSettings: View {
    let center: WellnessCenter

    var body: some View {
        Form {
            Section {
                if center.sample {
                    Label("Sample data", systemImage: "heart.fill")
                } else {
                    Text(wellnessExplanation)
                }
                if center.enabled {
                    NavigationLink("See your week") { WellnessDetail(center: center) }
                }
                if !center.access.covers(.all) {
                    Button(center.enabled ? "Choose more records" : "Connect Health") {
                        Task { await center.connect() }
                    }
                    .disabled(center.connecting)
                }
                if center.enabled { Button("Disconnect Health", role: .destructive) { center.disconnect() } }
                if let message = center.message { Text(message).foregroundStyle(.secondary) }
            } footer: {
                if center.enabled && !center.sample {
                    Text("Disconnecting clears Hermie’s results. Manage access separately in Health under your profile → Apps and Services → Hermie.")
                }
            }
            Section("Try in a bot chat") {
                Text("Compare my sleep and workouts this week with last week.")
                Text("Make a plan based on my sleep.")
                Text("Log 500 mL of water.")
                Text("Log 520 calories and 31 g protein.")
            }
        }
        .navigationTitle("Health")
    }
}

struct WellnessSpace: View {
    @Environment(\.colorScheme) private var scheme
    let center: WellnessCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "heart.fill").foregroundStyle(.pink)
                Text("Health").font(.headline)
                Spacer()
                if center.sample { Text("Sample").font(.caption).foregroundStyle(.secondary) }
            }
            if let row = center.report?.available.first(where: { $0.summary != nil }), let summary = row.summary {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .bottom, spacing: 20) {
                        headline(row, summary)
                        trend(row).frame(minWidth: 84)
                    }
                    VStack(alignment: .leading) { headline(row, summary); trend(row) }
                }
                Text(row.comparison).font(.subheadline).foregroundStyle(.secondary)
            } else if let today = center.report?.available.first, let value = today.values[14] {
                Text(today.metric == .sleep ? "Sleep last night" : "\(today.metric.name) today").foregroundStyle(.secondary)
                Text(today.metric.format(value)).font(.title.bold())
            } else {
                WellnessEmpty(center: center)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Theme(scheme).bubble, in: .rect(cornerRadius: 26))
        .overlay { RoundedRectangle(cornerRadius: 26).strokeBorder(Theme(scheme).bubbleEdge) }
        .accessibilityElement(children: .combine)
        .privacySensitive()
    }

    private func headline(_ row: WellnessSeries, _ summary: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(row.metric.name) · 7-day \(row.metric.totalsWeek ? "total" : "average")")
                .font(.subheadline).foregroundStyle(.secondary)
            Text(row.metric.format(summary)).font(.title.bold()).monospacedDigit()
        }
    }

    private func trend(_ row: WellnessSeries) -> some View {
        Chart(7..<14, id: \.self) { day in
            if let value = row.values[day] {
                BarMark(x: .value("Day", Double(day)), y: .value(row.metric.name, value))
                    .cornerRadius(4).foregroundStyle(.pink)
            }
        }
        .chartXScale(domain: 6.5...13.5)
        .chartXAxis(.hidden).chartYAxis(.hidden)
        .frame(height: 48).accessibilityHidden(true)
    }
}

private struct WellnessEmpty: View {
    let center: WellnessCenter

    var body: some View {
        if center.loading { ProgressView("Checking Health…") }
        else if let message = center.message { Text(message) }
        else if center.access.reads.isEmpty { Text("Choose records to see your week.").foregroundStyle(.secondary) }
        else { Text("No recent records to show. Check Hermie’s access in Health.").foregroundStyle(.secondary) }
    }
}

struct WellnessDetail: View {
    @Environment(\.colorScheme) private var scheme
    let center: WellnessCenter
    @State private var metric: WellnessMetric

    init(center: WellnessCenter, initialMetric: WellnessMetric = .sleep) {
        self.center = center
        _metric = State(initialValue: initialMetric)
    }

    @State private var selectedDay: Double?
    private var selection: Int? { selectedDay.map { Int($0.rounded()) } }
    @State private var plan: WellnessRequest?
    @State private var position = ScrollPosition()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let report = center.report, let row = report.available.first(where: { $0.metric == metric }) ?? report.available.first {
                    if row.summary != nil || row.baseline != nil {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Last 7 full days · \(row.label)").font(.subheadline).foregroundStyle(.secondary)
                            if let summary = row.summary { Text(row.metric.format(summary)).font(.largeTitle.bold()) }
                            Text(row.comparison).font(.headline)
                        }
                        plot(row)
                        if row.metric == .runs, let runs = report.runComparison { Text(runs) }
                        if let overlap = report.overlap(for: row.metric) {
                            Text(overlap)
                        }
                        if let plan, plan.phase != .cleared, plan.needed.reads.contains(row.metric) {
                            WellnessCard(request: plan)
                                .onChange(of: plan.phase, initial: true) {
                                    if case .result = plan.phase {
                                        withAnimation(reduceMotion ? nil : .snappy) { position.scrollTo(edge: .bottom) }
                                    }
                                }
                        } else {
                            Button("Suggest a plan") { plan = center.plan(for: row.metric) }
                                .buttonStyle(.glass)
                        }
                    } else if let today = row.values[14] {
                        LabeledContent(row.metric == .sleep ? "Last night" : "Today", value: row.metric.format(today))
                    }
                } else {
                    WellnessEmpty(center: center)
                }
                if !center.access.covers(.all) {
                    Button(center.access.reads.isEmpty ? "Choose records" : "Choose more records") { Task { await center.connect() } }.disabled(center.connecting)
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .background(Theme(scheme).canvas)
        .scrollPosition($position)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let report = center.report, let row = report.available.first(where: { $0.metric == metric }) ?? report.available.first {
                HStack {
                    if report.available.count > 1 {
                        Menu {
                            Picker("Measure", selection: Binding(get: { row.metric }, set: {
                                metric = $0
                                selectedDay = nil
                                plan = nil
                                position.scrollTo(edge: .top)
                            })) {
                                ForEach(report.available) { item in Text(item.metric.name).tag(item.metric) }
                            }
                        } label: {
                            HStack {
                                Text(row.metric.name).font(.title2.bold())
                                Image(systemName: "chevron.down").font(.subheadline.bold()).foregroundStyle(.secondary)
                            }.foregroundStyle(.primary).frame(minHeight: 44)
                        }
                    } else {
                        Text(row.metric.name).font(.title2.bold())
                    }
                    Spacer()
                    if center.sample { Text("Sample").font(.subheadline).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: 640)
                .padding(.horizontal, 20)
                .padding(.top, 6)
                .frame(maxWidth: .infinity)
                .background(Theme(scheme).canvas)
            }
        }
        .navigationTitle("Health")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { center.refresh() }
        .privacySensitive()
    }

    @ViewBuilder private func plot(_ row: WellnessSeries) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if let selection, (0..<14).contains(selection) {
                Text("\(row.window.dates[selection].formatted(.dateTime.month().day())) · \(row.values[selection].map(row.metric.format) ?? "No record")")
            } else {
                Text("Last 14 full days · Drag to explore").foregroundStyle(.secondary)
            }
            Chart(0..<14, id: \.self) { day in
                if day == 7 { RuleMark(x: .value("Week", 6.5)).foregroundStyle(Color.secondary.opacity(0.35)) }
                if let value = row.values[day] {
                    BarMark(x: .value("Day", Double(day)), y: .value(row.metric.name, value))
                        .cornerRadius(5)
                        .foregroundStyle(day < 7 ? Color.secondary.opacity(0.45) : Color.pink)
                        .opacity(selection == nil || selection == day ? 1 : 0.45)
                        .accessibilityLabel(row.window.dates[day].formatted(.dateTime.month().day()))
                        .accessibilityValue(row.metric.format(value))
                }
            }
            .chartXScale(domain: -0.5...13.5)
            .chartXSelection(value: $selectedDay)
            .chartXAxis {
                AxisMarks(values: [0.0, 7.0, 13.0]) { tick in
                    if let index = tick.as(Double.self).map({ Int($0) }) {
                        AxisValueLabel { Text(row.window.dates[index].formatted(.dateTime.month().day())) }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 3)) { tick in
                    AxisGridLine()
                    if let value = tick.as(Double.self) {
                        AxisValueLabel { Text(row.metric.format(value)) }
                    }
                }
            }
            .frame(height: 175)
            HStack {
                Circle().fill(.pink).frame(width: 9, height: 9)
                LabeledContent("Last 7 days", value: row.summary.map(row.metric.format) ?? "—")
            }
            HStack {
                Circle().fill(.secondary.opacity(0.45)).frame(width: 9, height: 9)
                LabeledContent("Week before", value: row.baseline.map(row.metric.format) ?? "—")
            }
            if let today = row.values[14] {
                LabeledContent(row.metric == .sleep ? "Last night" : "Today", value: row.metric.format(today))
                    .padding(.top, 4)
            }
            Text(row.coverage).font(.footnote).foregroundStyle(.secondary)
        }
        .monospacedDigit()
    }
}
