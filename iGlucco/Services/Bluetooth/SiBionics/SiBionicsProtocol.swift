// iGlucco - iOS/Mac CGM Monitor
// Services/Bluetooth/SiBionics/SiBionicsProtocol.swift
// SiBionics BLE protocol: RC4 crypto, packet building, packet parsing
//
// Reverse-engineered from libdata-handle-lib.so (x86_64) binary disassembly
// and verified against real BLE session logs (4,356 data packets, 100% checksum match).
//
// Protocol summary:
// - BLE Service 0xFF30, Notify char FF31, Write char FF32
// - ALL packets RC4-encrypted with a single hardcoded 16-byte master key
// - RC4 state re-initialized per packet (no carried state)
// - Checksum: two's complement byte sum on plaintext
// - 4-step handshake: auth -> activation -> time sync -> data request
// - 8-byte glucose entries: temperature, impedance, raw glucose, trend/flags

import Foundation
import CoreBluetooth
import os.log

// MARK: - Constants

/// Conversion factor from mmol/L to mg/dL used by the native SiBionics algorithm.
/// The native C++ code uses 18.0 (not the standard 18.0182): `const int mgdL = std::round(newvalue * convfactordL);`
/// This affects rounding: round(8.8 * 18.0) = 158, but round(8.8 * 18.0182) = 159.
/// Using 18.0 ensures our mg/dL values match the native output exactly.
let kSiBionicsConvFactorDL: Float = 18.0

// MARK: - BLE UUIDs

enum SiBionicsUUID {
    /// SiBionics custom BLE service
    static let service = CBUUID(string: "0000FF30-0000-1000-8000-00805F9B34FB")

    /// Notify characteristic (sensor -> phone)
    static let notify  = CBUUID(string: "0000FF31-0000-1000-8000-00805F9B34FB")

    /// Write characteristic (phone -> sensor)
    static let write   = CBUUID(string: "0000FF32-0000-1000-8000-00805F9B34FB")

    /// Client Characteristic Configuration Descriptor (enable notifications)
    static let cccd    = CBUUID(string: "2902")
}

// MARK: - Sensor Variant

/// SiBionics sensor variants, each with a different registration key and app identity.
/// The variant determines which session identity key is derived during key registration.
enum SiBionicsVariant: Int, CaseIterable {
    case chinese    = 0  // com.sisensing.sisensingcgm
    case eu         = 1  // com.sisensing.sijoy (SiBionics 1 EU)
    case hematonix  = 2  // com.sisensing.rusibionics (Russian)
    case sibionics2 = 3  // com.sisensing.eco (SiBionics 2)
    case gs3iOS     = 4  // com.sisensing.gs3 (iOS key)
    case gs3Android = 5  // com.sisensing.gs3 (Android key)

    /// Registration key hex string (from eu.cpp + user-provided GS3 keys)
    var registrationKeyHex: String {
        switch self {
        case .eu:
            return "56CE249349040C94F8B4B2375A8752D5CBE7A17814B502D9132489C0BFDFC99F0CAC670E8CBB085AF1C780B3D282E3"
        case .hematonix:
            return "60B05FEB7C0A148DEED2B3375A8754D9D0E6A5751BCE02D9132489C0BFDFC99F0CAC670E8DA7115CEACF87B7DE8FD4612E1B7638C2"
        case .chinese:
            return "4E8E1CAF43051F97EEC9C1475A8752D5C387D17A65B002D9132489C0BFDFC99F0CAC670E8CBB1150E6D581B7D08FC03404052C57AD58"
        case .sibionics2:
            return "068449FA5C1B1F97EEC9C1475A8752D5C387D17A65B002D9132489C0BFDFC99F0CAC670E9AB10D62FDE0B2B1E7"
        case .gs3iOS:
            return "74BA05906E180C94F8B4B2375A8752D5CBE7A17814B502D9132489C0BFDFC99F0CAC670E98A15105C9E09BE980"
        case .gs3Android:
            return "46C04E9267430C94F8B4B2375A8752D5CBE7A17814B502D9132489C0BFDFC99F0CAC670E98A1510AEA9186FAC6"
        }
    }

