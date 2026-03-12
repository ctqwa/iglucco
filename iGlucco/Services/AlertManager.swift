// iGlucco - iOS/Mac CGM Monitor
// Services/AlertManager.swift
// Local notification scheduling, alert sound playback, and snooze management

import Foundation
import UserNotifications
import Combine
#if canImport(AVFoundation)
import AVFoundation
#endif

/// Manages local notifications and alert sounds for glucose alerts.
/// Evaluates current glucose state, fires notifications, respects snooze, and plays alert sounds.
@MainActor
final class AlertManager: ObservableObject {
    // MARK: - Published State

    @Published var pendingAlerts: [ActiveAlert] = []
    @Published var isNotificationAuthorized: Bool = false

    // MARK: - Private

    private var snoozeStates: [AlertType: Date] = [:]  // alertType -> snoozedUntil
    private var lastFiredAlerts: [AlertType: Date] = [:] // debounce: alertType -> lastFired
    private var alertConfigs: [AlertConfig] = AlertConfig.defaults
    #if canImport(AVFoundation)
    private var audioPlayer: AVAudioPlayer?
    #endif
    private let defaults = UserDefaults.standard

    // MARK: - Init

    init() {
        loadSnoozeStates()
        loadAlertConfigs()
        requestNotificationPermission()
    }

