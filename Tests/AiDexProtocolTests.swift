// iGlucco - iOS/Mac CGM Monitor
// Tests/AiDexProtocolTests.swift
// Unit tests for AiDex BLE protocol logic: CRC, crypto, parsing, key derivation
// Test vectors from NIST SP 800-38A, captured HCI traces, and live sensor data

import XCTest
@testable import iGlucco

// MARK: - CRC-8/MAXIM Tests

final class CRC8Tests: XCTestCase {

    func testEmptyInput() {
        XCTAssertEqual(AiDexCRC8.checksum([UInt8]()), 0x00)
        XCTAssertEqual(AiDexCRC8.checksum(Data()), 0x00)
    }

    func testSingleByte() {
        // CRC-8/MAXIM of [0x00] should be 0x00 (identity)
        XCTAssertEqual(AiDexCRC8.checksum([0x00]), 0x00)
    }

    func testKnownValues() {
        // CRC-8/MAXIM("123456789") = 0xA1 (standard check value)
        let check: [UInt8] = [0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39]
        XCTAssertEqual(AiDexCRC8.checksum(check), 0xA1)
    }

    func testDataOverloadMatchesArray() {
        let bytes: [UInt8] = [0x10, 0x20, 0x30, 0x40, 0x50]
        XCTAssertEqual(AiDexCRC8.checksum(bytes), AiDexCRC8.checksum(Data(bytes)))
    }
}

// MARK: - CRC-16/CCITT-FALSE Tests

final class CRC16Tests: XCTestCase {

    // Known test vectors from HCI trace (verified in AiDexConstants.swift comments)
    func testPostBondConfig() {
        // CRC-16(0x10) = 0xF3C1
        XCTAssertEqual(AiDexCRC16.checksum([0x10]), 0xF3C1)
    }

    func testGetStartTime() {
        // CRC-16(0x11) = 0xE3E0
        XCTAssertEqual(AiDexCRC16.checksum([0x11]), 0xE3E0)
    }

    func testGetDeviceInfo() {
        // CRC-16(0x21) = 0xD5B3
        XCTAssertEqual(AiDexCRC16.checksum([0x21]), 0xD5B3)
    }

    func testDeleteBond() {
        // CRC-16(0xF2) = 0x2EAD
        XCTAssertEqual(AiDexCRC16.checksum([0xF2]), 0x2EAD)
    }

    func testDataOverloadMatchesArray() {
        let bytes: [UInt8] = [0x23, 0x40, 0x38]
        XCTAssertEqual(AiDexCRC16.checksum(bytes), AiDexCRC16.checksum(Data(bytes)))
    }

    func testMakeCommand_NoParams() {
        // makeCommand(0x11) should produce [0x11, 0xE0, 0xE3]
        let cmd = AiDexCRC16.makeCommand(0x11)
        XCTAssertEqual(cmd, Data([0x11, 0xE0, 0xE3]))
    }

    func testMakeCommand_PostBondConfig() {
        // makeCommand(0x10) should produce [0x10, 0xC1, 0xF3]
        let cmd = AiDexCRC16.makeCommand(0x10)
        XCTAssertEqual(cmd, Data([0x10, 0xC1, 0xF3]))
    }

    func testMakeCommand_DeleteBond() {
        // makeCommand(0xF2) should produce [0xF2, 0xAD, 0x2E]
        let cmd = AiDexCRC16.makeCommand(0xF2)
        XCTAssertEqual(cmd, Data([0xF2, 0xAD, 0x2E]))
    }

    func testMakeCommand_WithParams() {
        // From live log: plaintext=23 40 38 9D A9
        // opcode=0x23, params=[0x40, 0x38], CRC=[0x9D, 0xA9]
        let cmd = AiDexCRC16.makeCommand(0x23, 0x40, 0x38)
        XCTAssertEqual(cmd, Data([0x23, 0x40, 0x38, 0x9D, 0xA9]))
    }

    func testMakeCommandWithU16() {
        // From live log: plaintext=23 40 38 9D A9
        // offset = 0x3840 = 14400
        let cmd = AiDexCRC16.makeCommandWithU16(0x23, param: 14400)
        XCTAssertEqual(cmd, Data([0x23, 0x40, 0x38, 0x9D, 0xA9]))
    }

    func testValidateResponse() {
        // From live log: decrypted history response starts with 23 01 40 38 ... ends with 8B 7D
        // Full 244-byte response — just test the CRC validation on a known-good response
        let header: [UInt8] = [0x23, 0x01, 0x40, 0x38]
        let body: [UInt8] = [
            0x42, 0x80, 0x42, 0x40, 0x41, 0x80, 0x3F, 0x80,
            0x3E, 0x80, 0x3D, 0x40, 0x3E, 0x80, 0x43, 0x80,
        ]
        // Test on a shorter payload: makeCommand already validates CRC round-trip
        let cmd = AiDexCRC16.makeCommand(0x21)
        XCTAssertTrue(AiDexCRC16.validateResponse(cmd))
    }