    /// Expected app ID for verification during key registration
    var appId: String {
        switch self {
        case .chinese:    return "com.sisensing.sisensingcgm"
        case .eu:         return "com.sisensing.sijoy"
        case .hematonix:  return "com.sisensing.rusibionics"
        case .sibionics2: return "com.sisensing.eco"
        case .gs3iOS, .gs3Android: return "com.sisensing.gs3"
        }
    }

    /// Whether this is a GS3 variant
    var isGS3: Bool {
        switch self {
        case .gs3iOS, .gs3Android: return true
        default: return false
        }
    }

    /// The 3 distinct session identity keys across all variants:
    /// - EU, GS3: "THE544U0TYITE461"
    /// - Hematonix: "LQSS54U0RURUA99J"
    /// - Chinese, SiBionics 2: "GKSHGDU0TYA456G4"
    ///
    /// We use the iOS key for GS3 (both iOS and Android keys produce the same session key).
    static let defaultVariant: SiBionicsVariant = .eu
}

// MARK: - RC4 Cipher

/// Standard RC4 stream cipher implementation.
/// Used for ALL SiBionics EU protocol encryption/decryption.
/// State is re-initialized from the master key for each packet independently.
struct SiBionicsRC4 {
    private var S: [UInt8] = Array(0...255)
    private var i: UInt8 = 0
    private var j: UInt8 = 0

    /// Initialize the RC4 state with a key (KSA - Key Scheduling Algorithm)
    mutating func initialize(key: [UInt8]) {
        S = Array(0...255)
        var j: UInt8 = 0
        for i in 0..<256 {
            j = j &+ S[i] &+ key[i % key.count]
            S.swapAt(i, Int(j))
        }
        self.i = 0
        self.j = 0
    }

    /// XOR data with RC4 keystream (PRGA - Pseudo-Random Generation Algorithm).
    /// Since RC4 is symmetric, encrypt == decrypt.
    mutating func process(_ data: [UInt8]) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: data.count)
        for k in 0..<data.count {
            i = i &+ 1
            j = j &+ S[Int(i)]
            S.swapAt(Int(i), Int(j))
            let keystreamByte = S[Int(S[Int(i)] &+ S[Int(j)])]
            output[k] = data[k] ^ keystreamByte
        }
        return output
    }
}

// MARK: - SiBionics Crypto Engine

/// Handles all SiBionics protocol cryptography.
///
/// Key facts:
/// - Single hardcoded 16-byte RC4 master key for ALL packet encryption
/// - RC4 state re-initialized per packet (no carried state between packets)
/// - Session identity key derived once from variant-specific registration key
/// - Session identity key embedded in auth packet, NOT used for packet encryption
struct SiBionicsCrypto {

    /// The hardcoded master RC4 key (from .rodata at 0x41ad0 in libdata-handle-lib.so)
    static let masterKey: [UInt8] = [
        0x01, 0x38, 0x0B, 0x9A, 0x00, 0x5B, 0x02, 0x5D,
        0xCD, 0x9E, 0xC3, 0x99, 0x09, 0x37, 0xAA, 0xE8
    ]

    /// RC4-encrypt (or decrypt) a packet using the master key.
    /// A fresh RC4 state is initialized for each call.
    static func encrypt(_ data: [UInt8]) -> [UInt8] {
        var rc4 = SiBionicsRC4()
        rc4.initialize(key: masterKey)
        return rc4.process(data)
    }

    /// Same as encrypt — RC4 is symmetric.
    static func decrypt(_ data: [UInt8]) -> [UInt8] {
        return encrypt(data)
    }

    /// Two's complement checksum used by all SiBionics packets.
    /// Computed on plaintext, placed at the position indicated by plaintext[0].
    ///
    /// Algorithm: sum all bytes, take two's complement of low byte.
    /// Verification: sum of all bytes including checksum == 0 (mod 256).
    static func checksum(_ data: [UInt8]) -> UInt8 {
        var sum: UInt16 = 0
        for byte in data {
            sum &+= UInt16(byte)
        }
        return UInt8((~sum &+ 1) & 0xFF)
    }

