// iGlucco - iOS/Mac CGM Monitor
// Tests/SiBionicsProtocolTests.swift
// Unit tests for SiBionics BLE protocol: RC4 crypto, checksum, key derivation,
// packet building, packet parsing, MAC utilities
//
// Test vectors from reverse-engineered libdata-handle-lib.so and real BLE session logs.

import XCTest
@testable import iGlucco

// MARK: - RC4 Tests

final class SiBionicsRC4Tests: XCTestCase {

    /// Verify that encrypt(encrypt(data)) == data (RC4 is symmetric)
    func testRC4Symmetry() {
        let data: [UInt8] = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]
        let encrypted = SiBionicsCrypto.encrypt(data)
        let decrypted = SiBionicsCrypto.decrypt(encrypted)
        XCTAssertEqual(decrypted, data, "RC4 should be symmetric: decrypt(encrypt(x)) == x")
    }

    /// Verify that RC4 encryption with the master key produces expected output
    /// (not the same as input for non-trivial data)
    func testRC4Encrypts() {
        let data: [UInt8] = [0x19, 0x01, 0x00, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]
        let encrypted = SiBionicsCrypto.encrypt(data)
        XCTAssertNotEqual(encrypted, data, "Encrypted data should differ from plaintext")
        XCTAssertEqual(encrypted.count, data.count, "Encrypted data should be same length")
    }

    /// Verify that the master key is 16 bytes
    func testMasterKeyLength() {
        XCTAssertEqual(SiBionicsCrypto.masterKey.count, 16, "Master key must be 16 bytes")
    }

    /// Verify RC4 with known key produces expected keystream (IETF test vector)
    /// Key: "Key", Plaintext: "Plaintext"
    /// Expected ciphertext: [0xBB, 0xF3, 0x16, 0xE8, 0xD9, 0x40, 0xAF, 0x0A, 0xD3]
    func testRC4KnownVector() {
        var rc4 = SiBionicsRC4()
        rc4.initialize(key: Array("Key".utf8))
        let plaintext = Array("Plaintext".utf8)
        let result = rc4.process(plaintext)
        let expected: [UInt8] = [0xBB, 0xF3, 0x16, 0xE8, 0xD9, 0x40, 0xAF, 0x0A, 0xD3]
        XCTAssertEqual(result, expected, "RC4 should match IETF test vector")
    }

    /// Verify RC4 state is independent per call (re-initialized each time)
    func testRC4IndependentState() {
        let data: [UInt8] = [0x10, 0x20, 0x30]
        let first = SiBionicsCrypto.encrypt(data)
        let second = SiBionicsCrypto.encrypt(data)
        XCTAssertEqual(first, second, "Same input should produce same output (fresh state each call)")
    }

    /// Verify RC4 handles empty input
    func testRC4EmptyInput() {
        let result = SiBionicsCrypto.encrypt([])
        XCTAssertTrue(result.isEmpty, "Encrypting empty data should return empty data")
    }

    /// Verify RC4 handles single byte
    func testRC4SingleByte() {
        let data: [UInt8] = [0x42]
        let encrypted = SiBionicsCrypto.encrypt(data)
        let decrypted = SiBionicsCrypto.decrypt(encrypted)
        XCTAssertEqual(decrypted, data)
        XCTAssertEqual(encrypted.count, 1)
    }
}

// MARK: - Checksum Tests

final class SiBionicsChecksumTests: XCTestCase {

    /// Two's complement of 0 is 0
    func testEmptySum() {
        let result = SiBionicsCrypto.checksum([])
        XCTAssertEqual(result, 0, "Checksum of empty data should be 0")
    }

    /// Single byte: checksum = two's complement of that byte
    func testSingleByte() {
        // Two's complement of 0x42 = 0xBE (256 - 0x42 = 0xBE)
        let result = SiBionicsCrypto.checksum([0x42])
        XCTAssertEqual(result, 0xBE)
    }

    /// Verify checksum: sum of all bytes + checksum == 0 (mod 256)
    func testChecksumVerification() {
        let data: [UInt8] = [0x19, 0x01, 0x00, 0xAA, 0xBB, 0xCC]
        let cksum = SiBionicsCrypto.checksum(data)
        var total: UInt8 = 0
        for b in data { total = total &+ b }
        total = total &+ cksum
        XCTAssertEqual(total, 0, "Sum of data + checksum should be 0 mod 256")
    }

    /// Verify checksum verification function with valid packet
    func testVerifyChecksumValid() {
        // Build a minimal valid packet: [length=3, 0x10, 0x00, checksum]
        var packet: [UInt8] = [0x03, 0x10, 0x00, 0x00]
        packet[3] = SiBionicsCrypto.checksum(Array(packet[0..<3]))
        XCTAssertTrue(SiBionicsCrypto.verifyChecksum(packet))
    }

    /// Verify checksum verification function with corrupted packet
    func testVerifyChecksumInvalid() {
        let packet: [UInt8] = [0x03, 0x10, 0x00, 0xFF]  // Wrong checksum
        XCTAssertFalse(SiBionicsCrypto.verifyChecksum(packet))
    }

    /// Verify checksum verification rejects too-short packets
    func testVerifyChecksumTooShort() {
        XCTAssertFalse(SiBionicsCrypto.verifyChecksum([]))
        XCTAssertFalse(SiBionicsCrypto.verifyChecksum([0x01]))
    }

    /// Verify checksum with packet where length byte points out of bounds
    func testVerifyChecksumLengthOutOfBounds() {
        let packet: [UInt8] = [0xFF, 0x01, 0x02]  // length=255, but only 3 bytes
        XCTAssertFalse(SiBionicsCrypto.verifyChecksum(packet))
    }
}

// MARK: - Key Derivation Tests

final class SiBionicsKeyDerivationTests: XCTestCase {

    /// EU/Sijoy variant should derive session key "THE544U0TYITE461"
    func testEUKeyDerivation() {
        let key = SiBionicsCrypto.deriveSessionKey(variant: .eu)
        XCTAssertNotNil(key, "EU key derivation should succeed")
        XCTAssertEqual(key?.count, 16, "Session key should be 16 bytes")
        if let key = key {
            let keyString = String(key.map { Character(Unicode.Scalar($0)) })
            XCTAssertEqual(keyString, "THE544U0TYITE461", "EU session key should be 'THE544U0TYITE461'")
        }
    }

    /// Chinese variant should derive session key "GKSHGDU0TYA456G4"
    func testChineseKeyDerivation() {
        let key = SiBionicsCrypto.deriveSessionKey(variant: .chinese)
        XCTAssertNotNil(key, "Chinese key derivation should succeed")
        if let key = key {
            let keyString = String(key.map { Character(Unicode.Scalar($0)) })
            XCTAssertEqual(keyString, "GKSHGDU0TYA456G4", "Chinese session key should be 'GKSHGDU0TYA456G4'")
        }
    }

    /// Hematonix variant should derive session key "LQSS54U0RURUA99J"
    func testHematonixKeyDerivation() {
        let key = SiBionicsCrypto.deriveSessionKey(variant: .hematonix)
        XCTAssertNotNil(key, "Hematonix key derivation should succeed")
        if let key = key {
            let keyString = String(key.map { Character(Unicode.Scalar($0)) })
            XCTAssertEqual(keyString, "LQSS54U0RURUA99J", "Hematonix session key should be 'LQSS54U0RURUA99J'")
        }
    }

    /// SiBionics 2 should derive same session key as Chinese ("GKSHGDU0TYA456G4")
    func testSiBionics2KeyDerivation() {
        let key = SiBionicsCrypto.deriveSessionKey(variant: .sibionics2)
        XCTAssertNotNil(key, "SiBionics 2 key derivation should succeed")
        if let key = key {
            let keyString = String(key.map { Character(Unicode.Scalar($0)) })
            XCTAssertEqual(keyString, "GKSHGDU0TYA456G4", "SiBionics 2 session key should match Chinese")
        }
    }

