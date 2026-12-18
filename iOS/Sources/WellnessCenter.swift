import Foundation
import Observation

@MainActor @Observable
final class WellnessCenter {
    let sample: Bool
    var valid: @MainActor () -> Bool = { false }
    var scope = "" {
        didSet {
            guard oldValue != scope else { return }
            cancelAll()
            entries.removeAll()
            access = sample ? .all : WellnessAccess()
        }
    }
    private(set) var access: WellnessAccess
    var enabled: Bool { access.enabled }
    private(set) var report: WellnessReport?
    private(set) var connecting = false
    private(set) var message: String?
    private(set) var loading = false

    @ObservationIgnored private var entries: [UUID: WellnessEntry] = [:]
    @ObservationIgnored private var requests = NSHashTable<WellnessRequest>.weakObjects()
    @ObservationIgnored private var update: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    private var key: String { "wellness.access.\(scope)" }

    init(sample: Bool) {
        self.sample = sample
        access = sample ? .all : WellnessAccess()
    }

    static func matches(_ words: String) -> Bool { WellnessIntent.parse(words) != nil }

    func begin(_ words: String) -> WellnessRequest {
        makeRequest(words, intent: WellnessIntent.parse(words), detail: false)
    }

    func plan(for metric: WellnessMetric) -> WellnessRequest {
        makeRequest("Help me plan next week based on my \(metric.name)", intent: .read([metric], .plan), detail: true)
    }

    private func makeRequest(_ words: String, intent: WellnessIntent?, detail: Bool) -> WellnessRequest {
        let request = WellnessRequest(center: self, words: words, intent: intent, generation: generation, detail: detail)
        guard current(generation) else { request.clear(); return request }
        requests.add(request)
        request.start()
        return request
    }

    fileprivate func current(_ ticket: Int) -> Bool {
        generation == ticket && !Task.isCancelled && valid() && (sample || !scope.isEmpty)
    }

    func cancelAll() {
        generation += 1
        for request in requests.allObjects { request.clear() }
        requests.removeAllObjects()
        update?.cancel()
        update = nil
        loading = false
        connecting = false
        report = nil
        message = nil
    }

    func disconnect() {
        cancelAll()
        entries.removeAll()
        access = WellnessAccess()
        if !sample && !scope.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
    }

    func connect() async {
        let ticket = generation
        guard current(ticket), !connecting else { return }
        do {
            try await grant(.all, ticket: ticket)
        } catch is CancellationError {
        } catch {
            guard current(ticket) else { return }
            message = "Couldn’t connect. Check that Health is available on this device."
        }
    }

    fileprivate func grant(_ requested: WellnessAccess, ticket: Int) async throws {
        guard current(ticket) else { throw CancellationError() }
        guard !connecting else { throw WellnessStore.Failure.unavailable }
        connecting = true
        defer { if generation == ticket { connecting = false } }
        if !sample {
            guard let store = WellnessStore() else { throw WellnessStore.Failure.unavailable }
            try await store.request(requested) { self.current(ticket) }
            guard current(ticket) else { throw CancellationError() }
        }
        access.include(requested)
        if !sample { UserDefaults.standard.set(try JSONEncoder().encode(access), forKey: key) }
        refresh()
    }

    func refresh() {
        guard current(generation) else { return }
        if !sample {
            let data = UserDefaults.standard.data(forKey: key)
            access = data.flatMap { try? JSONDecoder().decode(WellnessAccess.self, from: $0) } ?? WellnessAccess()
        }
        update?.cancel()
        report = nil
        message = nil
        loading = false
        guard enabled else { return }
        let ticket = generation
        loading = true
        update = Task { [weak self] in
            guard let self, current(ticket) else { return }
            defer { if current(ticket) { loading = false } }
            do {
                let result = try await read(access.reads, ticket: ticket)
                guard current(ticket) else { return }
                report = result
            } catch {
                if current(ticket) { message = "Couldn’t refresh Health. Try again with your device unlocked." }
            }
        }
    }

    fileprivate func read(_ metrics: Set<WellnessMetric>, ticket: Int) async throws -> WellnessReport {
        guard current(ticket), metrics.isSubset(of: access.reads) else { throw CancellationError() }
        let window = WellnessWindow()
        if sample { return .sample(metrics, entries: Array(entries.values), window: window) }
        guard let store = WellnessStore() else { throw WellnessStore.Failure.unavailable }
        return try await store.read(metrics, window: window) { self.current(ticket) }
    }

    fileprivate enum Receipt { case sample(UUID), saved(WellnessStore.Receipt) }