    /// Verify a plaintext packet's checksum.
    /// The checksum byte is at plaintext[plaintext[0]].
    static func verifyChecksum(_ plaintext: [UInt8]) -> Bool {
        guard plaintext.count >= 2 else { return false }
        let lengthByte = Int(plaintext[0])
        guard lengthByte < plaintext.count else { return false }

        // Sum all bytes from [0] through [lengthByte] inclusive
        var sum: UInt8 = 0
        for i in 0...lengthByte {
            sum = sum &+ plaintext[i]
        }
        return sum == 0
    }

    // MARK: - Key Registration (Session Identity Key Derivation)

    /// Convert a hex character to its nibble value.
    private static func hexNibble(_ ch: UInt8) -> UInt8 {
        if ch >= 0x61 && ch <= 0x7A { return ch - 0x61 + 10 }  // a-z
        if ch >= 0x41 && ch <= 0x5A { return ch - 0x41 + 10 }  // A-Z
        if ch >= 0x30 && ch <= 0x39 { return ch - 0x30 }       // 0-9
        return 0
    }

    /// Derive the 16-byte session identity key from a variant's registration key.
    ///
    /// Process (mirrors `register_key()` in libdata-handle-lib.so):
    /// 1. Convert hex string chars to nibbles
    /// 2. Pack nibble pairs into bytes
    /// 3. RC4-decrypt packed bytes with master key
    /// 4. Extract 16-byte session key from decrypted[6..21]
    /// 5. Verify app name at decrypted[22+] matches expected
    ///
    /// Returns nil if verification fails.
    static func deriveSessionKey(variant: SiBionicsVariant) -> [UInt8]? {
        let hexString = variant.registrationKeyHex
        let hexBytes = Array(hexString.utf8)
        let keyLen = hexBytes.count

        // Step 1: Convert to nibbles
        var buf = hexBytes.map { hexNibble($0) }

        // Step 2: Pack nibble pairs
        let packedLen = keyLen / 2
        for i in 0..<packedLen {
            buf[i] = (buf[i * 2] << 4) | buf[i * 2 + 1]
        }
        let packed = Array(buf[0..<packedLen])

        // Step 3: RC4 decrypt
        let decrypted = decrypt(packed)

        // Step 4: Extract session key (bytes 6-21)
        guard decrypted.count >= 22 else { return nil }
        let sessionKey = Array(decrypted[6..<22])

        // Step 5: Verify app name
        let appNameBytes = Array(decrypted[22..<packedLen])
        let appName = String(appNameBytes.compactMap {
            (0x20...0x7E).contains($0) ? Character(Unicode.Scalar($0)) : nil
        })

        guard appName.hasPrefix(variant.appId) else {
            return nil
        }

        return sessionKey
    }
}

// MARK: - Trend Direction

/// SiBionics glucose trend direction, encoded in bits [5:3] of the flags byte.
enum SiBionicsTrend: UInt8, CustomStringConvertible {
    case notDetermined   = 0
    case risingRapidly   = 1
    case rising          = 2
    case risingSlowly    = 3
    case stable          = 4
    case fallingSlowly   = 5
    case falling         = 6
    case fallingRapidly  = 7

    var description: String {
        switch self {
        case .notDetermined:  return "Not determined"
        case .risingRapidly:  return "Rising rapidly"
        case .rising:         return "Rising"
        case .risingSlowly:   return "Rising slowly"
        case .stable:         return "Stable"
        case .fallingSlowly:  return "Falling slowly"
        case .falling:        return "Falling"
        case .fallingRapidly: return "Falling rapidly"
        }
    }

    var arrow: String {
        switch self {
        case .notDetermined:  return "?"
        case .risingRapidly:  return "\u{2191}\u{2191}"
        case .rising:         return "\u{2191}"
        case .risingSlowly:   return "\u{2197}"
        case .stable:         return "\u{2192}"
        case .fallingSlowly:  return "\u{2198}"
        case .falling:        return "\u{2193}"
        case .fallingRapidly: return "\u{2193}\u{2193}"
        }
    }
}

// MARK: - Parsed Glucose Entry

