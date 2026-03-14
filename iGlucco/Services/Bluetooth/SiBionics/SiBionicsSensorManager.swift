// iGlucco - iOS/Mac CGM Monitor
// Services/Bluetooth/SiBionics/SiBionicsSensorManager.swift
// SiBionics CGM CoreBluetooth state machine
// Handles connection, handshake, authentication, and glucose streaming
//
// Protocol: RC4-encrypted packets over custom FF30 service
// Handshake: auth -> activation -> time sync -> data request -> streaming

import Foundation
import CoreBluetooth
import Combine
import os.log

// MARK: - Connection Phase

/// Connection states for the SiBionics handshake/streaming protocol
enum SiBionicsConnectionPhase: Equatable, CustomStringConvertible {
    /// Not connected
    case disconnected
    /// CBPeripheral connected, discovering services
    case discoveringServices
    /// Services found, discovering characteristics
    case discoveringCharacteristics
    /// Enabling notifications on FF31
    case enablingNotifications
    /// Auth packet sent, waiting for sensor response
    case authenticating
    /// Activation packet sent, waiting for sensor response
    case activating
    /// Time sync packet sent, waiting for sensor response
    case syncingTime
    /// Data request sent, waiting for streaming to begin
    case requestingData
    /// Receiving glucose data
    case streaming
    /// Error state
    case error(String)

    var description: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .discoveringServices: return "Discovering Services"
        case .discoveringCharacteristics: return "Discovering Characteristics"
        case .enablingNotifications: return "Enabling Notifications"
        case .authenticating: return "Authenticating"
        case .activating: return "Activating"
        case .syncingTime: return "Syncing Time"
        case .requestingData: return "Requesting Data"
        case .streaming: return "Streaming"
        case .error(let msg): return "Error: \(msg)"
        }
    }
}

// MARK: - SiBionics Sensor Manager

/// Manages the complete lifecycle of a SiBionics CGM sensor connection.
///
/// Responsibilities:
/// - Service/characteristic discovery for FF31 (notify) and FF32 (write)
/// - RC4-encrypted 4-step handshake: auth -> activation -> time sync -> data request
/// - Glucose data packet decryption and parsing
/// - Reconnection with persisted last-known index for history backfill
/// - Sensor variant detection (Chinese, EU, Hematonix, SiBionics 2, GS3)
///
/// This class does NOT own the CBCentralManager. It receives a connected CBPeripheral
/// from BLEManager and manages the sensor-specific protocol from there.
final class SiBionicsSensorManager: NSObject, ObservableObject {

    // MARK: - Published State

    @Published private(set) var phase: SiBionicsConnectionPhase = .disconnected
    @Published private(set) var lastGlucoseMgdL: Float?
    @Published private(set) var lastTrend: SiBionicsTrend?
    @Published private(set) var packetsReceived: Int = 0
    @Published private(set) var readingsReceived: Int = 0

    // MARK: - Callbacks

    /// Called when a valid glucose reading is parsed.
    /// Parameters: (glucoseMgDl, rawValue, rawI1, rawI2, sensorGlucose, sensorSerial)
    /// - rawI1 = temperature (raw)
    /// - rawI2 = impedance (raw)
    /// - sensorGlucose = same as glucoseMgDl (no separate calibration channel)
    var onGlucoseReading: ((Float, Float, Float, Float, Float, String) -> Void)?

    /// Called when sensor info changes (status, start time, etc.)
    var onSensorInfo: ((SensorInfo) -> Void)?

    /// Called on connection error
    var onError: ((String) -> Void)?

    /// Called when history readings are fetched (backfill on reconnect).
    /// Parameters: array of (timestamp, valueMgDl, rawValueMgDl, rawI1, rawI2, sensorGlucoseMgDl, sensorSerial)
    var onHistoryReadings: (([(timestamp: Date, value: Float, rawValue: Float, rawI1: Float, rawI2: Float, sensorGlucose: Float, sensorSerial: String)]) -> Void)?

    /// Called to look up a previously persisted sensor's info (for start date preservation).
    var lookupPersistedSensor: ((String) -> SensorInfo?)?

    // MARK: - Private Properties

    private let logger = Logger(subsystem: "com.iglucco", category: "SiBionics")

    private var peripheral: CBPeripheral?
    private var centralManager: CBCentralManager?
    private var sensorSerial: String = ""

    /// BLE characteristics
    private var notifyCharacteristic: CBCharacteristic?  // FF31
    private var writeCharacteristic: CBCharacteristic?   // FF32

