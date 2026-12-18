import Foundation
import HealthKit

private extension WellnessMetric {
    var quantity: (HKQuantityType, HKUnit)? {
        let bpm = HKUnit.count().unitDivided(by: .minute())
        switch self {
        case .sleep, .workouts, .runs: return nil
        case .steps: return (.init(.stepCount), .count())
        case .distance: return (.init(.distanceWalkingRunning), .meterUnit(with: .kilo))
        case .activeEnergy: return (.init(.activeEnergyBurned), .kilocalorie())
        case .exercise: return (.init(.appleExerciseTime), .minute())
        case .restingHeart: return (.init(.restingHeartRate), bpm)
        case .heart: return (.init(.heartRate), bpm)
        case .variability: return (.init(.heartRateVariabilitySDNN), .secondUnit(with: .milli))
        case .water: return (.init(.dietaryWater), .literUnit(with: .milli))
        case .calories: return (.init(.dietaryEnergyConsumed), .kilocalorie())
        case .protein: return (.init(.dietaryProtein), .gram())
        case .carbs: return (.init(.dietaryCarbohydrates), .gram())
        case .fat: return (.init(.dietaryFatTotal), .gram())
        case .fiber: return (.init(.dietaryFiber), .gram())
        }
    }

    static func readTypes(_ metrics: Set<Self>) -> Set<HKObjectType> {
        var types = Set<HKObjectType>(metrics.map(\.type))
        if metrics.contains(.runs) { types.insert(WellnessMetric.distance.type) }
        return types
    }

    var type: HKSampleType {
        if let quantity { return quantity.0 }
        if self == .sleep { return HKCategoryType(.sleepAnalysis) }
        return HKWorkoutType.workoutType()
    }
}

struct WellnessAccess: Codable, Equatable {
    var reads: Set<WellnessMetric> = []
    var writes: Set<WellnessMetric> = []

    static let all = Self(reads: Set(WellnessMetric.allCases), writes: WellnessMetric.nutrition)
    var enabled: Bool { !reads.isEmpty || !writes.isEmpty }

    func covers(_ other: Self) -> Bool {
        reads.isSuperset(of: other.reads) && writes.isSuperset(of: other.writes)
    }

    mutating func include(_ other: Self) {
        reads.formUnion(other.reads)
        writes.formUnion(other.writes)
    }
}

@MainActor
final class WellnessStore {
    enum Failure: Error { case unavailable, cannotWrite, tooManyRecords }
    private let store: HKHealthStore

    init?() {
        guard HKHealthStore.isHealthDataAvailable() else { return nil }
        store = HKHealthStore()
    }

    // Completion records which choices were presented. It reveals nothing
    // about which records can be read. Never prompt from refresh or retry.
    func request(_ access: WellnessAccess, valid: () -> Bool) async throws {
        let reads = WellnessMetric.readTypes(access.reads)
        let writes = Set(access.writes.intersection(WellnessMetric.nutrition).map(\.type))
        let status = try await store.statusForAuthorizationRequest(toShare: writes, read: reads)
        guard valid() else { throw CancellationError() }
        switch status {
        case .unnecessary: return
        case .shouldRequest: try await store.requestAuthorization(toShare: writes, read: reads)
        default: throw Failure.unavailable
        }
    }

    struct Receipt {
        fileprivate let samples: [HKQuantitySample]
    }

    func log(_ entry: WellnessEntry) async throws -> Receipt {
        let now = Date.now
        let samples = try entry.amounts.map { metric, amount in
            guard WellnessMetric.nutrition.contains(metric), let (type, unit) = metric.quantity,
                  store.authorizationStatus(for: type) == .sharingAuthorized else { throw Failure.cannotWrite }
            return HKQuantitySample(type: type, quantity: HKQuantity(unit: unit, doubleValue: amount),
                                    start: now, end: now, metadata: [HKMetadataKeyWasUserEntered: true])
        }
        try await store.save(samples)
        return Receipt(samples: samples)
    }

    func undo(_ receipt: Receipt) async throws {
        try await store.delete(receipt.samples)
    }

