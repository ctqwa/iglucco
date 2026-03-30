// iGlucco - iOS/Mac CGM Monitor
// Services/Bluetooth/BLEManager.swift
// CoreBluetooth manager for CGM sensor communication

import Foundation
import CoreBluetooth
import Combine
import os.log

// MARK: - BLE Service UUIDs

/// Known BLE service UUIDs for supported CGM sensors
enum SensorServiceUUID {
    // FreeStyle Libre 3
    static let libre3Service = CBUUID(string: "089810CC-EF89-11E9-81B4-2A2AE2DBCCE4")
    static let libre3Notify  = CBUUID(string: "08981ACC-EF89-11E9-81B4-2A2AE2DBCCE4")
    static let libre3Write   = CBUUID(string: "08981BCC-EF89-11E9-81B4-2A2AE2DBCCE4")

    // FreeStyle Libre 2
    static let libre2Service = CBUUID(string: "FDE3")

    // Dexcom G7
    static let dexcomService = CBUUID(string: "F8083532-849E-531C-C594-30F1F86A4EA5")

    // SiBionics
    static let sibionicsService = CBUUID(string: "0000FF30-0000-1000-8000-00805F9B34FB")

    // AiDex — correct UUIDs from reverse-engineered protocol
    static let aidexPrimaryService = CBUUID(string: "0000F000-0000-1000-8000-00805F9B34FB")
    static let aidexCGMService = CBUUID(string: "0000181F-0000-1000-8000-00805F9B34FB")

    // Accu-Chek
    static let accuChekService = CBUUID(string: "00001808-0000-1000-8000-00805F9B34FB") // Glucose Service

    /// All known service UUIDs for scanning.
    /// Note: AiDex sensors may not always advertise F000/181F. We also scan with nil
    /// (all peripherals) as a fallback and identify AiDex by name prefix.
    static let allServices: [CBUUID] = [
        libre3Service, libre2Service, dexcomService,
        sibionicsService, aidexPrimaryService, aidexCGMService, accuChekService
    ]
}

// MARK: - BLE Connection State

enum BLEConnectionState: Equatable {
    case disconnected
    case scanning
    case connecting
    case connected
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

// MARK: - BLE Manager

/// Manages all Bluetooth LE communication with CGM sensors.
/// Handles scanning, connecting, and receiving glucose data.
///
/// For AiDex sensors, delegates protocol handling to AiDexSensorManager.
/// For other sensors, uses the (stub) parsers directly.
final class BLEManager: NSObject, ObservableObject {
    // MARK: Published State

    @Published var connectionState: BLEConnectionState = .disconnected
    @Published var discoveredDevices: [BLEDevice] = []
    @Published var connectedSensorType: SensorType?
    @Published var isBluetoothAvailable: Bool = false
    @Published var bluetoothStateDescription: String = "Initializing..."
    @Published var rssi: Int = 0

    // Broadcast scanning state
    @Published var isBroadcastScanning: Bool = false
    @Published var lastBroadcastGlucose: Float?
    @Published var lastBroadcastTime: Date?
    private var lastBroadcastOffsetMinutes: UInt32 = 0
    private var lastBroadcastStoreTime: Date?
    private var broadcastTargetName: String?
    private var broadcastSensorInfoEmitted: Bool = false
    private var shouldResumeBroadcastScanning: Bool = false

    // MARK: Callbacks

    /// Called when a new glucose reading is received from a sensor
    /// Parameters: (value mg/dL, rawValue mg/dL, rawI1, rawI2, sensorGlucose mg/dL, rate mg/dL/min or nil, sensorSerial)
    var onGlucoseReading: ((Float, Float, Float, Float, Float, Float?, String) -> Void)?

    /// Called when sensor info is updated
    var onSensorInfo: ((SensorInfo) -> Void)?

    /// Called when a pairing-related error occurs (sensor bonded to another device, etc.)
    /// The String parameter contains a user-facing message explaining what to do.
    var onPairingError: ((String) -> Void)?

    /// Called when history readings have been fetched and need to be stored.
    /// Parameters: array of (timestamp, valueMgDl, rawValueMgDl, rawI1, rawI2, sensorGlucose, sensorSerial)
    var onHistoryReadings: (([(timestamp: Date, value: Float, rawValue: Float, rawI1: Float, rawI2: Float, sensorGlucose: Float, sensorSerial: String)]) -> Void)?

    /// Called to look up a previously persisted sensor by serial (for start date preservation).
    var lookupPersistedSensor: ((String) -> SensorInfo?)?

    /// Called to look up how many readings are persisted for a given sensor serial.
    var lookupPersistedReadingCount: ((String) -> Int)?

    /// Called to look up recent persisted display-minus-raw deltas for a sensor.
    var lookupPersistedRecentDeltas: ((String) -> [Float])?

    /// Called when a sensor is forgotten/unbonded and should be marked as expired in the repository.
    var onSensorDeactivated: ((String) -> Void)?

    /// Called when calibration records are received from the sensor hardware.
    /// Parameters: array of calibration records, sensor serial
    var onCalibrationRecords: (([AiDexCalibrationRecord], String) -> Void)?

    /// Called when SET_CALIBRATION gets a response from the sensor.
    /// Parameters: success (bool), message (string)
    var onCalibrationResult: ((Bool, String) -> Void)?

    // MARK: Sensor-Specific Managers

    /// AiDex sensor manager — handles the full AiDex protocol
    let aidexManager = AiDexSensorManager()

    /// SiBionics sensor manager — handles the SiBionics protocol (RC4-encrypted, FF30 service)
    let sibionicsManager = SiBionicsSensorManager()

    // MARK: Private

    private var centralManager: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    private var targetPeripheralID: UUID?
    private var reconnectTimer: Timer?
    private var recentAdvertisementNames: [UUID: String] = [:]
    private let logger = Logger(subsystem: "com.iglucco", category: "BLE")

    /// Cache of discovered CBPeripheral objects, keyed by UUID.
    /// CoreBluetooth requires us to hold a strong reference to peripherals.
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]

    // Generic sensor state (for non-AiDex sensors)
    private var sensorSerial: String = ""
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?

    /// Flag: AiDex manager requested a disconnect-reconnect to force link encryption.
    /// Set true when the callback fires, checked in `didDisconnectPeripheral`.
    private var needsEncryptionReconnect = false

    /// Flag: sensor reset in progress — on disconnect, remove bond and auto-reconnect
    /// instead of forgetting the sensor.
    private var pendingResetReconnect = false

