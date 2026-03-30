// iGlucco - iOS/Mac CGM Monitor
// ViewModels/SensorViewModel.swift
// Sensor management: list, connect, disconnect, status, NFC scanning
// Mirrors Android SensorViewModel.kt

import Foundation
import Combine
#if os(macOS)
import AppKit
#endif

/// ViewModel for the Sensors screen.
/// Manages sensor list, BLE scanning/connection, NFC activation, and sensor lifecycle.
@MainActor
final class SensorViewModel: ObservableObject {
    // MARK: - Published State: Sensor List

    @Published var sensors: [SensorInfo] = []
    @Published var currentSensorSerial: String = ""

    // MARK: - Published State: BLE Scanning

    @Published var discoveredDevices: [BLEDevice] = []
    @Published var isScanning: Bool = false
    @Published var connectionState: BLEConnectionState = .disconnected
    @Published var bluetoothState: String = "Initializing..."

    // MARK: - Published State: NFC

    @Published var nfcState: NFCSessionState = .idle
    @Published var lastNFCScan: NFCScanResult?
    @Published var isNFCAvailable: Bool = false

    // MARK: - Published State: Broadcast Scanning

    @Published var isBroadcastScanning: Bool = false
    @Published var lastBroadcastGlucose: Float?
    @Published var lastBroadcastTime: Date?

    // MARK: - Published State: Chart Lines

    @Published var chartShowAuto: Bool = true
    @Published var chartShowRaw: Bool = false
    @Published var chartShowDelta: Bool = false
    @Published var primaryDisplayMode: DashboardPrimaryDisplayMode = .auto

    // MARK: - Published State: UI

    @Published var showingScanSheet: Bool = false
    @Published var showingNFCPrompt: Bool = false
    @Published var selectedSensor: SensorInfo?
    @Published var errorMessage: String?
    @Published var showingError: Bool = false
    @Published var showingPairingError: Bool = false
    @Published var pairingErrorMessage: String?

    // MARK: - Published State: Calibration

    @Published var calibrationRecords: [PersistedCalibration] = []
    @Published var calibrationInputText: String = ""
    @Published var calibrationSending: Bool = false
    @Published var calibrationStatusMessage: String?
    @Published var unit: GlucoseUnit = .mgdL

    // MARK: - Dependencies

    private let repository: GlucoseRepository
    private let bleManager: BLEManager
    #if canImport(CoreNFC)
    private let nfcManager: NFCManager
    #endif
    private var cancellables = Set<AnyCancellable>()
    private var pollingTimer: Timer?
    private let defaults = UserDefaults.standard

    // MARK: - Init

    #if canImport(CoreNFC)
    init(repository: GlucoseRepository, bleManager: BLEManager, nfcManager: NFCManager) {
        self.repository = repository
        self.bleManager = bleManager
        self.nfcManager = nfcManager
        self.isNFCAvailable = NFCManager.isAvailable

        bindManagers()
        loadSensors()
    }
    #else
    init(repository: GlucoseRepository, bleManager: BLEManager) {
        self.repository = repository
        self.bleManager = bleManager
        self.isNFCAvailable = false

        bindManagers()
        loadSensors()
    }
    #endif

    deinit {
        pollingTimer?.invalidate()
    }

    // MARK: - Bindings

    private func bindManagers() {
        // BLE state
        bleManager.$connectionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.connectionState = state
                if case .error(let msg) = state {
                    self?.showError(msg)
                }
            }
            .store(in: &cancellables)

        bleManager.$discoveredDevices
            .receive(on: DispatchQueue.main)
            .assign(to: &$discoveredDevices)

        bleManager.$connectionState
            .map { $0 == .scanning }
            .receive(on: DispatchQueue.main)
            .assign(to: &$isScanning)

        bleManager.$bluetoothStateDescription
            .receive(on: DispatchQueue.main)
            .assign(to: &$bluetoothState)

        // Broadcast scanning state
        bleManager.$isBroadcastScanning
            .receive(on: DispatchQueue.main)
            .assign(to: &$isBroadcastScanning)

        bleManager.$lastBroadcastGlucose
            .receive(on: DispatchQueue.main)
            .assign(to: &$lastBroadcastGlucose)

        bleManager.$lastBroadcastTime
            .receive(on: DispatchQueue.main)
            .assign(to: &$lastBroadcastTime)