    func testValidateResponse_CorruptData() {
        // Corrupt: flip a bit
        var cmd = AiDexCRC16.makeCommand(0x21)
        cmd[0] ^= 0x01
        XCTAssertFalse(AiDexCRC16.validateResponse(cmd))
    }

    func testValidateResponse_TooShort() {
        XCTAssertFalse(AiDexCRC16.validateResponse(Data([0x11])))
        XCTAssertFalse(AiDexCRC16.validateResponse(Data()))
    }

    // Verify CRC-16 on multiple live log command plaintexts
    func testLiveLogPlaintextCRCs() {
        let vectors: [(plaintext: [UInt8], label: String)] = [
            ([0x23, 0x40, 0x38, 0x9D, 0xA9], "GET_HISTORIES_RAW(14400)"),
            ([0x23, 0xB7, 0x38, 0xCB, 0x23], "GET_HISTORIES_RAW(14519)"),
            ([0x23, 0x2E, 0x39, 0x99, 0x91], "GET_HISTORIES_RAW(14638)"),
            ([0x23, 0xA5, 0x39, 0xFB, 0x56], "GET_HISTORIES_RAW(14757)"),
            ([0x23, 0x1C, 0x3A, 0x0D, 0xC2], "GET_HISTORIES_RAW(14876)"),
            ([0x23, 0x93, 0x3A, 0xAB, 0xC9], "GET_HISTORIES_RAW(14995)"),
            ([0x23, 0x0A, 0x3B, 0xF9, 0x7B], "GET_HISTORIES_RAW(15114)"),
            ([0x23, 0x81, 0x3B, 0x9B, 0xBC], "GET_HISTORIES_RAW(15233)"),
            ([0x23, 0xF8, 0x3B, 0x5A, 0x0E], "GET_HISTORIES_RAW(15352)"),
        ]

        for v in vectors {
            XCTAssertTrue(AiDexCRC16.validateResponse(Data(v.plaintext)), "CRC failed for \(v.label)")
        }
    }
}

// MARK: - Serial Crypto Tests

final class SerialCryptoTests: XCTestCase {

    func testCharToNumeric_Digits() {
        XCTAssertEqual(AiDexSerialCrypto.charToNumeric("0"), 0)
        XCTAssertEqual(AiDexSerialCrypto.charToNumeric("5"), 5)
        XCTAssertEqual(AiDexSerialCrypto.charToNumeric("9"), 9)
    }

    func testCharToNumeric_Letters() {
        XCTAssertEqual(AiDexSerialCrypto.charToNumeric("A"), 10)
        XCTAssertEqual(AiDexSerialCrypto.charToNumeric("F"), 15)
        XCTAssertEqual(AiDexSerialCrypto.charToNumeric("V"), 31)
        XCTAssertEqual(AiDexSerialCrypto.charToNumeric("Z"), 35)
    }

    func testSnToBytes() {
        // "2222267V4E" → [2, 2, 2, 2, 2, 6, 7, 31, 4, 14]
        let bytes = AiDexSerialCrypto.snToBytes("2222267V4E")
        XCTAssertEqual(bytes, [2, 2, 2, 2, 2, 6, 7, 31, 4, 14])
    }

    func testDeriveSecret() {
        // Known vector: SN "2222267V4E" → secret = 4b76169576da80e4eeacf886230873d2
        let secret = AiDexSerialCrypto.deriveSecret(sn: "2222267V4E")
        let expected: [UInt8] = [
            0x4b, 0x76, 0x16, 0x95, 0x76, 0xda, 0x80, 0xe4,
            0xee, 0xac, 0xf8, 0x86, 0x23, 0x08, 0x73, 0xd2
        ]
        XCTAssertEqual(secret, expected)
    }

    func testDeriveIV() {
        // Known vector: SN "2222267V4E" → IV = 14cb6a3a39b96c448ebc39185f70f8aa
        let iv = AiDexSerialCrypto.deriveIV(sn: "2222267V4E")
        let expected: [UInt8] = [
            0x14, 0xcb, 0x6a, 0x3a, 0x39, 0xb9, 0x6c, 0x44,
            0x8e, 0xbc, 0x39, 0x18, 0x5f, 0x70, 0xf8, 0xaa
        ]
        XCTAssertEqual(iv, expected)
    }

    func testStripPrefix() {
        XCTAssertEqual(AiDexSerialCrypto.stripPrefix("AiDEX X-2222267V4E"), "2222267V4E")
        XCTAssertEqual(AiDexSerialCrypto.stripPrefix("X-2222267V4E"), "2222267V4E")
        XCTAssertEqual(AiDexSerialCrypto.stripPrefix("2222267V4E"), "2222267V4E")
    }