    // MARK: Init

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: "com.iglucco.ble",
            CBCentralManagerOptionShowPowerAlertKey: true
        ])

        // Wire up AiDex callbacks
        setupAiDexCallbacks()

        // Wire up SiBionics callbacks
        setupSiBionicsCallbacks()
    }

    // MARK: - AiDex Callback Wiring

    private func setupAiDexCallbacks() {
        aidexManager.onGlucoseReading = { [weak self] glucoseMgDl, rawValue, i1, i2, sensorGlucose, serial in
            guard let self = self else { return }
            // Forward to the unified callback — rate is not provided by AiDex live data
            self.onGlucoseReading?(glucoseMgDl, rawValue, i1, i2, sensorGlucose, nil, serial)
        }

        aidexManager.onSensorInfo = { [weak self] sensorInfo in
            self?.onSensorInfo?(sensorInfo)
        }

        aidexManager.onError = { [weak self] errorMessage in
            self?.logger.error("AiDex error: \(errorMessage)")
            // Don't disconnect on protocol errors — the sensor may recover
        }

        aidexManager.onPairingError = { [weak self] message in
            self?.logger.error("AiDex pairing error: \(message)")
            self?.onPairingError?(message)
        }

        aidexManager.onHistoryReadings = { [weak self] readings in
            self?.onHistoryReadings?(readings)
        }

        aidexManager.onCalibrationRecords = { [weak self] records, serial in
            self?.onCalibrationRecords?(records, serial)
        }

        aidexManager.onCalibrationResult = { [weak self] success, message in
            self?.onCalibrationResult?(success, message)
        }

        aidexManager.lookupPersistedSensor = { [weak self] serial in
            self?.lookupPersistedSensor?(serial)
        }

        aidexManager.lookupPersistedReadingCount = { [weak self] serial in
            self?.lookupPersistedReadingCount?(serial) ?? 0
        }

        aidexManager.onNeedEncryptionReconnect = { [weak self] in
            guard let self = self, let peripheral = self.connectedPeripheral else { return }
            dlog("BLE: AiDex requested encryption reconnect — disconnecting to force LTK encryption on reconnect")
            self.needsEncryptionReconnect = true
            // Detach the AiDex manager before disconnecting
            self.aidexManager.detach()
            self.centralManager.cancelPeripheralConnection(peripheral)
        }

        aidexManager.onNeedVendorDeleteBondReconnect = { [weak self] in
            guard let self = self else { return }
            dlog("BLE: AiDex requested vendor DELETE_BOND reconnect — removing SMP bond and reconnecting")
            // Do NOT use nuclearRebond() here — that sets nuclearRebondRequested which
            // forces the unbonded handshake plan. After vendor DELETE_BOND, we want the
            // vendor-native path (vendorDeleteBondCompleted is already set by AiDexSensorManager).
            self.performVendorDeleteBondReconnect()
        }
    }

    // MARK: - SiBionics Callback Wiring

    private func setupSiBionicsCallbacks() {
        sibionicsManager.onGlucoseReading = { [weak self] glucoseMgDl, rawValue, i1, i2, sensorGlucose, serial in
            guard let self = self else { return }
            // Forward to the unified callback — SiBionics doesn't provide rate directly
            self.onGlucoseReading?(glucoseMgDl, rawValue, i1, i2, sensorGlucose, nil, serial)
        }

        sibionicsManager.onSensorInfo = { [weak self] sensorInfo in
            self?.onSensorInfo?(sensorInfo)
        }

        sibionicsManager.onError = { [weak self] errorMessage in
            self?.logger.error("SiBionics error: \(errorMessage)")
            // Don't disconnect on protocol errors — the sensor may recover
        }

        sibionicsManager.onHistoryReadings = { [weak self] readings in
            self?.onHistoryReadings?(readings)
        }

        sibionicsManager.lookupPersistedSensor = { [weak self] serial in
            self?.lookupPersistedSensor?(serial)
        }

        sibionicsManager.lookupPersistedReadingCount = { [weak self] serial in
            self?.lookupPersistedReadingCount?(serial) ?? 0
        }

        sibionicsManager.lookupPersistedRecentDeltas = { [weak self] serial in
            self?.lookupPersistedRecentDeltas?(serial) ?? []
        }
    }

    // MARK: - Public API

    /// Attempt to start scanning. Returns `true` if scanning actually started,
    /// or `false` with a human-readable reason if it could not.
    @discardableResult
    func startScanning() -> (started: Bool, reason: String?) {
        let state = centralManager.state
        guard state == .poweredOn else {
            let reason: String
            switch state {
            case .poweredOff:
                reason = "Bluetooth is turned off. Please enable Bluetooth in System Settings."
            case .unauthorized:
                reason = "Bluetooth access is not authorized. Grant Bluetooth permission in System Settings > Privacy & Security > Bluetooth."
            case .unsupported:
                reason = "This device does not support Bluetooth Low Energy."
            case .resetting:
                reason = "Bluetooth is resetting. Please try again in a moment."
            default:
                reason = "Bluetooth is not ready (state: \(state.rawValue)). Please try again."
            }
            logger.warning("Cannot scan: \(reason)")
            return (false, reason)
        }

        discoveredDevices.removeAll()
        discoveredPeripherals.removeAll()
        connectionState = .scanning

        centralManager.stopScan()
        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        logger.info("Started BLE scanning")
        dlog("BLE: scanning for CGM sensors")

        // Auto-stop interactive scan after 30 seconds (broadcast continues)
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            if self?.connectionState == .scanning {
                self?.stopScanning()
            }
        }

        return (true, nil)
    }

    func stopScanning() {
        if connectionState == .scanning {
            connectionState = .disconnected
        }
        centralManager.stopScan()
        logger.info("Stopped BLE scanning")
    }

    /// Connect to a discovered BLE device.
    /// For AiDex sensors, this initiates the AiDex protocol via AiDexSensorManager.
    func connect(to device: BLEDevice) {
        guard let peripheral = discoveredPeripherals[device.id] else {
            logger.error("Cannot connect: peripheral \(device.name) not in cache")
            connectionState = .error("Peripheral not found — try scanning again")
            return
        }

        stopScanning()

        connectionState = .connecting
        connectedSensorType = device.sensorType

        // Derive sensor serial from device name
        // AiDex: strip "AiDEX X-" prefix → serial
        // SiBionics: device name IS the serial (e.g., "P225043JMV")
        // Others: use full name as serial
        if device.sensorType == .aidex {
            sensorSerial = AiDexSerialCrypto.stripPrefix(device.name)
        } else {
            sensorSerial = device.name
        }
        targetPeripheralID = device.id

        // Hold a strong reference and set delegate
        connectedPeripheral = peripheral
        peripheral.delegate = self

        // Actually connect via CoreBluetooth
        centralManager.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnConnectionKey: true,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
        ])

        logger.info("Connecting to \(device.name) (type: \(device.sensorType?.displayName ?? "unknown"))")
    }

    func disconnect() {
        // Detach sensor-specific managers
        if connectedSensorType == .aidex {
            aidexManager.detach()
        } else if connectedSensorType == .sibionics {
            sibionicsManager.detach()
        }

        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        connectionState = .disconnected
        connectedPeripheral = nil
        connectedSensorType = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        reconnectTimer?.invalidate()
        // Note: broadcast scanning continues — we want glucose from ads even when disconnected
    }

    /// Forget the saved sensor — disconnect, clear saved state, and stop auto-reconnect.
    /// The user should also remove the bond from System Settings > Bluetooth.
    func forgetSensor() {
        dlog("BLE: FORGET SENSOR — clearing all saved state")

        // Capture serial before clearing state so we can deactivate it in the repository
        let serial = sensorSerial

        // Disconnect first
        if connectedSensorType == .aidex {
            aidexManager.detach()
        } else if connectedSensorType == .sibionics {
            sibionicsManager.detach()
        }
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }

        // Clear saved state
        UserDefaults.standard.removeObject(forKey: "last_peripheral_uuid")
        UserDefaults.standard.removeObject(forKey: "last_sensor_serial")
        UserDefaults.standard.removeObject(forKey: "last_sensor_type")

        // Reset runtime state
        connectionState = .disconnected
        connectedPeripheral = nil
        connectedSensorType = nil
        sensorSerial = ""
        writeCharacteristic = nil
        notifyCharacteristic = nil

        // Reset broadcast state
        lastBroadcastOffsetMinutes = 0
        lastBroadcastStoreTime = nil
        lastBroadcastGlucose = nil
        lastBroadcastTime = nil
        broadcastTargetName = nil
        broadcastSensorInfoEmitted = false
        shouldResumeBroadcastScanning = false

        // Mark sensor as expired in the repository
        if !serial.isEmpty {
            onSensorDeactivated?(serial)
        }

        dlog("BLE: Sensor forgotten. User should also remove bond in System Settings > Bluetooth.")
    }

    /// Prepare for a sensor reset — set flag so that on disconnect, we remove the
    /// stale SMP bond and auto-reconnect instead of forgetting the sensor.
    func prepareForReset() {
        pendingResetReconnect = true
        dlog("BLE: prepareForReset — will auto-reconnect after sensor reboots")
    }

    /// Send a blood glucose calibration value to the connected AiDex sensor.
    /// - Parameter glucoseMgDl: Blood glucose reference in mg/dL (30-500)
    /// - Returns: true if the command was sent
    @discardableResult
    func sendSetCalibration(glucoseMgDl: Int) -> Bool {
        guard connectedSensorType == .aidex else {
            dlog("BLE: sendSetCalibration — not connected to AiDex sensor")
            return false
        }
        return aidexManager.sendSetCalibration(glucoseMgDl: glucoseMgDl)
    }

    /// Forget the saved sensor AND remove the OS-level SMP bond.
    ///
    /// This is the full dissociation path:
    /// 1. Remove the OS SMP bond via private API (so the user doesn't have to do it manually)
    /// 2. Disconnect and clear all saved state (same as `forgetSensor()`)
    ///
    /// Should be called after sending a vendor DELETE_BOND command to the sensor.
    func forgetSensorWithBondRemoval() {
        dlog("BLE: FORGET SENSOR WITH BOND REMOVAL — clearing OS bond + all saved state")

        // Step 1: Remove OS SMP bond if we have a peripheral reference
        if let peripheral = connectedPeripheral {
            #if os(macOS)
            aidexManager.nuclearUnpair(peripheral, centralManager: centralManager)
            #endif
        } else if let lastUUID = UserDefaults.standard.string(forKey: "last_peripheral_uuid"),
                  let uuid = UUID(uuidString: lastUUID) {
            // Try to retrieve the peripheral even if not connected
            let peripherals = centralManager.retrievePeripherals(withIdentifiers: [uuid])
            if let peripheral = peripherals.first {
                #if os(macOS)
                aidexManager.nuclearUnpair(peripheral, centralManager: centralManager)
                #endif
            }
        }

        // Step 2: Standard forget (disconnect + clear saved state)
        forgetSensor()

        dlog("BLE: OS bond removed and sensor forgotten.")
    }

    /// Nuclear rebond: disconnect, remove BLE bond, and reconnect fresh.
    ///
    /// This is the drastic approach for when the sensor won't respond to any handshake
    /// commands — typically because the bond was established without proper key formation
    /// or the application-layer key exchange never completed.
    ///
    /// Flow:
    /// 1. Disconnect the peripheral and detach aidexManager
    /// 2. Attempt to remove the BLE bond via private API (unpairPeer:)
    /// 3. After a delay (for bluetoothd to process the unpair), reconnect
    /// 4. On reconnect, sensor will be unbonded → B0 key formation + SMP pairing
    /// 5. After pairing, vendor-native PAIR/BOND key exchange
    func nuclearRebond() {
        dlog("BLE: ===== NUCLEAR REBOND — removing bond and reconnecting fresh =====")

        // Step 1: Disconnect
        if connectedSensorType == .aidex {
            aidexManager.detach()
        }
        if let peripheral = connectedPeripheral {
            // Step 2: Try to remove bond via private API
            #if os(macOS)
            aidexManager.nuclearUnpair(peripheral, centralManager: centralManager)
            #endif

            centralManager.cancelPeripheralConnection(peripheral)
            dlog("BLE: Disconnected for nuclear rebond")
        }

        // Reset connection state but KEEP the saved peripheral UUID/serial for reconnect
        connectionState = .disconnected
        connectedPeripheral = nil
        connectedSensorType = nil
        needsEncryptionReconnect = false

        // Step 4: Reconnect after a delay to let bluetoothd process the unpair
        dlog("BLE: Waiting 3s for bluetoothd to process unpair, then reconnecting...")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self = self else { return }
            dlog("BLE: Attempting auto-reconnect after nuclear rebond")
            self.autoReconnect()
        }
    }

    /// Vendor DELETE_BOND reconnect: disconnect, remove SMP bond, and reconnect.
    ///
    /// Similar to `nuclearRebond()` but does NOT set `nuclearRebondRequested` on the
    /// AiDex manager, so the reconnect follows the vendor-native PAIR/BOND path instead
    /// of the unbonded handshake plan.
    ///
    /// Called after AiDexSensorManager has sent the vendor DELETE_BOND command (B4 02 8B)
    /// and received acknowledgment. The sensor's internal vendor bond is cleared; now we
    /// need to clear the macOS SMP bond and reconnect so CoreBluetooth re-pairs fresh.
    private func performVendorDeleteBondReconnect() {
        dlog("BLE: ===== VENDOR DELETE_BOND RECONNECT — removing SMP bond and reconnecting fresh =====")

        // Disconnect
        if connectedSensorType == .aidex {
            aidexManager.detach()
        }
        if let peripheral = connectedPeripheral {
            // Remove SMP bond via private API
            #if os(macOS)
            aidexManager.nuclearUnpair(peripheral, centralManager: centralManager)
            #endif

            centralManager.cancelPeripheralConnection(peripheral)
            dlog("BLE: Disconnected for vendor DELETE_BOND reconnect")
        }

        // Reset connection state but KEEP the saved peripheral UUID/serial for reconnect
        connectionState = .disconnected
        connectedPeripheral = nil
        connectedSensorType = nil
        needsEncryptionReconnect = false

        // Reconnect after a delay to let bluetoothd process the unpair
        dlog("BLE: Waiting 3s for bluetoothd to process unpair, then reconnecting...")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self = self else { return }
            dlog("BLE: Attempting auto-reconnect after vendor DELETE_BOND")
            self.autoReconnect()
        }
    }

    /// Auto-reconnect to last known sensor.
    func autoReconnect() {
        guard let lastSerial = UserDefaults.standard.string(forKey: "last_sensor_serial"),
              !lastSerial.isEmpty else {
            dlog("BLE: autoReconnect skipped — no saved sensor serial")
            return
        }

        // Check for nuclear rebond flag (set via: defaults write com.iglucco.app nuclear_rebond -bool true)
        if UserDefaults.standard.bool(forKey: "nuclear_rebond") {
            UserDefaults.standard.removeObject(forKey: "nuclear_rebond")
            dlog("BLE: ===== NUCLEAR REBOND FLAG DETECTED — will remove bond and reconnect fresh =====")
        }

        // Check for vendor DELETE_BOND reset flag
        // (set via: defaults write com.iglucco.app reset_vendor_delete_bond -bool true)
        // This clears the vendorDeleteBondCompleted flag so DELETE_BOND will be sent again.
        if UserDefaults.standard.bool(forKey: "reset_vendor_delete_bond") {
            UserDefaults.standard.removeObject(forKey: "reset_vendor_delete_bond")
            // Clear the per-sensor flag
            if let serial = UserDefaults.standard.string(forKey: "last_sensor_serial") {
                UserDefaults.standard.removeObject(forKey: "aidex_vendor_delete_bond_done_\(serial)")
                dlog("BLE: ===== VENDOR DELETE_BOND RESET — will send DELETE_BOND on next connection to \(serial) =====")
            }
        }

        if let lastUUID = UserDefaults.standard.string(forKey: "last_peripheral_uuid"),
           let uuid = UUID(uuidString: lastUUID) {
            dlog("BLE: autoReconnect trying UUID \(lastUUID) serial \(lastSerial)")
            let peripherals = centralManager.retrievePeripherals(withIdentifiers: [uuid])
            if let peripheral = peripherals.first {
                // Restore sensor type from saved info
                if let typeString = UserDefaults.standard.string(forKey: "last_sensor_type"),
                   let sensorType = SensorType(rawValue: typeString) {
                    connectedSensorType = sensorType
                    dlog("BLE: restored sensor type = \(sensorType.displayName)")
                }
                sensorSerial = lastSerial
                performGATTConnect(peripheral: peripheral)
                return
            } else {
                dlog("BLE: retrievePeripherals returned empty for UUID \(lastUUID) — falling back to scan")
                startScanForReconnect()
                return
            }
        }

        // No saved UUID at all — try scan-based reconnect
        dlog("BLE: no saved peripheral UUID — trying scan-based reconnect for \(lastSerial)")
        startScanForReconnect()
    }

    /// Scan-based reconnect fallback: scan for the saved sensor by name when
    /// `retrievePeripherals` can't find it (e.g., after macOS reboot, bluetoothd restart).
    /// Auto-connects when the saved sensor is found. Times out after 30 seconds.
    private func startScanForReconnect() {
        guard centralManager.state == .poweredOn else {
            dlog("BLE: Cannot start scan-for-reconnect — Bluetooth not powered on")
            return
        }

        guard let savedSerial = UserDefaults.standard.string(forKey: "last_sensor_serial"),
              !savedSerial.isEmpty else {
            dlog("BLE: Cannot start scan-for-reconnect — no saved sensor serial")
            return
        }

        // Don't start a new scan if we're already connecting/connected
        guard connectionState == .disconnected || connectionState == .scanning else { return }

        dlog("BLE: Starting scan-for-reconnect targeting serial \(savedSerial)")

        // Restore sensor type early so we know how to handle the connection
        if let typeString = UserDefaults.standard.string(forKey: "last_sensor_type"),
           let sensorType = SensorType(rawValue: typeString) {
            connectedSensorType = sensorType
        }
        sensorSerial = savedSerial

        // Stop any existing scan, then start scanning with duplicates allowed
        // (so we also catch broadcast glucose while searching)
        centralManager.stopScan()
        isBroadcastScanning = true
        broadcastTargetName = savedSerial
        broadcastSensorInfoEmitted = false

        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )

        // Enable auto-connect-on-discovery flag
        scanReconnectTargetSerial = savedSerial

        // Timeout after 60 seconds
        let scanGeneration = reconnectAttempt
        DispatchQueue.main.asyncAfter(deadline: .now() + 60.0) { [weak self] in
            guard let self = self else { return }
            // Only cancel if we haven't connected and scan generation matches
            guard self.scanReconnectTargetSerial != nil,
                  self.connectionState == .disconnected || self.connectionState == .scanning,
                  self.reconnectAttempt == scanGeneration else { return }
            dlog("BLE: Scan-for-reconnect timed out after 60s")
            self.scanReconnectTargetSerial = nil
        }
    }

    /// Serial number of a sensor we're actively scanning to reconnect to.
    /// When set, `didDiscover` will auto-connect matching peripherals.
    private var scanReconnectTargetSerial: String?

    /// Actually perform the GATT connect (factored out of autoReconnect).
    private func performGATTConnect(peripheral: CBPeripheral) {
        connectionState = .connecting
        connectedPeripheral = peripheral
        peripheral.delegate = self
        centralManager.connect(peripheral, options: nil)
        dlog("BLE: GATT connecting to \(sensorSerial) (\(peripheral.identifier.uuidString))")
    }

    // MARK: - Private Helpers

    /// Identify sensor type from advertised service UUIDs and/or device name
    private func identifySensorType(from advertisedServices: [CBUUID], name: String?) -> SensorType? {
        // Check service UUIDs first
        for uuid in advertisedServices {
            switch uuid {
            case SensorServiceUUID.libre3Service: return .libre3
            case SensorServiceUUID.libre2Service: return .libre2
            case SensorServiceUUID.dexcomService: return .dexcomG7
            case SensorServiceUUID.sibionicsService: return .sibionics
            case SensorServiceUUID.aidexPrimaryService, SensorServiceUUID.aidexCGMService: return .aidex
            case SensorServiceUUID.accuChekService: return .accuChek
            default: continue
            }
        }

        // Fallback: identify AiDex by device name prefix
        if AiDexAdvertisement.isAiDexDevice(name: name) {
            return .aidex
        }

        // Fallback: identify SiBionics by device name pattern
        if SiBionicsSensorManager.isSiBionicsDevice(name: name) {
            return .sibionics
        }

        return nil
    }

    private var reconnectAttempt: Int = 0
    private static let maxReconnectAttempts = 60

    private func scheduleReconnect() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        reconnectAttempt = 0

        // First attempt immediately
        dlog("BLE: Reconnect — trying immediately")
        autoReconnect()

        // Then schedule retries with backoff
        scheduleNextReconnectAttempt()
    }

    private func scheduleNextReconnectAttempt() {
        reconnectAttempt += 1

        guard reconnectAttempt < BLEManager.maxReconnectAttempts else {
            dlog("BLE: Reconnect — giving up after \(reconnectAttempt) attempts, falling back to scan")
            startScanForReconnect()
            return
        }

        // Backoff: 2s, 3s, 5s, then 5s forever
        let delay: TimeInterval
        switch reconnectAttempt {
        case 1: delay = 2.0
        case 2: delay = 3.0
        default: delay = 5.0
        }

        reconnectTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            guard self.connectionState == .disconnected else {
                self.reconnectTimer = nil
                return
            }
            dlog("BLE: Reconnect attempt \(self.reconnectAttempt + 1)")
            self.autoReconnect()
            self.scheduleNextReconnectAttempt()
        }
    }

    /// Route received data to the appropriate sensor parser.
    /// AiDex data is handled by AiDexSensorManager; others use stub parsers.
    private func handleReceivedData(_ data: Data, from characteristic: CBCharacteristic) {
        guard let sensorType = connectedSensorType else { return }

        switch sensorType {
        case .aidex:
            // AiDex data is handled by AiDexSensorManager's own delegate methods
            // This path should not be reached for AiDex — log if it does
            logger.warning("AiDex data routed through generic handler — should use AiDexSensorManager")
        case .sibionics:
            // SiBionics data is handled by SiBionicsSensorManager's own delegate methods
            // This path should not be reached for SiBionics — log if it does
            logger.warning("SiBionics data routed through generic handler — should use SiBionicsSensorManager")
        case .libre3:
            parseLibre3Data(data)
        case .libre2:
            parseLibre2Data(data)
        case .dexcomG7:
            parseDexcomData(data)
        case .accuChek:
            parseAccuChekData(data)
        default:
            logger.warning("Unknown sensor type for data parsing")
        }
    }

    // MARK: - Stub Sensor Data Parsers (Non-AiDex)
    // These are placeholders — real implementations need proper crypto/protocol work

    private func parseLibre3Data(_ data: Data) {
        // Libre 3 BLE protocol: encrypted glucose packets
        // Real implementation needs ASCON-128a decryption
        guard data.count >= 4 else { return }

        let valueMgdl = Float(data[0]) + Float(data[1]) * 256.0
        let rawMgdl = valueMgdl
        let rate: Float? = data.count >= 6 ? Float(Int16(data[4]) | (Int16(data[5]) << 8)) / 10.0 : nil

        if valueMgdl > 20 && valueMgdl < 500 {
            onGlucoseReading?(valueMgdl / 10.0, rawMgdl / 10.0, 0, 0, 0, rate, sensorSerial)
        }
    }

    private func parseLibre2Data(_ data: Data) {
        // Libre 2 BLE protocol: AES-CCM encrypted
        guard data.count >= 7 else { return }

        let valueMgdl = Float(UInt16(data[1]) | (UInt16(data[2]) << 8)) / 10.0
        let rawMgdl = Float(UInt16(data[3]) | (UInt16(data[4]) << 8)) / 10.0

        if valueMgdl > 2 && valueMgdl < 500 {
            onGlucoseReading?(valueMgdl, rawMgdl, 0, 0, 0, nil, sensorSerial)
        }
    }

    private func parseDexcomData(_ data: Data) {
        guard data.count >= 6 else { return }

        let valueMgdl = Float(UInt16(data[2]) | (UInt16(data[3]) << 8))
        let trend = Int8(bitPattern: data[4])
        let rate = Float(trend) / 10.0

        if valueMgdl > 20 && valueMgdl < 500 {
            onGlucoseReading?(valueMgdl, valueMgdl, 0, 0, 0, rate, sensorSerial)
        }
    }

    private func parseAccuChekData(_ data: Data) {
        guard data.count >= 10 else { return }

        let flags = data[0]
        let hasMgdl = (flags & 0x04) == 0

        let raw = UInt16(data[8]) | (UInt16(data[9]) << 8)
        let mantissa = Int16(raw & 0x0FFF)
        let exponent = Int8(Int16(raw >> 12) | (raw & 0x0800 != 0 ? Int16(bitPattern: 0xF000) : 0))
        var valueMgdl = Float(mantissa) * pow(10, Float(exponent))

        if !hasMgdl {
            valueMgdl *= 18.0182
        }

        if valueMgdl > 20 && valueMgdl < 500 {
            onGlucoseReading?(valueMgdl, valueMgdl, 0, 0, 0, nil, sensorSerial)
        }
    }

    /// Write data to the connected sensor (for commands, authentication, etc.)
    func writeToSensor(_ data: Data) {
        guard let peripheral = connectedPeripheral,
              let characteristic = writeCharacteristic else {
            logger.warning("Cannot write: no connected peripheral or write characteristic")
            return
        }
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
    }

    // MARK: - Broadcast Glucose Scanning

    /// Start scanning for AiDex broadcast glucose data from BLE advertisements.
    ///
    /// This does NOT connect to the sensor — it just listens for manufacturer data
    /// (company ID 0x0059) in BLE advertisements. The sensor continuously broadcasts
    /// current glucose, so no GATT handshake is needed.
    ///
    /// Can run simultaneously with a GATT connection (though CoreBluetooth may not
    /// deliver advertisements for a connected peripheral — we'll see).
    ///
    /// - Parameter targetName: Optional device name to filter (e.g. "AiDEX X-22222689WH").
    ///   If nil, uses saved sensor serial. If no saved serial, accepts any AiDex device.
    func startBroadcastScanning(targetName: String? = nil) {
        guard centralManager.state == .poweredOn else {
            dlog("BLE-BCAST: Cannot start broadcast scan — Bluetooth not powered on")
            return
        }

        shouldResumeBroadcastScanning = true

        // Determine target
        broadcastTargetName = targetName
            ?? UserDefaults.standard.string(forKey: "last_sensor_serial")
        broadcastSensorInfoEmitted = false

        // Stop any existing scan first
        centralManager.stopScan()

        // Scan with AllowDuplicates = true so we get repeated advertisements
        // from the same device (needed for continuous glucose updates)
        centralManager.scanForPeripherals(
            withServices: nil,  // AiDex may not advertise standard service UUIDs
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )

        isBroadcastScanning = true
        dlog("BLE-BCAST: Started broadcast scanning (target: \(broadcastTargetName ?? "any AiDex"))")
    }

    /// Stop broadcast glucose scanning.
    func stopBroadcastScanning(clearResumeIntent: Bool = true) {
        guard isBroadcastScanning else { return }
        centralManager.stopScan()
        isBroadcastScanning = false
        if clearResumeIntent {
            shouldResumeBroadcastScanning = false
        }
        dlog("BLE-BCAST: Stopped broadcast scanning")
    }

    // MARK: - Private: Broadcast Advertisement Processing

    /// Process a BLE advertisement for AiDex broadcast glucose data.
    /// Called from `centralManager(_:didDiscover:advertisementData:rssi:)`.
    ///
    /// Returns true if the advertisement contained valid AiDex glucose data.
    @discardableResult
    private func processAdvertisementForGlucose(
        peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: NSNumber
    ) -> Bool {
        // Get device name
        let name = peripheral.name
            ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? "Unknown"
        let advertisementLocalName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        if let advertisementLocalName, !advertisementLocalName.isEmpty {
            recentAdvertisementNames[peripheral.identifier] = advertisementLocalName
        }

        // Filter: only process AiDex devices
        guard AiDexAdvertisement.isAiDexDevice(name: name) else { return false }

        // If we have a target, only process that specific device.
        // Target can be a full device name ("AiDEX X-22222689WH") or just the serial ("22222689WH").
        if let target = broadcastTargetName, !target.isEmpty {
            guard name.contains(target) || name == target else { return false }
        }

        // Extract manufacturer data from advertisement
        guard let manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data else {
            // AiDex device seen but no manufacturer data in this advertisement
            // (This is common — not every advertisement contains manufacturer data)
            return false
        }

        // Debug: log raw manufacturer data from AiDex devices
        let hexStr = manufacturerData.map { String(format: "%02X", $0) }.joined(separator: " ")
        dlog("BLE-BCAST: \(name) mfr data (\(manufacturerData.count) bytes): \(hexStr)")

        // Try to parse the manufacturer data
        guard let reading = AiDexBroadcastParser.parse(
            rawManufacturerData: manufacturerData,
            deviceName: name
        ) else {
            // Log why parsing failed for debugging
            if manufacturerData.count >= 2 {
                let companyID = UInt16(manufacturerData[0]) | (UInt16(manufacturerData[1]) << 8)
                if companyID != AiDexBroadcastParser.companyID {
                    dlog("BLE-BCAST: REJECTED — company ID 0x\(String(companyID, radix: 16, uppercase: true)) != expected 0x0059")
                } else {
                    let payloadSize = manufacturerData.count - 2
                    if payloadSize < AiDexBroadcastParser.minimumPayloadSize {
                        dlog("BLE-BCAST: REJECTED — payload too short (\(payloadSize) bytes, need \(AiDexBroadcastParser.minimumPayloadSize))")
                    } else {
                        dlog("BLE-BCAST: REJECTED — parse returned nil (check Bubble Mini filter, offset, or glucose range)")
                    }
                }
            } else {
                dlog("BLE-BCAST: REJECTED — manufacturer data too short (\(manufacturerData.count) bytes)")
            }
            return false
        }

        // Dedup: check time offset (must be strictly greater than last stored)
        if reading.timeOffsetMinutes <= lastBroadcastOffsetMinutes && lastBroadcastOffsetMinutes > 0 {
            // Same or older reading — skip (but don't log every time, it's noisy)
            return true  // We did recognize it as AiDex data, just deduped
        }

        // Dedup: check wall-clock time (minimum 50s between stores, matching Android)
        if let lastStore = lastBroadcastStoreTime {
            let elapsed = Date().timeIntervalSince(lastStore)
            if elapsed < AiDexBroadcastParser.minStoreIntervalSeconds {
                return true  // Too soon — deduped
            }
        }

        // Valid new reading — deliver it
        let glucoseMgDl = Float(reading.bestGlucose)

        // Update dedup state
        lastBroadcastOffsetMinutes = reading.timeOffsetMinutes
        lastBroadcastStoreTime = Date()

        // Update published state
        lastBroadcastGlucose = glucoseMgDl
        lastBroadcastTime = Date()
        self.rssi = rssi.intValue

        dlog("BLE-BCAST: GLUCOSE \(reading.bestGlucose) mg/dL from \(name) (offset=\(reading.timeOffsetMinutes)min, trend=\(reading.trend), packed=\(reading.glucoseMgDl), fallback=\(reading.glucoseFallback))")

        // Emit sensor info on first reading (so the sensor appears in the UI)
        // Use the bare serial (strip "AiDEX X-" prefix) so it matches the GATT path's serial.
        // Otherwise we get duplicate sensor entries: one with "AiDEX X-22222689WH" (broadcast)
        // and one with "22222689WH" (GATT connection).
        let bareSerial = AiDexSerialCrypto.stripPrefix(name)
        if !broadcastSensorInfoEmitted {
            broadcastSensorInfoEmitted = true
            let sensorInfo = SensorInfo(
                serial: bareSerial,
                type: .aidex,
                status: .active,
                startDate: Date().addingTimeInterval(-Double(reading.timeOffsetMinutes) * 60.0),
                batteryLevel: nil,
                startDateVerified: false
            )
            dlog("BLE-BCAST: Emitting SensorInfo for broadcast sensor: \(bareSerial) (from device name: \(name))")
            onSensorInfo?(sensorInfo)
        }

        // Deliver glucose to the pipeline using the bare serial
        // rate is not directly available from broadcast, but we could compute it
        // from consecutive readings in the future
        onGlucoseReading?(glucoseMgDl, glucoseMgDl, 0, 0, 0, nil, bareSerial)

        return true
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            isBluetoothAvailable = true
            bluetoothStateDescription = "Bluetooth Ready"
            dlog("BLE: Bluetooth powered on")
            // Start broadcast scanning immediately — this gives us glucose
            // from advertisements without needing a GATT connection
            // Also try to reconnect via GATT for metadata/history
            autoReconnect()
        case .poweredOff:
            isBluetoothAvailable = false
            bluetoothStateDescription = "Bluetooth Off"
            connectionState = .disconnected
            logger.warning("Bluetooth powered off")
        case .unauthorized:
            isBluetoothAvailable = false
            bluetoothStateDescription = "Not Authorized — grant permission in System Settings > Privacy & Security > Bluetooth"
            connectionState = .error("Bluetooth not authorized")
        case .unsupported:
            isBluetoothAvailable = false
            bluetoothStateDescription = "Not Supported"
            connectionState = .error("Bluetooth not supported")
        case .resetting:
            isBluetoothAvailable = false
            bluetoothStateDescription = "Resetting..."
        default:
            bluetoothStateDescription = "Unknown (\(central.state.rawValue))"
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                         advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // === Broadcast glucose parsing (always-on when broadcast scanning) ===
        if isBroadcastScanning {
            processAdvertisementForGlucose(
                peripheral: peripheral,
                advertisementData: advertisementData,
                rssi: RSSI
            )
        }

        // === Auto-connect for scan-based reconnect ===
        // When retrievePeripherals fails (e.g. after reboot), we fall back to scanning.
        // If we discover a peripheral matching our target serial, connect immediately.
        if let targetSerial = scanReconnectTargetSerial {
            let name = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String
            if let name = name, name.contains(targetSerial) {
                dlog("BLE: Scan-for-reconnect found target \(name) — auto-connecting")
                scanReconnectTargetSerial = nil
                discoveredPeripherals[peripheral.identifier] = peripheral
                connectedSensorType = identifySensorType(
                    from: advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [],
                    name: name
                )
                performGATTConnect(peripheral: peripheral)
                return
            }
        }

        // === Device discovery for connection UI ===
        // (Skip adding to discoveredDevices if we're only broadcast scanning
        // and not in the interactive scan flow — reduces noise)
        guard connectionState == .scanning else { return }

        let advertisementLocalName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? advertisementLocalName ?? "Unknown"
        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let sensorType = identifySensorType(from: serviceUUIDs, name: name)

        if let advertisementLocalName, !advertisementLocalName.isEmpty {
            recentAdvertisementNames[peripheral.identifier] = advertisementLocalName
            UserDefaults.standard.set(advertisementLocalName, forKey: "sibionics_ble_local_name_\(peripheral.identifier.uuidString)")
        }

        // Only show devices we can identify as CGM sensors
        guard sensorType != nil || name != "Unknown" else { return }

        // Cache the CBPeripheral (required: CoreBluetooth needs a strong reference)
        discoveredPeripherals[peripheral.identifier] = peripheral

        let device = BLEDevice(
            id: peripheral.identifier,
            name: name,
            rssi: RSSI.intValue,
            advertisedServiceUUIDs: serviceUUIDs.map(\.uuidString),
            sensorType: sensorType
        )

        // Avoid duplicates
        if !discoveredDevices.contains(where: { $0.id == device.id }) {
            discoveredDevices.append(device)
            logger.info("Discovered: \(name) (RSSI: \(RSSI.intValue), type: \(sensorType?.displayName ?? "unknown"))")

            if sensorType == .sibionics {
                let serviceList = serviceUUIDs.map(\.uuidString).joined(separator: ", ")
                dlog("BLE: SiBionics advertisement \(name) services=[\(serviceList)]")
                if let advertisementLocalName {
                    dlog("BLE: SiBionics advertisement local name=\(advertisementLocalName), peripheral.name=\(peripheral.name ?? "nil")")
                }

                if let manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
                    let hex = manufacturerData.map { String(format: "%02X", $0) }.joined(separator: " ")
                    dlog("BLE: SiBionics manufacturer data (\(manufacturerData.count) bytes): \(hex)")
                } else {
                    dlog("BLE: SiBionics advertisement has no manufacturer data")
                }

                if let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data], !serviceData.isEmpty {
                    for (uuid, data) in serviceData {
                        let hex = data.map { String(format: "%02X", $0) }.joined(separator: " ")
                        dlog("BLE: SiBionics service data \(uuid.uuidString) (\(data.count) bytes): \(hex)")
                    }
                } else {
                    dlog("BLE: SiBionics advertisement has no service data")
                }
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectionState = .connected
        connectedPeripheral = peripheral

        // Stop reconnect timer — we're connected now
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        scanReconnectTargetSerial = nil
        reconnectAttempt = 0

        // Save for auto-reconnect
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: "last_peripheral_uuid")
        UserDefaults.standard.set(sensorSerial, forKey: "last_sensor_serial")
        if let sensorType = connectedSensorType {
            UserDefaults.standard.set(sensorType.rawValue, forKey: "last_sensor_type")
        }

        dlog("BLE: CONNECTED to \(peripheral.name ?? "unknown") (UUID: \(peripheral.identifier.uuidString))")

        // On macOS, CoreBluetooth stops delivering advertisements from a connected
        // peripheral, so broadcast scanning is useless during GATT connection.
        // The broadcast glucose was already captured during the broadcast-first phase.
        // Stop scanning to reduce noise and power usage.
        if isBroadcastScanning {
            dlog("BLE: Stopping broadcast scanning (macOS won't deliver ads from connected peripheral)")
            stopBroadcastScanning(clearResumeIntent: false)
        }

        // Route to sensor-specific manager
        if connectedSensorType == .aidex {
            dlog("BLE: delegating to AiDexSensorManager")
            // AiDex: delegate everything to AiDexSensorManager
            // It will handle service discovery, handshake, and data parsing
            aidexManager.attach(peripheral: peripheral, serial: sensorSerial, centralManager: centralManager)
        } else if connectedSensorType == .sibionics {
            dlog("BLE: delegating to SiBionicsSensorManager")
            // SiBionics: delegate everything to SiBionicsSensorManager
            // It will handle service discovery, handshake, and data parsing
            sibionicsManager.attach(
                peripheral: peripheral,
                serial: sensorSerial,
                centralManager: centralManager,
                advertisedLocalName: recentAdvertisementNames[peripheral.identifier]
                    ?? UserDefaults.standard.string(forKey: "sibionics_ble_local_name_\(peripheral.identifier.uuidString)")
            )
        } else {
            // Generic path: discover all advertised services
            peripheral.delegate = self
            peripheral.discoverServices(SensorServiceUUID.allServices)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let errorMessage: String
        var isPairingError = false

        if let error = error {
            let nsError = error as NSError
            // CBError codes related to pairing
            // CBError.peerRemovedPairingInformation = 14
            // CBError.encryptionTimedOut = 11
            // CBATTError.insufficientAuthentication = 5
            // CBATTError.insufficientEncryption = 15
            if nsError.domain == CBErrorDomain {
                switch nsError.code {
                case 14: // peerRemovedPairingInformation
                    isPairingError = true
                    errorMessage = "Sensor is paired to another device. Unpair the sensor from the other device first (e.g., forget it in Bluetooth settings on your phone), then try again."
                case 11: // encryptionTimedOut
                    isPairingError = true
                    errorMessage = "Pairing timed out. The sensor may be bonded to another device."
                default:
                    errorMessage = error.localizedDescription
                }
            } else if nsError.domain == CBATTErrorDomain {
                switch nsError.code {
                case 5: // insufficientAuthentication
                    isPairingError = true
                    errorMessage = "Authentication required. The sensor needs to be paired first."
                case 15: // insufficientEncryption
                    isPairingError = true
                    errorMessage = "Encryption required. The sensor needs to be paired."
                default:
                    errorMessage = error.localizedDescription
                }
            } else {
                errorMessage = error.localizedDescription
            }
        } else {
            errorMessage = "Connection failed (unknown reason)"
        }

        connectionState = .error(errorMessage)
        dlog("BLE: FAILED to connect: \(errorMessage) (pairing issue: \(isPairingError))")

        if isPairingError {
            // For pairing errors, notify the AiDex manager if relevant
            if connectedSensorType == .aidex {
                aidexManager.handlePairingError(errorMessage)
            }
            // Notify listeners about the pairing error
            onPairingError?(errorMessage)
            // Don't auto-reconnect for pairing errors — user needs to take action
        } else {
            scheduleReconnect()
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // Check if this disconnect is an intentional encryption reconnect
        let isEncryptionReconnect = needsEncryptionReconnect
        needsEncryptionReconnect = false

        // Check if this disconnect is due to a sensor reset (auto-reconnect needed)
        let isResetReconnect = pendingResetReconnect
        pendingResetReconnect = false

        // Clean up sensor-specific managers (skip if already detached by encryption reconnect)
        if connectedSensorType == .aidex && !isEncryptionReconnect {
            aidexManager.detach()
        } else if connectedSensorType == .sibionics {
            sibionicsManager.detach()
        }

        // Check if the disconnect was due to a pairing issue
        var isPairingDisconnect = false
        if let error = error {
            let nsError = error as NSError
            if nsError.domain == CBErrorDomain && (nsError.code == 14 || nsError.code == 11) {
                isPairingDisconnect = true
                connectionState = .error("Sensor disconnected due to pairing issue. It may be bonded to another device.")
            }
        }

        if !isPairingDisconnect && !isEncryptionReconnect {
            connectionState = .disconnected
        }

        connectedPeripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        dlog("BLE: DISCONNECTED from \(peripheral.name ?? "unknown"): \(error?.localizedDescription ?? "clean")\(isEncryptionReconnect ? " (encryption reconnect)" : "")\(isResetReconnect ? " (reset reconnect)" : "")")

        // Restart broadcast scanning immediately — provides glucose data from advertisements
        // as a bridge during the reconnect gap. macOS only delivers advertisements from
        // disconnected peripherals, so this is useful precisely when GATT is down.
        if !isEncryptionReconnect && shouldResumeBroadcastScanning {
            startBroadcastScanning()
        }

        if isEncryptionReconnect {
            // Immediately reconnect — CoreBluetooth should auto-encrypt using stored LTK
            dlog("BLE: Reconnecting immediately for encryption activation...")
            connectionState = .connecting
            connectedPeripheral = peripheral
            peripheral.delegate = self
            centralManager.connect(peripheral, options: [
                CBConnectPeripheralOptionNotifyOnConnectionKey: true,
                CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
            ])
        } else if isResetReconnect {
            // Sensor reset — remove stale SMP bond (sensor cleared its bond table),
            // then auto-reconnect after a delay for the sensor to reboot.
            dlog("BLE: ===== POST-RESET RECONNECT — removing stale bond, will reconnect in 5s =====")
            #if os(macOS)
            aidexManager.nuclearUnpair(peripheral, centralManager: centralManager)
            #endif
            connectedSensorType = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                guard let self = self else { return }
                dlog("BLE: Attempting auto-reconnect after sensor reset...")
                self.autoReconnect()
            }
        } else if !isPairingDisconnect {
            scheduleReconnect()
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] {
            for peripheral in peripherals {
                if peripheral.state == .connected {
                    connectedPeripheral = peripheral
                    connectionState = .connected

                    // Restore sensor type and re-attach AiDex manager if needed
                    if let typeString = UserDefaults.standard.string(forKey: "last_sensor_type"),
                       let sensorType = SensorType(rawValue: typeString) {
                        connectedSensorType = sensorType
                        sensorSerial = UserDefaults.standard.string(forKey: "last_sensor_serial") ?? ""

                        if sensorType == .aidex {
                            aidexManager.attach(peripheral: peripheral, serial: sensorSerial, centralManager: centralManager)
                        } else if sensorType == .sibionics {
                            sibionicsManager.attach(
                                peripheral: peripheral,
                                serial: sensorSerial,
                                centralManager: centralManager,
                                advertisedLocalName: self.recentAdvertisementNames[peripheral.identifier]
                                    ?? UserDefaults.standard.string(forKey: "sibionics_ble_local_name_\(peripheral.identifier.uuidString)")
                            )
                        } else {
                            peripheral.delegate = self
                        }
                    } else {
                        peripheral.delegate = self
                    }

                    logger.info("Restored connection to \(peripheral.name ?? "unknown")")
                    dlog("BLE: restored connection to \(peripheral.name ?? "unknown")")
                }
            }
        }
    }
}