    /// Session identity key derived from variant registration key
    private var sessionKey: [UInt8]?

    /// Sensor variant (determines which registration key to use)
    private var variant: SiBionicsVariant = .eu

    /// Sensor MAC address (6 bytes, from CoreBluetooth identifier or advertisement)
    private var sensorMAC: [UInt8]?

    /// Last known reading index — used for history backfill on reconnect
    private var lastKnownIndex: UInt16 = 0

    /// Sensor start time (computed from first reading: eventTime - index * 60)
    private var sensorStartTime: Date?

    /// Timeout timer for handshake phases
    private var handshakeTimeout: Timer?
    private static let handshakeTimeoutInterval: TimeInterval = 15.0

    /// Timeout for data streaming (no data received)
    private var streamingTimeout: Timer?
    private static let streamingTimeoutInterval: TimeInterval = 300.0  // 5 minutes

    // MARK: - Attach / Detach

    /// Called by BLEManager when a SiBionics peripheral connects.
    /// Takes over as CBPeripheralDelegate and starts the protocol.
    func attach(peripheral: CBPeripheral, serial: String, centralManager: CBCentralManager) {
        detach()  // Clean up any previous state

        self.peripheral = peripheral
        self.sensorSerial = serial
        self.centralManager = centralManager

        // Determine variant from sensor name/serial
        self.variant = detectVariant(name: peripheral.name, serial: serial)

        // Derive session key for this variant
        guard let key = SiBionicsCrypto.deriveSessionKey(variant: variant) else {
            logger.error("SiBionics: failed to derive session key for variant \(self.variant.appId)")
            phase = .error("Key derivation failed")
            onError?("Failed to derive session key for SiBionics variant \(variant.appId)")
            return
        }
        self.sessionKey = key

        // Restore last known index from UserDefaults
        let savedIndex = UserDefaults.standard.integer(forKey: "sibionics_last_index_\(serial)")
        if savedIndex > 0 {
            lastKnownIndex = UInt16(min(savedIndex, Int(UInt16.max)))
            logger.info("SiBionics: restored last index \(self.lastKnownIndex) for \(serial)")
        }

        // Take over as peripheral delegate
        peripheral.delegate = self
        phase = .discoveringServices

        // Discover SiBionics service
        peripheral.discoverServices([SiBionicsUUID.service])

        logger.info("SiBionics: attached to \(peripheral.name ?? "unknown") serial=\(serial) variant=\(self.variant.appId)")
    }

    /// Called by BLEManager on disconnect or when forgetting the sensor.
    func detach() {
        handshakeTimeout?.invalidate()
        handshakeTimeout = nil
        streamingTimeout?.invalidate()
        streamingTimeout = nil

        if let peripheral = peripheral {
            // Unsubscribe from notifications
            if let notify = notifyCharacteristic {
                peripheral.setNotifyValue(false, for: notify)
            }
            // Don't nil the delegate here — BLEManager may reassign it
        }

        peripheral = nil
        centralManager = nil
        notifyCharacteristic = nil
        writeCharacteristic = nil
        sensorMAC = nil
        phase = .disconnected

        logger.info("SiBionics: detached")
    }

    // MARK: - Variant Detection

    /// Detect the SiBionics variant from the sensor's BLE name and serial.
    ///
    /// The variant determines which registration key and session identity key to use.
    /// Detection heuristics:
    /// - GS3 sensors have "GS3" or "gs3" in their name
    /// - SiBionics 2 sensors have specific name patterns (subtype 3)
    /// - Default to EU variant for non-Chinese regions
    ///
    /// TODO: Refine detection as more real sensor data becomes available.
    private func detectVariant(name: String?, serial: String) -> SiBionicsVariant {
        let deviceName = (name ?? "").lowercased()

        // GS3 detection
        if deviceName.contains("gs3") || deviceName.contains("gks2") {
            // Use iOS key for GS3 (both keys produce same session key)
            return .gs3iOS
        }

        // Try to match based on the 4-digit suffix pattern from SiBionicsSetupWizard
        // SiBionics 2 uses subtype 3, requires explicit transmitter code
        // For now, use the EU variant as default (most common for non-Chinese users)

        // The user can test with Chinese and SiBionics 2 sensors.
        // Since Chinese and SiBionics 2 share the same session key ("GKSHGDU0TYA456G4"),
        // and EU/GS3 share "THE544U0TYITE461", the variant mainly matters for
        // the app name verification step.

        // Check persisted variant preference
        if let savedVariant = UserDefaults.standard.string(forKey: "sibionics_variant_\(serial)"),
           let saved = SiBionicsVariant(rawValue: Int(savedVariant) ?? -1) {
            return saved
        }

        return .eu
    }