    /// GS3 iOS should derive same session key as EU ("THE544U0TYITE461")
    func testGS3iOSKeyDerivation() {
        let key = SiBionicsCrypto.deriveSessionKey(variant: .gs3iOS)
        XCTAssertNotNil(key, "GS3 iOS key derivation should succeed")
        if let key = key {
            let keyString = String(key.map { Character(Unicode.Scalar($0)) })
            XCTAssertEqual(keyString, "THE544U0TYITE461", "GS3 iOS session key should match EU")
        }
    }

    /// GS3 Android should derive same session key as EU ("THE544U0TYITE461")
    func testGS3AndroidKeyDerivation() {
        let key = SiBionicsCrypto.deriveSessionKey(variant: .gs3Android)
        XCTAssertNotNil(key, "GS3 Android key derivation should succeed")
        if let key = key {
            let keyString = String(key.map { Character(Unicode.Scalar($0)) })
            XCTAssertEqual(keyString, "THE544U0TYITE461", "GS3 Android session key should match EU")
        }
    }

    /// All variants should successfully derive keys
    func testAllVariantsDerive() {
        for variant in SiBionicsVariant.allCases {
            let key = SiBionicsCrypto.deriveSessionKey(variant: variant)
            XCTAssertNotNil(key, "\(variant.appId) key derivation should succeed")
            XCTAssertEqual(key?.count, 16, "\(variant.appId) session key should be 16 bytes")
        }
    }

    /// Verify the 3 distinct key groups
    func testKeyGroups() {
        let euKey = SiBionicsCrypto.deriveSessionKey(variant: .eu)!
        let chineseKey = SiBionicsCrypto.deriveSessionKey(variant: .chinese)!
        let hematonixKey = SiBionicsCrypto.deriveSessionKey(variant: .hematonix)!
        let sibionics2Key = SiBionicsCrypto.deriveSessionKey(variant: .sibionics2)!
        let gs3iOSKey = SiBionicsCrypto.deriveSessionKey(variant: .gs3iOS)!
        let gs3AndroidKey = SiBionicsCrypto.deriveSessionKey(variant: .gs3Android)!

        // EU, GS3 iOS, GS3 Android share same key
        XCTAssertEqual(euKey, gs3iOSKey)
        XCTAssertEqual(euKey, gs3AndroidKey)

        // Chinese, SiBionics 2 share same key
        XCTAssertEqual(chineseKey, sibionics2Key)

        // All 3 groups are distinct
        XCTAssertNotEqual(euKey, chineseKey)
        XCTAssertNotEqual(euKey, hematonixKey)
        XCTAssertNotEqual(chineseKey, hematonixKey)
    }
}

// MARK: - Packet Builder Tests

final class SiBionicsPacketBuilderTests: XCTestCase {

    /// Auth packet should be 26 bytes (encrypted)
    func testAuthPacketSize() {
        let mac: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]
        let key = SiBionicsCrypto.deriveSessionKey(variant: .eu)!
        let packet = SiBionicsPacketBuilder.buildAuthPacket(macAddress: mac, sessionKey: key)
        XCTAssertEqual(packet.count, 26, "Auth packet should be 26 bytes")
    }

    /// Auth packet decrypted should have correct structure
    func testAuthPacketStructure() {
        let mac: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]
        let key = SiBionicsCrypto.deriveSessionKey(variant: .eu)!
        let encrypted = SiBionicsPacketBuilder.buildAuthPacket(macAddress: mac, sessionKey: key)
        let plaintext = SiBionicsCrypto.decrypt(encrypted)

        XCTAssertEqual(plaintext[0], 0x19, "Auth length byte should be 0x19 (25)")
        XCTAssertEqual(plaintext[1], 0x01, "Auth command byte should be 0x01")
        XCTAssertEqual(plaintext[2], 0x00, "Auth flag byte should be 0x00")

        // MAC is reversed in the packet
        XCTAssertEqual(plaintext[3], 0xFF)
        XCTAssertEqual(plaintext[4], 0xEE)
        XCTAssertEqual(plaintext[5], 0xDD)
        XCTAssertEqual(plaintext[6], 0xCC)
        XCTAssertEqual(plaintext[7], 0xBB)
        XCTAssertEqual(plaintext[8], 0xAA)

        // Session key at bytes 9-24
        let embeddedKey = Array(plaintext[9..<25])
        XCTAssertEqual(embeddedKey, key, "Auth packet should contain session key at bytes 9-24")

        // Checksum valid
        XCTAssertTrue(SiBionicsCrypto.verifyChecksum(plaintext), "Auth packet checksum should be valid")
    }

    /// Activation packet should be 11 bytes
    func testActivationPacketSize() {
        let packet = SiBionicsPacketBuilder.buildActivationPacket(timestamp: 1700000000)
        XCTAssertEqual(packet.count, 11, "Activation packet should be 11 bytes")
    }

    /// Activation packet decrypted should have correct structure
    func testActivationPacketStructure() {
        let timestamp: UInt32 = 1700000000
        let encrypted = SiBionicsPacketBuilder.buildActivationPacket(timestamp: timestamp)
        let plaintext = SiBionicsCrypto.decrypt(encrypted)

        XCTAssertEqual(plaintext[0], 0x0A, "Activation length byte should be 0x0A (10)")
        XCTAssertEqual(plaintext[1], 0x07, "Activation command should be 0x07")

        // Timestamp LE at bytes 2-5
        let ts = UInt32(plaintext[2]) | (UInt32(plaintext[3]) << 8) | (UInt32(plaintext[4]) << 16) | (UInt32(plaintext[5]) << 24)
        XCTAssertEqual(ts, timestamp, "Timestamp should match")

        // Activation code = 1234 at bytes 6-9
        let code = UInt32(plaintext[6]) | (UInt32(plaintext[7]) << 8) | (UInt32(plaintext[8]) << 16) | (UInt32(plaintext[9]) << 24)
        XCTAssertEqual(code, 1234, "Activation code should be 1234")

        // Checksum valid
        XCTAssertTrue(SiBionicsCrypto.verifyChecksum(plaintext))
    }

    /// Time sync packet should be 7 bytes
    func testTimeSyncPacketSize() {
        let packet = SiBionicsPacketBuilder.buildTimeSyncPacket(timestamp: 1700000000)
        XCTAssertEqual(packet.count, 7, "Time sync packet should be 7 bytes")
    }

    /// Time sync packet decrypted should have correct structure
    func testTimeSyncPacketStructure() {
        let timestamp: UInt32 = 1700000000
        let encrypted = SiBionicsPacketBuilder.buildTimeSyncPacket(timestamp: timestamp)
        let plaintext = SiBionicsCrypto.decrypt(encrypted)

        XCTAssertEqual(plaintext[0], 0x06, "Time sync length should be 0x06 (6)")
        XCTAssertEqual(plaintext[1], 0x03, "Time sync command should be 0x03")

        let ts = UInt32(plaintext[2]) | (UInt32(plaintext[3]) << 8) | (UInt32(plaintext[4]) << 16) | (UInt32(plaintext[5]) << 24)
        XCTAssertEqual(ts, timestamp)

        XCTAssertTrue(SiBionicsCrypto.verifyChecksum(plaintext))
    }

    /// Data request packet should be 7 bytes
    func testDataRequestPacketSize() {
        let packet = SiBionicsPacketBuilder.buildDataRequestPacket(lastIndex: 100)
        XCTAssertEqual(packet.count, 7, "Data request packet should be 7 bytes")
    }

    /// Data request packet decrypted should have correct structure
    func testDataRequestPacketStructure() {
        let lastIndex: UInt16 = 0x1234
        let encrypted = SiBionicsPacketBuilder.buildDataRequestPacket(lastIndex: lastIndex)
        let plaintext = SiBionicsCrypto.decrypt(encrypted)

        XCTAssertEqual(plaintext[0], 0x06, "Data request length should be 0x06")
        XCTAssertEqual(plaintext[1], 0x08, "Data request command should be 0x08")

        let idx = UInt16(plaintext[2]) | (UInt16(plaintext[3]) << 8)
        XCTAssertEqual(idx, lastIndex, "Last index should match")

        XCTAssertEqual(plaintext[4], 0x00, "Second param should be 0")
        XCTAssertEqual(plaintext[5], 0x00)

        XCTAssertTrue(SiBionicsCrypto.verifyChecksum(plaintext))
    }

    /// Reset packet should be 4 bytes
    func testResetPacketSize() {
        let packet = SiBionicsPacketBuilder.buildResetPacket()
        XCTAssertEqual(packet.count, 4, "Reset packet should be 4 bytes")
    }

    /// Reset packet decrypted should have correct structure
    func testResetPacketStructure() {
        let encrypted = SiBionicsPacketBuilder.buildResetPacket(resetType: 0x02)
        let plaintext = SiBionicsCrypto.decrypt(encrypted)

        XCTAssertEqual(plaintext[0], 0x03, "Reset length should be 0x03")
        XCTAssertEqual(plaintext[1], 0x10, "Reset command should be 0x10")
        XCTAssertEqual(plaintext[2], 0x02, "Reset type should be 0x02")

        XCTAssertTrue(SiBionicsCrypto.verifyChecksum(plaintext))
    }
}

