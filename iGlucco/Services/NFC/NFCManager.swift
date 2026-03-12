// iGlucco - iOS/Mac CGM Monitor
// Services/NFC/NFCManager.swift
// CoreNFC manager for Libre sensor activation and data reading

import Foundation

// MARK: - NFC Session State

enum NFCSessionState: Equatable {
    case idle
    case scanning
    case processing
    case success(String)
    case error(String)
}

// MARK: - NFC Scan Result

struct NFCScanResult {
    let sensorSerial: String
    let sensorType: SensorType
    let sensorData: Data        // Raw NFC data (sensor memory dump)
    let patchInfo: Data?        // Sensor patch/firmware info
    let uid: Data               // Sensor UID (ISO 15693)
    let startDate: Date?
    let readings: [NFCGlucoseReading]
}

struct NFCGlucoseReading {
    let index: Int
    let rawValue: Float   // Raw glucose in mg/dL
    let minutesAgo: Int
    let timestamp: Date
    let quality: Int
    let isValid: Bool
}

// MARK: - NFC Manager

#if canImport(CoreNFC)
import CoreNFC
import os.log

/// Handles NFC communication with FreeStyle Libre sensors using ISO 15693 (NFC-V).
/// Reads sensor memory, activates new sensors, and extracts glucose data.
final class NFCManager: NSObject, ObservableObject {
    @Published var sessionState: NFCSessionState = .idle
    @Published var lastScanResult: NFCScanResult?

    var onScanComplete: ((NFCScanResult) -> Void)?
    var onScanError: ((String) -> Void)?

    private var nfcSession: NFCTagReaderSession?
    private let logger = Logger(subsystem: "com.iglucco", category: "NFC")

    /// Check if NFC is available on this device
    static var isAvailable: Bool {
        NFCTagReaderSession.readingAvailable
    }

    // MARK: - Public API

    /// Start an NFC scan session to read a Libre sensor
    func startScan() {
        guard NFCManager.isAvailable else {
            sessionState = .error("NFC is not available on this device")
            onScanError?("NFC is not available on this device")
            return
        }

        guard nfcSession == nil else {
            logger.warning("NFC session already active")
            return
        }

        sessionState = .scanning
        nfcSession = NFCTagReaderSession(
            pollingOption: .iso15693,
            delegate: self,
            queue: .main
        )
        nfcSession?.alertMessage = "Hold your iPhone near the sensor to scan it."
        nfcSession?.begin()

        logger.info("Started NFC scan session")
    }

    /// Cancel the current NFC session
    func cancelScan() {
        nfcSession?.invalidate()
        nfcSession = nil
        sessionState = .idle
    }

    // MARK: - Private

    /// Read all memory blocks from a Libre sensor via ISO 15693
    private func readSensorMemory(tag: NFCISO15693Tag) async throws -> (Data, Data, Data) {
        // Get system info for UID
        let systemInfo = try await tag.systemInfo(requestFlags: [.highDataRate, .address])
        let uid = systemInfo.icManufacturerCode

        // Read patch info (custom command for Abbott sensors)
        let patchInfo: Data
        do {
            patchInfo = try await tag.customCommand(
                requestFlags: [.highDataRate, .address],
                customCommandCode: 0xA1,
                customRequestParameters: Data()
            )
        } catch {
            patchInfo = Data()
        }

        // Read sensor memory blocks (Libre sensors have 244 blocks of 8 bytes each)
        // Block 0-43: Header + Status + Body
        // The first 344 bytes contain current glucose data
        var sensorData = Data()
        let totalBlocks = 244

        // Read in chunks (iOS limits to ~20-40 blocks per read)
        let chunkSize = 20
        for startBlock in stride(from: 0, to: totalBlocks, by: chunkSize) {
            let endBlock = min(startBlock + chunkSize - 1, totalBlocks - 1)
            let range = NSRange(location: startBlock, length: endBlock - startBlock + 1)

            let blockData = try await tag.readMultipleBlocks(
                requestFlags: [.highDataRate, .address],
                blockRange: range
            )

            for block in blockData {
                sensorData.append(block)
            }
        }

        return (sensorData, patchInfo, Data([UInt8(uid)]))
    }

