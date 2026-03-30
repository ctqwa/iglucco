import SwiftUI
import SwiftData

@main
struct iGluccoApp: App {
    // MARK: - Services & ViewModels (all created once in init)

    @StateObject private var bleManager: BLEManager
    @StateObject private var alertManager: AlertManager
    @StateObject private var healthKitManager: HealthKitManager
    @StateObject private var nightscoutService: NightscoutService
    @StateObject private var repository: GlucoseRepository

    #if canImport(CoreNFC)
    @StateObject private var nfcManager: NFCManager
    #endif

    @StateObject private var dashboardViewModel: DashboardViewModel
    @StateObject private var statsViewModel: StatsViewModel
    @StateObject private var sensorViewModel: SensorViewModel
    @StateObject private var settingsViewModel: SettingsViewModel

    // MARK: - State

    @AppStorage("themeMode") private var themeModeRaw: String = ThemeMode.system.rawValue
    @State private var selectedTab: Tab = .dashboard
    @State private var hasWiredServices = false

    enum Tab: Hashable {
        case stats
        case dashboard
        case sensors
        case settings
    }

    // MARK: - Init (create everything once)

    init() {
        let ble = BLEManager()
        let alert = AlertManager()
        let health = HealthKitManager()
        let nightscout = NightscoutService()
        let repo = GlucoseRepository()

        _bleManager = StateObject(wrappedValue: ble)
        _alertManager = StateObject(wrappedValue: alert)
        _healthKitManager = StateObject(wrappedValue: health)
        _nightscoutService = StateObject(wrappedValue: nightscout)
        _repository = StateObject(wrappedValue: repo)

        #if canImport(CoreNFC)
        let nfc = NFCManager()
        _nfcManager = StateObject(wrappedValue: nfc)
        #endif

        _dashboardViewModel = StateObject(wrappedValue: DashboardViewModel(repository: repo, bleManager: ble))
        _statsViewModel = StateObject(wrappedValue: StatsViewModel(repository: repo))
        _settingsViewModel = StateObject(wrappedValue: SettingsViewModel(repository: repo))

        #if canImport(CoreNFC)
        _sensorViewModel = StateObject(wrappedValue: SensorViewModel(repository: repo, bleManager: ble, nfcManager: nfc))
        #else
        _sensorViewModel = StateObject(wrappedValue: SensorViewModel(repository: repo, bleManager: ble))
        #endif

        #if DEBUG
        // Run crypto self-test at startup (debug builds only)
        AiDexCryptoEngine.runSelfTest()
        #endif

        // One-time migration: purge corrupt readings from old u16 brief history parser
        repo.migrateCorruptBriefHistoryIfNeeded()

        // One-time migration: purge readings where rawValue was set to autoValue
        // (wrong fallback when no i2 data exists)
        repo.migrateCorruptRawFallbackIfNeeded()

        // One-time migration: purge readings without valid sensorGlucose data
        // (field added after initial data collection, old readings have sensorGlucose=0)
        repo.migrateSensorGlucoseFieldIfNeeded()

        // One-time migrations
        repo.migrateHistoryFormatV2IfNeeded()
        repo.migrateHistoryFormatV3IfNeeded()
        repo.migrateHistoryFormatV4IfNeeded()
        repo.migrateHistoryFormatV5IfNeeded()
        repo.migrateHistoryFormatV6IfNeeded()
        repo.migrateHistoryFormatV7IfNeeded()
        repo.migrateHistoryFormatV8IfNeeded()
        repo.migrateSiBionicsDisplayValueFormatIfNeeded()
        repo.migrateSiBionicsDisplayValueFormatV2IfNeeded()
        repo.migrateSiBionicsAlgorithmContextV2IfNeeded()
        repo.migrateSiBionicsAlgorithmContextV3IfNeeded()
        repo.migrateSiBionicsAlgorithmContextV4IfNeeded()
        repo.migrateSiBionicsAlgorithmContextV5IfNeeded()
        repo.migrateSiBionicsAlgorithmContextV6IfNeeded()
        repo.migrateSiBionicsAlgorithmContextV7IfNeeded()
        repo.migrateSiBionicsAdjustmentTreeV16IfNeeded()
        repo.migrateSiBionicsAlgorithmV17IfNeeded()
        repo.migrateSiBionicsCalibrationV18IfNeeded()
        repo.migrateSiBionicsCumulativeF3GapV19IfNeeded()
        repo.migrateSiBionicsDuplicateReadingsIfNeeded()

        let defaults = UserDefaults.standard
        var replayedSiBionicsSerials = Set<String>()

        if let serial = defaults.string(forKey: "sibionics_recalculate_all_history_serial"), !serial.isEmpty {
            defaults.removeObject(forKey: "sibionics_recalculate_all_history_serial")
            replayPersistedSiBionicsHistoryOnStartup(serial: serial, repository: repo)
            replayedSiBionicsSerials.insert(serial)
        }

        if let type = UserDefaults.standard.string(forKey: "last_sensor_type"),
           type == SensorType.sibionics.rawValue,
           let serial = UserDefaults.standard.string(forKey: "last_sensor_serial"),
           !serial.isEmpty,
           replayedSiBionicsSerials.contains(serial) == false {
            replayPersistedSiBionicsHistoryOnStartup(serial: serial, repository: repo)
        }
    }