/// A single glucose reading parsed from a SiBionics data packet.
struct SiBionicsGlucoseEntry {
    /// Absolute index (sensor-lifetime counter, starts at 0)
    let index: UInt16
    /// Unix timestamp of this reading
    let eventTime: Date
    /// Raw temperature (divide by 10.0 for degrees C)
    let rawTemperature: UInt16
    /// Raw impedance/sensor current
    let rawImpedance: UInt16
    /// Raw glucose value (divide by 10.0 for mmol/L)
    let rawGlucose: UInt16
    /// Trend direction
    let trend: SiBionicsTrend
    /// Reindex: 0 = most recent, higher = older
    let reindex: Int

    /// Glucose in mmol/L
    var glucoseMmolL: Float {
        Float(rawGlucose) / 10.0
    }

    /// Glucose in mg/dL
    var glucoseMgdL: Float {
        Float(rawGlucose) / 10.0 * kSiBionicsConvFactorDL
    }

    /// Temperature in degrees Celsius
    var temperatureC: Float {
        Float(rawTemperature) / 10.0
    }
}

// MARK: - Command/Response Types

/// Handshake response types from the sensor (byte [1] of decrypted 5-byte responses)
enum SiBionicsResponseType: UInt8 {
    case authAccepted     = 0x01  // -> send activation
    case timeSyncNeeded   = 0x07  // -> send time sync (isec update)
    case dataRequested    = 0x03  // -> send data request (asknewdata)
    case streamingReady   = 0x08  // -> sensor begins streaming data
}

// MARK: - Packet Builder

/// Builds SiBionics command packets (plaintext + checksum + RC4 encrypt).
enum SiBionicsPacketBuilder {

    /// Build auth packet (26 bytes plaintext, RC4-encrypted).
    ///
    /// Plaintext layout:
    /// [0] = 0x19 (25 = length, checksum at byte 25)
    /// [1] = 0x01 (command: authenticate)
    /// [2] = 0x00 (flag)
    /// [3..8] = reversed MAC address (6 bytes)
    /// [9..24] = 16-byte session identity key
    /// [25] = checksum
    static func buildAuthPacket(macAddress: [UInt8], sessionKey: [UInt8]) -> [UInt8] {
        precondition(macAddress.count == 6, "MAC must be 6 bytes")
        precondition(sessionKey.count == 16, "Session key must be 16 bytes")

        var packet = [UInt8](repeating: 0, count: 26)
        packet[0] = 0x19  // length = 25
        packet[1] = 0x01  // auth command
        packet[2] = 0x00  // flag

        // Reversed MAC address
        let reversedMac = macAddress.reversed()
        for (i, byte) in reversedMac.enumerated() {
            packet[3 + i] = byte
        }

        // Session identity key
        for (i, byte) in sessionKey.enumerated() {
            packet[9 + i] = byte
        }

        // Checksum
        packet[25] = SiBionicsCrypto.checksum(Array(packet[0..<25]))

        return SiBionicsCrypto.encrypt(packet)
    }

    /// Build activation command (11 bytes plaintext, RC4-encrypted).
    ///
    /// Plaintext layout:
    /// [0] = 0x0A (10 = length)
    /// [1] = 0x07 (command: activation)
    /// [2..5] = Unix timestamp (u32 LE)
    /// [6..9] = activation code (u32 LE, always 1234 = 0xD2040000)
    /// [10] = checksum
    static func buildActivationPacket(timestamp: UInt32) -> [UInt8] {
        var packet = [UInt8](repeating: 0, count: 11)
        packet[0] = 0x0A  // length = 10
        packet[1] = 0x07  // activation command

        // Timestamp (u32 LE)
        packet[2] = UInt8(timestamp & 0xFF)
        packet[3] = UInt8((timestamp >> 8) & 0xFF)
        packet[4] = UInt8((timestamp >> 16) & 0xFF)
        packet[5] = UInt8((timestamp >> 24) & 0xFF)

        // Activation code: 1234 = 0x000004D2
        let activationCode: UInt32 = 1234
        packet[6] = UInt8(activationCode & 0xFF)
        packet[7] = UInt8((activationCode >> 8) & 0xFF)
        packet[8] = UInt8((activationCode >> 16) & 0xFF)
        packet[9] = UInt8((activationCode >> 24) & 0xFF)

        // Checksum
        packet[10] = SiBionicsCrypto.checksum(Array(packet[0..<10]))

        return SiBionicsCrypto.encrypt(packet)
    }