    /// Detect the SiBionics sensor variant from the device name.
    /// Returns true if this device name looks like a SiBionics sensor.
    static func isSiBionicsDevice(name: String?) -> Bool {
        guard let name = name, !name.isEmpty else { return false }
        let lower = name.lowercased()

        // Known SiBionics device name patterns:
        // - 10-char alphanumeric names like "P225043JMV"
        // - Names containing "sibionics", "gs3", "sijoy", "eco"
        if lower.contains("sibionics") || lower.contains("sijoy") ||
           lower.contains("gs3") || lower.contains("gks2") {
            return true
        }

        // SiBionics sensors typically have 10-character alphanumeric names
        // This is a heuristic — service UUID matching is more reliable
        return false
    }

    // MARK: - Protocol State Machine

    /// Send the initial auth packet to start the handshake.
    private func sendAuthPacket() {
        guard let peripheral = peripheral,
              let writeChar = writeCharacteristic,
              let sessionKey = sessionKey else {
            logger.error("SiBionics: cannot send auth — missing peripheral/characteristic/key")
            return
        }

        // Get MAC address from peripheral identifier
        // CoreBluetooth doesn't expose the raw MAC on macOS/iOS, so we use
        // a zeroed MAC (the sensor accepts it for auth)
        let mac = sensorMAC ?? [UInt8](repeating: 0, count: 6)

        let encrypted = SiBionicsPacketBuilder.buildAuthPacket(
            macAddress: mac,
            sessionKey: sessionKey
        )

        phase = .authenticating
        peripheral.writeValue(Data(encrypted), for: writeChar, type: .withResponse)
        startHandshakeTimeout()

        logger.info("SiBionics: sent auth packet (\(encrypted.count) bytes)")
    }

    /// Handle a handshake response and send the next command.
    private func handleHandshakeResponse(_ type: SiBionicsResponseType) {
        cancelHandshakeTimeout()

        guard let peripheral = peripheral,
              let writeChar = writeCharacteristic else {
            logger.error("SiBionics: cannot continue handshake — missing peripheral/characteristic")
            return
        }

        let timestamp = UInt32(Date().timeIntervalSince1970)

        switch type {
        case .authAccepted:
            // Auth accepted -> send activation
            logger.info("SiBionics: auth accepted, sending activation")
            let encrypted = SiBionicsPacketBuilder.buildActivationPacket(timestamp: timestamp)
            phase = .activating
            peripheral.writeValue(Data(encrypted), for: writeChar, type: .withResponse)
            startHandshakeTimeout()

        case .timeSyncNeeded:
            // Time sync needed -> send time sync
            logger.info("SiBionics: time sync needed, sending isec update")
            let encrypted = SiBionicsPacketBuilder.buildTimeSyncPacket(timestamp: timestamp)
            phase = .syncingTime
            peripheral.writeValue(Data(encrypted), for: writeChar, type: .withResponse)
            startHandshakeTimeout()

        case .dataRequested:
            // Sensor wants data -> send data request with last known index
            logger.info("SiBionics: data requested, sending data request from index \(self.lastKnownIndex)")
            let encrypted = SiBionicsPacketBuilder.buildDataRequestPacket(lastIndex: lastKnownIndex)
            phase = .requestingData
            peripheral.writeValue(Data(encrypted), for: writeChar, type: .withResponse)
            startHandshakeTimeout()

        case .streamingReady:
            // Sensor is ready to stream
            logger.info("SiBionics: streaming ready")
            phase = .streaming
            startStreamingTimeout()
        }
    }