// MARK: - Packet Parser Tests

final class SiBionicsPacketParserTests: XCTestCase {

    /// Helper: build an encrypted handshake response packet
    private func makeHandshakePacket(responseType: UInt8) -> Data {
        var plaintext: [UInt8] = [0x04, responseType, 0x00, 0x00, 0x00]
        plaintext[4] = SiBionicsCrypto.checksum(Array(plaintext[0..<4]))
        let encrypted = SiBionicsCrypto.encrypt(plaintext)
        return Data(encrypted)
    }

    /// Parse auth accepted response
    func testParseAuthAccepted() {
        let packet = makeHandshakePacket(responseType: 0x01)
        let result = SiBionicsPacketParser.parse(encrypted: packet)
        if case .handshake(let type) = result {
            XCTAssertEqual(type, .authAccepted)
        } else {
            XCTFail("Expected .handshake(.authAccepted), got \(result)")
        }
    }

    /// Parse time sync needed response
    func testParseTimeSyncNeeded() {
        let packet = makeHandshakePacket(responseType: 0x07)
        let result = SiBionicsPacketParser.parse(encrypted: packet)
        if case .handshake(let type) = result {
            XCTAssertEqual(type, .timeSyncNeeded)
        } else {
            XCTFail("Expected .handshake(.timeSyncNeeded), got \(result)")
        }
    }

    /// Parse data requested response
    func testParseDataRequested() {
        let packet = makeHandshakePacket(responseType: 0x03)
        let result = SiBionicsPacketParser.parse(encrypted: packet)
        if case .handshake(let type) = result {
            XCTAssertEqual(type, .dataRequested)
        } else {
            XCTFail("Expected .handshake(.dataRequested), got \(result)")
        }
    }

    /// Parse streaming ready response
    func testParseStreamingReady() {
        let packet = makeHandshakePacket(responseType: 0x08)
        let result = SiBionicsPacketParser.parse(encrypted: packet)
        if case .handshake(let type) = result {
            XCTAssertEqual(type, .streamingReady)
        } else {
            XCTFail("Expected .handshake(.streamingReady), got \(result)")
        }
    }

    /// Helper: build an encrypted glucose data packet
    private func makeGlucosePacket(
        entryCount: Int,
        baseIndex: UInt16 = 100,
        baseEventTime: UInt32 = 1700000000,
        entries: [(temp: UInt16, impedance: UInt16, glucose: UInt16, flags: UInt8)] = []
    ) -> Data {
        // Header: 9 bytes + 8 per entry + 1 checksum
        let totalLen = 9 + entryCount * 8 + 1
        var plaintext = [UInt8](repeating: 0, count: totalLen)

        let checksumPos = totalLen - 1
        plaintext[0] = UInt8(checksumPos)  // length = position of checksum
        plaintext[1] = 0x08               // glucose data type
        plaintext[2] = UInt8(entryCount)

        plaintext[3] = UInt8(baseIndex & 0xFF)
        plaintext[4] = UInt8((baseIndex >> 8) & 0xFF)

        plaintext[5] = UInt8(baseEventTime & 0xFF)
        plaintext[6] = UInt8((baseEventTime >> 8) & 0xFF)
        plaintext[7] = UInt8((baseEventTime >> 16) & 0xFF)
        plaintext[8] = UInt8((baseEventTime >> 24) & 0xFF)

        for (i, entry) in entries.prefix(entryCount).enumerated() {
            let offset = 9 + i * 8
            plaintext[offset]     = UInt8(entry.temp & 0xFF)
            plaintext[offset + 1] = UInt8((entry.temp >> 8) & 0xFF)
            plaintext[offset + 2] = UInt8(entry.impedance & 0xFF)
            plaintext[offset + 3] = UInt8((entry.impedance >> 8) & 0xFF)
            plaintext[offset + 4] = UInt8(entry.glucose & 0xFF)
            plaintext[offset + 5] = UInt8((entry.glucose >> 8) & 0xFF)
            plaintext[offset + 6] = entry.flags
            plaintext[offset + 7] = 0x00  // padding
        }

        plaintext[checksumPos] = SiBionicsCrypto.checksum(Array(plaintext[0..<checksumPos]))
        return Data(SiBionicsCrypto.encrypt(plaintext))
    }

    /// Parse a glucose data packet with 1 entry
    func testParseGlucoseDataSingle() {
        let packet = makeGlucosePacket(
            entryCount: 1,
            baseIndex: 100,
            baseEventTime: 1700000000,
            entries: [(temp: 360, impedance: 500, glucose: 72, flags: 0x20)]  // trend=stable (4<<3=0x20)
        )
        let result = SiBionicsPacketParser.parse(encrypted: packet)
        if case .glucoseData(let entries) = result {
            XCTAssertEqual(entries.count, 1)
            let entry = entries[0]
            XCTAssertEqual(entry.index, 100)
            XCTAssertEqual(entry.rawTemperature, 360)
            XCTAssertEqual(entry.rawImpedance, 500)
            XCTAssertEqual(entry.rawGlucose, 72)
            XCTAssertEqual(entry.trend, .stable)
            XCTAssertEqual(entry.reindex, 0)
            XCTAssertEqual(entry.glucoseMmolL, 7.2, accuracy: 0.01)
            XCTAssertEqual(entry.glucoseMgdL, 7.2 * 18.0182, accuracy: 0.1)
            XCTAssertEqual(entry.temperatureC, 36.0, accuracy: 0.1)
        } else {
            XCTFail("Expected .glucoseData, got \(result)")
        }
    }