    /// Build time sync command (7 bytes plaintext, RC4-encrypted).
    ///
    /// Plaintext layout:
    /// [0] = 0x06 (6 = length)
    /// [1] = 0x03 (command: isec update / time sync)
    /// [2..5] = Unix timestamp (u32 LE)
    /// [6] = checksum
    static func buildTimeSyncPacket(timestamp: UInt32) -> [UInt8] {
        var packet = [UInt8](repeating: 0, count: 7)
        packet[0] = 0x06  // length = 6
        packet[1] = 0x03  // time sync command

        // Timestamp (u32 LE)
        packet[2] = UInt8(timestamp & 0xFF)
        packet[3] = UInt8((timestamp >> 8) & 0xFF)
        packet[4] = UInt8((timestamp >> 16) & 0xFF)
        packet[5] = UInt8((timestamp >> 24) & 0xFF)

        // Checksum
        packet[6] = SiBionicsCrypto.checksum(Array(packet[0..<6]))

        return SiBionicsCrypto.encrypt(packet)
    }

    /// Build data request command (7 bytes plaintext, RC4-encrypted).
    ///
    /// Plaintext layout:
    /// [0] = 0x06 (6 = length)
    /// [1] = 0x08 (command: request data)
    /// [2..3] = last known reading index (u16 LE)
    /// [4..5] = second parameter (u16 LE, always 0)
    /// [6] = checksum
    static func buildDataRequestPacket(lastIndex: UInt16) -> [UInt8] {
        var packet = [UInt8](repeating: 0, count: 7)
        packet[0] = 0x06  // length = 6
        packet[1] = 0x08  // data request command

        // Last known index (u16 LE)
        packet[2] = UInt8(lastIndex & 0xFF)
        packet[3] = UInt8((lastIndex >> 8) & 0xFF)

        // Second param = 0
        packet[4] = 0x00
        packet[5] = 0x00

        // Checksum
        packet[6] = SiBionicsCrypto.checksum(Array(packet[0..<6]))

        return SiBionicsCrypto.encrypt(packet)
    }

    /// Build sensor reset command (4 bytes plaintext, RC4-encrypted).
    ///
    /// Plaintext layout:
    /// [0] = 0x03 (3 = length)
    /// [1] = 0x10 (command: reset)
    /// [2] = resetType (u8)
    /// [3] = checksum
    static func buildResetPacket(resetType: UInt8 = 0) -> [UInt8] {
        var packet = [UInt8](repeating: 0, count: 4)
        packet[0] = 0x03  // length = 3
        packet[1] = 0x10  // reset command
        packet[2] = resetType

        // Checksum
        packet[3] = SiBionicsCrypto.checksum(Array(packet[0..<3]))

        return SiBionicsCrypto.encrypt(packet)
    }
}

// MARK: - Chinese Protocol Packet Builder

/// Builds packets for the Chinese SiBionics protocol variant.
///
/// Chinese SiBionics sensors use a completely different protocol from V120 (EU/GS3/Hematonix):
/// - NO RC4 encryption (plaintext packets)
/// - NO auth/activation/time sync handshake
/// - Different packet format: AA 55 header, big-endian fields, 14-byte entries
/// - Data request sent immediately after enabling notifications
enum SiBionicsChinesePacketBuilder {