    /// Process a received glucose data packet.
    private func processGlucoseData(_ entries: [SiBionicsGlucoseEntry]) {
        guard !entries.isEmpty else {
            // Keepalive / status packet — reset streaming timeout
            resetStreamingTimeout()
            return
        }

        packetsReceived += 1
        resetStreamingTimeout()

        // If we weren't in streaming phase yet (first data packet), transition now
        if phase != .streaming {
            cancelHandshakeTimeout()
            phase = .streaming
        }

        // Compute sensor start time from first entry if not yet known
        if sensorStartTime == nil, let first = entries.first {
            let startTime = Date(timeIntervalSince1970: first.eventTime.timeIntervalSince1970 - Double(first.index) * 60.0)
            sensorStartTime = startTime
            logger.info("SiBionics: computed sensor start time: \(startTime)")
            emitSensorInfo()
        }

        // Separate history entries (reindex > 0) from live entries (reindex == 0)
        var historyEntries: [(timestamp: Date, value: Float, rawValue: Float, rawI1: Float, rawI2: Float, sensorGlucose: Float, sensorSerial: String)] = []

        for entry in entries {
            let glucoseMgdL = entry.glucoseMgdL

            // Skip clearly invalid readings
            guard glucoseMgdL > 20 && glucoseMgdL < 500 else {
                logger.warning("SiBionics: skipping invalid glucose \(glucoseMgdL) mg/dL at index \(entry.index)")
                continue
            }

            readingsReceived += 1

            // Update last known index
            if entry.index >= lastKnownIndex {
                lastKnownIndex = entry.index + 1
                UserDefaults.standard.set(Int(lastKnownIndex), forKey: "sibionics_last_index_\(sensorSerial)")
            }

            let rawValueMmolL = Float(entry.rawGlucose) / 10.0

            if entry.reindex == 0 {
                // Live/most recent entry — deliver via callback
                lastGlucoseMgdL = glucoseMgdL
                lastTrend = entry.trend

                // SiBionics doesn't have separate i1/i2/sensorGlucose channels like AiDex.
                // We map: rawI1 = temperature, rawI2 = impedance, sensorGlucose = glucoseMgdL
                onGlucoseReading?(
                    glucoseMgdL,
                    rawValueMmolL * 18.0182,  // rawValue in mg/dL
                    Float(entry.rawTemperature),
                    Float(entry.rawImpedance),
                    glucoseMgdL,  // sensorGlucose = same as calibrated
                    sensorSerial
                )
            } else {
                // History entry — batch for storage
                historyEntries.append((
                    timestamp: entry.eventTime,
                    value: glucoseMgdL,
                    rawValue: rawValueMmolL * 18.0182,
                    rawI1: Float(entry.rawTemperature),
                    rawI2: Float(entry.rawImpedance),
                    sensorGlucose: glucoseMgdL,
                    sensorSerial: sensorSerial
                ))
            }
        }

        // Deliver history entries if any
        if !historyEntries.isEmpty {
            logger.info("SiBionics: delivering \(historyEntries.count) history entries")
            onHistoryReadings?(historyEntries)
        }
    }

    // MARK: - Sensor Info

    private func emitSensorInfo() {
        let startDate = sensorStartTime ?? Date()
        let startVerified = sensorStartTime != nil

        // Check if we have a persisted sensor with a known start date
        if let persisted = lookupPersistedSensor?(sensorSerial) {
            onSensorInfo?(SensorInfo(
                serial: sensorSerial,
                type: .sibionics,
                status: .active,
                startDate: persisted.startDate,
                lastReading: Date(),
                startDateVerified: persisted.startDateVerified
            ))
        } else {
            onSensorInfo?(SensorInfo(
                serial: sensorSerial,
                type: .sibionics,
                status: .active,
                startDate: startDate,
                lastReading: Date(),
                startDateVerified: startVerified
            ))
        }
    }

    // MARK: - Timeouts

    private func startHandshakeTimeout() {
        handshakeTimeout?.invalidate()
        handshakeTimeout = Timer.scheduledTimer(withTimeInterval: Self.handshakeTimeoutInterval, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.logger.warning("SiBionics: handshake timeout in phase \(self.phase.description)")
            self.onError?("Handshake timeout in phase: \(self.phase.description)")
            // Don't disconnect — try to retry the current phase
            self.retryCurrentPhase()
        }
    }

    private func cancelHandshakeTimeout() {
        handshakeTimeout?.invalidate()
        handshakeTimeout = nil
    }

    private func startStreamingTimeout() {
        streamingTimeout?.invalidate()
        streamingTimeout = Timer.scheduledTimer(withTimeInterval: Self.streamingTimeoutInterval, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.logger.warning("SiBionics: streaming timeout — no data for \(Self.streamingTimeoutInterval)s")
            self.onError?("No data received for \(Int(Self.streamingTimeoutInterval))s")
        }
    }

    private func resetStreamingTimeout() {
        if phase == .streaming {
            startStreamingTimeout()
        }
    }

    private func retryCurrentPhase() {
        switch phase {
        case .authenticating:
            sendAuthPacket()
        case .activating, .syncingTime, .requestingData:
            // Re-send auth to restart the handshake from the beginning
            sendAuthPacket()
        default:
            break
        }
    }

