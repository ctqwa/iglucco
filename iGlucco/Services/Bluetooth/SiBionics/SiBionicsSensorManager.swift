// iGlucco - iOS/Mac CGM Monitor
// Services/Bluetooth/SiBionics/SiBionicsSensorManager.swift
// SiBionics CGM CoreBluetooth state machine
// Handles connection, handshake, authentication, and glucose streaming
//
// Dual protocol support:
// - Chinese protocol: plaintext AA 55 packets, no auth, 14-byte entries (big-endian)
// - V120 protocol: RC4-encrypted packets, 4-step handshake, 8-byte entries (little-endian)
//
// Protocol detection: try Chinese first, fall back to V120 after 5s timeout
// or on V120 auth marker detection.

import Foundation
import CoreBluetooth
import Combine

// MARK: - Protocol Mode

/// Which wire protocol the sensor uses.
enum SiBionicsProtocolMode: Int {
    case unknown  = 0  // Not yet determined
    case chinese  = 1  // Plaintext AA 55, no auth, 14-byte BE entries
    case v120     = 2  // RC4-encrypted, 4-step handshake, 8-byte LE entries
}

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
    /// Chinese protocol probe: sent plaintext data request, waiting for response
    case probingChinese
    /// V120: auth packet sent, waiting for sensor response
    case authenticating
    /// V120: activation packet sent, waiting for sensor response
    case activating
    /// V120: time sync packet sent, waiting for sensor response
    case syncingTime
    /// V120: data request sent, waiting for streaming to begin
    case requestingData
    /// Receiving glucose data (either protocol)
    case streaming
    /// Error state
    case error(String)

    var description: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .discoveringServices: return "Discovering Services"
        case .discoveringCharacteristics: return "Discovering Characteristics"
        case .enablingNotifications: return "Enabling Notifications"
        case .probingChinese: return "Probing Chinese Protocol"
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
/// Supports two distinct protocols:
/// - **Chinese**: Used by Chinese SiBionics 1 (siSubtype=0), possibly SiBionics 2 (siSubtype=3).
///   Plaintext packets (no RC4), no auth handshake, 14-byte entries, big-endian fields.
/// - **V120**: Used by EU/Sijoy, GS3, Hematonix. RC4-encrypted, 4-step handshake
///   (auth -> activation -> time sync -> data request), 8-byte entries, little-endian fields.
///
/// Protocol detection:
/// 1. Check UserDefaults for a previously successful protocol mode for this sensor serial.
/// 2. If unknown, try Chinese first (send plaintext data request immediately).
/// 3. If sensor responds with `AA 55 09` -> Chinese confirmed.
/// 4. If sensor responds with V120 auth marker (`23 F7 6F D9 F4`) -> switch to V120.
/// 5. If no response in 5s -> fall back to V120.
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

    /// Called to look up how many readings are already persisted for this sensor.
    var lookupPersistedReadingCount: ((String) -> Int)?

    /// Called to look up recent persisted display-minus-raw deltas for this sensor.
    var lookupPersistedRecentDeltas: ((String) -> [Float])?

    // MARK: - Private Properties

    private var peripheral: CBPeripheral?
    private var centralManager: CBCentralManager?
    private var sensorSerial: String = ""

    /// BLE characteristics
    private var notifyCharacteristic: CBCharacteristic?  // FF31
    private var writeCharacteristic: CBCharacteristic?   // FF32

    /// Write type for FF32 — auto-detected from characteristic properties.
    /// Android infers this from the property bits; we do the same.
    /// .writeWithoutResponse if FF32 supports it, otherwise .withResponse.
    private var writeType: CBCharacteristicWriteType = .withoutResponse

    /// Detected protocol mode
    private var protocolMode: SiBionicsProtocolMode = .unknown

    /// Session identity key derived from variant registration key (V120 only)
    private var sessionKey: [UInt8]?

    /// Sensor variant — determines which registration key to use (V120 only)
    private var variant: SiBionicsVariant = .chinese

    /// Sensor MAC address (6 bytes, from CoreBluetooth identifier or advertisement)
    private var sensorMAC: [UInt8]?
    private var advertisedLocalName: String?

    /// Stateful SiBionics display algorithm wrapper.
    private var algorithmContext: SiBionicsAlgorithmContext?

    /// Last known reading index — used for history backfill on reconnect
    private var lastKnownIndex: UInt16 = 0

    /// Sensor start time (computed from first reading: eventTime - index * 60)
    private var sensorStartTime: Date?
    private var lastLiveIndexSeen: UInt16?

    /// Buffered history rows waiting to be flushed to the repository callback.
    private var pendingHistoryEntries: [(timestamp: Date, value: Float, rawValue: Float, rawI1: Float, rawI2: Float, sensorGlucose: Float, sensorSerial: String)] = []
    private var historyFlushTimer: Timer?
    private var historyReplayInProgress = false
    private static let historyFlushInterval: TimeInterval = 15.0
    private static let historyFlushBatchSize = 1000
    private static let historyReplayFlushBatchSize = 500

    /// Timeout timer for handshake phases / Chinese probe
    private var handshakeTimeout: Timer?

    /// Chinese probe timeout (5s) — if no response, fall back to V120
    private static let chineseProbeTimeoutInterval: TimeInterval = 5.0
    /// After an echoed AA 55 07, wait longer for the real AA 55 09 data response.
    private static let chineseDataTimeoutInterval: TimeInterval = 30.0
    /// Auth timeout is shorter (5s) to allow fast key rotation
    private static let authTimeoutInterval: TimeInterval = 5.0
    /// Other handshake phases get a longer timeout
    private static let handshakeTimeoutInterval: TimeInterval = 15.0

    /// Timeout for data streaming (no data received)
    private var streamingTimeout: Timer?
    private static let streamingTimeoutInterval: TimeInterval = 300.0  // 5 minutes

    /// Chinese protocol polling timer — requests new data every 60 seconds
    private var chinesePollingTimer: Timer?
    private static let chinesePollingInterval: TimeInterval = 60.0

    /// Juggluco wear-duration rules for SiBionics.
    /// Chinese/plaintext sensors use `(572h * 60 - 19) * 60 = 2,058,060s`.
    /// V120 subtype 1 uses `1,966,080s`; other V120 variants use `1,972,800s`.
    private static let chineseExpectedWearSeconds: TimeInterval = 2_058_060
    private static let v120Subtype1WearSeconds: TimeInterval = 1_966_080
    private static let v120OtherWearSeconds: TimeInterval = 1_972_800

    // MARK: - Key Group Rotation (V120 only)

    /// The 3 distinct key groups to try, in order.
    /// Each group maps to one or more SiBionicsVariant values that share the same session key.
    /// - Group 0: Chinese/SiBionics2 -> "GKSHGDU0TYA456G4"
    /// - Group 1: EU/GS3           -> "THE544U0TYITE461"
    /// - Group 2: Hematonix        -> "LQSS54U0RURUA99J"
    private static let keyGroupVariants: [SiBionicsVariant] = [.chinese, .eu, .hematonix]

    /// Index into keyGroupVariants for the current auth attempt
    private var currentKeyGroupIndex: Int = 0

    /// Whether auth has been accepted (to stop rotation)
    private var authAccepted: Bool = false

    // MARK: - Attach / Detach

    /// Called by BLEManager when a SiBionics peripheral connects.
    /// Takes over as CBPeripheralDelegate and starts the protocol.
    func attach(peripheral: CBPeripheral, serial: String, centralManager: CBCentralManager, advertisedLocalName: String? = nil) {
        detach()  // Clean up any previous state

        self.peripheral = peripheral
        self.sensorSerial = serial
        self.centralManager = centralManager
        self.advertisedLocalName = advertisedLocalName
        self.authAccepted = false
        self.algorithmContext = SiBionicsAlgorithmContext(serial: serial)

        dlog("[SiBionics] attach: \(peripheral.name ?? "nil") serial=\(serial)")
        resolveSensorMAC()

        // Check for persisted protocol mode from a previous successful connection
        let savedMode = UserDefaults.standard.integer(forKey: "sibionics_protocol_\(serial)")
        if savedMode != 0, let mode = SiBionicsProtocolMode(rawValue: savedMode) {
            self.protocolMode = mode
            dlog("[SiBionics] using persisted protocol mode: \(mode)")
        } else {
            self.protocolMode = .unknown
            dlog("[SiBionics] protocol mode unknown — will probe Chinese first")
        }

        // Check for persisted variant from a previous successful V120 connection
        if let savedRaw = UserDefaults.standard.object(forKey: "sibionics_variant_\(serial)") as? Int,
           let saved = SiBionicsVariant(rawValue: savedRaw) {
            self.variant = saved
            self.currentKeyGroupIndex = Self.keyGroupVariants.firstIndex(of: saved) ?? 0
            dlog("[SiBionics] using persisted variant: \(saved.appId) (keyGroup \(currentKeyGroupIndex))")
        } else {
            // Detect from name, defaulting to first key group
            self.variant = detectVariant(name: peripheral.name, serial: serial)
            self.currentKeyGroupIndex = Self.keyGroupVariants.firstIndex(of: variant) ?? 0
            dlog("[SiBionics] detected variant: \(variant.appId) (keyGroup \(currentKeyGroupIndex))")
        }

        // Pre-derive V120 session key (needed if we switch to V120)
        if let key = SiBionicsCrypto.deriveSessionKey(variant: variant) {
            self.sessionKey = key
            let keyAscii = String(key.compactMap { (0x20...0x7E).contains($0) ? Character(Unicode.Scalar($0)) : nil })
            dlog("[SiBionics] derived session key: \(keyAscii)")
        } else {
            dlog("[SiBionics] WARNING: failed to derive session key for \(variant.appId) — V120 will fail")
        }

        configureAlgorithmContext()

        // Restore last known index from UserDefaults
        let savedIndex = UserDefaults.standard.integer(forKey: "sibionics_last_index_\(serial)")
        if savedIndex > 0 {
            let persistedCount = lookupPersistedReadingCount?(serial) ?? 0
            let expectedEntries = max(savedIndex - 1, 0)
            let isStale = expectedEntries > 100 && persistedCount < expectedEntries / 4

            if isStale {
                lastKnownIndex = 0
                UserDefaults.standard.removeObject(forKey: "sibionics_last_index_\(serial)")
                algorithmContext?.reset()
                dlog("[SiBionics] STALE lastKnownIndex detected: stored=\(savedIndex), expected≈\(expectedEntries) entries but DB has \(persistedCount). Forcing full history refetch")
            } else {
                lastKnownIndex = UInt16(min(savedIndex, Int(UInt16.max)))
                dlog("[SiBionics] restored lastKnownIndex=\(lastKnownIndex) for \(serial) (DB has \(persistedCount) readings)")
            }
        } else {
            lastKnownIndex = 0
            algorithmContext?.reset()
        }

        seedAlgorithmFromPersistedDeltasIfNeeded(for: serial)
        consumePendingAlgorithmResetIfNeeded(for: serial)

        // Take over as peripheral delegate
        peripheral.delegate = self
        phase = .discoveringServices

        // Discover SiBionics service
        dlog("[SiBionics] starting service discovery for FF30")
        peripheral.discoverServices([SiBionicsUUID.service])
    }

    /// Called by BLEManager on disconnect or when forgetting the sensor.
    func detach() {
        handshakeTimeout?.invalidate()
        handshakeTimeout = nil
        streamingTimeout?.invalidate()
        streamingTimeout = nil
        chinesePollingTimer?.invalidate()
        chinesePollingTimer = nil
        historyFlushTimer?.invalidate()
        historyFlushTimer = nil
        flushPendingHistoryEntries(reason: "detach")
        algorithmContext?.persist()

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
        advertisedLocalName = nil
        algorithmContext = nil
        lastLiveIndexSeen = nil
        historyReplayInProgress = false
        authAccepted = false
        phase = .disconnected

        dlog("[SiBionics] detached")
    }

    // MARK: - Variant Detection

    /// Detect the SiBionics variant from the sensor's BLE name and serial.
    ///
    /// Detection heuristics:
    /// - GS3 sensors have "GS3" or "gks2" in their name
    /// - Default to Chinese variant (most common globally and shares key with SiBionics 2)
    /// - If auth fails, key rotation will try EU and Hematonix keys automatically
    private func detectVariant(name: String?, serial: String) -> SiBionicsVariant {
        let deviceName = (name ?? "").lowercased()

        // GS3 detection
        if deviceName.contains("gs3") || deviceName.contains("gks2") {
            return .gs3iOS
        }

        // Default to Chinese — shares session key with SiBionics 2
        // If this is wrong, key rotation will try EU and Hematonix
        return .chinese
    }

    /// Detect the SiBionics sensor variant from the device name.
    /// Returns true if this device name looks like a SiBionics sensor.
    static func isSiBionicsDevice(name: String?) -> Bool {
        guard let name = name, !name.isEmpty else { return false }
        let lower = name.lowercased()

        // Known SiBionics device name patterns:
        // - Names containing "sibionics", "gs3", "sijoy", "eco"
        if lower.contains("sibionics") || lower.contains("sijoy") ||
           lower.contains("gs3") || lower.contains("gks2") {
            return true
        }

        // SiBionics sensors typically have 10-character alphanumeric names
        // This is a heuristic — service UUID matching is more reliable
        return false
    }

    // MARK: - Protocol Probe (Chinese-First Strategy)

    /// Start the protocol detection sequence.
    /// If we already know the protocol mode (from a previous connection), skip probing.
    private func startProtocolProbe() {
        switch protocolMode {
        case .chinese:
            dlog("[SiBionics] protocol mode = Chinese (persisted) — sending data request immediately")
            sendChineseDataRequest()
            startChineseProbeTimeout()

        case .v120:
            dlog("[SiBionics] protocol mode = V120 (persisted) — starting auth")
            sendAuthPacket()

        case .unknown:
            dlog("[SiBionics] protocol mode unknown — probing Chinese first (5s timeout)")
            sendChineseDataRequest()
            startChineseProbeTimeout()
        }
    }

    /// Send a Chinese-format plaintext data request.
    private func sendChineseDataRequest() {
        guard let peripheral = peripheral,
              let writeChar = writeCharacteristic else {
            dlog("[SiBionics] ERROR: cannot send Chinese data request — missing peripheral/characteristic")
            return
        }

        resolveSensorMAC()

        // CoreBluetooth on macOS doesn't expose raw MAC addresses.
        // Try private APIs first; if unavailable, fall back to zeroed MAC.
        let mac = sensorMAC ?? [UInt8](repeating: 0, count: 6)

        // Android initializes new SiBionics sensors with siIndex/lockcount = 1, not 0.
        // Matching that avoids asking from an index the sensor may treat as invalid.
        let requestIndex = max(lastKnownIndex, 1)

        let packet = SiBionicsChinesePacketBuilder.buildDataRequestPacket(
            lastIndex: requestIndex,
            macAddress: mac
        )

        // Only set probingChinese phase during initial probe, not during polling
        if phase != .streaming {
            phase = .probingChinese
        }
        peripheral.writeValue(Data(packet), for: writeChar, type: writeType)

        let hex = packet.map { String(format: "%02x", $0) }.joined(separator: " ")
        dlog("[SiBionics] sent Chinese data request index=\(requestIndex) (\(packet.count) bytes, writeType=\(writeType == .withResponse ? "withResponse" : "withoutResponse")): \(hex)")
    }

    private func resolveSensorMAC() {
        guard sensorMAC == nil,
              let peripheral = peripheral else {
            return
        }

        let bdAddressSelector = NSSelectorFromString("BDAddress")
        if peripheral.responds(to: bdAddressSelector),
           let value = peripheral.perform(bdAddressSelector)?.takeUnretainedValue(),
           let mac = parseMACValue(value) {
            sensorMAC = mac
            dlog("[SiBionics] resolved BLE address via CBPeripheral.BDAddress: \(formatMAC(mac))")
            return
        }

        let retrieveSelector = NSSelectorFromString("retrieveAddressForPeripheral:")
        if let centralManager,
           centralManager.responds(to: retrieveSelector),
           let value = centralManager.perform(retrieveSelector, with: peripheral)?.takeUnretainedValue(),
           let mac = parseMACValue(value) {
            sensorMAC = mac
            dlog("[SiBionics] resolved BLE address via CBCentralManager.retrieveAddressForPeripheral: \(formatMAC(mac))")
            return
        }
    }

    private func parseMACValue(_ value: Any) -> [UInt8]? {
        if let data = value as? Data, data.count >= 6 {
            return Array(data.prefix(6))
        }

        if let data = value as? NSData, data.length >= 6 {
            var bytes = [UInt8](repeating: 0, count: 6)
            data.getBytes(&bytes, length: 6)
            return bytes
        }

        if let string = value as? String, let mac = SiBionicsMAC.parse(string) {
            return mac
        }

        let description = String(describing: value)
        if let mac = SiBionicsMAC.parse(description) {
            return mac
        }

        let hexChars = description.filter { $0.isHexDigit }
        if hexChars.count >= 12 {
            let compact = String(hexChars.prefix(12))
            let pairs = stride(from: 0, to: 12, by: 2).map {
                compact.index(compact.startIndex, offsetBy: $0)..<compact.index(compact.startIndex, offsetBy: $0 + 2)
            }
            let macString = pairs.map { String(compact[$0]) }.joined(separator: ":")
            if let mac = SiBionicsMAC.parse(macString) {
                return mac
            }
        }

        return nil
    }

    private func formatMAC(_ mac: [UInt8]) -> String {
        mac.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Start the 5-second timeout for Chinese probe.
    /// If no response, fall back to V120.
    private func startChineseProbeTimeout() {
        handshakeTimeout?.invalidate()
        handshakeTimeout = Timer.scheduledTimer(withTimeInterval: Self.chineseProbeTimeoutInterval, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            guard self.phase == .probingChinese else { return }  // Already got a response

            dlog("[SiBionics] Chinese probe timeout (5s) — no response, switching to V120")
            self.protocolMode = .v120
            self.configureAlgorithmContext()
            self.sendAuthPacket()
        }
    }

    /// After the sensor echoes AA 55 07, wait longer for the actual AA 55 09 payload.
    /// Android does not immediately retry here; it keeps the connection open and waits.
    private func startChineseDataTimeout() {
        handshakeTimeout?.invalidate()
        handshakeTimeout = Timer.scheduledTimer(withTimeInterval: Self.chineseDataTimeoutInterval, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            guard self.phase == .probingChinese else { return }

            dlog("[SiBionics] Chinese data timeout (30s) — echoed request but still no AA 55 09, retrying")
            self.sendChineseDataRequest()
            self.startChineseProbeTimeout()
        }
    }

    // MARK: - Incoming Packet Router

    /// Route an incoming BLE notification to the correct protocol handler.
    /// Called from `peripheral(_:didUpdateValueFor:error:)`.
    private func handleIncomingPacket(_ data: Data) {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return }

        // Check for Chinese protocol markers
        if bytes.count >= 3 && bytes[0] == 0xAA && bytes[1] == 0x55 {
            // Chinese protocol response
            handleChineseResponse(data)
            return
        }

        // Check for V120 auth marker during Chinese probe
        // (sensor received our Chinese plaintext request but responded with RC4-encrypted handshake)
        let v120AuthMarker: [UInt8] = [0x23, 0xF7, 0x6F, 0xD9, 0xF4]
        if phase == .probingChinese && bytes.count == v120AuthMarker.count && bytes == v120AuthMarker {
            dlog("[SiBionics] V120 auth marker detected during Chinese probe — switching to V120")
            cancelHandshakeTimeout()
            protocolMode = .v120
            configureAlgorithmContext()
            // Persist for faster reconnection
            UserDefaults.standard.set(SiBionicsProtocolMode.v120.rawValue, forKey: "sibionics_protocol_\(sensorSerial)")
            sendAuthPacket()
            return
        }

        // Otherwise treat as V120 RC4-encrypted packet
        handleV120Response(data)
    }

    // MARK: - Chinese Protocol Handling

    /// Handle a Chinese protocol response (AA 55 header detected).
    private func handleChineseResponse(_ data: Data) {
        let bytes = [UInt8](data)

        // Handle echo of our own data request (AA 55 07) — ignore it
        // The sensor echoes back the request as an acknowledgment before sending data (AA 55 09).
        if bytes.count >= 3 && bytes[2] == 0x07 {
            if protocolMode == .unknown {
                dlog("[SiBionics] Chinese echo received during probe — switching to Chinese wait mode")
                protocolMode = .chinese
                configureAlgorithmContext()
            }
            cancelHandshakeTimeout()
            startChineseDataTimeout()
            dlog("[SiBionics-CN] received echo of data request (AA 55 07) — waiting for data response")
            return
        }

        // Only confirm Chinese after a real response packet, not the echoed request.
        if bytes.count >= 3 && bytes[2] == 0x09 && (protocolMode == .unknown || phase == .probingChinese) {
            dlog("[SiBionics] Chinese protocol CONFIRMED")
            protocolMode = .chinese
            configureAlgorithmContext()
            cancelHandshakeTimeout()
            UserDefaults.standard.set(SiBionicsProtocolMode.chinese.rawValue, forKey: "sibionics_protocol_\(sensorSerial)")
        }

        let result = SiBionicsChinesePacketParser.parse(rawData: data)

        switch result {
        case .glucoseData(let entries):
            if entries.isEmpty {
                dlog("[SiBionics-CN] data response with 0 entries (no new data)")
                // Still transition to streaming and start polling
                if phase != .streaming {
                    phase = .streaming
                    startStreamingTimeout()
                }
                resetStreamingTimeout()
                startChinesePollingTimer()
                return
            }
            if entries.count == 1 || ((entries.first?.index ?? 0) % 100 == 1) {
                dlog("[SiBionics-CN] received \(entries.count) glucose entries")
            }
            processChineseGlucoseData(entries)

        case .v120AuthRequired:
            // Shouldn't happen here (we already checked above), but handle it
            dlog("[SiBionics-CN] unexpected V120 auth required in Chinese handler — switching to V120")
            protocolMode = .v120
            configureAlgorithmContext()
            UserDefaults.standard.set(SiBionicsProtocolMode.v120.rawValue, forKey: "sibionics_protocol_\(sensorSerial)")
            sendAuthPacket()

        case .checksumError:
            dlog("[SiBionics-CN] CHECKSUM ERROR on \(data.count)-byte packet: \(data.map { String(format: "%02x", $0) }.joined(separator: " "))")

        case .unknown(let bytes):
            let hex = bytes.prefix(20).map { String(format: "%02x", $0) }.joined(separator: " ")
            dlog("[SiBionics-CN] unknown packet (\(bytes.count) bytes): \(hex)")
        }
    }

    /// Process parsed Chinese glucose data entries.
    private func processChineseGlucoseData(_ entries: [SiBionicsChinesePacketParser.ChineseGlucoseEntry]) {
        guard !entries.isEmpty else { return }

        packetsReceived += 1
        resetStreamingTimeout()

        // Transition to streaming if not yet there
        if phase != .streaming {
            cancelHandshakeTimeout()
            phase = .streaming
            startStreamingTimeout()
        }

        let now = Date()

        // Compute sensor start time from first entry if not yet known
        if sensorStartTime == nil, let first = entries.first, lastKnownIndex < 10 || first.index < 10 {
            let eventTime = first.eventTime(now: now)
            let startTime = Date(timeIntervalSince1970: eventTime.timeIntervalSince1970 - Double(first.index) * 60.0)
            sensorStartTime = startTime
            dlog("[SiBionics-CN] sensor start time: \(startTime) (from index \(first.index))")
            emitSensorInfo()
        }

        if let first = entries.first, first.index <= 1 {
            algorithmContext?.reset()
            configureAlgorithmContext()
        }

        let replayBatch = entries.contains(where: { !$0.isLive })
            && (historyReplayInProgress || entries.count > 1 || ((entries.last?.index ?? 0) + 1) < lastKnownIndex)
        if replayBatch && !historyReplayInProgress {
            algorithmContext?.beginReplaySession()
            historyReplayInProgress = true
        }

        // Separate live vs history entries
        var historyEntries: [(timestamp: Date, value: Float, rawValue: Float, rawI1: Float, rawI2: Float, sensorGlucose: Float, sensorSerial: String)] = []
        var sawLiveEntry = false

        // Pre-scan for the live entry's index to prevent storing both live AND history
        // for the same minute. Without this, the history entry (processed before the live)
        // wouldn't match lastLiveIndexSeen (which is from the previous packet).
        let currentLiveIndex = entries.first(where: { $0.isLive })?.index

        for entry in entries {
            if !entry.isLive, !historyReplayInProgress,
               (entry.index == lastLiveIndexSeen || entry.index == currentLiveIndex) {
                continue
            }

            let rawValueMmolL = Float(entry.rawGlucose) / 10.0
            let rawValueMgdL = rawValueMmolL * kSiBionicsConvFactorDL
            let displayMmol: Float
            if entry.isLive {
                displayMmol = algorithmContext?.process(
                    rawMmol: rawValueMmolL,
                    temperatureC: entry.temperatureC,
                    index: Int(entry.index),
                    mode: .live
                ) ?? rawValueMmolL
            } else if historyReplayInProgress {
                displayMmol = algorithmContext?.process(
                    rawMmol: rawValueMmolL,
                    temperatureC: entry.temperatureC,
                    index: Int(entry.index),
                    mode: .replay
                ) ?? rawValueMmolL
            } else {
                displayMmol = algorithmContext?.displayUsingCurrentLiveDelta(rawMmol: rawValueMmolL) ?? rawValueMmolL
            }
            let glucoseMgdL = displayMmol * kSiBionicsConvFactorDL
            let eventTime = entry.eventTime(now: now)

            // Do not filter valid-but-low readings here; dying sensors can legitimately
            // drift far below physiologic range. Only drop zero/negative values and
            // clearly impossible highs.
            guard rawValueMgdL > 0 && glucoseMgdL > 0 && glucoseMgdL < 500 else {
                dlog("[SiBionics-CN] SKIP invalid glucose display=\(String(format: "%.1f", glucoseMgdL)) raw=\(String(format: "%.1f", rawValueMgdL)) mg/dL at index \(entry.index)")
                continue
            }

            readingsReceived += 1

            // Update last known index
            if entry.index >= lastKnownIndex {
                lastKnownIndex = entry.index + 1
                UserDefaults.standard.set(Int(lastKnownIndex), forKey: "sibionics_last_index_\(sensorSerial)")
            }

            if entry.isLive {
                sawLiveEntry = true
                // Live/most recent entry
                lastGlucoseMgdL = glucoseMgdL
                // Chinese protocol doesn't provide trend in the same way
                lastTrend = .notDetermined
                lastLiveIndexSeen = entry.index

                dlog("[SiBionics-CN] LIVE display=\(String(format: "%.1f", glucoseMgdL)) mg/dL raw=\(String(format: "%.1f", rawValueMgdL)) mg/dL temp=\(String(format: "%.1f", entry.temperatureC))C idx=\(entry.index)")

                onGlucoseReading?(
                    glucoseMgdL,
                    rawValueMgdL,
                    Float(entry.rawTemperature),
                    Float(entry.rawImpedance),
                    glucoseMgdL,
                    sensorSerial
                )
            } else {
                if entry.index == lastLiveIndexSeen {
                    continue
                }
                // History entry
                historyEntries.append((
                    timestamp: eventTime,
                    value: glucoseMgdL,
                    rawValue: rawValueMgdL,
                    rawI1: Float(entry.rawTemperature),
                    rawI2: Float(entry.rawImpedance),
                    sensorGlucose: glucoseMgdL,
                    sensorSerial: sensorSerial
                ))
            }
        }

        algorithmContext?.persist()

        // Deliver history entries
        if !historyEntries.isEmpty {
            let firstIndex = entries.first?.index ?? 0
            let lastIndex = entries.last?.index ?? 0
            enqueueHistoryEntries(
                historyEntries,
                label: "SiBionics-CN",
                firstIndex: firstIndex,
                lastIndex: lastIndex,
                deferFlush: !sawLiveEntry
            )
        }

        if sawLiveEntry {
            if historyReplayInProgress {
                flushPendingHistoryEntries(reason: "caught up to live")
                algorithmContext?.completeReplaySession()
            }
            historyReplayInProgress = false
        }

        // Schedule next Chinese poll (Chinese protocol requires periodic polling)
        startChinesePollingTimer()
    }

    // MARK: - V120 Protocol Handling

    /// Handle a V120 (RC4-encrypted) response.
    private func handleV120Response(_ data: Data) {
        let result = SiBionicsPacketParser.parse(encrypted: data)

        switch result {
        case .handshake(let responseType):
            dlog("[SiBionics-V120] handshake response: \(responseType) (phase: \(phase))")
            handleV120HandshakeResponse(responseType)

        case .glucoseData(let entries):
            if !entries.isEmpty {
                if entries.count == 1 || ((entries.last?.index ?? 0) % 100 == 0) {
                    dlog("[SiBionics-V120] received \(entries.count) glucose entries, latest index: \(entries.last?.index ?? 0)")
                }
            } else {
                dlog("[SiBionics-V120] keepalive/status packet (0 entries)")
            }
            processV120GlucoseData(entries)

        case .checksumError:
            dlog("[SiBionics-V120] CHECKSUM ERROR on \(data.count)-byte packet: \(data.map { String(format: "%02x", $0) }.joined(separator: " "))")

        case .unknown(let plaintext):
            dlog("[SiBionics-V120] unknown packet (\(plaintext.count) bytes): cmd=0x\(String(format: "%02x", plaintext.count > 1 ? plaintext[1] : 0))")
        }
    }

    // MARK: - V120 Protocol State Machine

    /// Send the V120 auth packet to start the handshake.
    private func sendAuthPacket() {
        guard let peripheral = peripheral,
              let writeChar = writeCharacteristic,
              let sessionKey = sessionKey else {
            dlog("[SiBionics-V120] ERROR: cannot send auth — missing peripheral/characteristic/key")
            return
        }

        // CoreBluetooth doesn't expose the raw MAC on macOS/iOS, so we use
        // a zeroed MAC (the sensor accepts it for auth)
        let mac = sensorMAC ?? [UInt8](repeating: 0, count: 6)

        let encrypted = SiBionicsPacketBuilder.buildAuthPacket(
            macAddress: mac,
            sessionKey: sessionKey
        )

        phase = .authenticating
        peripheral.writeValue(Data(encrypted), for: writeChar, type: writeType)
        startAuthTimeout()

        dlog("[SiBionics-V120] sent auth packet (\(encrypted.count) bytes) with key group \(currentKeyGroupIndex) (\(variant.appId))")
    }

    /// Handle a V120 handshake response and send the next command.
    private func handleV120HandshakeResponse(_ type: SiBionicsResponseType) {
        cancelHandshakeTimeout()

        guard let peripheral = peripheral,
              let writeChar = writeCharacteristic else {
            dlog("[SiBionics-V120] ERROR: cannot continue handshake — missing peripheral/characteristic")
            return
        }

        let timestamp = UInt32(Date().timeIntervalSince1970)

        switch type {
        case .authAccepted:
            // Auth accepted — this key group works! Persist it.
            authAccepted = true
            protocolMode = .v120
            UserDefaults.standard.set(variant.rawValue, forKey: "sibionics_variant_\(sensorSerial)")
            UserDefaults.standard.set(SiBionicsProtocolMode.v120.rawValue, forKey: "sibionics_protocol_\(sensorSerial)")
            dlog("[SiBionics-V120] AUTH ACCEPTED — persisted variant \(variant.appId) for \(sensorSerial)")

            // Send activation
            let encrypted = SiBionicsPacketBuilder.buildActivationPacket(timestamp: timestamp)
            phase = .activating
            peripheral.writeValue(Data(encrypted), for: writeChar, type: writeType)
            startHandshakeTimeout()

        case .timeSyncNeeded:
            dlog("[SiBionics-V120] time sync needed, sending isec update")
            let encrypted = SiBionicsPacketBuilder.buildTimeSyncPacket(timestamp: timestamp)
            phase = .syncingTime
            peripheral.writeValue(Data(encrypted), for: writeChar, type: writeType)
            startHandshakeTimeout()

        case .dataRequested:
            dlog("[SiBionics-V120] data requested, sending data request from index \(lastKnownIndex)")
            let encrypted = SiBionicsPacketBuilder.buildDataRequestPacket(lastIndex: lastKnownIndex)
            phase = .requestingData
            peripheral.writeValue(Data(encrypted), for: writeChar, type: writeType)
            startHandshakeTimeout()

        case .streamingReady:
            dlog("[SiBionics-V120] STREAMING READY — waiting for glucose data")
            phase = .streaming
            startStreamingTimeout()
        }
    }

    /// Process V120 glucose data entries.
    private func processV120GlucoseData(_ entries: [SiBionicsGlucoseEntry]) {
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
        if sensorStartTime == nil, let first = entries.first, lastKnownIndex < 10 || first.index < 10 {
            let startTime = Date(timeIntervalSince1970: first.eventTime.timeIntervalSince1970 - Double(first.index) * 60.0)
            sensorStartTime = startTime
            dlog("[SiBionics-V120] sensor start time: \(startTime) (from index \(first.index))")
            emitSensorInfo()
        }

        if let first = entries.first, first.index <= 1 {
            algorithmContext?.reset()
            configureAlgorithmContext()
        }

        let replayBatch = entries.contains(where: { $0.reindex > 0 })
            && (historyReplayInProgress || entries.count > 1 || ((entries.last?.index ?? 0) + 1) < lastKnownIndex)
        if replayBatch && !historyReplayInProgress {
            algorithmContext?.beginReplaySession()
            historyReplayInProgress = true
        }

        // Separate history entries (reindex > 0) from live entries (reindex == 0)
        var historyEntries: [(timestamp: Date, value: Float, rawValue: Float, rawI1: Float, rawI2: Float, sensorGlucose: Float, sensorSerial: String)] = []
        var sawLiveEntry = false

        // Pre-scan for the live entry's index to prevent storing both live AND history
        // for the same minute. Without this, the history entry (processed before the live)
        // wouldn't match lastLiveIndexSeen (which is from the previous packet).
        let currentLiveIndex = entries.first(where: { $0.reindex == 0 })?.index

        for entry in entries {
            if entry.reindex > 0, !historyReplayInProgress,
               (entry.index == lastLiveIndexSeen || entry.index == currentLiveIndex) {
                continue
            }

            let rawValueMmolL = Float(entry.rawGlucose) / 10.0
            let rawValueMgdL = rawValueMmolL * kSiBionicsConvFactorDL
            let displayMmol: Float
            if entry.reindex == 0 {
                displayMmol = algorithmContext?.process(
                    rawMmol: rawValueMmolL,
                    temperatureC: entry.temperatureC,
                    index: Int(entry.index),
                    mode: .live
                ) ?? rawValueMmolL
            } else if historyReplayInProgress {
                displayMmol = algorithmContext?.process(
                    rawMmol: rawValueMmolL,
                    temperatureC: entry.temperatureC,
                    index: Int(entry.index),
                    mode: .replay
                ) ?? rawValueMmolL
            } else {
                displayMmol = algorithmContext?.displayUsingCurrentLiveDelta(rawMmol: rawValueMmolL) ?? rawValueMmolL
            }
            let glucoseMgdL = displayMmol * kSiBionicsConvFactorDL

            // Do not filter valid-but-low readings here; dying sensors can legitimately
            // drift far below physiologic range. Only drop zero/negative values and
            // clearly impossible highs.
            guard rawValueMgdL > 0 && glucoseMgdL > 0 && glucoseMgdL < 500 else {
                dlog("[SiBionics-V120] SKIP invalid glucose display=\(String(format: "%.1f", glucoseMgdL)) raw=\(String(format: "%.1f", rawValueMgdL)) mg/dL at index \(entry.index)")
                continue
            }

            readingsReceived += 1

            // Update last known index
            if entry.index >= lastKnownIndex {
                lastKnownIndex = entry.index + 1
                UserDefaults.standard.set(Int(lastKnownIndex), forKey: "sibionics_last_index_\(sensorSerial)")
            }

            if entry.reindex == 0 {
                sawLiveEntry = true
                // Live/most recent entry — deliver via callback
                lastGlucoseMgdL = glucoseMgdL
                lastTrend = entry.trend
                lastLiveIndexSeen = entry.index

                dlog("[SiBionics-V120] LIVE display=\(String(format: "%.1f", glucoseMgdL)) mg/dL raw=\(String(format: "%.1f", rawValueMgdL)) mg/dL trend=\(entry.trend) temp=\(String(format: "%.1f", entry.temperatureC))C idx=\(entry.index)")

                // SiBionics doesn't have separate i1/i2/sensorGlucose channels like AiDex.
                // We map: rawI1 = temperature, rawI2 = impedance, sensorGlucose = glucoseMgdL
                onGlucoseReading?(
                    glucoseMgdL,
                    rawValueMgdL,
                    Float(entry.rawTemperature),
                    Float(entry.rawImpedance),
                    glucoseMgdL,
                    sensorSerial
                )
            } else {
                if entry.index == lastLiveIndexSeen {
                    continue
                }
                // History entry — batch for storage
                historyEntries.append((
                    timestamp: entry.eventTime,
                    value: glucoseMgdL,
                    rawValue: rawValueMgdL,
                    rawI1: Float(entry.rawTemperature),
                    rawI2: Float(entry.rawImpedance),
                    sensorGlucose: glucoseMgdL,
                    sensorSerial: sensorSerial
                ))
            }
        }

        algorithmContext?.persist()

        // Deliver history entries if any
        if !historyEntries.isEmpty {
            let firstIndex = entries.first?.index ?? 0
            let lastIndex = entries.last?.index ?? 0
            enqueueHistoryEntries(
                historyEntries,
                label: "SiBionics-V120",
                firstIndex: firstIndex,
                lastIndex: lastIndex,
                deferFlush: !sawLiveEntry
            )
        }

        if sawLiveEntry {
            if historyReplayInProgress {
                flushPendingHistoryEntries(reason: "caught up to live")
                algorithmContext?.completeReplaySession()
            }
            historyReplayInProgress = false
        }
    }

    // MARK: - Sensor Info

    private func emitSensorInfo() {
        let startDate: Date
        let expectedEndDate: Date
        let startVerified: Bool

        if let known = sensorStartTime {
            startDate = known
            expectedEndDate = calculateExpectedEndDate(from: known)
            startVerified = true
            dlog("[SiBionics] emitSensorInfo: using protocol-derived startDate=\(known), expectedEndDate=\(expectedEndDate)")
        } else if let persisted = lookupPersistedSensor?(sensorSerial) {
            startDate = persisted.startDate
            expectedEndDate = persisted.expectedEndDate
            startVerified = persisted.startDateVerified
            dlog("[SiBionics] emitSensorInfo: using persisted startDate=\(persisted.startDate), expectedEndDate=\(persisted.expectedEndDate), verified=\(persisted.startDateVerified)")
        } else {
            startDate = Date()
            expectedEndDate = calculateExpectedEndDate(from: startDate)
            startVerified = false
            dlog("[SiBionics] emitSensorInfo: no persisted startDate, using Date() = \(startDate) (UNVERIFIED)")
        }

        onSensorInfo?(SensorInfo(
            serial: sensorSerial,
            type: .sibionics,
            status: .active,
            startDate: startDate,
            expectedEndDate: expectedEndDate,
            lastReading: Date(),
            startDateVerified: startVerified
        ))
    }

    private func configureAlgorithmContext() {
        guard let algorithmContext else { return }
        let shortCode = deriveShortCodeForAlgorithm()
        let sensitivity = SiBionicsSensitivityDecoder.sensitivity(for: shortCode)
        algorithmContext.configure(
            shortCode: shortCode,
            sensitivity: sensitivity,
            useChineseEmpiricalLowRange: protocolMode == .chinese
        )
        let source = SiBionicsSensitivityDecoder.tryDecode(shortCode: shortCode) != nil ? "decoded" : "fallback"
        dlog("[SiBionics] algorithm context configured: shortCode=\(shortCode) sensitivity=\(String(format: "%.2f", sensitivity)) source=\(source)")

        // Persist the derived short code so startup replay can use it
        // (BLE name derivation alone may produce wrong results for some serial formats)
        if !sensorSerial.isEmpty {
            UserDefaults.standard.set(shortCode, forKey: "sibionics_short_code_override_\(sensorSerial)")
        }
    }

    private func deriveShortCodeForAlgorithm() -> String {
        let fallback = SiBionicsSensitivityDecoder.fallbackCode(for: variant, protocolMode: protocolMode)

        if let override = UserDefaults.standard.string(forKey: "sibionics_short_code_override_\(sensorSerial)") {
            let normalizedOverride = override.uppercased().filter { $0.isLetter || $0.isNumber }
            if normalizedOverride.count == 8 {
                return normalizedOverride
            }
        }

        for candidate in [advertisedLocalName, peripheral?.name, sensorSerial].compactMap({ $0 }) {
            if let derived = SiBionicsSensitivityDecoder.deriveShortCode(fromBLEName: candidate),
               SiBionicsSensitivityDecoder.tryDecode(shortCode: derived) != nil {
                return derived
            }
        }

        return fallback
    }

    private func calculateExpectedEndDate(from startDate: Date) -> Date {
        startDate.addingTimeInterval(expectedWearDurationSeconds())
    }

    private func expectedWearDurationSeconds() -> TimeInterval {
        switch protocolMode {
        case .chinese:
            return Self.chineseExpectedWearSeconds
        case .v120:
            switch variant {
            case .eu:
                return Self.v120Subtype1WearSeconds
            default:
                return Self.v120OtherWearSeconds
            }
        case .unknown:
            return TimeInterval(SensorType.sibionics.maxLifetimeDays * 24 * 60 * 60)
        }
    }

    private func enqueueHistoryEntries(
        _ entries: [(timestamp: Date, value: Float, rawValue: Float, rawI1: Float, rawI2: Float, sensorGlucose: Float, sensorSerial: String)],
        label: String,
        firstIndex: UInt16,
        lastIndex: UInt16,
        deferFlush: Bool
    ) {
        guard !entries.isEmpty else { return }

        pendingHistoryEntries.append(contentsOf: entries)

        if deferFlush {
            historyReplayInProgress = true
            if pendingHistoryEntries.count >= Self.historyReplayFlushBatchSize {
                flushPendingHistoryEntries(reason: "\(label) replay idx \(firstIndex)...\(lastIndex)")
            }
            return
        }

        if pendingHistoryEntries.count >= Self.historyFlushBatchSize {
            flushPendingHistoryEntries(reason: "\(label) idx \(firstIndex)...\(lastIndex)")
            return
        }

        if historyFlushTimer == nil {
            historyFlushTimer = Timer.scheduledTimer(withTimeInterval: Self.historyFlushInterval, repeats: false) { [weak self] _ in
                self?.flushPendingHistoryEntries(reason: "timer")
            }
        }
    }

    private func flushPendingHistoryEntries(reason: String) {
        historyFlushTimer?.invalidate()
        historyFlushTimer = nil

        guard !pendingHistoryEntries.isEmpty else { return }

        let batch = pendingHistoryEntries
        pendingHistoryEntries.removeAll(keepingCapacity: true)
        if batch.count >= 100 || reason == "detach" {
            dlog("[SiBionics] flushing \(batch.count) buffered history entries (\(reason))")
        }
        onHistoryReadings?(batch)
    }

    // MARK: - Timeouts

    /// Start a short auth timeout (5s). If no auth response, try next key group.
    private func startAuthTimeout() {
        handshakeTimeout?.invalidate()
        handshakeTimeout = Timer.scheduledTimer(withTimeInterval: Self.authTimeoutInterval, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            dlog("[SiBionics-V120] auth timeout (5s) — key group \(self.currentKeyGroupIndex) (\(self.variant.appId)) did not work")
            self.tryNextKeyGroup()
        }
    }

    private func startHandshakeTimeout() {
        handshakeTimeout?.invalidate()
        handshakeTimeout = Timer.scheduledTimer(withTimeInterval: Self.handshakeTimeoutInterval, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            dlog("[SiBionics-V120] handshake timeout (15s) in phase \(self.phase.description)")
            self.onError?("Handshake timeout in phase: \(self.phase.description)")
            // Re-send auth to restart handshake
            self.sendAuthPacket()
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
            dlog("[SiBionics] streaming timeout — no data for \(Int(Self.streamingTimeoutInterval))s")
            self.onError?("No data received for \(Int(Self.streamingTimeoutInterval))s")
        }
    }

    private func resetStreamingTimeout() {
        if phase == .streaming {
            startStreamingTimeout()
        }
    }

    // MARK: - Chinese Polling Timer

    /// Start (or restart) the periodic polling timer for Chinese protocol.
    /// Chinese sensors don't auto-stream — we must send data requests every ~60s.
    private func startChinesePollingTimer() {
        chinesePollingTimer?.invalidate()
        chinesePollingTimer = Timer.scheduledTimer(withTimeInterval: Self.chinesePollingInterval, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard self.protocolMode == .chinese, self.phase == .streaming else { return }
            dlog("[SiBionics-CN] polling timer fired — sending data request (idx=\(self.lastKnownIndex))")
            self.sendChineseDataRequest()
        }
    }

    // MARK: - Key Group Rotation (V120 only)

    /// Try the next key group. Called when auth times out (sensor didn't respond).
    private func tryNextKeyGroup() {
        // Move to the next key group
        currentKeyGroupIndex += 1

        if currentKeyGroupIndex >= Self.keyGroupVariants.count {
            // All 3 key groups exhausted
            dlog("[SiBionics-V120] ERROR: all 3 key groups exhausted — none accepted by sensor")
            phase = .error("Auth failed: all key groups rejected")
            onError?("SiBionics auth failed: none of the 3 session keys were accepted by the sensor")
            // Reset for next connection attempt
            currentKeyGroupIndex = 0
            return
        }

        let newVariant = Self.keyGroupVariants[currentKeyGroupIndex]
        dlog("[SiBionics-V120] rotating to key group \(currentKeyGroupIndex): \(newVariant.appId)")

        // Derive the new session key
        guard let key = SiBionicsCrypto.deriveSessionKey(variant: newVariant) else {
            dlog("[SiBionics-V120] ERROR: key derivation failed for \(newVariant.appId)")
            // Try the next one
            tryNextKeyGroup()
            return
        }

        self.variant = newVariant
        self.sessionKey = key
        let keyAscii = String(key.compactMap { (0x20...0x7E).contains($0) ? Character(Unicode.Scalar($0)) : nil })
        dlog("[SiBionics-V120] new session key: \(keyAscii)")

        // Retry auth with the new key
        sendAuthPacket()
    }

    // MARK: - Write Helper

    private func writeToSensor(_ data: [UInt8]) {
        guard let peripheral = peripheral,
              let writeChar = writeCharacteristic else {
            dlog("[SiBionics] ERROR: cannot write — no peripheral or write characteristic")
            return
        }
        peripheral.writeValue(Data(data), for: writeChar, type: writeType)
    }

    private func consumePendingAlgorithmResetIfNeeded(for serial: String) {
        let resetKey = "sibionics_reset_algorithm_\(serial)"
        guard UserDefaults.standard.bool(forKey: resetKey) else { return }

        UserDefaults.standard.removeObject(forKey: resetKey)
        algorithmContext?.reset()
        configureAlgorithmContext()
        seedAlgorithmFromPersistedDeltasIfNeeded(for: serial, force: true)
        dlog("[SiBionics] consumed soft algorithm reset request for \(serial) (history/index preserved)")
    }

    private func seedAlgorithmFromPersistedDeltasIfNeeded(for serial: String, force: Bool = false) {
        guard let algorithmContext else { return }
        if force == false && algorithmContext.currentLivePollDeltaMmol > 0.1 {
            return
        }

        let deltas = lookupPersistedRecentDeltas?(serial) ?? []
        guard !deltas.isEmpty else { return }

        let sorted = deltas.sorted()
        let median = sorted[sorted.count / 2]
        guard median.isFinite, median > 0.5, median < 10 else { return }

        algorithmContext.seedLivePollDeltaMmol(median)
        dlog("[SiBionics] seeded live poll delta from persisted history: \(String(format: "%.2f", median)) mmol/L (samples=\(deltas.count))")
    }
}