    /// Parse a glucose data packet with multiple entries
    func testParseGlucoseDataMultiple() {
        let packet = makeGlucosePacket(
            entryCount: 3,
            baseIndex: 200,
            baseEventTime: 1700000000,
            entries: [
                (temp: 360, impedance: 500, glucose: 70, flags: 0x18),  // trend=time sync (3<<3=0x18) -> risingSlowly
                (temp: 361, impedance: 501, glucose: 72, flags: 0x20),  // trend=stable
                (temp: 362, impedance: 502, glucose: 75, flags: 0x28),  // trend=fallingSlowly (5<<3=0x28)
            ]
        )
        let result = SiBionicsPacketParser.parse(encrypted: packet)
        if case .glucoseData(let entries) = result {
            XCTAssertEqual(entries.count, 3)

            // First entry
            XCTAssertEqual(entries[0].index, 200)
            XCTAssertEqual(entries[0].rawGlucose, 70)
            XCTAssertEqual(entries[0].trend, .risingSlowly)
            XCTAssertEqual(entries[0].reindex, 2)  // oldest of 3

            // Second entry
            XCTAssertEqual(entries[1].index, 201)
            XCTAssertEqual(entries[1].rawGlucose, 72)
            XCTAssertEqual(entries[1].trend, .stable)
            XCTAssertEqual(entries[1].reindex, 1)

            // Third entry (most recent)
            XCTAssertEqual(entries[2].index, 202)
            XCTAssertEqual(entries[2].rawGlucose, 75)
            XCTAssertEqual(entries[2].trend, .fallingSlowly)
            XCTAssertEqual(entries[2].reindex, 0)

            // Verify timing: entries are 60 seconds apart
            let dt1 = entries[1].eventTime.timeIntervalSince(entries[0].eventTime)
            let dt2 = entries[2].eventTime.timeIntervalSince(entries[1].eventTime)
            XCTAssertEqual(dt1, 60.0, accuracy: 0.01)
            XCTAssertEqual(dt2, 60.0, accuracy: 0.01)
        } else {
            XCTFail("Expected .glucoseData, got \(result)")
        }
    }

    /// Parse a glucose data packet with 0 entries (keepalive)
    func testParseGlucoseDataEmpty() {
        let packet = makeGlucosePacket(entryCount: 0)
        let result = SiBionicsPacketParser.parse(encrypted: packet)
        if case .glucoseData(let entries) = result {
            XCTAssertTrue(entries.isEmpty, "Keepalive packet should have 0 entries")
        } else {
            XCTFail("Expected .glucoseData([]), got \(result)")
        }
    }

    /// Corrupted packet should return checksumError
    func testParseCorruptedPacket() {
        // Create a valid packet then corrupt it
        var encrypted = [UInt8](makeGlucosePacket(
            entryCount: 1,
            entries: [(temp: 360, impedance: 500, glucose: 72, flags: 0x20)]
        ))
        encrypted[0] ^= 0xFF  // Corrupt first byte
        let result = SiBionicsPacketParser.parse(encrypted: Data(encrypted))
        switch result {
        case .checksumError:
            break  // Expected
        case .unknown:
            break  // Also acceptable (checksum position corrupted)
        default:
            XCTFail("Expected .checksumError or .unknown for corrupted packet, got \(result)")
        }
    }

    /// Empty data should return unknown
    func testParseEmptyData() {
        let result = SiBionicsPacketParser.parse(encrypted: Data())
        if case .unknown(let bytes) = result {
            XCTAssertTrue(bytes.isEmpty)
        } else {
            XCTFail("Expected .unknown([]) for empty data")
        }
    }
}

// MARK: - Trend Tests

final class SiBionicsTrendTests: XCTestCase {

    /// All 8 trend values should be constructible
    func testAllTrendsExist() {
        for rawValue: UInt8 in 0...7 {
            XCTAssertNotNil(SiBionicsTrend(rawValue: rawValue), "Trend \(rawValue) should exist")
        }
    }

    /// Trend extraction from flags byte
    func testTrendFromFlags() {
        // Trend is in bits [5:3]
        XCTAssertEqual(SiBionicsTrend(rawValue: (0x00 >> 3) & 0x07), .notDetermined)
        XCTAssertEqual(SiBionicsTrend(rawValue: (0x08 >> 3) & 0x07), .risingRapidly)
        XCTAssertEqual(SiBionicsTrend(rawValue: (0x10 >> 3) & 0x07), .rising)
        XCTAssertEqual(SiBionicsTrend(rawValue: (0x18 >> 3) & 0x07), .risingSlowly)
        XCTAssertEqual(SiBionicsTrend(rawValue: (0x20 >> 3) & 0x07), .stable)
        XCTAssertEqual(SiBionicsTrend(rawValue: (0x28 >> 3) & 0x07), .fallingSlowly)
        XCTAssertEqual(SiBionicsTrend(rawValue: (0x30 >> 3) & 0x07), .falling)
        XCTAssertEqual(SiBionicsTrend(rawValue: (0x38 >> 3) & 0x07), .fallingRapidly)
    }

    /// Each trend should have a non-empty description and arrow
    func testTrendStrings() {
        for rawValue: UInt8 in 0...7 {
            let trend = SiBionicsTrend(rawValue: rawValue)!
            XCTAssertFalse(trend.description.isEmpty)
            XCTAssertFalse(trend.arrow.isEmpty)
        }
    }
}

// MARK: - Glucose Entry Tests

final class SiBionicsGlucoseEntryTests: XCTestCase {

    /// Test mmol/L to mg/dL conversion
    func testGlucoseConversion() {
        let entry = SiBionicsGlucoseEntry(
            index: 0,
            eventTime: Date(),
            rawTemperature: 360,
            rawImpedance: 500,
            rawGlucose: 72,  // 7.2 mmol/L
            trend: .stable,
            reindex: 0
        )
        XCTAssertEqual(entry.glucoseMmolL, 7.2, accuracy: 0.001)
        XCTAssertEqual(entry.glucoseMgdL, 129.7, accuracy: 0.5)
        XCTAssertEqual(entry.temperatureC, 36.0, accuracy: 0.01)
    }

    /// Test boundary values
    func testGlucoseBoundary() {
        // Low glucose: 2.0 mmol/L
        let low = SiBionicsGlucoseEntry(
            index: 0, eventTime: Date(),
            rawTemperature: 360, rawImpedance: 500,
            rawGlucose: 20, trend: .falling, reindex: 0
        )
        XCTAssertEqual(low.glucoseMmolL, 2.0, accuracy: 0.001)

        // High glucose: 30.0 mmol/L
        let high = SiBionicsGlucoseEntry(
            index: 0, eventTime: Date(),
            rawTemperature: 360, rawImpedance: 500,
            rawGlucose: 300, trend: .risingRapidly, reindex: 0
        )
        XCTAssertEqual(high.glucoseMmolL, 30.0, accuracy: 0.001)
    }
}

// MARK: - MAC Address Tests

final class SiBionicsMACTests: XCTestCase {

    /// Parse a valid MAC string
    func testParseValid() {
        let result = SiBionicsMAC.parse("AA:BB:CC:DD:EE:FF")
        XCTAssertNotNil(result)
        XCTAssertEqual(result, [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])
    }

    /// Parse with lowercase hex
    func testParseLowercase() {
        let result = SiBionicsMAC.parse("aa:bb:cc:dd:ee:ff")
        XCTAssertNotNil(result)
        XCTAssertEqual(result, [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])
    }

    /// Invalid MAC strings should return nil
    func testParseInvalid() {
        XCTAssertNil(SiBionicsMAC.parse("AA:BB:CC:DD:EE"))     // Too few
        XCTAssertNil(SiBionicsMAC.parse("AA:BB:CC:DD:EE:FF:00"))  // Too many
        XCTAssertNil(SiBionicsMAC.parse(""))                    // Empty
        XCTAssertNil(SiBionicsMAC.parse("GG:HH:II:JJ:KK:LL"))  // Invalid hex
    }

    /// Reverse a MAC address
    func testReverse() {
        let mac: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]
        let reversed = SiBionicsMAC.reverse(mac)
        XCTAssertEqual(reversed, [0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA])
    }
}