    /// Build a Chinese-format data request packet (20 bytes, NOT encrypted).
    ///
    /// Layout:
    /// [0..2] = AA 55 07   (header/start marker)
    /// [3..4] = index       (u16 LE — last known reading index)
    /// [5..10] = MAC[5..0]  (6-byte reversed MAC address)
    /// [11..18] = 0x00 * 8  (8 zero bytes)
    /// [19] = checksum      (two's complement of sum of bytes [0..18])
    ///
    /// - Parameters:
    ///   - lastIndex: Last known reading index (for resuming from where we left off)
    ///   - macAddress: 6-byte sensor BLE MAC address (will be reversed in packet)
    static func buildDataRequestPacket(lastIndex: UInt16, macAddress: [UInt8]) -> [UInt8] {
        var packet = [UInt8](repeating: 0, count: 20)

        // Header: AA 55 07
        packet[0] = 0xAA
        packet[1] = 0x55
        packet[2] = 0x07

        // Index (u16 LE)
        packet[3] = UInt8(lastIndex & 0xFF)
        packet[4] = UInt8((lastIndex >> 8) & 0xFF)

        // Reversed MAC address (6 bytes)
        let mac = macAddress.count == 6 ? macAddress : [UInt8](repeating: 0, count: 6)
        for i in 0..<6 {
            packet[5 + i] = mac[5 - i]
        }

        // 8 zero bytes at [11..18] — already zero from initialization

        // Checksum: two's complement of sum of bytes [0..18]
        var sum: UInt8 = 0
        for i in 0..<19 {
            sum = sum &+ packet[i]
        }
        packet[19] = (~sum) &+ 1

        return packet  // NOT encrypted — Chinese protocol is plaintext
    }
}

// MARK: - Chinese Protocol Packet Parser

/// Parses response packets from Chinese SiBionics sensors.
///
/// Chinese SiBionics responses:
/// - Start with AA 55 09 header
/// - Contain 14-byte entries (NOT 8-byte like V120)
/// - Fields are big-endian (NOT little-endian like V120)
/// - NOT RC4-encrypted
/// - Timing relative to phone's current time (addtime - numOfUnreceived * 60)
enum SiBionicsChinesePacketParser {

    /// A parsed entry from a Chinese SiBionics data packet.
    struct ChineseGlucoseEntry {
        let index: UInt16
        let rawTemperature: UInt16   // raw temp / 10.0 = °C
        let rawImpedance: UInt16     // "electric" — raw impedance
        let rawGlucose: UInt16       // raw glucose / 10.0 = mmol/L
        let status: UInt16
        let numOfUnreceived: UInt16  // how many readings since last received
        let addtime: UInt16          // time offset

        /// Glucose in mmol/L
        var glucoseMmolL: Float { Float(rawGlucose) / 10.0 }

        /// Glucose in mg/dL
        var glucoseMgdL: Float { glucoseMmolL * kSiBionicsConvFactorDL }

        /// Temperature in °C
        var temperatureC: Float { Float(rawTemperature) / 10.0 }

        /// Whether this is a live (current) reading vs historical
        var isLive: Bool { numOfUnreceived == 0 }

        /// Compute the event time relative to the current time
        func eventTime(now: Date) -> Date {
            let offset = Int(addtime) - Int(numOfUnreceived) * 60
            return now.addingTimeInterval(TimeInterval(offset))
        }
    }

    /// Result of parsing a Chinese protocol packet.
    enum ParseResult {
        /// Glucose data entries
        case glucoseData([ChineseGlucoseEntry])
        /// V120 auth required — sensor responded with RC4-encrypted handshake
        /// (sensor is NOT Chinese, switch to V120 protocol)
        case v120AuthRequired
        /// Checksum error
        case checksumError
        /// Unknown/unrecognized packet
        case unknown([UInt8])
    }

    /// The RC4-encrypted "auth required" marker that a V120 sensor sends back
    /// when it receives a Chinese-format request.
    /// Plaintext [04 00 00 00 FC] → RC4-encrypted → [23 F7 6F D9 F4]
    private static let v120AuthMarker: [UInt8] = [0x23, 0xF7, 0x6F, 0xD9, 0xF4]