    private func replayPersistedSiBionicsHistoryOnStartup(serial: String, repository repo: GlucoseRepository) {
        let defaults = UserDefaults.standard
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
        let readingCount = repo.getReadingCount(for: serial)
        let startIndex = max(lastKnownIndex - readingCount, 1)

        // Diagnostic: show date range of persisted readings
        let dateRange = repo.getReadingDateRange(for: serial)
        dlog("[iGluccoApp] SiBionics replay: serial=\(serial) lastKnownIndex=\(lastKnownIndex) readingCount=\(readingCount) startIndex=\(startIndex)")
        if let (earliest, latest) = dateRange {
            dlog("[iGluccoApp] SiBionics date range: \(earliest) → \(latest)")
        } else {
            dlog("[iGluccoApp] SiBionics date range: no readings found")
        }

        let updated = repo.replayAllSiBionicsDisplayHistory(
            for: serial,
            startIndex: startIndex,
            algorithmContext: algorithmContext
        )

        if updated > 0 {
            dlog("[iGluccoApp] Replayed persisted SiBionics history for \(serial) using algorithm context (startIndex=\(startIndex), updated=\(updated))")
        }
    }

    // MARK: - Body

    var body: some Scene {
        WindowGroup {
            contentView
                .modelContainer(GlucoseDatabase.shared)
                .environmentObject(bleManager)
                .environmentObject(alertManager)
                .environmentObject(healthKitManager)
                .environmentObject(nightscoutService)
                .environmentObject(repository)
                .onAppear {
                    if !hasWiredServices {
                        wireServices()
                        hasWiredServices = true
                    }
                }
                .preferredColorScheme(colorScheme)
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var contentView: some View {
        TabView(selection: $selectedTab) {
            StatsView(viewModel: statsViewModel)
                .tabItem {
                    Label("Stats", systemImage: "chart.bar.fill")
                }
                .tag(Tab.stats)

            DashboardView(viewModel: dashboardViewModel)
                .tabItem {
                    Label("Dashboard", systemImage: "heart.text.square.fill")
                }
                .tag(Tab.dashboard)

            SensorsView(viewModel: sensorViewModel)
                .tabItem {
                    Label("Sensors", systemImage: "sensor.fill")
                }
                .tag(Tab.sensors)

            SettingsView(viewModel: settingsViewModel)
                .tabItem {
                    Label("Settings", systemImage: "gearshape.fill")
                }
                .tag(Tab.settings)
        }
    }

    // MARK: - Service Wiring

    private func wireServices() {
        // Wire BLE glucose readings → alert evaluation + Nightscout upload + HealthKit write
        // NOTE: DashboardViewModel.bindBLEManager() already wires BLE → repository,
        // so we only wire the secondary services here.
        let repo = repository
        let alerts = alertManager
        let ns = nightscoutService
        let hk = healthKitManager

        bleManager.onGlucoseReading = { (value: Float, rawValue: Float, rawI1: Float, rawI2: Float, sensorGlucose: Float, rate: Float?, sensorSerial: String) in
            Task { @MainActor in
                // Store the reading
                repo.storeReading(
                    timestamp: Date(),
                    value: value,
                    rawValue: rawValue,
                    rate: rate,
                    sensorSerial: sensorSerial,
                    rawI1: rawI1,
                    rawI2: rawI2,
                    sensorGlucose: sensorGlucose
                )

                // Evaluate alerts
                alerts.evaluate(
                    glucoseValue: value,
                    rate: rate,
                    unit: repo.unit,
                    targetLow: repo.targetLow,
                    targetHigh: repo.targetHigh
                )

                // Upload to Nightscout
                let trend: GlucoseTrend = rate.map { r -> GlucoseTrend in
                    if r > 2 { return .risingQuickly }
                    else if r > 1 { return .rising }
                    else if r > -1 { return .stable }
                    else if r > -2 { return .falling }
                    else { return .fallingQuickly }
                } ?? .notDetermined
                ns.queueUpload(
                    timestamp: Date(),
                    valueMgdl: value,
                    trend: trend
                )

                // Write to HealthKit
                if hk.isAuthorized {
                    await hk.writeGlucose(valueMgdl: value, timestamp: Date())
                }
            }
        }

        // Wire BLE sensor info → repository
        bleManager.onSensorInfo = { (sensorInfo: SensorInfo) in
            Task { @MainActor in
                repo.addSensor(sensorInfo)
            }
        }

        // Wire BLE history readings → repository (batch store for backfill)
        bleManager.onHistoryReadings = { (readings: [(timestamp: Date, value: Float, rawValue: Float, rawI1: Float, rawI2: Float, sensorGlucose: Float, sensorSerial: String)]) in
            Task { @MainActor in
                let batch = readings.map { r in
                    (timestamp: r.timestamp, value: r.value, rawValue: r.rawValue, rate: nil as Float?, sensorSerial: r.sensorSerial, rawI1: r.rawI1, rawI2: r.rawI2, sensorGlucose: r.sensorGlucose)
                }
                repo.storeReadings(batch, reloadHistory: false)
                if batch.count >= 500 {
                    dlog("[iGluccoApp] Stored \(batch.count) history readings from sensor")
                }
            }
        }

        // Wire sensor lookup so AiDexSensorManager can find persisted start dates
        bleManager.lookupPersistedSensor = { (serial: String) -> SensorInfo? in
            // This closure is called synchronously from AiDexSensorManager on the main thread
            return repo.lookupSensor(serial: serial)
        }

        // Wire reading count lookup so AiDexSensorManager can detect stale incremental offsets
        bleManager.lookupPersistedReadingCount = { (serial: String) -> Int in
            return repo.getReadingCount(for: serial)
        }

        bleManager.lookupPersistedRecentDeltas = { (serial: String) -> [Float] in
            return repo.getRecentDisplayDeltas(for: serial)
        }

        // Wire sensor deactivation so forgetSensor() marks the sensor as expired in SwiftData
        bleManager.onSensorDeactivated = { (serial: String) in
            Task { @MainActor in
                repo.deactivateSensor(serial: serial)
            }
        }

        // Wire calibration records from sensor hardware → repository
        bleManager.onCalibrationRecords = { (records: [AiDexCalibrationRecord], serial: String) in
            Task { @MainActor in
                guard let sensorStartDate = repo.lookupSensor(serial: serial)?.startDate else {
                    dlog("[iGluccoApp] Cannot store calibration records: no sensor start date for \(serial)")
                    return
                }
                for record in records {
                    repo.storeSensorCalibration(
                        sensorSerial: serial,
                        calibrationIndex: record.index,
                        timeOffsetMinutes: Int(record.timeOffsetMinutes),
                        referenceGlucoseMgDl: Int(record.referenceGlucoseMgDl),
                        cf: record.calibrationFactor,
                        calibrationOffset: record.calibrationOffset,
                        sensorStartDate: sensorStartDate
                    )
                }
                dlog("[iGluccoApp] Stored \(records.count) calibration records from sensor \(serial)")
            }
        }

        // Wire signal loss detection
        setupSignalLossTimer()
    }

    private func setupSignalLossTimer() {
        let alerts = alertManager
        let repo = repository
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { @MainActor in
                guard let lastReading = repo.currentReading else { return }
                alerts.evaluateSignalLoss(lastReadingTime: lastReading.timestamp)
            }
        }
    }

    // MARK: - Theme

    private var colorScheme: ColorScheme? {
        guard let mode = ThemeMode(rawValue: themeModeRaw) else { return nil }
        switch mode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}