    fileprivate func log(_ entry: WellnessEntry, ticket: Int) async throws -> Receipt {
        guard current(ticket), Set(entry.amounts.keys).isSubset(of: access.writes) else { throw CancellationError() }
        if sample {
            let id = UUID()
            entries[id] = entry
            return .sample(id)
        }
        guard let store = WellnessStore() else { throw WellnessStore.Failure.unavailable }
        return .saved(try await store.log(entry))
    }

    fileprivate func undo(_ receipt: Receipt, ticket: Int) async throws {
        guard current(ticket) else { throw CancellationError() }
        switch receipt {
        case let .sample(id): entries[id] = nil
        case let .saved(saved):
            guard !sample, let store = WellnessStore() else { throw WellnessStore.Failure.unavailable }
            try await store.undo(saved)
        }
    }
}

@MainActor @Observable
final class WellnessRequest {
    enum Phase: Equatable {
        case permission, busy, result(String, Bool), failure(String), logged, undoFailed, undone, cleared
    }
    private(set) var phase = Phase.cleared
    private(set) var intent: WellnessIntent?
    private var words: String
    private(set) weak var center: WellnessCenter?
    private(set) var comparison: [WellnessSeries] = []
    private let ticket: Int
    let detail: Bool
    var sample: Bool { center?.sample == true }
    var progress: String {
        if receipt != nil { return "Removing entry…" }
        if case .log = intent { return "Saving to Health…" }
        return "Checking Health…"
    }
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var receipt: WellnessCenter.Receipt?

    fileprivate init(center: WellnessCenter, words: String, intent: WellnessIntent?, generation: Int, detail: Bool) {
        self.detail = detail
        self.center = center
        self.words = words
        self.intent = intent
        ticket = generation
    }

    var needed: WellnessAccess {
        switch intent {
        case let .read(metrics, _): WellnessAccess(reads: metrics)
        case let .log(entry): WellnessAccess(writes: Set(entry.amounts.keys))
        default: WellnessAccess()
        }
    }
    var newReads: Set<WellnessMetric> {
        let new = needed.reads.subtracting(center?.access.reads ?? [])
        return new.isEmpty ? needed.reads : new
    }
    var offerBroad: Bool { center?.enabled == false }
    var connecting: Bool { center?.connecting == true }

    fileprivate func start() {
        guard let center, center.current(ticket) else { return }
        guard needed.enabled else {
            phase = .failure("Include exact amounts, like “Log 300 mL of water” or “Log 420 calories and 20 g protein”.")
            return
        }
        if center.access.covers(needed) { run(authorizing: nil) }
        else { phase = .permission }
    }

    func allow(all: Bool) {
        guard phase == .permission, !connecting else { return }
        run(authorizing: all ? .all : needed)
    }

    private func run(authorizing access: WellnessAccess?) {
        guard let center, center.current(ticket) else { return }
        phase = .busy
        task = Task {
            do {
                if let access { try await center.grant(access, ticket: ticket) }
                guard center.current(ticket) else { return }
                switch intent {
                case let .read(metrics, period):
                    let report = try await center.read(metrics, ticket: ticket)
                    guard center.current(ticket) else { return }
                    let interpret = !center.sample && (period == .weeks || period == .plan)
                    let insight = interpret ? await WellnessAnalysis.interpret(words, report: report, plan: period == .plan) : nil
                    guard center.current(ticket) else { return }
                    let rows = report.series.filter { $0.summary != nil }
                    if period == .weeks, !detail, report.runComparison == nil, (1...3).contains(rows.count),
                       rows.count == metrics.count {
                        comparison = rows
                        let note = [report.overlap, insight].compactMap { $0 }.joined(separator: "\n\n")
                        phase = .result(note, insight != nil)
                    } else {
                        phase = .result(report.answer(period, interpretation: insight, detail: detail), insight != nil)
                    }
                case let .log(entry):
                    let saved = try await center.log(entry, ticket: ticket)
                    guard center.current(ticket) else { return }
                    receipt = saved
                    phase = .logged
                    center.refresh()
                default: break
                }
            } catch {
                guard center.current(ticket) else { return }
                if case .log = intent {
                    phase = .failure("Couldn’t log this entry. Check Hermie’s write access in Health.")
                } else {
                    phase = .failure("Couldn’t check Health. Try again with your device unlocked.")
                }
            }
        }
    }

    func undo() {
        guard let receipt, let center, center.current(ticket), phase == .logged || phase == .undoFailed else { return }
        phase = .busy
        task = Task {
            do {
                try await center.undo(receipt, ticket: ticket)
                guard center.current(ticket) else { return }
                self.receipt = nil
                phase = .undone
                center.refresh()
            } catch {
                if center.current(ticket) { phase = .undoFailed }
            }
        }
    }

    func settled() async { await task?.value }

    fileprivate func clear() {
        task?.cancel()
        task = nil
        words = ""
        intent = nil
        receipt = nil
        comparison = []
        phase = .cleared
    }
}