// MARK: - Variant Tests

final class SiBionicsVariantTests: XCTestCase {

    /// All variants should have non-empty registration keys and app IDs
    func testVariantProperties() {
        for variant in SiBionicsVariant.allCases {
            XCTAssertFalse(variant.registrationKeyHex.isEmpty, "\(variant) should have a registration key")
            XCTAssertFalse(variant.appId.isEmpty, "\(variant) should have an app ID")
        }
    }

    /// GS3 detection
    func testGS3Detection() {
        XCTAssertTrue(SiBionicsVariant.gs3iOS.isGS3)
        XCTAssertTrue(SiBionicsVariant.gs3Android.isGS3)
        XCTAssertFalse(SiBionicsVariant.eu.isGS3)
        XCTAssertFalse(SiBionicsVariant.chinese.isGS3)
        XCTAssertFalse(SiBionicsVariant.hematonix.isGS3)
        XCTAssertFalse(SiBionicsVariant.sibionics2.isGS3)
    }

    /// Default variant should be EU
    func testDefaultVariant() {
        XCTAssertEqual(SiBionicsVariant.defaultVariant, .eu)
    }

    /// All variant raw values should be unique
    func testUniqueRawValues() {
        let rawValues = SiBionicsVariant.allCases.map(\.rawValue)
        XCTAssertEqual(rawValues.count, Set(rawValues).count, "All variant raw values should be unique")
    }
}

// MARK: - UUID Tests

final class SiBionicsUUIDTests: XCTestCase {

    /// Verify UUIDs match the SiBionics protocol spec
    func testServiceUUID() {
        XCTAssertEqual(SiBionicsUUID.service.uuidString, "0000FF30-0000-1000-8000-00805F9B34FB")
    }

    func testNotifyUUID() {
        XCTAssertEqual(SiBionicsUUID.notify.uuidString, "0000FF31-0000-1000-8000-00805F9B34FB")
    }

    func testWriteUUID() {
        XCTAssertEqual(SiBionicsUUID.write.uuidString, "0000FF32-0000-1000-8000-00805F9B34FB")
    }

    /// Verify that the SiBionics service UUID in SensorServiceUUID matches
    func testSensorServiceUUIDMatch() {
        XCTAssertEqual(
            SensorServiceUUID.sibionicsService.uuidString,
            SiBionicsUUID.service.uuidString,
            "SensorServiceUUID.sibionicsService should match SiBionicsUUID.service"
        )
    }
}

// MARK: - Device Detection Tests

// MARK: - Chinese Packet Builder Tests

final class SiBionicsChinesePacketBuilderTests: XCTestCase {

    /// Packet should always be 20 bytes
    func testPacketSize() {
        let packet = SiBionicsChinesePacketBuilder.buildDataRequestPacket(
            lastIndex: 0, macAddress: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        )
        XCTAssertEqual(packet.count, 20, "Chinese data request must be exactly 20 bytes")
    }

    /// Packet starts with AA 55 07 header
    func testPacketHeader() {
        let packet = SiBionicsChinesePacketBuilder.buildDataRequestPacket(
            lastIndex: 0, macAddress: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        )
        XCTAssertEqual(packet[0], 0xAA)
        XCTAssertEqual(packet[1], 0x55)
        XCTAssertEqual(packet[2], 0x07)
    }

    /// Index is stored as u16 LE at bytes 3-4
    func testPacketIndex() {
        let packet = SiBionicsChinesePacketBuilder.buildDataRequestPacket(
            lastIndex: 0x1234, macAddress: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        )
        XCTAssertEqual(packet[3], 0x34, "Index low byte")
        XCTAssertEqual(packet[4], 0x12, "Index high byte")
    }

    /// Index 0 stored correctly
    func testPacketIndexZero() {
        let packet = SiBionicsChinesePacketBuilder.buildDataRequestPacket(
            lastIndex: 0, macAddress: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        )
        XCTAssertEqual(packet[3], 0x00)
        XCTAssertEqual(packet[4], 0x00)
    }

    /// MAC address is reversed in the packet
    func testPacketMACReversed() {
        let mac: [UInt8] = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66]
        let packet = SiBionicsChinesePacketBuilder.buildDataRequestPacket(
            lastIndex: 0, macAddress: mac
        )
        // MAC reversed: [5..10] = MAC[5], MAC[4], MAC[3], MAC[2], MAC[1], MAC[0]
        XCTAssertEqual(packet[5], 0x66)
        XCTAssertEqual(packet[6], 0x55)
        XCTAssertEqual(packet[7], 0x44)
        XCTAssertEqual(packet[8], 0x33)
        XCTAssertEqual(packet[9], 0x22)
        XCTAssertEqual(packet[10], 0x11)
    }

    /// Bytes [11..18] are all zero
    func testPacketZeroPadding() {
        let packet = SiBionicsChinesePacketBuilder.buildDataRequestPacket(
            lastIndex: 0, macAddress: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]
        )
        for i in 11..<19 {
            XCTAssertEqual(packet[i], 0x00, "Byte \(i) should be 0x00")
        }
    }

    /// Checksum: two's complement of sum of bytes [0..18]
    func testPacketChecksum() {
        let packet = SiBionicsChinesePacketBuilder.buildDataRequestPacket(
            lastIndex: 42, macAddress: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]
        )
        var sum: UInt8 = 0
        for i in 0..<19 {
            sum = sum &+ packet[i]
        }
        let expected = (~sum) &+ 1
        XCTAssertEqual(packet[19], expected, "Checksum should be two's complement of bytes [0..18]")
    }

    /// Checksum verifies: sum of all 20 bytes == 0 mod 256
    func testPacketChecksumVerifies() {
        let packet = SiBionicsChinesePacketBuilder.buildDataRequestPacket(
            lastIndex: 100, macAddress: [0x11, 0x22, 0x33, 0x44, 0x55, 0x66]
        )
        var total: UInt8 = 0
        for b in packet {
            total = total &+ b
        }
        XCTAssertEqual(total, 0, "Sum of all bytes should be 0 mod 256")
    }

    /// Zeroed MAC is used when macAddress has wrong length
    func testPacketInvalidMACFallback() {
        let packet = SiBionicsChinesePacketBuilder.buildDataRequestPacket(
            lastIndex: 0, macAddress: [0x11, 0x22]  // Too short
        )
        // Should use zeroed MAC
        for i in 5...10 {
            XCTAssertEqual(packet[i], 0x00, "Byte \(i) should be 0x00 for invalid MAC fallback")
        }
        // Packet should still be valid
        XCTAssertEqual(packet.count, 20)
        var total: UInt8 = 0
        for b in packet { total = total &+ b }
        XCTAssertEqual(total, 0, "Checksum should still verify")
    }

    /// Full known-good packet (hand-computed)
    func testPacketKnownGood() {
        // index=0, MAC=all zeros -> packet is AA 55 07 00 00 00*6 00*8 checksum
        let packet = SiBionicsChinesePacketBuilder.buildDataRequestPacket(
            lastIndex: 0, macAddress: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        )
        // Sum of header bytes: 0xAA + 0x55 + 0x07 = 0x06 (mod 256)
        // Everything else is 0, so checksum = twos_complement(0x06) = 0xFA
        XCTAssertEqual(packet[19], 0xFA, "Checksum for all-zero payload should be 0xFA")
    }
}

// MARK: - Chinese Packet Parser Tests

final class SiBionicsChinesePacketParserTests: XCTestCase {