    /// Parse a raw (NOT decrypted) BLE notification from a Chinese SiBionics sensor.
    ///
    /// Chinese packets are NOT RC4-encrypted. The raw bytes are the plaintext.
    static func parse(rawData: Data, now: Date = Date()) -> ParseResult {
        let bytes = [UInt8](rawData)
        guard !bytes.isEmpty else { return .unknown([]) }

        // Check for V120 auth marker (sensor is not Chinese, needs V120 protocol)
        if bytes.count == v120AuthMarker.count && bytes == v120AuthMarker {
            return .v120AuthRequired
        }

        // Chinese data packets start with AA 55 09
        guard bytes.count >= 4,
              bytes[0] == 0xAA, bytes[1] == 0x55, bytes[2] == 0x09 else {
            return .unknown(bytes)
        }

        // Verify checksum: two's complement sum of all bytes [0..len-2], compare to last byte
        let len = bytes.count
        var sum: UInt8 = 0
        for i in 0..<(len - 1) {
            sum = sum &+ bytes[i]
        }
        let expectedChecksum = (~sum) &+ 1
        guard bytes[len - 1] == expectedChecksum else {
            return .checksumError
        }

        // data[3] = number of 14-byte entries
        let entryCount = Int(bytes[3])
        guard entryCount >= 0 else { return .glucoseData([]) }

        // Validate size: 4 header + entryCount * 14 + 1 checksum
        let expectedSize = 4 + entryCount * 14 + 1
        guard bytes.count >= expectedSize else {
            return .unknown(bytes)
        }

        var entries: [ChineseGlucoseEntry] = []
        entries.reserveCapacity(entryCount)

        for i in 0..<entryCount {
            let offset = 4 + i * 14
            // All fields are big-endian u16
            let index = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
            let rawTemp = (UInt16(bytes[offset + 2]) << 8) | UInt16(bytes[offset + 3])
            let rawImpedance = (UInt16(bytes[offset + 4]) << 8) | UInt16(bytes[offset + 5])
            let rawGlucose = (UInt16(bytes[offset + 6]) << 8) | UInt16(bytes[offset + 7])
            let status = (UInt16(bytes[offset + 8]) << 8) | UInt16(bytes[offset + 9])
            let numOfUnreceived = (UInt16(bytes[offset + 10]) << 8) | UInt16(bytes[offset + 11])
            let addtime = (UInt16(bytes[offset + 12]) << 8) | UInt16(bytes[offset + 13])

            let entry = ChineseGlucoseEntry(
                index: index,
                rawTemperature: rawTemp,
                rawImpedance: rawImpedance,
                rawGlucose: rawGlucose,
                status: status,
                numOfUnreceived: numOfUnreceived,
                addtime: addtime
            )
            entries.append(entry)
        }

        return .glucoseData(entries)
    }
}

// MARK: - Packet Parser

/// Parses decrypted SiBionics response packets.
enum SiBionicsPacketParser {

    private static let logger = Logger(subsystem: "com.iglucco", category: "SiBionicsProtocol")

    /// Result of parsing a decrypted packet
    enum ParseResult {
        /// Handshake response — indicates what to send next
        case handshake(SiBionicsResponseType)
        /// Glucose data entries
        case glucoseData([SiBionicsGlucoseEntry])
        /// Unknown or unrecognized packet
        case unknown([UInt8])
        /// Checksum verification failed
        case checksumError
    }

    /// Decrypt and parse a raw BLE notification from FF31.
    ///
    /// Returns a ParseResult indicating what was received.
    static func parse(encrypted: Data) -> ParseResult {
        let encryptedBytes = [UInt8](encrypted)
        guard !encryptedBytes.isEmpty else { return .unknown([]) }

        // RC4 decrypt
        let plaintext = SiBionicsCrypto.decrypt(encryptedBytes)

        // Verify checksum
        guard SiBionicsCrypto.verifyChecksum(plaintext) else {
            logger.warning("SiBionics: checksum verification failed for \(plaintext.count)-byte packet")
            return .checksumError
        }

        let length = Int(plaintext[0])

        // 5-byte handshake responses: length=4, command byte at [1]
        if plaintext.count == 5 && length == 4 {
            return parseHandshake(plaintext)
        }

        // Data packets: length > 4, command byte 0x08 at [1]
        if plaintext.count > 9 && plaintext[1] == 0x08 {
            return parseDataPacket(plaintext)
        }

        // Status/keepalive: length=0x0B (11 bytes, 0 entries)
        // or other lengths — treat as unknown
        logger.info("SiBionics: unrecognized \(plaintext.count)-byte packet, cmd=0x\(String(format: "%02x", plaintext.count > 1 ? plaintext[1] : 0))")
        return .unknown(plaintext)
    }