    func testDeriveSecretAndIV_Length() {
        let secret = AiDexSerialCrypto.deriveSecret(sn: "22222689WH")
        let iv = AiDexSerialCrypto.deriveIV(sn: "22222689WH")
        XCTAssertEqual(secret.count, 16)
        XCTAssertEqual(iv.count, 16)
    }

    func testDeriveSecretDeterministic() {
        let s1 = AiDexSerialCrypto.deriveSecret(sn: "2222267V4E")
        let s2 = AiDexSerialCrypto.deriveSecret(sn: "2222267V4E")
        XCTAssertEqual(s1, s2)
    }

    func testDifferentSNsDifferentKeys() {
        let s1 = AiDexSerialCrypto.deriveSecret(sn: "2222267V4E")
        let s2 = AiDexSerialCrypto.deriveSecret(sn: "22222689WH")
        XCTAssertNotEqual(s1, s2)
    }
}

// MARK: - AES-128-CFB Crypto Tests

final class CryptoEngineTests: XCTestCase {

    // NIST SP 800-38A F.3.13 AES-128-CFB test vector
    private let nistKey: [UInt8] = [
        0x2b, 0x7e, 0x15, 0x16, 0x28, 0xae, 0xd2, 0xa6,
        0xab, 0xf7, 0x15, 0x88, 0x09, 0xcf, 0x4f, 0x3c
    ]
    private let nistIV = Data([
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
        0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f
    ])
    private let nistPlaintext = Data([
        0x6b, 0xc1, 0xbe, 0xe2, 0x2e, 0x40, 0x9f, 0x96,
        0xe9, 0x3d, 0x7e, 0x11, 0x73, 0x93, 0x17, 0x2a
    ])
    private let nistCiphertext = Data([
        0x3b, 0x3f, 0xd9, 0x2e, 0xb7, 0x2d, 0xad, 0x20,
        0x33, 0x34, 0x49, 0xf8, 0xe8, 0x3c, 0xfb, 0x4a
    ])

    func testNISTEncrypt() {
        let encrypted = AiDexCryptoEngine.encryptCFB(data: nistPlaintext, iv: nistIV, key: nistKey)
        XCTAssertNotNil(encrypted)
        XCTAssertEqual(encrypted, nistCiphertext)
    }

    func testNISTDecrypt() {
        let decrypted = AiDexCryptoEngine.decryptCFB(data: nistCiphertext, iv: nistIV, key: nistKey)
        XCTAssertNotNil(decrypted)
        XCTAssertEqual(decrypted, nistPlaintext)
    }

    func testNISTRoundTrip() {
        let encrypted = AiDexCryptoEngine.encryptCFB(data: nistPlaintext, iv: nistIV, key: nistKey)!
        let decrypted = AiDexCryptoEngine.decryptCFB(data: encrypted, iv: nistIV, key: nistKey)
        XCTAssertEqual(decrypted, nistPlaintext)
    }

    func testECBEncrypt_NIST() {
        // ECB(key, IV) XOR plaintext == ciphertext
        let ecb = AiDexCryptoEngine.ecbEncryptWithKey(block: nistIV, key: nistKey)
        XCTAssertNotNil(ecb)
        guard let ecb = ecb else { return }
        XCTAssertEqual(ecb.count, 16)
        var xored = Data(count: 16)
        for i in 0..<16 { xored[i] = ecb[i] ^ nistPlaintext[i] }
        XCTAssertEqual(xored, nistCiphertext)
    }

    func testCustomKeyRoundTrip() {
        // Custom key from runSelfTest()
        let testKey: [UInt8] = [
            0xAC, 0x4C, 0x8E, 0xCD, 0xD8, 0x76, 0x1B, 0x51,
            0x2E, 0xEB, 0x95, 0xD7, 0x07, 0x94, 0x29, 0x12
        ]
        let testIV = Data([
            0x48, 0x1B, 0x33, 0x85, 0x5D, 0xD7, 0xB8, 0xB8,
            0xFB, 0xDE, 0x15, 0xDC, 0xE1, 0x11, 0x00, 0x0B
        ])
        let testPlain = Data([
            0x01, 0x00, 0x02, 0x00, 0x2B, 0x00, 0x3F, 0x84,
            0x4F, 0x03, 0x86, 0x0B, 0x43, 0x02, 0x00, 0x7D
        ])

        let encrypted = AiDexCryptoEngine.encryptCFB(data: testPlain, iv: testIV, key: testKey)
        XCTAssertNotNil(encrypted)
        let decrypted = AiDexCryptoEngine.decryptCFB(data: encrypted!, iv: testIV, key: testKey)
        XCTAssertEqual(decrypted, testPlain)
    }

    func testDecryptNilOnWrongKey() {
        let wrongKey: [UInt8] = Array(repeating: 0xFF, count: 16)
        let decrypted = AiDexCryptoEngine.decryptCFB(data: nistCiphertext, iv: nistIV, key: wrongKey)
        XCTAssertNotNil(decrypted) // decryption succeeds but produces wrong data
        XCTAssertNotEqual(decrypted, nistPlaintext)
    }