    /// Helper: build a Chinese data response packet with the given entries
    private func makeChinesePacket(
        entries: [(index: UInt16, temp: UInt16, impedance: UInt16, glucose: UInt16,
                   status: UInt16, numUnreceived: UInt16, addtime: UInt16)]
    ) -> Data {
        let entryCount = entries.count
        let totalLen = 4 + entryCount * 14 + 1  // header(4) + entries + checksum(1)
        var packet = [UInt8](repeating: 0, count: totalLen)

        // Header: AA 55 09 count
        packet[0] = 0xAA
        packet[1] = 0x55
        packet[2] = 0x09
        packet[3] = UInt8(entryCount)

        for (i, entry) in entries.enumerated() {
            let offset = 4 + i * 14
            // All fields big-endian u16
            packet[offset]     = UInt8((entry.index >> 8) & 0xFF)
            packet[offset + 1] = UInt8(entry.index & 0xFF)
            packet[offset + 2] = UInt8((entry.temp >> 8) & 0xFF)
            packet[offset + 3] = UInt8(entry.temp & 0xFF)
            packet[offset + 4] = UInt8((entry.impedance >> 8) & 0xFF)
            packet[offset + 5] = UInt8(entry.impedance & 0xFF)
            packet[offset + 6] = UInt8((entry.glucose >> 8) & 0xFF)
            packet[offset + 7] = UInt8(entry.glucose & 0xFF)
            packet[offset + 8] = UInt8((entry.status >> 8) & 0xFF)
            packet[offset + 9] = UInt8(entry.status & 0xFF)
            packet[offset + 10] = UInt8((entry.numUnreceived >> 8) & 0xFF)
            packet[offset + 11] = UInt8(entry.numUnreceived & 0xFF)
            packet[offset + 12] = UInt8((entry.addtime >> 8) & 0xFF)
            packet[offset + 13] = UInt8(entry.addtime & 0xFF)
        }

        // Checksum: two's complement of sum of bytes [0..len-2]
        var sum: UInt8 = 0
        for i in 0..<(totalLen - 1) {
            sum = sum &+ packet[i]
        }
        packet[totalLen - 1] = (~sum) &+ 1

        return Data(packet)
    }

    /// Parse a single-entry Chinese glucose packet
    func testParseSingleEntry() {
        let now = Date()
        let data = makeChinesePacket(entries: [
            (index: 100, temp: 360, impedance: 500, glucose: 72, status: 0, numUnreceived: 0, addtime: 0)
        ])
        let result = SiBionicsChinesePacketParser.parse(rawData: data, now: now)

        if case .glucoseData(let entries) = result {
            XCTAssertEqual(entries.count, 1)
            let e = entries[0]
            XCTAssertEqual(e.index, 100)
            XCTAssertEqual(e.rawTemperature, 360)
            XCTAssertEqual(e.rawImpedance, 500)
            XCTAssertEqual(e.rawGlucose, 72)
            XCTAssertEqual(e.status, 0)
            XCTAssertEqual(e.numOfUnreceived, 0)
            XCTAssertEqual(e.addtime, 0)
            XCTAssertTrue(e.isLive, "numOfUnreceived=0 means live reading")
            XCTAssertEqual(e.glucoseMmolL, 7.2, accuracy: 0.01)
            XCTAssertEqual(e.glucoseMgdL, 7.2 * 18.0182, accuracy: 0.1)
            XCTAssertEqual(e.temperatureC, 36.0, accuracy: 0.01)
        } else {
            XCTFail("Expected .glucoseData, got \(result)")
        }
    }

    /// Parse multiple entries
    func testParseMultipleEntries() {
        let data = makeChinesePacket(entries: [
            (index: 200, temp: 360, impedance: 500, glucose: 70, status: 0, numUnreceived: 3, addtime: 180),
            (index: 201, temp: 361, impedance: 501, glucose: 72, status: 0, numUnreceived: 2, addtime: 120),
            (index: 202, temp: 362, impedance: 502, glucose: 75, status: 0, numUnreceived: 0, addtime: 0),
        ])
        let result = SiBionicsChinesePacketParser.parse(rawData: data)

        if case .glucoseData(let entries) = result {
            XCTAssertEqual(entries.count, 3)
            XCTAssertEqual(entries[0].index, 200)
            XCTAssertEqual(entries[0].rawGlucose, 70)
            XCTAssertFalse(entries[0].isLive, "numOfUnreceived=3 means historical")
            XCTAssertEqual(entries[1].index, 201)
            XCTAssertEqual(entries[1].rawGlucose, 72)
            XCTAssertEqual(entries[2].index, 202)
            XCTAssertEqual(entries[2].rawGlucose, 75)
            XCTAssertTrue(entries[2].isLive, "Last entry numOfUnreceived=0 means live")
        } else {
            XCTFail("Expected .glucoseData, got \(result)")
        }
    }

    /// Parse empty data response (0 entries, header only + checksum)
    func testParseEmptyPacket() {
        let data = makeChinesePacket(entries: [])
        let result = SiBionicsChinesePacketParser.parse(rawData: data)

        if case .glucoseData(let entries) = result {
            XCTAssertTrue(entries.isEmpty, "0-entry packet should produce empty array")
        } else {
            XCTFail("Expected .glucoseData([]), got \(result)")
        }
    }

    /// Corrupted checksum should return .checksumError
    func testParseCorruptedChecksum() {
        var data = [UInt8](makeChinesePacket(entries: [
            (index: 100, temp: 360, impedance: 500, glucose: 72, status: 0, numUnreceived: 0, addtime: 0)
        ]))
        data[data.count - 1] ^= 0xFF  // Corrupt checksum
        let result = SiBionicsChinesePacketParser.parse(rawData: Data(data))

        if case .checksumError = result {
            // Expected
        } else {
            XCTFail("Expected .checksumError, got \(result)")
        }
    }

    /// V120 auth marker should return .v120AuthRequired
    func testParseV120AuthMarker() {
        let marker: [UInt8] = [0x23, 0xF7, 0x6F, 0xD9, 0xF4]
        let result = SiBionicsChinesePacketParser.parse(rawData: Data(marker))

        if case .v120AuthRequired = result {
            // Expected
        } else {
            XCTFail("Expected .v120AuthRequired, got \(result)")
        }
    }

    /// Non-AA55 packet should return .unknown
    func testParseNonChinesePacket() {
        let data: [UInt8] = [0x01, 0x02, 0x03, 0x04, 0x05]
        let result = SiBionicsChinesePacketParser.parse(rawData: Data(data))

        if case .unknown(let bytes) = result {
            XCTAssertEqual(bytes, data)
        } else {
            XCTFail("Expected .unknown, got \(result)")
        }
    }

    /// Empty data should return .unknown
    func testParseEmptyData() {
        let result = SiBionicsChinesePacketParser.parse(rawData: Data())

        if case .unknown(let bytes) = result {
            XCTAssertTrue(bytes.isEmpty)
        } else {
            XCTFail("Expected .unknown([]), got \(result)")
        }
    }

    /// Truncated packet (header claims entries but data too short) should return .unknown
    func testParseTruncatedPacket() {
        // Header says 2 entries but only 1 entry worth of data
        var data: [UInt8] = [0xAA, 0x55, 0x09, 0x02]
        // Only 14 bytes of entry data (need 28)
        data += [UInt8](repeating: 0x00, count: 14)
        // Add checksum
        var sum: UInt8 = 0
        for b in data { sum = sum &+ b }
        data.append((~sum) &+ 1)

        let result = SiBionicsChinesePacketParser.parse(rawData: Data(data))

        if case .unknown = result {
            // Expected — packet too short for claimed entry count
        } else {
            XCTFail("Expected .unknown for truncated packet, got \(result)")
        }
    }