    /// Parse raw sensor data into glucose readings
    private func parseSensorData(_ data: Data, uid: Data) -> NFCScanResult {
        // Determine sensor type from data header/patch info
        let sensorType: SensorType = data.count > 28 ? .libre2 : .libre2

        // Extract sensor serial from data (bytes 0-5 of UID typically)
        let serialBytes = uid.prefix(8)
        let serial = serialBytes.map { String(format: "%02X", $0) }.joined()

        // Parse glucose readings from Libre sensor FRAM
        // Libre sensor memory layout:
        // Byte 24: Sensor status
        // Byte 26-27: Current minute counter
        // Bytes 28-123: 16 most recent readings (trend data, every minute)
        // Bytes 124-315: 32 historical readings (every 15 minutes)

        var readings: [NFCGlucoseReading] = []

        guard data.count >= 344 else {
            return NFCScanResult(
                sensorSerial: serial,
                sensorType: sensorType,
                sensorData: data,
                patchInfo: nil,
                uid: uid,
                startDate: nil,
                readings: []
            )
        }

        // Parse trend data (most recent, every minute)
        let currentTrendIndex = Int(data[26])
        let minuteCounter = Int(UInt16(data[26]) | (UInt16(data[27]) << 8))

        for i in 0..<16 {
            let offset = 28 + ((currentTrendIndex - i + 16) % 16) * 6
            guard offset + 5 < data.count else { continue }

            let rawValue = Float(UInt16(data[offset]) | ((UInt16(data[offset + 1]) & 0x1F) << 8))
            let quality = Int(data[offset + 4])
            let isValid = quality == 0 && rawValue > 38 && rawValue < 502

            let reading = NFCGlucoseReading(
                index: i,
                rawValue: rawValue / 10.0,
                minutesAgo: i,
                timestamp: Date().addingTimeInterval(TimeInterval(-i * 60)),
                quality: quality,
                isValid: isValid
            )
            readings.append(reading)
        }

        // Parse history data (every 15 minutes)
        let currentHistoryIndex = Int(data[27])
        for i in 0..<32 {
            let offset = 124 + ((currentHistoryIndex - i + 32) % 32) * 6
            guard offset + 5 < data.count else { continue }

            let rawValue = Float(UInt16(data[offset]) | ((UInt16(data[offset + 1]) & 0x1F) << 8))
            let quality = Int(data[offset + 4])
            let isValid = quality == 0 && rawValue > 38 && rawValue < 502

            let minutesAgo = 16 + i * 15  // After the 16 minutes of trend data
            let reading = NFCGlucoseReading(
                index: 16 + i,
                rawValue: rawValue / 10.0,
                minutesAgo: minutesAgo,
                timestamp: Date().addingTimeInterval(TimeInterval(-minutesAgo * 60)),
                quality: quality,
                isValid: isValid
            )
            readings.append(reading)
        }

        // Estimate sensor start date
        let sensorAge = minuteCounter  // minutes since sensor activation
        let startDate = Date().addingTimeInterval(TimeInterval(-sensorAge * 60))

        return NFCScanResult(
            sensorSerial: serial,
            sensorType: sensorType,
            sensorData: data,
            patchInfo: nil,
            uid: uid,
            startDate: startDate,
            readings: readings.filter(\.isValid)
        )
    }
}

// MARK: - NFCTagReaderSessionDelegate

extension NFCManager: NFCTagReaderSessionDelegate {
    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {
        logger.info("NFC session active")
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        let nfcError = error as? NFCReaderError
        if nfcError?.code != .readerSessionInvalidationErrorFirstNDEFTagRead &&
           nfcError?.code != .readerSessionInvalidationErrorUserCanceled {
            sessionState = .error(error.localizedDescription)
            onScanError?(error.localizedDescription)
            logger.error("NFC session error: \(error.localizedDescription)")
        }
        nfcSession = nil
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard let tag = tags.first else {
            session.invalidate(errorMessage: "No tag found")
            return
        }

        guard case .iso15693(let iso15693Tag) = tag else {
            session.invalidate(errorMessage: "Not an ISO 15693 tag. Please use a FreeStyle Libre sensor.")
            return
        }

        Task { @MainActor in
            do {
                try await session.connect(to: tag)
                sessionState = .processing
                session.alertMessage = "Reading sensor data..."

                let (sensorData, patchInfo, uid) = try await readSensorMemory(tag: iso15693Tag)

                let result = parseSensorData(sensorData, uid: uid)
                lastScanResult = result

                let readingCount = result.readings.count
                session.alertMessage = "Sensor scanned successfully! Found \(readingCount) readings."
                sessionState = .success(result.sensorSerial)

                // Notify callback
                onScanComplete?(result)

                logger.info("NFC scan complete: \(result.sensorSerial) with \(readingCount) readings")

                // Dismiss after a brief delay so user sees success message
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    session.invalidate()
                }
            } catch {
                session.invalidate(errorMessage: "Failed to read sensor: \(error.localizedDescription)")
                sessionState = .error(error.localizedDescription)
                onScanError?(error.localizedDescription)
                logger.error("NFC read error: \(error.localizedDescription)")
            }
        }
    }
}
#endif