    func testMultiBlockRoundTrip() {
        // Test with 48 bytes (3 blocks)
        let multiBlock = Data(repeating: 0xAB, count: 48)
        let encrypted = AiDexCryptoEngine.encryptCFB(data: multiBlock, iv: nistIV, key: nistKey)
        XCTAssertNotNil(encrypted)
        XCTAssertEqual(encrypted!.count, 48)
        let decrypted = AiDexCryptoEngine.decryptCFB(data: encrypted!, iv: nistIV, key: nistKey)
        XCTAssertEqual(decrypted, multiBlock)
    }
}

// MARK: - F003 Data Frame Parsing Tests

final class DataFrameParsingTests: XCTestCase {

    func testParseDataFrame_RawrExample() {
        // From rawr.txt: 01 00 02 00 2B 00 3F 84 4F 03 86 0B 43 02 00 7D CE
        // glucose = bytes[6..7] LE with mask 0x03FF = 0x843F & 0x03FF = 63 mg/dL
        // i1 = bytes[8..9] LE = 0x034F / 100 = 8.47
        // i2 = bytes[10..11] LE = 0x0B86 / 100 = 29.50
        // CRC = bytes[15..16] LE = 0xCE7D
        let frame = Data([
            0x01, 0x00, 0x02, 0x00, 0x2B, 0x00, 0x3F, 0x84,
            0x4F, 0x03, 0x86, 0x0B, 0x43, 0x02, 0x00, 0x7D, 0xCE
        ])

        let parsed = AiDexParser.parseDataFrame(frame)
        XCTAssertNotNil(parsed)
        guard let parsed = parsed else { return }

        XCTAssertEqual(parsed.opcode, 0x01)
        // rawGlucosePacked = 0x843F, glucose = 0x843F & 0x03FF = 0x003F = 63
        XCTAssertEqual(parsed.rawGlucosePacked, 0x843F)
        XCTAssertEqual(parsed.glucoseMgDl, 63.0, accuracy: 0.01)
        XCTAssertEqual(parsed.i1, 8.47, accuracy: 0.01)
        XCTAssertEqual(parsed.i2, 29.50, accuracy: 0.01)
        XCTAssertEqual(parsed.crc16, 0xCE7D)
        XCTAssertTrue(parsed.isValid) // 63 is in range [20, 500]
    }

    func testParseDataFrame_WrongLength() {
        XCTAssertNil(AiDexParser.parseDataFrame(Data([0x01, 0x02, 0x03])))
        XCTAssertNil(AiDexParser.parseDataFrame(Data(repeating: 0, count: 16)))
        XCTAssertNil(AiDexParser.parseDataFrame(Data(repeating: 0, count: 18)))
    }

    func testParseDataFrame_SentinelValue() {
        // Sentinel: rawGlucose = 1023 (0x03FF)
        var frame = Data(repeating: 0x00, count: 17)
        frame[6] = 0xFF // glucosePacked lo = 0xFF
        frame[7] = 0x03 // glucosePacked hi = 0x03 → 0x03FF & 0x03FF = 1023
        let parsed = AiDexParser.parseDataFrame(frame)
        XCTAssertNotNil(parsed)
        XCTAssertFalse(parsed!.isValid)
        XCTAssertTrue(parsed!.glucoseMgDl == 1023.0) // sentinel, but isValid=false
    }

    func testParseDataFrame_HalfScaleOpcode() {
        // opcode 0xD2 → scaling = 0.5
        var frame = Data(repeating: 0x00, count: 17)
        frame[0] = 0xD2 // half-scale opcode
        frame[6] = 100  // rawGlucose = 100
        frame[7] = 0x00
        let parsed = AiDexParser.parseDataFrame(frame)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed!.glucoseMgDl, 50.0, accuracy: 0.01)
        XCTAssertTrue(parsed!.isValid)
    }

    func testParseDataFrame_DirectOpcode() {
        // opcode 0xA1 → scaling = 1.0
        var frame = Data(repeating: 0x00, count: 17)
        frame[0] = 0xA1
        frame[6] = 80  // rawGlucose = 80
        frame[7] = 0x00
        let parsed = AiDexParser.parseDataFrame(frame)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed!.glucoseMgDl, 80.0, accuracy: 0.01)
    }

    func testClassifyFrame() {
        XCTAssertEqual(AiDexParser.classifyFrame(Data(repeating: 0, count: 17)), .data)
        XCTAssertEqual(AiDexParser.classifyFrame(Data(repeating: 0, count: 5)), .status)
        XCTAssertEqual(AiDexParser.classifyFrame(Data(repeating: 0, count: 10)), .unknown)
        XCTAssertEqual(AiDexParser.classifyFrame(Data()), .unknown)
    }
}