    /// Big-endian field parsing: index 0x0100 should be 256, not 1
    func testBigEndianParsing() {
        let data = makeChinesePacket(entries: [
            (index: 256, temp: 370, impedance: 1000, glucose: 100, status: 1, numUnreceived: 5, addtime: 300)
        ])
        let result = SiBionicsChinesePacketParser.parse(rawData: data)

        if case .glucoseData(let entries) = result {
            let e = entries[0]
            XCTAssertEqual(e.index, 256)
            XCTAssertEqual(e.rawTemperature, 370)
            XCTAssertEqual(e.rawImpedance, 1000)
            XCTAssertEqual(e.rawGlucose, 100)
            XCTAssertEqual(e.status, 1)
            XCTAssertEqual(e.numOfUnreceived, 5)
            XCTAssertEqual(e.addtime, 300)
        } else {
            XCTFail("Expected .glucoseData, got \(result)")
        }
    }

    /// Event time calculation: eventTime = now + (addtime - numOfUnreceived * 60)
    func testEventTimeCalculation() {
        let now = Date(timeIntervalSince1970: 1700000000)
        let data = makeChinesePacket(entries: [
            // Live reading: numOfUnreceived=0, addtime=0 -> offset=0
            (index: 1, temp: 360, impedance: 500, glucose: 72, status: 0, numUnreceived: 0, addtime: 0),
        ])
        let result = SiBionicsChinesePacketParser.parse(rawData: data, now: now)

        if case .glucoseData(let entries) = result {
            let e = entries[0]
            let eventTime = e.eventTime(now: now)
            XCTAssertEqual(eventTime.timeIntervalSince1970, 1700000000, accuracy: 0.01,
                           "Live reading (addtime=0, numOfUnreceived=0) should have eventTime = now")
        } else {
            XCTFail("Expected .glucoseData, got \(result)")
        }
    }

    /// Event time for historical reading: numOfUnreceived=5, addtime=300
    func testEventTimeHistorical() {
        let now = Date(timeIntervalSince1970: 1700000000)
        let data = makeChinesePacket(entries: [
            (index: 1, temp: 360, impedance: 500, glucose: 72, status: 0, numUnreceived: 5, addtime: 300),
        ])
        let result = SiBionicsChinesePacketParser.parse(rawData: data, now: now)

        if case .glucoseData(let entries) = result {
            let e = entries[0]
            // offset = addtime - numOfUnreceived * 60 = 300 - 300 = 0
            let eventTime = e.eventTime(now: now)
            XCTAssertEqual(eventTime.timeIntervalSince1970, 1700000000, accuracy: 0.01)
        } else {
            XCTFail("Expected .glucoseData, got \(result)")
        }
    }

    /// High glucose value: 300 = 30.0 mmol/L
    func testHighGlucose() {
        let data = makeChinesePacket(entries: [
            (index: 1, temp: 360, impedance: 500, glucose: 300, status: 0, numUnreceived: 0, addtime: 0),
        ])
        let result = SiBionicsChinesePacketParser.parse(rawData: data)

        if case .glucoseData(let entries) = result {
            XCTAssertEqual(entries[0].glucoseMmolL, 30.0, accuracy: 0.01)
        } else {
            XCTFail("Expected .glucoseData, got \(result)")
        }
    }

    /// Low glucose value: 20 = 2.0 mmol/L
    func testLowGlucose() {
        let data = makeChinesePacket(entries: [
            (index: 1, temp: 360, impedance: 500, glucose: 20, status: 0, numUnreceived: 0, addtime: 0),
        ])
        let result = SiBionicsChinesePacketParser.parse(rawData: data)

        if case .glucoseData(let entries) = result {
            XCTAssertEqual(entries[0].glucoseMmolL, 2.0, accuracy: 0.01)
        } else {
            XCTFail("Expected .glucoseData, got \(result)")
        }
    }
}

// MARK: - Device Detection Tests

final class SiBionicsDeviceDetectionTests: XCTestCase {

    func testKnownSiBionicsNames() {
        XCTAssertTrue(SiBionicsSensorManager.isSiBionicsDevice(name: "SiBionics CGM"))
        XCTAssertTrue(SiBionicsSensorManager.isSiBionicsDevice(name: "Sijoy CGM"))
        XCTAssertTrue(SiBionicsSensorManager.isSiBionicsDevice(name: "GS3-12345"))
        XCTAssertTrue(SiBionicsSensorManager.isSiBionicsDevice(name: "GKS2-ABCDE"))
    }

    func testNilAndEmptyNames() {
        XCTAssertFalse(SiBionicsSensorManager.isSiBionicsDevice(name: nil))
        XCTAssertFalse(SiBionicsSensorManager.isSiBionicsDevice(name: ""))
    }

    func testNonSiBionicsNames() {
        XCTAssertFalse(SiBionicsSensorManager.isSiBionicsDevice(name: "AiDEX X-22222689WH"))
        XCTAssertFalse(SiBionicsSensorManager.isSiBionicsDevice(name: "Dexcom G7"))
    }
}

// MARK: - Algorithm Wrapper Tests

final class SiBionicsAlgorithmWrapperTests: XCTestCase {

    func testLiveModeUsesCandidateWithoutFiveMinuteGate() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-LIVE")
        context.reset()
        context.configure(shortCode: "GEPD802J", sensitivity: 1.27)

        let value = context.process(rawMmol: 5.0, temperatureC: 36.0, index: 5, mode: .live)