        // Repository sensors
        repository.$activeSensors
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sensors in
                self?.sensors = self?.normalizedDisplayedSensors(sensors) ?? sensors
            }
            .store(in: &cancellables)

        repository.$currentSensorSerial
            .receive(on: DispatchQueue.main)
            .assign(to: &$currentSensorSerial)

        // Chart line toggles
        repository.$chartShowAuto
            .receive(on: DispatchQueue.main)
            .assign(to: &$chartShowAuto)

        repository.$chartShowRaw
            .receive(on: DispatchQueue.main)
            .assign(to: &$chartShowRaw)

        repository.$chartShowDelta
            .receive(on: DispatchQueue.main)
            .assign(to: &$chartShowDelta)

        NotificationCenter.default.publisher(for: .dashboardPrimaryDisplayModeChanged)
            .compactMap { $0.object as? String }
            .compactMap(DashboardPrimaryDisplayMode.init(rawValue:))
            .receive(on: DispatchQueue.main)
            .assign(to: &$primaryDisplayMode)

        repository.$unit
            .receive(on: DispatchQueue.main)
            .assign(to: &$unit)

        #if canImport(CoreNFC)
        // NFC state
        nfcManager.$sessionState
            .receive(on: DispatchQueue.main)
            .assign(to: &$nfcState)

        nfcManager.$lastScanResult
            .receive(on: DispatchQueue.main)
            .assign(to: &$lastNFCScan)

        // NFC scan complete: register new sensor and import readings
        nfcManager.onScanComplete = { [weak self] result in
            Task { @MainActor in
                self?.handleNFCScanResult(result)
            }
        }

        nfcManager.onScanError = { [weak self] error in
            Task { @MainActor in
                self?.showError(error)
            }
        }
        #endif

        // Wire BLE sensor info updates
        bleManager.onSensorInfo = { [weak self] sensorInfo in
            Task { @MainActor in
                self?.handleSensorInfoUpdate(sensorInfo)
            }
        }

        // Wire BLE pairing error handling
        bleManager.onPairingError = { [weak self] message in
            Task { @MainActor in
                self?.handlePairingError(message)
            }
        }

        // Wire calibration result callback (async success/failure from sensor)
        bleManager.onCalibrationResult = { [weak self] success, message in
            Task { @MainActor in
                guard let self = self else { return }
                self.calibrationSending = false
                self.calibrationStatusMessage = message
                if success {
                    self.loadCalibrations()
                }
            }
        }
    }

    // MARK: - Sensor List

    func loadSensors() {
        repository.loadSensors()
        loadCalibrations()
        if let modeRaw = defaults.string(forKey: "dashboard_primary_display_mode"),
           let mode = DashboardPrimaryDisplayMode(rawValue: modeRaw) {
            primaryDisplayMode = mode
        }
    }

    private func normalizedDisplayedSensors(_ sensors: [SensorInfo]) -> [SensorInfo] {
        var bestByKey: [String: SensorInfo] = [:]

        for sensor in sensors {
            let key: String
            if sensor.type == .aidex {
                key = "aidex:\(AiDexSerialCrypto.stripPrefix(sensor.serial))"
            } else {
                key = "\(sensor.type.rawValue):\(sensor.serial)"
            }

            if let existing = bestByKey[key] {
                let existingCanonical = existing.type == .aidex && existing.serial == AiDexSerialCrypto.stripPrefix(existing.serial)
                let candidateCanonical = sensor.type == .aidex && sensor.serial == AiDexSerialCrypto.stripPrefix(sensor.serial)

                let shouldReplace: Bool
                if existingCanonical != candidateCanonical {
                    shouldReplace = candidateCanonical
                } else if existing.startDateVerified != sensor.startDateVerified {
                    shouldReplace = sensor.startDateVerified
                } else if existing.isActive != sensor.isActive {
                    shouldReplace = sensor.isActive
                } else {
                    shouldReplace = sensor.startDate > existing.startDate
                }

                if shouldReplace {
                    bestByKey[key] = sensor
                }
            } else {
                bestByKey[key] = sensor
            }
        }

        return bestByKey.values.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive {
                return lhs.isActive && !rhs.isActive
            }
            return lhs.startDate > rhs.startDate
        }
    }

    func selectSensor(_ sensor: SensorInfo) {
        selectedSensor = sensor
    }

    func setMainSensor(_ sensor: SensorInfo) {
        repository.switchSensor(to: sensor.serial)
    }

    func removeSensor(_ sensor: SensorInfo) {
        repository.removeSensor(serial: sensor.serial)
    }

    // MARK: - Chart Lines

    func setChartShowAuto(_ enabled: Bool) {
        repository.setChartLine(auto: enabled)
    }

    func setChartShowRaw(_ enabled: Bool) {
        repository.setChartLine(raw: enabled)
    }

    func setChartShowDelta(_ enabled: Bool) {
        repository.setChartLine(delta: enabled)
    }

    func setPrimaryDisplayMode(_ mode: DashboardPrimaryDisplayMode) {
        primaryDisplayMode = mode
        defaults.set(mode.rawValue, forKey: "dashboard_primary_display_mode")
        NotificationCenter.default.post(name: .dashboardPrimaryDisplayModeChanged, object: mode.rawValue)
    }

    // MARK: - BLE Scanning

    func startScanning() {
        let result = bleManager.startScanning()
        if result.started {
            showingScanSheet = true
        } else if let reason = result.reason {
            showError(reason)
        } else {
            showError("Could not start scanning.")
        }
    }

    func stopScanning() {
        bleManager.stopScanning()
    }

    // MARK: - Broadcast Scanning

    func startBroadcastScanning() {
        bleManager.startBroadcastScanning()
    }

    func stopBroadcastScanning() {
        bleManager.stopBroadcastScanning()
    }

    /// Formatted time since last broadcast reading, e.g. "12s ago", "2m ago"
    var broadcastTimeAgo: String? {
        guard let time = lastBroadcastTime else { return nil }
        let seconds = Int(-time.timeIntervalSinceNow)
        if seconds < 60 {
            return "\(seconds)s ago"
        } else if seconds < 3600 {
            return "\(seconds / 60)m ago"
        } else {
            return "\(seconds / 3600)h ago"
        }
    }

    func connectToDevice(_ device: BLEDevice) {
        bleManager.connect(to: device)
        showingScanSheet = false

        // If the device has a sensor type, register it
        if let sensorType = device.sensorType {
            let serial = sensorType == .aidex
                ? AiDexSerialCrypto.stripPrefix(device.name)
                : device.name
            let info = SensorInfo(serial: serial, type: sensorType, startDateVerified: false)
            repository.addSensor(info)
        }
    }

    func disconnect() {
        bleManager.disconnect()
    }

    /// Forget the current sensor — disconnect, clear saved state, stop auto-reconnect.
    /// User should also manually remove the bond in System Settings > Bluetooth.
    func forgetSensor() {
        bleManager.forgetSensor()
    }

    func reconnect() {
        bleManager.autoReconnect()
    }

    // MARK: - NFC Scanning

    func startNFCScan() {
        #if canImport(CoreNFC)
        guard isNFCAvailable else {
            showError("NFC is not available on this device")
            return
        }
        nfcManager.startScan()
        #else
        showError("NFC is not available on this platform")
        #endif
    }

    func cancelNFCScan() {
        #if canImport(CoreNFC)
        nfcManager.cancelScan()
        #endif
    }

    private func handleNFCScanResult(_ result: NFCScanResult) {
        // Register the sensor
        let info = SensorInfo(
            serial: result.sensorSerial,
            type: result.sensorType,
            status: .active,
            startDate: result.startDate ?? Date(),
            startDateVerified: result.startDate != nil
        )
        repository.addSensor(info)

        // Import the glucose readings from the NFC scan
        let readings = result.readings.map { reading in
            (
                timestamp: reading.timestamp,
                value: reading.rawValue,  // NFC gives raw values
                rawValue: reading.rawValue,
                rate: nil as Float?,
                sensorSerial: result.sensorSerial,
                rawI1: Float(0),
                rawI2: Float(0),
                sensorGlucose: Float(0)
            )
        }
        repository.storeReadings(readings)
    }

    private func handleSensorInfoUpdate(_ info: SensorInfo) {
        // Always call addSensor — it does upsert (preserves existing startDate)
        repository.addSensor(info)
    }

    // MARK: - Calibration

    /// Minimum interval between calibration commands (seconds).
    private static let calibrationCooldown: TimeInterval = 30.0
    /// Last time a calibration command was sent.
    private var lastCalibrationTime: Date?

    /// Load calibration records from the repository for the current sensor.
    func loadCalibrations() {
        calibrationRecords = repository.getCalibrations()
    }

    /// Send a blood glucose calibration to the connected sensor.
    /// The value is parsed from `calibrationInputText` in the user's preferred unit,
    /// then converted to mg/dL for the sensor protocol.
    func sendCalibration() {
        // Rate limiting: prevent rapid-fire calibrations
        if let lastTime = lastCalibrationTime {
            let elapsed = Date().timeIntervalSince(lastTime)
            if elapsed < SensorViewModel.calibrationCooldown {
                let remaining = Int(ceil(SensorViewModel.calibrationCooldown - elapsed))
                calibrationStatusMessage = "Wait \(remaining)s before sending another calibration"
                return
            }
        }

        let trimmed = calibrationInputText.trimmingCharacters(in: .whitespaces)
        guard let inputValue = Float(trimmed) else {
            calibrationStatusMessage = "Enter a valid number"
            return
        }

        // Convert to mg/dL if user is in mmol/L mode
        let mgdl: Int
        if unit == .mmolL {
            mgdl = Int(round(inputValue * GlucoseUnit.conversionFactor))
        } else {
            mgdl = Int(round(inputValue))
        }

        guard mgdl >= 30 && mgdl <= 500 else {
            if unit == .mmolL {
                calibrationStatusMessage = "Enter a value between 1.7-27.8 mmol/L"
            } else {
                calibrationStatusMessage = "Enter a value between 30-500 mg/dL"
            }
            return
        }

        calibrationSending = true
        calibrationStatusMessage = nil

        let sent = bleManager.sendSetCalibration(glucoseMgDl: mgdl)
        if sent {
            lastCalibrationTime = Date()
            let displayValue = unit == .mmolL
                ? String(format: "%.1f mmol/L", inputValue)
                : "\(mgdl) mg/dL"
            calibrationStatusMessage = "Sending calibration: \(displayValue)..."
            calibrationInputText = ""
            // calibrationSending stays true until async result callback
        } else {
            calibrationStatusMessage = "Failed to send. Is sensor connected and handshake complete?"
            calibrationSending = false
        }
    }

    // MARK: - Polling (for live updates)

    func startPolling() {
        pollingTimer?.invalidate()
        pollingTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.loadSensors()
            }
        }
    }

    func stopPolling() {
        pollingTimer?.invalidate()
        pollingTimer = nil
    }

    // MARK: - Error Handling

    private func showError(_ message: String) {
        errorMessage = message
        showingError = true
    }

    func dismissError() {
        errorMessage = nil
        showingError = false
    }

    private func handlePairingError(_ message: String) {
        pairingErrorMessage = message
        showingPairingError = true
    }

    func dismissPairingError() {
        pairingErrorMessage = nil
        showingPairingError = false
    }

    // MARK: - Sensor Unbind / Forget / Reset

    /// Attempt to send an unbind command to an AiDex sensor.
    /// This tells the sensor to forget its bonding so a new device can pair.
    func attemptSensorUnbind() {
        guard bleManager.connectedSensorType == .aidex else {
            showError("Unbind is only supported for AiDex sensors")
            return
        }

        let sent = bleManager.aidexManager.attemptSensorUnbind()
        if sent {
            // After unbinding, disconnect and let the user re-pair
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.disconnect()
            }
        } else {
            showError("Could not send unbind command. Make sure the sensor is connected.")
        }
    }

    /// Full unbond: send vendor DELETE_BOND to the sensor, remove OS SMP bond, and forget.
    ///
    /// Flow:
    /// 1. Send vendor DELETE_BOND via encrypted F002 (or FF32 fallback)
    /// 2. Wait briefly for the command to be transmitted
    /// 3. Remove OS-level SMP bond via private API
    /// 4. Disconnect and clear all saved state
    ///
    /// This is the proper way to fully dissociate from an AiDex sensor so it can
    /// be paired with another device (or re-paired fresh with this one).
    func unbondSensor() {
        guard bleManager.connectedSensorType == .aidex else {
            showError("Unbond is only supported for AiDex sensors")
            return
        }

        // Step 1: Send vendor DELETE_BOND via encrypted F002 (or plaintext fallback)
        let sent = bleManager.aidexManager.sendUserDeleteBond()
        if sent {
            dlog("SensorVM: Vendor DELETE_BOND sent via F002, will remove OS bond and forget in 2s")
        } else {
            dlog("SensorVM: Could not send vendor DELETE_BOND (no connection?), proceeding with OS bond removal")
        }

        // Step 2-4: After a delay (give F002 response time to arrive), remove OS bond and forget
        let delay: TimeInterval = sent ? 2.0 : 0.5
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            self.bleManager.forgetSensorWithBondRemoval()
        }
    }

    /// Reset the sensor via FF32 maintenance interface.
    ///
    /// WARNING: This is a destructive operation — it resets the sensor hardware.
    /// The sensor will restart its warmup period and all stored data may be lost.
    func resetSensor() {
        guard bleManager.connectedSensorType == .aidex else {
            showError("Reset is only supported for AiDex sensors")
            return
        }

        // Set flag BEFORE sending reset — the sensor may disconnect immediately
        // after receiving the RESET command, and didDisconnectPeripheral needs to know
        // this was an intentional reset so it can auto-reconnect.
        bleManager.prepareForReset()

        let sent = bleManager.aidexManager.sendResetSensor()
        if sent {
            dlog("SensorVM: RESET command sent — sensor will reboot and auto-reconnect")
        } else {
            showError("Could not send reset command. Make sure the sensor is connected.")
        }
    }

    // MARK: - Algorithm Reload

    @Published var isReloadingAlgorithm: Bool = false
    @Published var algorithmReloadMessage: String?

    /// Re-run the SiBionics algorithm over all persisted readings for the current sensor.
    /// This creates a fresh algorithm context and replays every reading through the pipeline.
    func reloadAlgorithm() {
        let defaults = UserDefaults.standard
        guard let serial = defaults.string(forKey: "last_sensor_serial"), !serial.isEmpty else {
            algorithmReloadMessage = "No active sensor"
            return
        }
        guard defaults.string(forKey: "last_sensor_type") == SensorType.sibionics.rawValue else {
            algorithmReloadMessage = "Only supported for SiBionics sensors"
            return
        }

        isReloadingAlgorithm = true
        algorithmReloadMessage = nil

        // Derive short code — prefer stored override, fall back to BLE name derivation
        let shortCode: String
        if let override = defaults.string(forKey: "sibionics_short_code_override_\(serial)") {
            let normalized = override.uppercased().filter { $0.isLetter || $0.isNumber }
            shortCode = normalized.count == 8 ? normalized : (SiBionicsSensitivityDecoder.deriveShortCode(fromBLEName: serial) ?? "GEPD802J")
        } else {
            shortCode = SiBionicsSensitivityDecoder.deriveShortCode(fromBLEName: serial) ?? "GEPD802J"
        }

        let sensitivity = SiBionicsSensitivityDecoder.sensitivity(for: shortCode)
        let algorithmContext = SiBionicsAlgorithmContext(serial: serial)
        algorithmContext.configure(shortCode: shortCode, sensitivity: sensitivity, useChineseEmpiricalLowRange: true)

        let lastKnownIndex = defaults.integer(forKey: "sibionics_last_index_\(serial)")
        let readingCount = repository.getReadingCount(for: serial)
        let startIndex = max(lastKnownIndex - readingCount, 1)

        let updated = repository.replayAllSiBionicsDisplayHistory(
            for: serial,
            startIndex: startIndex,
            algorithmContext: algorithmContext
        )

        isReloadingAlgorithm = false
        algorithmReloadMessage = "Replayed \(readingCount) readings (updated \(updated)), sens=\(String(format: "%.2f", sensitivity)), code=\(shortCode)"
        dlog("[SensorVM] Algorithm reload: serial=\(serial) shortCode=\(shortCode) sens=\(sensitivity) updated=\(updated)/\(readingCount)")
    }

    /// Open the system Bluetooth settings (macOS only).
    /// On iOS, users must go to Settings > Bluetooth manually.
    func openBluetoothSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preferences.Bluetooth") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    // MARK: - Computed Properties

    var hasActiveSensor: Bool {
        sensors.contains { $0.isActive }
    }

    var activeSensor: SensorInfo? {
        sensors.first { $0.isActive }
    }

    var connectedSensorName: String {
        if let active = activeSensor {
            return "\(active.type.displayName) (\(active.serial.suffix(4)))"
        }
        return "No sensor connected"
    }

    var isConnected: Bool {
        connectionState.isConnected
    }

    /// Whether there is a saved sensor that auto-reconnect will try to connect to
    var hasSavedSensor: Bool {
        UserDefaults.standard.string(forKey: "last_sensor_serial") != nil
    }
}