// MARK: - History Response Parsing Tests

final class HistoryParsingTests: XCTestCase {

    func testParseHistoryResponse_LiveData() {
        // From live log: decrypted response for GET_HISTORIES_RAW(14400)
        // First few bytes after opcode+status: 40 38 42 80 42 40 41 80 3F 80 3E 80 3D 40 3E 80
        // startOffset = u16LE(0x40, 0x38) = 0x3840 = 14400
        // Entry 0: [0x42, 0x80] → glucose = 0x42 | ((0x80 & 0x03) << 8) = 66
        // Entry 1: [0x42, 0x40] → glucose = 0x42 | ((0x40 & 0x03) << 8) = 66
        // Entry 2: [0x41, 0x80] → glucose = 0x41 | ((0x80 & 0x03) << 8) = 65
        // Entry 3: [0x3F, 0x80] → glucose = 0x3F | ((0x80 & 0x03) << 8) = 63
        // Entry 4: [0x3E, 0x80] → glucose = 0x3E | ((0x80 & 0x03) << 8) = 62
        // Entry 5: [0x3D, 0x40] → glucose = 0x3D | ((0x40 & 0x03) << 8) = 61
        // Entry 6: [0x3E, 0x80] → glucose = 0x3E | ((0x80 & 0x03) << 8) = 62
        let payload = Data([
            0x40, 0x38, // startOffset = 14400
            0x42, 0x80, // entry 0: glucose=66
            0x42, 0x40, // entry 1: glucose=66
            0x41, 0x80, // entry 2: glucose=65
            0x3F, 0x80, // entry 3: glucose=63
            0x3E, 0x80, // entry 4: glucose=62
            0x3D, 0x40, // entry 5: glucose=61
            0x3E, 0x80, // entry 6: glucose=62
        ])

        let records = AiDexParser.parseHistoryResponse(payload)
        XCTAssertEqual(records.count, 7)

        // Verify first few entries match live log
        XCTAssertEqual(records[0].timeOffsetMinutes, 14400)
        XCTAssertEqual(records[0].glucoseMgDl, 66)
        XCTAssertFalse(records[0].isSentinel)

        XCTAssertEqual(records[1].timeOffsetMinutes, 14401)
        XCTAssertEqual(records[1].glucoseMgDl, 66)

        XCTAssertEqual(records[2].timeOffsetMinutes, 14402)
        XCTAssertEqual(records[2].glucoseMgDl, 65)

        XCTAssertEqual(records[3].timeOffsetMinutes, 14403)
        XCTAssertEqual(records[3].glucoseMgDl, 63)

        XCTAssertEqual(records[4].timeOffsetMinutes, 14404)
        XCTAssertEqual(records[4].glucoseMgDl, 62)

        XCTAssertEqual(records[5].timeOffsetMinutes, 14405)
        XCTAssertEqual(records[5].glucoseMgDl, 61)

        XCTAssertEqual(records[6].timeOffsetMinutes, 14406)
        XCTAssertEqual(records[6].glucoseMgDl, 62)
    }

    func testParseHistoryResponse_Sentinel() {
        // Entry with glucose = 1023 (sentinel)
        let payload = Data([
            0x00, 0x00, // startOffset = 0
            0xFF, 0x03, // glucose = 0xFF | ((0x03 & 0x03) << 8) = 0x3FF = 1023
        ])
        let records = AiDexParser.parseHistoryResponse(payload)
        XCTAssertEqual(records.count, 1)
        XCTAssertTrue(records[0].isSentinel)
        XCTAssertEqual(records[0].glucoseMgDl, 1023)
    }

    func testParseHistoryResponse_StatusBit() {
        // Test statusBit extraction: (b1 & 0x04) != 0
        let payload = Data([
            0x00, 0x00,
            0x42, 0x84, // 0x84 & 0x04 = 0x04 → statusBit = true
            0x42, 0x80, // 0x80 & 0x04 = 0x00 → statusBit = false
        ])
        let records = AiDexParser.parseHistoryResponse(payload)
        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(records[0].statusBit)
        XCTAssertFalse(records[1].statusBit)
    }

    func testParseHistoryResponse_TooShort() {
        XCTAssertEqual(AiDexParser.parseHistoryResponse(Data()).count, 0)
        XCTAssertEqual(AiDexParser.parseHistoryResponse(Data([0x00])).count, 0)
        XCTAssertEqual(AiDexParser.parseHistoryResponse(Data([0x00, 0x00, 0x00])).count, 0)
    }

    func testParseHistoryResponse_OddBodyBytes() {
        // Body of 3 bytes → 1 full row (2 bytes) + 1 leftover (discarded)
        let payload = Data([0x00, 0x00, 0x42, 0x80, 0xFF])
        let records = AiDexParser.parseHistoryResponse(payload)
        XCTAssertEqual(records.count, 1)
    }
}

// MARK: - Calibration Response Parsing Tests