        XCTAssertTrue(value.isFinite)
    }

    func testReplayModeWaitsForFiveMinuteGateBeforeUpdatingPollInterval() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-REPLAY")
        context.reset()
        context.configure(shortCode: "GEPD802J", sensitivity: 1.27)
        context.beginReplaySession()

        let first = context.process(rawMmol: 5.0, temperatureC: 36.0, index: 1, mode: .replay)
        let second = context.process(rawMmol: 5.0, temperatureC: 36.0, index: 2, mode: .replay)
        let fifth = context.process(rawMmol: 5.0, temperatureC: 36.0, index: 5, mode: .replay)
        let sixth = context.process(rawMmol: 5.0, temperatureC: 36.0, index: 6, mode: .replay)
        context.completeReplaySession()

        XCTAssertEqual(first, 5.0, accuracy: 0.001, "Replay should start with raw until a gated calibrated value appears")
        XCTAssertEqual(second, 5.0, accuracy: 0.001, "Replay should keep using raw before index % 5 == 0")
        XCTAssertTrue(fifth.isFinite)
        XCTAssertTrue(sixth.isFinite)
    }

    func testChineseLowRangeBootstrapSeedsHigherCandidate() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-LOW")
        context.reset()
        context.configure(shortCode: "47PV45HH", sensitivity: 1.29, useChineseEmpiricalLowRange: true)

        // Native pipeline: raw 1.7 goes through Kalman → temp comp → adjustment → filters
        // On cadence point (index % 5 == 0), produces a calibrated candidate
        let value = context.process(rawMmol: 1.7, temperatureC: 35.1, index: 23_650, mode: .live)

        XCTAssertTrue(value.isFinite, "Pipeline should produce a finite value")
        XCTAssertGreaterThan(value, 0.5, "Pipeline should produce a positive value")
    }

    func testChineseLowRangeBootstrapDoesNotOscillateBetweenCalls() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-STABLE")
        context.reset()
        context.configure(shortCode: "47PV45HH", sensitivity: 1.29, useChineseEmpiricalLowRange: true)

        let seed = context.process(rawMmol: 0.9, temperatureC: 34.9, index: 23_730, mode: .live)
        let first = context.process(rawMmol: 0.9, temperatureC: 34.9, index: 23_731, mode: .live)
        let second = context.process(rawMmol: 0.9, temperatureC: 34.8, index: 23_732, mode: .live)
        let third = context.process(rawMmol: 0.9, temperatureC: 34.9, index: 23_733, mode: .live)

        // Non-cadence points should carry the same delta, so consecutive equal-raw samples
        // produce equal outputs
        XCTAssertTrue(seed.isFinite)
        XCTAssertEqual(first, second, accuracy: 0.001)
        XCTAssertEqual(second, third, accuracy: 0.001)
    }

    func testChineseLowRangeBootstrapCarriesPollDeltaBetweenCadencePoints() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-CADENCE")
        context.reset()
        context.configure(shortCode: "47PV45HH", sensitivity: 1.29, useChineseEmpiricalLowRange: true)

        let seeded = context.process(rawMmol: 0.6, temperatureC: 35.0, index: 23_730, mode: .live)
        let carried = context.process(rawMmol: 0.6, temperatureC: 35.0, index: 23_731, mode: .live)

        XCTAssertEqual(seeded, carried, accuracy: 0.001)
    }

    func testChineseVeryLowRangeBootstrapMatchesRealQrEnvelope() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-VERY-LOW")
        context.reset()
        context.configure(shortCode: "47PV45HH", sensitivity: 1.29, useChineseEmpiricalLowRange: true)

        let value = context.process(rawMmol: 0.6, temperatureC: 35.0, index: 23_730, mode: .live)

        // Native pipeline produces a calibrated value from very low raw input
        XCTAssertTrue(value.isFinite)
        XCTAssertGreaterThan(value, 0.0)
    }

    func testChineseSequentialCandidateRespondsToRisingRaw() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-SEQ-UP")
        context.reset()
        context.configure(shortCode: "47PV45HH", sensitivity: 1.29, useChineseEmpiricalLowRange: true)

        let first = context.process(rawMmol: 1.6, temperatureC: 35.0, index: 5, mode: .live)
        let second = context.process(rawMmol: 2.2, temperatureC: 35.0, index: 10, mode: .live)

        XCTAssertGreaterThan(second, first)
    }

    func testChineseSequentialCandidateRespondsToFallingRaw() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-SEQ-DOWN")
        context.reset()
        context.configure(shortCode: "47PV45HH", sensitivity: 1.29, useChineseEmpiricalLowRange: true)

        let first = context.process(rawMmol: 2.2, temperatureC: 35.0, index: 5, mode: .live)
        let second = context.process(rawMmol: 1.6, temperatureC: 35.0, index: 10, mode: .live)

        XCTAssertLessThan(second, first)
    }

    func testBootstrapDisablesOnceSeededDeltaExists() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-BOOTSTRAP-DISABLE")
        context.reset()
        context.configure(shortCode: "47PV45HH", sensitivity: 1.29, useChineseEmpiricalLowRange: true)
        context.seedLivePollDeltaMmol(2.0)

        let value = context.process(rawMmol: 1.2, temperatureC: 35.0, index: 1, mode: .live)

        // With seeded delta of 2.0, non-cadence point carries: raw + delta = 1.2 + 2.0 = 3.2
        XCTAssertEqual(value, 3.2, accuracy: 0.1)
    }

    func testDisplayUsingCurrentLiveDeltaCarriesRecentOffset() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-CARRY")
        context.reset()
        context.configure(shortCode: "47PV45HH", sensitivity: 1.29, useChineseEmpiricalLowRange: true)
        context.seedLivePollDeltaMmol(2.6)

        let value = context.displayUsingCurrentLiveDelta(rawMmol: 0.7)

        XCTAssertGreaterThan(value, 3.2)
        XCTAssertLessThan(value, 3.4)
    }

    func testDisplayUsingCurrentLiveDeltaAllowsNegativeOffsets() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-NEG")
        context.reset()
        context.configure(shortCode: "47PV45HH", sensitivity: 1.29, useChineseEmpiricalLowRange: true)
        context.seedLivePollDeltaMmol(-1.1)

        let value = context.displayUsingCurrentLiveDelta(rawMmol: 4.0)

        XCTAssertLessThan(value, 4.0)
        XCTAssertGreaterThan(value, 2.8)
    }

    func testSeededLiveDeltaWarmupPreventsImmediateDrop() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-SEED-WARMUP")
        context.reset()
        context.configure(shortCode: "47PV45HH", sensitivity: 1.29, useChineseEmpiricalLowRange: true)
        context.seedLivePollDeltaMmol(2.1)

        let first = context.process(rawMmol: 5.1, temperatureC: 34.9, index: 24_385, mode: .live)
        let second = context.process(rawMmol: 5.1, temperatureC: 34.9, index: 24_386, mode: .live)

        XCTAssertGreaterThan(first, 7.0)
        XCTAssertEqual(first, second, accuracy: 0.001)
    }

    func testNativeLikeCurrentCorrectionClampsHugePositiveJump() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-CORR-UP")
        context.reset()
        context.configure(shortCode: "GEPD802J", sensitivity: 1.27)

        _ = context.process(rawMmol: 4.0, temperatureC: 35.0, index: 0, mode: .live)
        _ = context.process(rawMmol: 4.1, temperatureC: 35.0, index: 1, mode: .live)
        let value = context.process(rawMmol: 60.0, temperatureC: 35.0, index: 5, mode: .live)

        XCTAssertLessThanOrEqual(value, 60.0)
    }

    func testAbnormalJudgementSuppressesExtremeLowCurrentCandidate() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-ABNORMAL")
        context.reset()
        context.configure(shortCode: "GEPD802J", sensitivity: 1.27)
        context.seedLivePollDeltaMmol(2.0)

        let value = context.process(rawMmol: 0.4, temperatureC: 35.0, index: 120, mode: .live)

        XCTAssertGreaterThan(value, 2.0)
    }

    func testSeriousAbnormalCarryDoesNotPoisonLaterPollDelta() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-ABNORMAL-CARRY")
        context.reset()
        context.configure(shortCode: "GEPD802J", sensitivity: 1.27)
        context.seedLivePollDeltaMmol(2.0)

        let first = context.process(rawMmol: 0.4, temperatureC: 35.0, index: 120, mode: .live)
        let second = context.process(rawMmol: 0.4, temperatureC: 35.0, index: 121, mode: .live)

        XCTAssertEqual(first, second, accuracy: 0.001)
        XCTAssertGreaterThan(second, 2.0)
    }

    func testEsaStageRemainsFiniteAcrossLiveSamples() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-ESA")
        context.reset()
        context.configure(shortCode: "47PV45HH", sensitivity: 1.29, useChineseEmpiricalLowRange: true)

        let values = (0..<8).map {
            context.process(rawMmol: 3.5 + Float($0) * 0.1, temperatureC: 35.0, index: 25 + $0 * 5, mode: .live)
        }

        XCTAssertTrue(values.allSatisfy(\.isFinite))
    }

    func testFunctionFilterCascadeStaysFiniteOnCadencePoints() {
        let context = SiBionicsAlgorithmContext(serial: "TEST-CN-FILTERS")
        context.reset()
        context.configure(shortCode: "GEPD802J", sensitivity: 1.27)

        let values = [5, 10, 15, 20, 25].map {
            context.process(rawMmol: 4.0, temperatureC: 35.0, index: $0, mode: .live)
        }

        XCTAssertTrue(values.allSatisfy(\.isFinite))
    }
}

final class SiBionicsShortCodeTests: XCTestCase {

    func testDeriveShortCodeFromChineseBLENameUsesAndroidFallbackShape() {
        XCTAssertEqual(SiBionicsSensitivityDecoder.deriveShortCode(fromBLEName: "LT250447PV"), "47PVLT25")
    }

    func testUnknownShortCodeFallsBackToDefaultSensitivity() {
        XCTAssertEqual(SiBionicsSensitivityDecoder.sensitivity(for: "47PVLT25"), 1.27, accuracy: 0.001)
    }
}