// MARK: - CBPeripheralDelegate (Generic / Non-AiDex Sensors)

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        // AiDex and SiBionics have their own delegates — this handles generic sensors only
        if connectedSensorType == .aidex || connectedSensorType == .sibionics { return }

        guard let services = peripheral.services else { return }

        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if connectedSensorType == .aidex || connectedSensorType == .sibionics { return }

        guard let characteristics = service.characteristics else { return }

        for characteristic in characteristics {
            if characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: characteristic)
                notifyCharacteristic = characteristic
                logger.info("Subscribed to notifications: \(characteristic.uuid)")
            }

            if characteristic.properties.contains(.write) || characteristic.properties.contains(.writeWithoutResponse) {
                writeCharacteristic = characteristic
                logger.info("Found write characteristic: \(characteristic.uuid)")
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, error == nil else {
            logger.error("Error reading characteristic: \(error?.localizedDescription ?? "unknown")")
            return
        }

        // AiDex/SiBionics data is handled by their own delegates (sensor manager is the peripheral delegate)
        if connectedSensorType == .aidex || connectedSensorType == .sibionics { return }

        handleReceivedData(data, from: characteristic)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if connectedSensorType == .aidex || connectedSensorType == .sibionics { return }

        if let error = error {
            logger.error("Notification state error for \(characteristic.uuid): \(error.localizedDescription)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if connectedSensorType == .aidex || connectedSensorType == .sibionics { return }

        if let error = error {
            logger.error("Write failed for \(characteristic.uuid): \(error.localizedDescription)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        rssi = RSSI.intValue
    }
}