final class CalibrationParsingTests: XCTestCase {

    func testParseCalibrationResponse_Valid() {
        // Synthetic calibration record:
        // startIndex = 1 (u16 LE)
        // Row: timeOffset=100, refGlucose=120, cf=150(=1.50), offset=50(=0.50)
        let payload = Data([
            0x01, 0x00, // startIndex = 1
            0x64, 0x00, // timeOffset = 100
            0x78, 0x00, // refGlucose = 120
            0x96, 0x00, // cf = 150
            0x32, 0x00, // offset = 50
        ])
        let records = AiDexParser.parseCalibrationResponse(payload)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].timeOffsetMinutes, 100)
        XCTAssertEqual(records[0].referenceGlucoseMgDl, 120)
        XCTAssertEqual(records[0].calibrationFactor, 1.50, accuracy: 0.01)
        XCTAssertEqual(records[0].calibrationOffset, 0.50, accuracy: 0.01)
    }

    func testParseCalibrationResponse_TooShort() {
        XCTAssertEqual(AiDexParser.parseCalibrationResponse(Data()).count, 0)
        XCTAssertEqual(AiDexParser.parseCalibrationResponse(Data(repeating: 0, count: 9)).count, 0)
    }

    func testParseCalibrationResponse_ImplausibleStartIndex() {
        // startIndex > 10000 should be rejected
        var payload = Data(repeating: 0, count: 10)
        payload[0] = 0x12 // 0x2712 = 10002
        payload[1] = 0x27
        XCTAssertEqual(AiDexParser.parseCalibrationResponse(payload).count, 0)
    }

    func testParseCalibrationResponse_BodyNotMultipleOf8() {
        // Body of 7 bytes (not multiple of 8) should be rejected
        let payload = Data(repeating: 0, count: 9) // 2 header + 7 body
        XCTAssertEqual(AiDexParser.parseCalibrationResponse(payload).count, 0)
    }
}

// MARK: - Opcode Scaling Tests

final class OpcodeScalingTests: XCTestCase {

    func testDirectOpcodes() {
        for opcode: UInt8 in [0xA1, 0xA4, 0x5B, 0xD7] {
            XCTAssertEqual(AiDexOpcode.scalingFactor(for: opcode), 1.0,
                           "Direct opcode 0x\(String(opcode, radix: 16)) should have scaling 1.0")
        }
    }

    func testHalfScaleOpcodes() {
        XCTAssertEqual(AiDexOpcode.scalingFactor(for: 0xD2), 0.5)
    }

    func testUnknownOpcodes() {
        XCTAssertNil(AiDexOpcode.scalingFactor(for: 0x00))
        XCTAssertNil(AiDexOpcode.scalingFactor(for: 0x01))
        XCTAssertNil(AiDexOpcode.scalingFactor(for: 0xFF))
    }
}

// MARK: - Hex Conversion Utility Tests

final class HexUtilityTests: XCTestCase {

    func testHexString() {
        let data = Data([0x01, 0xAB, 0xFF, 0x00])
        XCTAssertEqual(AiDexParser.hexString(data), "01 AB FF 00")
    }

    func testCompactHex() {
        let data = Data([0x01, 0xAB, 0xFF, 0x00])
        XCTAssertEqual(AiDexParser.compactHex(data), "01ABFF00")
    }

    func testDataFromHex() {
        let hex = "01 AB FF 00"
        let data = AiDexParser.dataFromHex(hex)
        XCTAssertEqual(data, Data([0x01, 0xAB, 0xFF, 0x00]))
    }

    func testDataFromHex_Compact() {
        let hex = "01ABFF00"
        let data = AiDexParser.dataFromHex(hex)
        XCTAssertEqual(data, Data([0x01, 0xAB, 0xFF, 0x00]))
    }

    func testHexRoundTrip() {
        let original = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let hex = AiDexParser.compactHex(original)
        let restored = AiDexParser.dataFromHex(hex)
        XCTAssertEqual(restored, original)
    }
}

// MARK: - Frame Classification Tests

final class FrameClassificationTests: XCTestCase {

    func testHandshakeEcho() {
        let sent = Data([0x6F, 0x01, 0x02])
        let received = Data([0x6F, 0xAA, 0xBB])
        XCTAssertTrue(AiDexParser.isHandshakeEcho(sent: sent, received: received))
    }

    func testHandshakeEcho_Mismatch() {
        let sent = Data([0x6F, 0x01, 0x02])
        let received = Data([0x70, 0xAA, 0xBB])
        XCTAssertFalse(AiDexParser.isHandshakeEcho(sent: sent, received: received))
    }

    func testHandshakeEcho_Empty() {
        XCTAssertFalse(AiDexParser.isHandshakeEcho(sent: Data(), received: Data()))
    }
}

// MARK: - Advertisement Parsing Tests

final class AdvertisementTests: XCTestCase {

