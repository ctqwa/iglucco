// iGlucco - iOS/Mac CGM Monitor
// Services/Network/NightscoutService.swift
// Nightscout API client for uploading/downloading glucose entries

import Foundation
import Combine

/// Nightscout REST API client for glucose data synchronization.
/// Supports uploading new entries and downloading history.
@MainActor
final class NightscoutService: ObservableObject {
    // MARK: - Published State

    @Published var isConnected: Bool = false
    @Published var lastSyncTime: Date?
    @Published var syncError: String?
    @Published var isSyncing: Bool = false

    // MARK: - Configuration

    private var baseURL: String = ""
    private var apiToken: String = ""
    private var isEnabled: Bool = false

    private let defaults = UserDefaults.standard
    private let session: URLSession
    private var uploadQueue: [(timestamp: Date, valueMgdl: Float, direction: String)] = []
    private var syncTimer: Timer?

    // MARK: - Init

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = true
        self.session = URLSession(configuration: config)
        loadConfig()
    }

    deinit {
        syncTimer?.invalidate()
    }

    // MARK: - Configuration

    func configure(url: String, token: String, enabled: Bool) {
        baseURL = url.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        apiToken = token
        isEnabled = enabled

        defaults.set(baseURL, forKey: "nightscout_url")
        defaults.set(apiToken, forKey: "nightscout_token")
        defaults.set(isEnabled, forKey: "nightscout_enabled")

        if isEnabled {
            startPeriodicSync()
        } else {
            stopPeriodicSync()
        }
    }

    private func loadConfig() {
        baseURL = defaults.string(forKey: "nightscout_url") ?? ""
        apiToken = defaults.string(forKey: "nightscout_token") ?? ""
        isEnabled = defaults.bool(forKey: "nightscout_enabled")

        if isEnabled && !baseURL.isEmpty {
            startPeriodicSync()
        }
    }

    // MARK: - Upload

    /// Queue a glucose reading for upload to Nightscout
    func queueUpload(timestamp: Date, valueMgdl: Float, trend: GlucoseTrend) {
        guard isEnabled, !baseURL.isEmpty else { return }

        let direction: String
        switch trend {
        case .risingQuickly: direction = "DoubleUp"
        case .rising: direction = "SingleUp"
        case .stable: direction = "Flat"
        case .falling: direction = "SingleDown"
        case .fallingQuickly: direction = "DoubleDown"
        case .notDetermined: direction = "NOT COMPUTABLE"
        }

        uploadQueue.append((timestamp: timestamp, valueMgdl: valueMgdl, direction: direction))

        // Upload immediately if queue is small, otherwise batch
        if uploadQueue.count >= 5 || uploadQueue.count == 1 {
            Task { await flushUploadQueue() }
        }
    }

    /// Upload all queued entries to Nightscout
    func flushUploadQueue() async {
        guard isEnabled, !baseURL.isEmpty, !uploadQueue.isEmpty else { return }

        isSyncing = true
        syncError = nil

        let entries = uploadQueue.map { entry -> [String: Any] in
            let dateMs = Int(entry.timestamp.timeIntervalSince1970 * 1000)
            return [
                "type": "sgv",
                "sgv": Int(entry.valueMgdl),
                "direction": entry.direction,
                "date": dateMs,
                "dateString": ISO8601DateFormatter().string(from: entry.timestamp),
                "device": "iGlucco"
            ]
        }

        guard let url = URL(string: "\(baseURL)/api/v1/entries") else {
            syncError = "Invalid Nightscout URL"
            isSyncing = false
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Authentication
        if !apiToken.isEmpty {
            if apiToken.contains("-") {
                // Token-based auth (e.g., "mytoken-abc123def456")
                request.setValue("Bearer \(apiToken)", forHTTPHeaderField: "Authorization")
            } else {
                // API secret (SHA1 hashed)
                request.setValue(apiToken.sha1(), forHTTPHeaderField: "api-secret")
            }
        }

        do {
            let body = try JSONSerialization.data(withJSONObject: entries)
            request.httpBody = body

            let (_, response) = try await session.data(for: request)

            if let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) {
                uploadQueue.removeAll()
                lastSyncTime = Date()
                isConnected = true
                syncError = nil
            } else {
                let httpResponse = response as? HTTPURLResponse
                syncError = "Upload failed: HTTP \(httpResponse?.statusCode ?? 0)"
                isConnected = false
            }
        } catch {
            syncError = "Upload failed: \(error.localizedDescription)"
            isConnected = false
        }

        isSyncing = false
    }

    // MARK: - Download

    /// Download recent glucose entries from Nightscout
    func downloadEntries(count: Int = 288) async -> [(timestamp: Date, valueMgdl: Float)] {
        guard isEnabled, !baseURL.isEmpty else { return [] }

        guard let url = URL(string: "\(baseURL)/api/v1/entries/sgv.json?count=\(count)") else {
            return []
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if !apiToken.isEmpty {
            if apiToken.contains("-") {
                request.setValue("Bearer \(apiToken)", forHTTPHeaderField: "Authorization")
            } else {
                request.setValue(apiToken.sha1(), forHTTPHeaderField: "api-secret")
            }
        }

        do {
            let (data, response) = try await session.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                return []
            }

            guard let entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return []
            }

            return entries.compactMap { entry in
                guard let sgv = entry["sgv"] as? Int,
                      let dateMs = entry["date"] as? Int else { return nil }

                let timestamp = Date(timeIntervalSince1970: TimeInterval(dateMs) / 1000.0)
                return (timestamp: timestamp, valueMgdl: Float(sgv))
            }
        } catch {
            syncError = "Download failed: \(error.localizedDescription)"
            return []
        }
    }

    // MARK: - Connection Test

    func testConnection() async -> Bool {
        guard !baseURL.isEmpty else { return false }

        guard let url = URL(string: "\(baseURL)/api/v1/status.json") else { return false }

        var request = URLRequest(url: url)
        if !apiToken.isEmpty {
            if apiToken.contains("-") {
                request.setValue("Bearer \(apiToken)", forHTTPHeaderField: "Authorization")
            } else {
                request.setValue(apiToken.sha1(), forHTTPHeaderField: "api-secret")
            }
        }

        do {
            let (_, response) = try await session.data(for: request)
            if let httpResponse = response as? HTTPURLResponse {
                isConnected = (200...299).contains(httpResponse.statusCode)
                return isConnected
            }
            return false
        } catch {
            isConnected = false
            return false
        }
    }

    // MARK: - Periodic Sync

    func startPeriodicSync() {
        syncTimer?.invalidate()
        syncTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.flushUploadQueue()
            }
        }
    }

    func stopPeriodicSync() {
        syncTimer?.invalidate()
        syncTimer = nil
    }
}

// MARK: - String SHA1 Extension

extension String {
    func sha1() -> String {
        let data = Data(self.utf8)
        var digest = [UInt8](repeating: 0, count: 20)

        data.withUnsafeBytes { buffer in
            _ = CC_SHA1(buffer.baseAddress, CC_LONG(data.count), &digest)
        }

        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// CommonCrypto bridge
import CommonCrypto