    // MARK: - Notification Permission

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge, .criticalAlert]) { [weak self] granted, error in
            Task { @MainActor in
                self?.isNotificationAuthorized = granted
                if let error = error {
                    print("Notification auth error: \(error)")
                }
            }
        }
    }

    // MARK: - Evaluate Alerts

    /// Evaluate current glucose state and fire alerts as needed.
    /// Called each time a new reading arrives.
    func evaluate(glucoseValue: Float, rate: Float?, unit: GlucoseUnit, targetLow: Float, targetHigh: Float) {
        guard defaults.bool(forKey: "global_alerts_enabled") != false else { return }

        var newAlerts: [ActiveAlert] = []

        // Convert to mg/dL for threshold comparison
        let valueMgdl = unit == .mmolL ? glucoseValue * GlucoseUnit.conversionFactor : glucoseValue

        // Check each alert config
        for config in alertConfigs {
            guard config.enabled else { continue }
            guard !isSnoozed(config.alertType) else { continue }
            guard !isDebounced(config.alertType, interval: TimeInterval(config.repeatIntervalMinutes * 60)) else { continue }

            var shouldFire = false
            var message = ""

            switch config.alertType {
            case .urgentLow:
                if let threshold = config.threshold, valueMgdl < threshold {
                    shouldFire = true
                    message = "Urgent Low Glucose: \(unit.format(glucoseValue)) \(unit.label)"
                }
            case .low:
                if let threshold = config.threshold, valueMgdl < threshold && valueMgdl >= 55 {
                    shouldFire = true
                    message = "Low Glucose: \(unit.format(glucoseValue)) \(unit.label)"
                }
            case .high:
                if let threshold = config.threshold, valueMgdl > threshold && valueMgdl <= 250 {
                    shouldFire = true
                    message = "High Glucose: \(unit.format(glucoseValue)) \(unit.label)"
                }
            case .urgentHigh:
                if let threshold = config.threshold, valueMgdl > threshold {
                    shouldFire = true
                    message = "Urgent High Glucose: \(unit.format(glucoseValue)) \(unit.label)"
                }
            case .risingFast:
                if let r = rate, let threshold = config.threshold, r > threshold {
                    shouldFire = true
                    message = "Rising Fast: +\(String(format: "%.1f", r)) \(unit.label)/min"
                }
            case .fallingFast:
                if let r = rate, let threshold = config.threshold, r < threshold {
                    shouldFire = true
                    message = "Falling Fast: \(String(format: "%.1f", r)) \(unit.label)/min"
                }
            default:
                break
            }

            if shouldFire {
                let alert = ActiveAlert(alertType: config.alertType, glucoseValue: glucoseValue, message: message)
                newAlerts.append(alert)
                fireNotification(alert: alert, config: config)
                lastFiredAlerts[config.alertType] = Date()
            }
        }

        pendingAlerts = newAlerts.sorted { $0.alertType.priority > $1.alertType.priority }
    }

    /// Fire alerts for signal loss / no recent data
    func evaluateSignalLoss(lastReadingTime: Date?) {
        guard let lastTime = lastReadingTime else { return }
        let elapsed = Date().timeIntervalSince(lastTime)

        // Signal loss: no data for >5 minutes
        if elapsed > 300 {
            let config = alertConfigs.first { $0.alertType == .signalLoss }
            guard config?.enabled == true else { return }
            guard !isSnoozed(.signalLoss) else { return }
            guard !isDebounced(.signalLoss, interval: 300) else { return }

            let alert = ActiveAlert(alertType: .signalLoss, message: "No sensor data for \(Int(elapsed / 60)) minutes")
            fireNotification(alert: alert, config: config!)
            lastFiredAlerts[.signalLoss] = Date()
        }
    }

    // MARK: - Notification Delivery

    private func fireNotification(alert: ActiveAlert, config: AlertConfig) {
        let content = UNMutableNotificationContent()
        content.title = alert.alertType.displayName
        content.body = alert.message
        content.categoryIdentifier = "GLUCOSE_ALERT"

        // Sound
        switch config.soundMode {
        case .sound, .soundAndVibration:
            if let customSound = config.customSoundName {
                content.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: customSound))
            } else if config.overrideDND {
                content.sound = .defaultCritical
            } else {
                content.sound = .default
            }
        case .vibrationOnly:
            content.sound = nil
        }

        // Critical alert for urgent conditions
        if config.overrideDND {
            content.interruptionLevel = .critical
        }

        let request = UNNotificationRequest(
            identifier: "alert_\(alert.alertType.rawValue)_\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil  // Immediate
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("Failed to schedule notification: \(error)")
            }
        }

        // Play sound immediately if app is in foreground
        #if canImport(AVFoundation)
        if config.soundMode != .vibrationOnly {
            playAlertSound(config.customSoundName)
        }
        #endif
    }

    #if canImport(AVFoundation)
    private func playAlertSound(_ soundName: String?) {
        // Use system sound for now; custom sound files would go in Resources/
        guard let soundName = soundName,
              let url = Bundle.main.url(forResource: soundName, withExtension: nil) else {
            // Play default system alert
            AudioServicesPlaySystemSound(SystemSoundID(1005))
            return
        }

        do {
            audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer?.play()
        } catch {
            print("Failed to play alert sound: \(error)")
        }
    }
    #endif

    // MARK: - Snooze Management

    func snooze(_ alertType: AlertType, minutes: Int) {
        snoozeStates[alertType] = Date().addingTimeInterval(TimeInterval(minutes * 60))
        saveSnoozeStates()
    }

    func unsnooze(_ alertType: AlertType) {
        snoozeStates.removeValue(forKey: alertType)
        saveSnoozeStates()
    }

    func isSnoozed(_ alertType: AlertType) -> Bool {
        guard let until = snoozeStates[alertType] else { return false }
        if Date() >= until {
            snoozeStates.removeValue(forKey: alertType)
            return false
        }
        return true
    }

    private func isDebounced(_ alertType: AlertType, interval: TimeInterval) -> Bool {
        guard let lastFired = lastFiredAlerts[alertType] else { return false }
        return Date().timeIntervalSince(lastFired) < interval
    }

    // MARK: - Persistence

    private func loadSnoozeStates() {
        if let data = defaults.data(forKey: "snooze_states"),
           let states = try? JSONDecoder().decode([SnoozeState].self, from: data) {
            for state in states where state.isActive {
                snoozeStates[state.alertType] = state.snoozedUntil
            }
        }
    }

    private func saveSnoozeStates() {
        let states = snoozeStates.map { SnoozeState(alertType: $0.key, snoozedUntil: $0.value) }
        if let data = try? JSONEncoder().encode(states) {
            defaults.set(data, forKey: "snooze_states")
        }
    }

    private func loadAlertConfigs() {
        if let data = defaults.data(forKey: "alert_configs"),
           let configs = try? JSONDecoder().decode([AlertConfig].self, from: data) {
            alertConfigs = configs
        }
    }

    func updateConfigs(_ configs: [AlertConfig]) {
        alertConfigs = configs
    }
}