// MARK: - CBPeripheralDelegate

extension SiBionicsSensorManager: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            dlog("[SiBionics] service discovery ERROR: \(error.localizedDescription)")
            phase = .error("Service discovery failed: \(error.localizedDescription)")
            onError?("Service discovery failed")
            return
        }

        guard let services = peripheral.services else {
            dlog("[SiBionics] ERROR: no services found")
            phase = .error("No services found")
            onError?("No SiBionics services found")
            return
        }

        dlog("[SiBionics] discovered \(services.count) services: \(services.map { $0.uuid.uuidString }.joined(separator: ", "))")

        // Find the SiBionics service (FF30)
        for service in services {
            if service.uuid == SiBionicsUUID.service {
                phase = .discoveringCharacteristics
                peripheral.discoverCharacteristics(
                    [SiBionicsUUID.notify, SiBionicsUUID.write],
                    for: service
                )
                dlog("[SiBionics] found FF30 service — discovering characteristics")
                return
            }
        }

        dlog("[SiBionics] ERROR: FF30 service not found")
        phase = .error("SiBionics service not found")
        onError?("SiBionics service (FF30) not found")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error {
            dlog("[SiBionics] characteristic discovery ERROR: \(error.localizedDescription)")
            phase = .error("Characteristic discovery failed")
            onError?("Characteristic discovery failed")
            return
        }

        guard let characteristics = service.characteristics else {
            dlog("[SiBionics] ERROR: no characteristics found in FF30")
            phase = .error("No characteristics found")
            return
        }

        dlog("[SiBionics] discovered \(characteristics.count) characteristics: \(characteristics.map { $0.uuid.uuidString }.joined(separator: ", "))")

        for char in characteristics {
            switch char.uuid {
            case SiBionicsUUID.notify:
                notifyCharacteristic = char
                dlog("[SiBionics] found FF31 (notify)")
            case SiBionicsUUID.write:
                writeCharacteristic = char
                // Auto-detect write type from characteristic properties (matching Android behavior)
                if char.properties.contains(.writeWithoutResponse) {
                    writeType = .withoutResponse
                    dlog("[SiBionics] found FF32 (write, type=withoutResponse)")
                } else {
                    writeType = .withResponse
                    dlog("[SiBionics] found FF32 (write, type=withResponse)")
                }
            default:
                dlog("[SiBionics] found other char: \(char.uuid)")
            }
        }

        // Verify we found both required characteristics
        guard notifyCharacteristic != nil else {
            dlog("[SiBionics] ERROR: FF31 notify characteristic not found")
            phase = .error("Notify characteristic not found")
            onError?("SiBionics notify characteristic (FF31) not found")
            return
        }

        guard writeCharacteristic != nil else {
            dlog("[SiBionics] ERROR: FF32 write characteristic not found")
            phase = .error("Write characteristic not found")
            onError?("SiBionics write characteristic (FF32) not found")
            return
        }

        // Enable notifications on FF31
        phase = .enablingNotifications
        dlog("[SiBionics] enabling notifications on FF31")
        peripheral.setNotifyValue(true, for: notifyCharacteristic!)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            dlog("[SiBionics] notification state ERROR for \(characteristic.uuid): \(error.localizedDescription)")
            phase = .error("Failed to enable notifications")
            onError?("Failed to enable notifications on \(characteristic.uuid)")
            return
        }

        if characteristic.uuid == SiBionicsUUID.notify && characteristic.isNotifying {
            dlog("[SiBionics] notifications enabled on FF31 — starting protocol probe")
            startProtocolProbe()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, error == nil else {
            dlog("[SiBionics] read ERROR: \(error?.localizedDescription ?? "unknown")")
            return
        }

        guard characteristic.uuid == SiBionicsUUID.notify else {
            return
        }

        handleIncomingPacket(data)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            dlog("[SiBionics] write ERROR for \(characteristic.uuid): \(error.localizedDescription)")
            // Don't fail hard — the sensor might still respond
        }
    }
}