    // MARK: - Write Helper

    private func writeToSensor(_ data: [UInt8]) {
        guard let peripheral = peripheral,
              let writeChar = writeCharacteristic else {
            logger.error("SiBionics: cannot write — no peripheral or write characteristic")
            return
        }
        peripheral.writeValue(Data(data), for: writeChar, type: .withResponse)
    }
}

// MARK: - CBPeripheralDelegate

extension SiBionicsSensorManager: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            logger.error("SiBionics: service discovery error: \(error.localizedDescription)")
            phase = .error("Service discovery failed: \(error.localizedDescription)")
            onError?("Service discovery failed")
            return
        }

        guard let services = peripheral.services else {
            logger.error("SiBionics: no services found")
            phase = .error("No services found")
            onError?("No SiBionics services found")
            return
        }

        // Find the SiBionics service (FF30)
        for service in services {
            if service.uuid == SiBionicsUUID.service {
                phase = .discoveringCharacteristics
                peripheral.discoverCharacteristics(
                    [SiBionicsUUID.notify, SiBionicsUUID.write],
                    for: service
                )
                logger.info("SiBionics: found FF30 service, discovering characteristics")
                return
            }
        }

        logger.error("SiBionics: FF30 service not found among \(services.map { $0.uuid.uuidString })")
        phase = .error("SiBionics service not found")
        onError?("SiBionics service (FF30) not found")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error {
            logger.error("SiBionics: characteristic discovery error: \(error.localizedDescription)")
            phase = .error("Characteristic discovery failed")
            onError?("Characteristic discovery failed")
            return
        }

        guard let characteristics = service.characteristics else {
            logger.error("SiBionics: no characteristics found")
            phase = .error("No characteristics found")
            return
        }

        for char in characteristics {
            switch char.uuid {
            case SiBionicsUUID.notify:
                notifyCharacteristic = char
                logger.info("SiBionics: found FF31 notify characteristic")
            case SiBionicsUUID.write:
                writeCharacteristic = char
                logger.info("SiBionics: found FF32 write characteristic")
            default:
                logger.info("SiBionics: found other characteristic \(char.uuid)")
            }
        }

        // Verify we found both required characteristics
        guard notifyCharacteristic != nil else {
            logger.error("SiBionics: FF31 notify characteristic not found")
            phase = .error("Notify characteristic not found")
            onError?("SiBionics notify characteristic (FF31) not found")
            return
        }

        guard writeCharacteristic != nil else {
            logger.error("SiBionics: FF32 write characteristic not found")
            phase = .error("Write characteristic not found")
            onError?("SiBionics write characteristic (FF32) not found")
            return
        }

        // Enable notifications on FF31
        phase = .enablingNotifications
        peripheral.setNotifyValue(true, for: notifyCharacteristic!)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            logger.error("SiBionics: notification state error for \(characteristic.uuid): \(error.localizedDescription)")
            phase = .error("Failed to enable notifications")
            onError?("Failed to enable notifications on \(characteristic.uuid)")
            return
        }

        if characteristic.uuid == SiBionicsUUID.notify && characteristic.isNotifying {
            logger.info("SiBionics: notifications enabled on FF31 — starting auth")
            // Notifications enabled — start the handshake
            sendAuthPacket()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, error == nil else {
            logger.error("SiBionics: read error: \(error?.localizedDescription ?? "unknown")")
            return
        }

        guard characteristic.uuid == SiBionicsUUID.notify else {
            return
        }

        // Parse the encrypted packet
        let result = SiBionicsPacketParser.parse(encrypted: data)

        switch result {
        case .handshake(let responseType):
            dlog("[SiBionics] handshake response: \(responseType) (phase: \(phase))")
            handleHandshakeResponse(responseType)

        case .glucoseData(let entries):
            if !entries.isEmpty {
                dlog("[SiBionics] received \(entries.count) glucose entries, latest: \(entries.last?.glucoseMgdL ?? 0) mg/dL, index: \(entries.last?.index ?? 0)")
            }
            processGlucoseData(entries)

        case .checksumError:
            logger.warning("SiBionics: checksum error on \(data.count)-byte packet")

        case .unknown(let plaintext):
            logger.info("SiBionics: unknown packet type, \(plaintext.count) bytes")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            logger.error("SiBionics: write error for \(characteristic.uuid): \(error.localizedDescription)")
            // Don't fail hard — the sensor might still respond
        }
    }
}
