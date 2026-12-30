import Foundation
import HealthKit

/// Only write authorization and mutations are exposed. No HealthKit query or read permission.
protocol HealthKitWriting {
    var available: Bool { get }
    func status(for kind: HealthExportKind) -> HKAuthorizationStatus
    func requestAuthorization() async throws
    func save(_ sample: HealthExportSample, version: Int) async throws
    func delete(identifier: String, kind: HealthExportKind) async throws
    var workoutAuthorized: Bool { get }
    func saveWorkout(identifier: String, sport: String, start: Date, end: Date, activeSeconds: Int, energyKcal: Int?, distanceMeters: Int?, heartRate: [(Date, Int)], version: Int) async throws
}

struct HealthKitWriter: HealthKitWriting {
    private let store = HKHealthStore()
    var available: Bool { HKHealthStore.isHealthDataAvailable() }

    private func type(_ kind: HealthExportKind) -> HKSampleType {
        switch kind {
        case .steps: HKQuantityType(.stepCount)
        case .heartRate: HKQuantityType(.heartRate)
        case .restingHeartRate: HKQuantityType(.restingHeartRate)
        case .oxygen: HKQuantityType(.oxygenSaturation)
        case .sleep: HKCategoryType(.sleepAnalysis)
        }
    }

    func status(for kind: HealthExportKind) -> HKAuthorizationStatus {
        store.authorizationStatus(for: type(kind))
    }

    func requestAuthorization() async throws {
        var share: Set<HKSampleType> = Set(HealthExportKind.allCases.map(type))
        share.insert(HKObjectType.workoutType())
        share.insert(HKQuantityType(.activeEnergyBurned))
        try await store.requestAuthorization(toShare: share, read: [])
    }

    var workoutAuthorized: Bool { store.authorizationStatus(for: HKObjectType.workoutType()) == .sharingAuthorized }

    func saveWorkout(identifier: String, sport: String, start: Date, end: Date, activeSeconds: Int, energyKcal: Int?, distanceMeters: Int?, heartRate: [(Date, Int)], version: Int) async throws {
        guard start < end, version > 0 else { throw WriterError.invalidSample }
        let elapsed = end.timeIntervalSince(start)
        let duration = activeSeconds > 0 ? min(TimeInterval(activeSeconds), elapsed) : elapsed
        let metadata: [String: Any] = [HKMetadataKeySyncIdentifier: identifier, HKMetadataKeySyncVersion: version]
        let energy = energyKcal.flatMap { $0 > 0 ? HKQuantity(unit: .kilocalorie(), doubleValue: Double($0)) : nil }
        let distance = distanceMeters.flatMap { $0 > 0 ? HKQuantity(unit: .meter(), doubleValue: Double($0)) : nil }
        let workout = HKWorkout(activityType: Self.activityType(for: sport), start: start, end: end,
                                duration: duration, totalEnergyBurned: energy,
                                totalDistance: distance, metadata: metadata)
        try await store.save(workout)
        var associated: [HKSample] = []
        if let kcal = energyKcal, kcal > 0 {
            let energyMeta: [String: Any] = [HKMetadataKeySyncIdentifier: identifier + ".energy", HKMetadataKeySyncVersion: version]
            associated.append(HKQuantitySample(type: HKQuantityType(.activeEnergyBurned),
                                               quantity: HKQuantity(unit: .kilocalorie(), doubleValue: Double(kcal)),
                                               start: start, end: end, metadata: energyMeta))
        }
        let bpm = HKUnit.count().unitDivided(by: .minute())
        for (ts, value) in heartRate where ValidRange.heartRate.contains(value) {
            let hrMeta: [String: Any] = [HKMetadataKeySyncIdentifier: identifier + ".hr.\(Int64(ts.timeIntervalSince1970.rounded()))", HKMetadataKeySyncVersion: version]
            associated.append(HKQuantitySample(type: HKQuantityType(.heartRate),
                                               quantity: HKQuantity(unit: bpm, doubleValue: Double(value)),
                                               start: ts, end: ts, metadata: hrMeta))
        }
        if !associated.isEmpty {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                store.add(associated, to: workout) { _, error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
        }
    }

    static func activityType(for sport: String) -> HKWorkoutActivityType {
        switch sport {
        case "elliptical": return .elliptical
        case "outdoor_running", "treadmill": return .running
        case "outdoor_walking_v1", "outdoor_walking_v2": return .walking
        case "indoor_cycling", "outdoor_cycling", "outdoor_cycling_v2": return .cycling
        case "pool_swimming": return .swimming
        case "rowing": return .rowing
        case "jump_roping": return .jumpRope
        case "hiit": return .highIntensityIntervalTraining
        default: return .other
        }
    }

    enum WriterError: Error { case invalidSample }

    func save(_ sample: HealthExportSample, version: Int) async throws {
        guard version > 0, sample.start <= sample.end else { throw WriterError.invalidSample }
        let metadata: [String: Any] = [HKMetadataKeySyncIdentifier: sample.identifier,
                                       HKMetadataKeySyncVersion: version]
        let object: HKSample
        switch sample.kind {
        case .steps:
            guard sample.value > 0, sample.start < sample.end else { throw WriterError.invalidSample }
            object = HKQuantitySample(type: HKQuantityType(.stepCount), quantity: HKQuantity(unit: .count(), doubleValue: Double(sample.value)),
                                      start: sample.start, end: sample.end, metadata: metadata)
        case .heartRate, .restingHeartRate:
            guard ValidRange.heartRate.contains(sample.value) else { throw WriterError.invalidSample }
            let unit = HKUnit.count().unitDivided(by: .minute())
            object = HKQuantitySample(type: sample.kind == .heartRate ? HKQuantityType(.heartRate) : HKQuantityType(.restingHeartRate), quantity: HKQuantity(unit: unit, doubleValue: Double(sample.value)),
                                      start: sample.start, end: sample.end, metadata: metadata)
        case .oxygen:
            guard ValidRange.spo2.contains(sample.value) else { throw WriterError.invalidSample }
            object = HKQuantitySample(type: HKQuantityType(.oxygenSaturation), quantity: HKQuantity(unit: .percent(), doubleValue: Double(sample.value) / 100),
                                      start: sample.start, end: sample.end, metadata: metadata)
        case .sleep:
            guard sample.start < sample.end, let rawStage = UInt8(exactly: sample.value),
                  let stage = StageKind(rawValue: rawStage) else { throw WriterError.invalidSample }
            let value: HKCategoryValueSleepAnalysis
            switch stage {
            case .awake: value = .awake
            case .light: value = .asleepCore
            case .deep: value = .asleepDeep
            case .rem: value = .asleepREM
            case .unknown, .notSleep: throw WriterError.invalidSample
            }
            object = HKCategorySample(type: HKCategoryType(.sleepAnalysis), value: value.rawValue,
                                      start: sample.start, end: sample.end, metadata: metadata)
        }
        try await store.save(object)
    }

    func delete(identifier: String, kind: HealthExportKind) async throws {
        guard identifier.hasPrefix("freeband.v1.") else { throw WriterError.invalidSample }
        let predicate = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncIdentifier, allowedValues: [identifier])
        _ = try await store.deleteObjects(of: type(kind), predicate: predicate)
    }
}
