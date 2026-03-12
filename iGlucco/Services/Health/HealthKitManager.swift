// iGlucco - iOS/Mac CGM Monitor
// Services/Health/HealthKitManager.swift
// HealthKit integration for reading/writing blood glucose data

import Foundation
import HealthKit
import Combine

/// Manages HealthKit integration for blood glucose data.
/// Reads glucose from other apps and writes iGlucco readings to Health.
@MainActor
final class HealthKitManager: ObservableObject {
    // MARK: - Published State

    @Published var isAuthorized: Bool = false
    @Published var isAvailable: Bool = false

    // MARK: - Private

    private let healthStore: HKHealthStore?
    private let glucoseType = HKObjectType.quantityType(forIdentifier: .bloodGlucose)!
    private let defaults = UserDefaults.standard

    // MARK: - Init

    init() {
        if HKHealthStore.isHealthDataAvailable() {
            healthStore = HKHealthStore()
            isAvailable = true
        } else {
            healthStore = nil
            isAvailable = false
        }
    }

    // MARK: - Authorization

    func requestAuthorization() async -> Bool {
        guard let store = healthStore else { return false }

        let typesToShare: Set<HKSampleType> = [glucoseType]
        let typesToRead: Set<HKObjectType> = [glucoseType]

        do {
            try await store.requestAuthorization(toShare: typesToShare, read: typesToRead)
            isAuthorized = true
            return true
        } catch {
            print("HealthKit authorization failed: \(error)")
            isAuthorized = false
            return false
        }
    }

    // MARK: - Write Glucose

    /// Write a glucose reading to HealthKit.
    /// Value must be in mg/dL.
    func writeGlucose(valueMgdl: Float, timestamp: Date) async {
        guard let store = healthStore, isAuthorized else { return }
        guard defaults.bool(forKey: "healthkit_write_enabled") else { return }

        let quantity = HKQuantity(unit: .gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci)),
                                   doubleValue: Double(valueMgdl))
        let sample = HKQuantitySample(
            type: glucoseType,
            quantity: quantity,
            start: timestamp,
            end: timestamp,
            metadata: [
                HKMetadataKeyWasUserEntered: false,
                "source": "iGlucco CGM"
            ]
        )

        do {
            try await store.save(sample)
        } catch {
            print("Failed to write glucose to HealthKit: \(error)")
        }
    }

    // MARK: - Read Glucose

    /// Read glucose data from HealthKit for a given time range.
    /// Returns values in mg/dL.
    func readGlucose(since startDate: Date, limit: Int = 1000) async -> [(timestamp: Date, valueMgdl: Float)] {
        guard let store = healthStore, isAuthorized else { return [] }
        guard defaults.bool(forKey: "healthkit_enabled") else { return [] }

        let predicate = HKQuery.predicateForSamples(
            withStart: startDate,
            end: Date(),
            options: .strictStartDate
        )

        let sortDescriptor = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)

        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: glucoseType,
                predicate: predicate,
                limit: limit,
                sortDescriptors: [sortDescriptor]
            ) { _, samples, error in
                guard let samples = samples as? [HKQuantitySample], error == nil else {
                    continuation.resume(returning: [])
                    return
                }

                let mgdlUnit = HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci))
                let readings = samples.map { sample in
                    (
                        timestamp: sample.startDate,
                        valueMgdl: Float(sample.quantity.doubleValue(for: mgdlUnit))
                    )
                }
                continuation.resume(returning: readings)
            }

            store.execute(query)
        }
    }

    // MARK: - Observe New Readings

    /// Start observing HealthKit for new glucose readings from other apps.
    func startObserving(onNewReading: @escaping (Date, Float) -> Void) {
        guard let store = healthStore, isAuthorized else { return }

        let query = HKObserverQuery(sampleType: glucoseType, predicate: nil) { [weak self] _, completionHandler, error in
            guard error == nil else {
                completionHandler()
                return
            }

            // Fetch the latest reading
            Task { @MainActor in
                let since = Date().addingTimeInterval(-300) // Last 5 minutes
                let readings = await self?.readGlucose(since: since, limit: 1) ?? []
                if let latest = readings.last {
                    onNewReading(latest.timestamp, latest.valueMgdl)
                }
            }

            completionHandler()
        }

        store.execute(query)

        // Enable background delivery
        store.enableBackgroundDelivery(for: glucoseType, frequency: .immediate) { success, error in
            if let error = error {
                print("HealthKit background delivery failed: \(error)")
            }
        }
    }
}