    func testIsAiDexDevice_ValidNames() {
        XCTAssertTrue(AiDexAdvertisement.isAiDexDevice(name: "AiDEX X-2222267V4E"))
        XCTAssertTrue(AiDexAdvertisement.isAiDexDevice(name: "AiDEX X-22222689WH"))
    }

    func testIsAiDexDevice_InvalidNames() {
        XCTAssertFalse(AiDexAdvertisement.isAiDexDevice(name: "Dexcom G7"))
        XCTAssertFalse(AiDexAdvertisement.isAiDexDevice(name: nil))
        XCTAssertFalse(AiDexAdvertisement.isAiDexDevice(name: ""))
    }
}

// MARK: - Status Frame Parsing Tests

final class StatusFrameTests: XCTestCase {

    func testParseStatusFrame_Valid() {
        let data = Data([0xAA, 0x01, 0x02, 0x03, 0x04])
        let frame = AiDexParser.parseStatusFrame(data)
        XCTAssertNotNil(frame)
        XCTAssertEqual(frame!.header, 0xAA)
    }

    func testParseStatusFrame_WrongLength() {
        XCTAssertNil(AiDexParser.parseStatusFrame(Data([0x01, 0x02])))
        XCTAssertNil(AiDexParser.parseStatusFrame(Data(repeating: 0, count: 17)))
    }
}

// MARK: - Live Sensor Encrypt/Decrypt Integration Test

final class LiveSensorCryptoTests: XCTestCase {

    /// Test F002 command encryption and response decryption using captured live sensor data.
    ///
    /// This test requires knowing the session key and IV for sensor 2222267V4E.
    /// The IV is derived from the serial number (stable), but the session key
    /// changes per connection. We test the components we can verify independently.

    func testCRC16_OnDecryptedResponse_14400() {
        // From live log: decrypted response (244 bytes) for GET_HISTORIES_RAW(14400)
        // Last 2 bytes = CRC-16 trailer [8B, 7D] → CRC = 0x7D8B
        // The validateResponse checks CRC-16 of all bytes
        let decryptedHex = "23 01 40 38 42 80 42 40 41 80 3F 80 3E 80 3D 40 3E 80 43 80 46 80 48 40 49 80 49 80 49 80 48 40 46 80 44 80 43 80 42 40 41 80 40 80 3F 80 3D 40 3D 80 3C 80 3C 80 3D 40 3D 80 3E 80 3E 80 3E 40 3E 80 3E 80 3E 80 3E 40 3D 80 3D 80 3C 80 3C 40 3C 80 3D 80 3E 80 3F 40 3F 80 3E 80 3D 80 3C 40 3B 80 3B 80 3B 80 3B 40 3B 80 3B 80 3B 80 3C 40 3C 80 3C 80 3C 80 3C 40 3C 80 3C 80 3C 80 3B 40 3B 80 3B 80 3C 80 3C 40 3D 80 3D 80 3D 80 3D 00 3D 80 3E 80 41 80 45 40 47 80 46 80 44 80 45 40 45 80 45 80 44 80 43 40 43 80 41 80 3F 80 3E 40 3E 80 3E 80 3E 80 3E 40 3F 80 3F 80 3F 80 3F 40 3F 80 3F 80 3F 80 3F 40 3F 80 3F 80 3E 80 3E 40 3E 80 3D 80 3C 80 3B 40 3B 80 3B 80 3B 80 3B 40 3B 80 3B 80 3C 80 3C 40 3C 80 3C 80 3C 80 3D 40 3F 80 8B 7D"
        let data = AiDexParser.dataFromHex(decryptedHex)
        XCTAssertEqual(data.count, 244)
        XCTAssertTrue(AiDexCRC16.validateResponse(data))
    }

    func testCRC16_OnDecryptedResponse_14519() {
        let decryptedHex = "23 01 B7 38 41 80 41 80 41 40 41 80 40 80 3E 80 3D 40 3D 80 3D 80 3E 80 3E 40 3F 80 3E 80 3F 80 3F 00 3F 80 40 80 40 80 41 00 41 80 41 80 40 80 3F 00 3F 80 3E 80 3D 80 3D 00 3C 80 3C 80 3D 80 3D 00 3C 80 3B 80 3B 80 3B 40 3D 80 3D 80 3F 80 3F 40 3E 80 3D 80 3C 80 3B 40 3B 80 3A 80 3A 80 3A 40 39 80 3A 80 3A 80 3A 40 3A 80 3A 80 3A 80 39 40 39 80 39 80 39 80 39 40 3A 80 3C 80 3E 80 43 40 45 80 45 80 44 80 43 40 42 80 41 80 41 80 41 40 43 80 44 80 44 80 44 40 44 80 44 80 43 80 43 40 46 80 4A 80 4C 80 4D 40 4C 80 50 80 56 80 5C 40 60 80 61 80 62 80 62 40 61 80 60 80 5E 80 5B 40 59 80 57 80 55 80 54 40 54 80 53 80 53 80 53 40 52 80 52 80 50 80 4E 40 4C 80 4B 80 4B 80 4B 40 4C 80 4B 80 4A 80 49 40 48 80 47 80 46 80 45 40 F6 CE"
        let data = AiDexParser.dataFromHex(decryptedHex)
        XCTAssertEqual(data.count, 244)
        XCTAssertTrue(AiDexCRC16.validateResponse(data))
    }