    func read(_ metrics: Set<WellnessMetric>, window: WellnessWindow, valid: () -> Bool) async throws -> WellnessReport {
        guard !metrics.isEmpty else { return WellnessReport(series: []) }
        let dates = try await store.earliestAuthorizedSampleDate(for: WellnessMetric.readTypes(metrics))
        guard valid() else { throw CancellationError() }
        let earliest = store.earliestPermittedSampleDate()
        var rows = [WellnessSeries]()
        var runs = [WellnessRun]()
        for metric in WellnessMetric.allCases where metrics.contains(metric) {
            guard valid() else { throw CancellationError() }
            let floor = max(earliest, dates[metric.type] ?? .distantPast)
            var workouts = [HKWorkout]()
            let values = try await read(metric, window: window, floor: floor, workouts: &workouts)
            if metric == .runs {
                let distanceStart = max(earliest, dates[WellnessMetric.distance.type] ?? .distantPast)
                for run in workouts.suffix(2).reversed() {
                    guard valid() else { throw CancellationError() }
                    var distance: Double?
                    if run.startDate >= distanceStart {
                        let type = HKQuantityType(.distanceWalkingRunning)
                        let filter = HKQuery.predicateForObjects(from: run)
                        let query = HKStatisticsQueryDescriptor(predicate: .quantitySample(type: type, predicate: filter), options: .cumulativeSum)
                        let statistics = try? await query.result(for: store)
                        distance = statistics?.sumQuantity()?.doubleValue(for: .meterUnit(with: .kilo))
                    }
                    runs.append(WellnessRun(seconds: run.duration, kilometers: distance))
                }
            }
            guard valid() else { throw CancellationError() }
            rows.append(.init(metric: metric, window: window, values: values))
        }
        return WellnessReport(series: rows, runs: runs)
    }

    private func read(_ metric: WellnessMetric, window: WellnessWindow, floor: Date, workouts: inout [HKWorkout]) async throws -> [Double?] {
        let dates = window.dates
        var values = [Double?](repeating: nil, count: dates.count)
        let start = max(metric == .sleep ? window.night(0).start : window.start, floor)
        guard start < window.now else { return values }
        let range = HKQuery.predicateForSamples(withStart: start, end: window.now, options: [.strictStartDate, .strictEndDate])

        if let (type, unit) = metric.quantity {
            let average = type.aggregationStyle != .cumulative
            let query = HKStatisticsCollectionQueryDescriptor(
                predicate: .quantitySample(type: type, predicate: range),
                options: average ? .discreteAverage : .cumulativeSum,
                anchorDate: dates[0], intervalComponents: DateComponents(day: 1)
            )
            let collection = try await query.result(for: store)
            for (index, day) in dates.enumerated() where day >= floor {
                guard let stats = collection.statistics(for: day) else { continue }
                let quantity = average ? stats.averageQuantity() : stats.sumQuantity()
                if let amount = quantity?.doubleValue(for: unit), amount.isFinite, amount >= 0 {
                    values[index] = amount
                }
            }
        } else if metric == .sleep {
            let query = HKSampleQueryDescriptor(predicates: [.categorySample(type: .init(.sleepAnalysis), predicate: range)], sortDescriptors: [], limit: 10_001)
            let records = try await query.result(for: store)
            guard records.count <= 10_000 else { throw Failure.tooManyRecords }
            let asleep = records.compactMap { sample -> DateInterval? in
                guard let stage = HKCategoryValueSleepAnalysis(rawValue: sample.value),
                      HKCategoryValueSleepAnalysis.allAsleepValues.contains(stage),
                      sample.endDate > sample.startDate else { return nil }
                return DateInterval(start: sample.startDate, end: sample.endDate)
            }
            for index in dates.indices where window.night(index).start >= floor {
                values[index] = WellnessWindow.sleepMinutes(asleep, during: window.night(index))
            }
        } else {
            let filter = metric == .runs
                ? NSCompoundPredicate(andPredicateWithSubpredicates: [range, HKQuery.predicateForWorkouts(with: .running)])
                : range
            let query = HKSampleQueryDescriptor(predicates: [.workout(filter)], sortDescriptors: [SortDescriptor(\.startDate)], limit: 1001)
            let records = try await query.result(for: store)
            guard records.count <= 1000 else { throw Failure.tooManyRecords }
            var through = start
            for record in records where record.duration.isFinite && record.duration > 0 {
                // Skip overlapping imports rather than counting an activity twice.
                guard record.startDate >= through,
                      let index = dates.firstIndex(of: window.calendar.startOfDay(for: record.startDate)),
                      dates[index] >= floor else { continue }
                if metric == .runs { workouts.append(record) }
                through = record.endDate
                values[index] = (values[index] ?? 0) + record.duration / 60
            }
        }
        return values
    }
}