    /// Parse a 5-byte handshake response.
    private static func parseHandshake(_ plaintext: [UInt8]) -> ParseResult {
        let responseType = plaintext[1]
        if let type = SiBionicsResponseType(rawValue: responseType) {
            return .handshake(type)
        }
        logger.warning("SiBionics: unknown handshake response type 0x\(String(format: "%02x", responseType))")
        return .unknown(plaintext)
    }

    /// Parse a glucose data packet.
    ///
    /// Plaintext layout:
    /// [0] = length
    /// [1] = 0x08 (type: glucose data)
    /// [2] = entry count
    /// [3..4] = base index (u16 LE)
    /// [5..8] = base eventTime (u32 LE, Unix timestamp)
    /// [9..] = N entries, each 8 bytes
    /// [last] = checksum (already verified)
    private static func parseDataPacket(_ plaintext: [UInt8]) -> ParseResult {
        guard plaintext.count >= 9 else { return .unknown(plaintext) }

        let entryCount = Int(plaintext[2])
        let baseIndex = UInt16(plaintext[3]) | (UInt16(plaintext[4]) << 8)
        let baseEventTime = UInt32(plaintext[5])
            | (UInt32(plaintext[6]) << 8)
            | (UInt32(plaintext[7]) << 16)
            | (UInt32(plaintext[8]) << 24)

        // Status/keepalive packet with 0 entries
        if entryCount == 0 {
            return .glucoseData([])
        }

        // Validate we have enough bytes for all entries (9 header + 8 per entry + 1 checksum)
        let expectedSize = 9 + entryCount * 8 + 1
        guard plaintext.count >= expectedSize else {
            logger.warning("SiBionics: data packet too short: \(plaintext.count) bytes for \(entryCount) entries (need \(expectedSize))")
            return .unknown(plaintext)
        }

        var entries: [SiBionicsGlucoseEntry] = []
        entries.reserveCapacity(entryCount)

        for i in 0..<entryCount {
            let offset = 9 + i * 8

            let rawTemp = UInt16(plaintext[offset]) | (UInt16(plaintext[offset + 1]) << 8)
            let rawImpedance = UInt16(plaintext[offset + 2]) | (UInt16(plaintext[offset + 3]) << 8)
            let rawGlucose = UInt16(plaintext[offset + 4]) | (UInt16(plaintext[offset + 5]) << 8)
            let flags = plaintext[offset + 6]
            // plaintext[offset + 7] is padding (always 0x00)

            let trend = SiBionicsTrend(rawValue: (flags >> 3) & 0x07) ?? .notDetermined

            let entryIndex = baseIndex + UInt16(i)
            let entryEventTime = Date(timeIntervalSince1970: TimeInterval(baseEventTime) + TimeInterval(i) * 60.0)
            let reindex = entryCount - i - 1

            let entry = SiBionicsGlucoseEntry(
                index: entryIndex,
                eventTime: entryEventTime,
                rawTemperature: rawTemp,
                rawImpedance: rawImpedance,
                rawGlucose: rawGlucose,
                trend: trend,
                reindex: reindex
            )
            entries.append(entry)
        }

        return .glucoseData(entries)
    }
}

// MARK: - MAC Address Utilities

enum SiBionicsMAC {
    /// Parse a MAC address string "AA:BB:CC:DD:EE:FF" into 6 bytes.
    static func parse(_ macString: String) -> [UInt8]? {
        let components = macString.split(separator: ":").map(String.init)
        guard components.count == 6 else { return nil }
        var bytes: [UInt8] = []
        for component in components {
            guard let byte = UInt8(component, radix: 16) else { return nil }
            bytes.append(byte)
        }
        return bytes
    }

    /// Reverse a 6-byte MAC address (SiBionics auth uses reversed MAC).
    static func reverse(_ mac: [UInt8]) -> [UInt8] {
        precondition(mac.count == 6)
        return mac.reversed()
    }
}