    func testCRC16_OnDecryptedResponse_14638() {
        let decryptedHex = "23 01 2E 39 42 80 40 80 40 80 41 40 42 80 43 80 42 80 41 40 40 80 40 80 40 80 41 40 42 80 42 80 42 80 44 40 45 80 44 80 44 80 42 40 40 80 3E 80 3E 80 3E 40 3E 80 3F 80 3F 80 3F 40 3F 80 40 80 40 80 40 40 41 80 41 80 41 80 41 40 42 80 44 80 46 80 47 40 47 80 46 80 45 80 45 40 44 80 43 80 43 80 42 40 43 80 43 80 44 80 44 40 45 80 44 80 45 80 47 40 48 80 48 80 47 80 45 40 42 80 3F 80 3D 80 3C 40 3C 80 3D 80 3E 80 3F 40 40 80 41 80 43 80 45 40 48 80 4D 80 52 80 54 40 58 80 5A 80 59 80 57 40 55 80 56 80 5A 80 5E 40 60 80 60 80 5F 80 5F 40 5E 80 5D 80 57 80 4E 40 47 80 45 80 44 80 45 40 45 80 46 80 47 80 49 40 4B 80 4E 80 4F 80 51 40 51 80 52 80 50 80 4E 40 4B 80 48 80 44 80 42 40 3F 80 3E 80 3E 80 3E 40 3F 80 40 80 42 80 C0 95"
        let data = AiDexParser.dataFromHex(decryptedHex)
        XCTAssertEqual(data.count, 244)
        XCTAssertTrue(AiDexCRC16.validateResponse(data))
    }

    func testHistoryParsing_FromDecryptedResponse_14400() {
        // Parse the payload portion (skip opcode[0], status[1]) of the decrypted response
        // opcode = 0x23, status = 0x01, then startOffset + body
        let decryptedHex = "23 01 40 38 42 80 42 40 41 80 3F 80 3E 80 3D 40 3E 80 43 80 46 80 48 40 49 80 49 80 49 80 48 40 46 80 44 80 43 80 42 40 41 80 40 80 3F 80 3D 40 3D 80 3C 80 3C 80 3D 40 3D 80 3E 80 3E 80 3E 40 3E 80 3E 80 3E 80 3E 40 3D 80 3D 80 3C 80 3C 40 3C 80 3D 80 3E 80 3F 40 3F 80 3E 80 3D 80 3C 40 3B 80 3B 80 3B 80 3B 40 3B 80 3B 80 3B 80 3C 40 3C 80 3C 80 3C 80 3C 40 3C 80 3C 80 3C 80 3B 40 3B 80 3B 80 3C 80 3C 40 3D 80 3D 80 3D 80 3D 00 3D 80 3E 80 41 80 45 40 47 80 46 80 44 80 45 40 45 80 45 80 44 80 43 40 43 80 41 80 3F 80 3E 40 3E 80 3E 80 3E 80 3E 40 3F 80 3F 80 3F 80 3F 40 3F 80 3F 80 3F 80 3F 40 3F 80 3F 80 3E 80 3E 40 3E 80 3D 80 3C 80 3B 40 3B 80 3B 80 3B 80 3B 40 3B 80 3B 80 3C 80 3C 40 3C 80 3C 80 3C 80 3D 40 3F 80 8B 7D"
        let fullData = AiDexParser.dataFromHex(decryptedHex)

        // Payload = bytes[2..<242] (skip opcode+status at start, CRC at end)
        let payload = fullData.subdata(in: 2..<(fullData.count - 2))
        let records = AiDexParser.parseHistoryResponse(payload)

        // 238 body bytes / 2 = 119 entries
        XCTAssertEqual(records.count, 119)

        // Verify against logged values
        XCTAssertEqual(records[0].glucoseMgDl, 66) // 0x42
        XCTAssertEqual(records[0].timeOffsetMinutes, 14400)

        XCTAssertEqual(records[1].glucoseMgDl, 66) // 0x42
        XCTAssertEqual(records[2].glucoseMgDl, 65) // 0x41
        XCTAssertEqual(records[3].glucoseMgDl, 63) // 0x3F
        XCTAssertEqual(records[4].glucoseMgDl, 62) // 0x3E

        // Last entry: 0x3F = 63
        XCTAssertEqual(records[118].glucoseMgDl, 63)
        XCTAssertEqual(records[118].timeOffsetMinutes, 14518)
    }
}
