// iGlucco - iOS/Mac CGM Monitor
// Views/Sensors/SensorsView.swift
// Sensor management: list, scan, connect, NFC activation

import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Sensor management screen showing active/past sensors, BLE scanning, and NFC activation.
struct SensorsView: View {
    @ObservedObject var viewModel: SensorViewModel
    @ObservedObject private var diagnosticLog = DiagnosticLog.shared
    @State private var showDiagnosticLog = false
    @State private var showForgetConfirmation = false
    @State private var showUnbondConfirmation = false
    @State private var showResetConfirmation = false

    var body: some View {
        NavigationStack {
            List {
                // Active sensors section
                if !activeSensors.isEmpty {
                    Section("Active Sensors") {
                        ForEach(activeSensors) { sensor in
                            sensorRow(sensor)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        viewModel.removeSensor(sensor)
                                    } label: {
                                        Label("Remove", systemImage: "trash")
                                    }
                                }
                        }

                        // Chart mode toggles — per-sensor, shown under the active sensor card
                        chartModeRow(
                            title: "Auto (Calibrated)",
                            isOn: Binding(
                                get: { viewModel.chartShowAuto },
                                set: { viewModel.setChartShowAuto($0) }
                            ),
                            mode: .auto
                        )

                        chartModeRow(
                            title: "Raw",
                            isOn: Binding(
                                get: { viewModel.chartShowRaw },
                                set: { viewModel.setChartShowRaw($0) }
                            ),
                            mode: .raw
                        )

                        chartModeRow(
                            title: "Sensor (Pre-Cal)",
                            isOn: Binding(
                                get: { viewModel.chartShowDelta },
                                set: { viewModel.setChartShowDelta($0) }
                            ),
                            mode: .sensor
                        )

                        if viewModel.activeSensor?.type == .sibionics {
                            Button {
                                viewModel.reloadAlgorithm()
                            } label: {
                                HStack {
                                    Label("Reload Algorithm", systemImage: "arrow.triangle.2.circlepath")
                                    if viewModel.isReloadingAlgorithm {
                                        Spacer()
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                }
                            }
                            .disabled(viewModel.isReloadingAlgorithm)

                            if let msg = viewModel.algorithmReloadMessage {
                                Text(msg)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                // Inactive sensors
                if !inactiveSensors.isEmpty {
                    Section("Past Sensors") {
                        ForEach(inactiveSensors) { sensor in
                            sensorRow(sensor)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        viewModel.removeSensor(sensor)
                                    } label: {
                                        Label("Remove", systemImage: "trash")
                                    }
                                }
                        }
                    }
                }

                // Calibration section — shown when connected to a sensor
                if viewModel.isConnected {
                    Section("Calibration") {
                        // Input field + send button
                        HStack {
                            TextField("Blood glucose (\(viewModel.unit.label))", text: $viewModel.calibrationInputText)
                                .textFieldStyle(.roundedBorder)
                                #if os(macOS)
                                .frame(maxWidth: 200)
                                #endif

                            Button {
                                viewModel.sendCalibration()
                            } label: {
                                Label("Send", systemImage: "arrow.up.circle.fill")
                            }
                            .disabled(viewModel.calibrationSending || viewModel.calibrationInputText.isEmpty)
                        }

                        if let status = viewModel.calibrationStatusMessage {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(status.contains("Failed") ? .red : .green)
                        }

                        // Stored calibration records
                        if !viewModel.calibrationRecords.isEmpty {
                            ForEach(viewModel.calibrationRecords, id: \.timestamp) { cal in
                                calibrationRow(cal)
                            }
                        } else {
                            Text("No calibration records")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                // Connection section
                Section("Connection") {
                    connectionStatusRow

                    // Show Bluetooth state
                    HStack {
                        Text("Bluetooth")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(viewModel.bluetoothState)
                            .font(.subheadline)
                            .foregroundStyle(viewModel.bluetoothState == "Bluetooth Ready" ? .green : .orange)
                    }

                    Button {
                        viewModel.startScanning()
                    } label: {
                        Label("Scan for Sensors", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .disabled(viewModel.isScanning)

                    #if canImport(CoreNFC)
                    if viewModel.isNFCAvailable {
                        Button {
                            viewModel.startNFCScan()
                        } label: {
                            Label("Scan Libre Sensor (NFC)", systemImage: "sensor.tag.radiowaves.forward")
                        }
                    }
                    #endif

                    if viewModel.isConnected {
                        Button(role: .destructive) {
                            viewModel.disconnect()
                        } label: {
                            Label("Disconnect", systemImage: "xmark.circle")
                        }
                    }

                    if viewModel.isConnected || viewModel.hasSavedSensor {
                        Button(role: .destructive) {
                            showForgetConfirmation = true
                        } label: {
                            Label("Forget Sensor", systemImage: "trash.circle")
                        }
                    }

                    // Unbond: sends vendor DELETE_BOND + removes OS SMP bond + forgets
                    if viewModel.isConnected && viewModel.connectionState == .connected {
                        Button(role: .destructive) {
                            showUnbondConfirmation = true
                        } label: {
                            Label("Unbond Sensor", systemImage: "link.badge.plus")
                        }

                        Button(role: .destructive) {
                            showResetConfirmation = true
                        } label: {
                            Label("Reset Sensor", systemImage: "arrow.counterclockwise.circle")
                        }
                    }

                    #if os(macOS)
                    Button {
                        viewModel.openBluetoothSettings()
                    } label: {
                        Label("Open Bluetooth Settings", systemImage: "gear")
                    }
                    #endif
                }

                // Broadcast scanning section
                Section("Broadcast Scanning") {
                    // Broadcast status
                    HStack {
                        Text("Broadcast Scan")
                            .foregroundStyle(.secondary)
                        Spacer()
                        HStack(spacing: 6) {
                            Circle()
                                .fill(viewModel.isBroadcastScanning ? Color.green : Color.gray)
                                .frame(width: 8, height: 8)
                            Text(viewModel.isBroadcastScanning ? "Active" : "Inactive")
                                .font(.subheadline)
                        }
                    }

                    // Last broadcast glucose
                    if let glucose = viewModel.lastBroadcastGlucose {
                        HStack {
                            Text("Last Broadcast")
                                .foregroundStyle(.secondary)
                            Spacer()
                            HStack(spacing: 4) {
                                Text("\(Int(glucose))")
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(glucoseColor(glucose))
                                Text("mg/dL")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let timeAgo = viewModel.broadcastTimeAgo {
                                    Text("(\(timeAgo))")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }

                    // Toggle button
                    Button {
                        if viewModel.isBroadcastScanning {
                            viewModel.stopBroadcastScanning()
                        } else {
                            viewModel.startBroadcastScanning()
                        }
                    } label: {
                        Label(
                            viewModel.isBroadcastScanning ? "Stop Broadcast Scan" : "Start Broadcast Scan",
                            systemImage: viewModel.isBroadcastScanning ? "stop.circle" : "play.circle"
                        )
                    }
                }

                // Diagnostic Log section
                Section {
                    DisclosureGroup("Diagnostic Log (\(diagnosticLog.entries.count))", isExpanded: $showDiagnosticLog) {
                        if diagnosticLog.entries.isEmpty {
                            Text("No log entries yet. Connect to a sensor to see diagnostic output.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .padding(.vertical, 4)
                        } else {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(diagnosticLog.entries.enumerated()), id: \.offset) { _, entry in
                                        Text(entry)
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.primary)
                                            .textSelection(.enabled)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .frame(maxHeight: 300)

                            HStack {
                                Button("Copy All") {
                                    #if os(macOS)
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(diagnosticLog.fullText, forType: .string)
                                    #endif
                                }
                                .font(.caption)

                                Spacer()

                                Button("Clear") {
                                    diagnosticLog.clear()
                                }
                                .font(.caption)
                                .foregroundStyle(.red)
                            }
                            .padding(.top, 4)
                        }
                    }
                }

                // Info section
                if viewModel.sensors.isEmpty {
                    Section {
                        VStack(spacing: 12) {
                            Image(systemName: "sensor.tag.radiowaves.forward")
                                .font(.system(size: 40))
                                .foregroundStyle(.secondary)
                            Text("No Sensors")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            Text("Tap 'Scan for Sensors' to discover nearby CGM sensors via Bluetooth, or use NFC to activate a FreeStyle Libre sensor.")
                                .font(.subheadline)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    }
                }
            }
            .navigationTitle("Sensors")
            .sheet(isPresented: $viewModel.showingScanSheet) {
                scanSheet
            }
            .alert("Error", isPresented: $viewModel.showingError) {
                Button("OK") { viewModel.dismissError() }
            } message: {
                Text(viewModel.errorMessage ?? "An unknown error occurred.")
            }
            .alert("Pairing Error", isPresented: $viewModel.showingPairingError) {
                #if os(macOS)
                Button("Open Bluetooth Settings") {
                    viewModel.openBluetoothSettings()
                    viewModel.dismissPairingError()
                }
                #endif
                Button("Dismiss", role: .cancel) {
                    viewModel.dismissPairingError()
                }
            } message: {
                Text(pairingErrorDescription)
            }
            .alert("Forget Sensor", isPresented: $showForgetConfirmation) {
                Button("Forget", role: .destructive) {
                    viewModel.forgetSensor()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This will disconnect and remove the saved sensor. iGlucco will stop auto-reconnecting.\n\nTo fully reset the connection, also go to System Settings > Bluetooth and click \"Forget This Device\" next to the AiDex sensor.")
            }
            .alert("Unbond Sensor", isPresented: $showUnbondConfirmation) {
                Button("Unbond", role: .destructive) {
                    viewModel.unbondSensor()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This will send a DELETE_BOND command to the sensor, remove the Bluetooth pairing, and forget the sensor.\n\nThe sensor will be available for pairing with any device afterwards. Use this to transfer the sensor to another phone or to fix pairing issues.")
            }
            .alert("Reset Sensor", isPresented: $showResetConfirmation) {
                Button("Reset", role: .destructive) {
                    viewModel.resetSensor()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("WARNING: This will reset the sensor hardware. The sensor will restart its warmup period and stored data may be lost.\n\nOnly use this if the sensor is malfunctioning and you want to force a full restart.")
            }
            .onAppear {
                viewModel.startPolling()
            }
            .onDisappear {
                viewModel.stopPolling()
            }
        }
    }

    // MARK: - Subviews

    private func sensorRow(_ sensor: SensorInfo) -> some View {
        HStack(spacing: 12) {
            Image(systemName: sensor.type.sfSymbol)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(sensor.type.displayName)
                        .font(.subheadline.weight(.medium))

                    if sensor.serial == viewModel.currentSensorSerial {
                        Text("MAIN")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.accentColor)
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                }

                Text(sensor.serial.suffix(8))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if sensor.status.isUsable {
                    if sensor.startDateVerified {
                        Text("Day \(sensor.daysDisplay) - \(sensor.daysRemaining)d remaining")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Day ?/\(sensor.type.maxLifetimeDays) - start date unknown")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if sensor.status == .warmingUp {
                    let elapsed = Int(Date().timeIntervalSince(sensor.startDate) / 60)
                    Text("Warming up (\(elapsed) min elapsed)")
                        .font(.caption)
                        .foregroundStyle(.blue)
                }
            }

            Spacer()

            SensorStatusBadge(status: sensor.status)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if sensor.serial != viewModel.currentSensorSerial && sensor.isActive {
                viewModel.setMainSensor(sensor)
            }
        }
    }

    private var connectionStatusRow: some View {
        HStack {
            Text("Status")
                .foregroundStyle(.secondary)
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(connectionColor)
                    .frame(width: 8, height: 8)
                Text(connectionLabel)
                    .font(.subheadline)
            }
        }
    }

    // MARK: - Scan Sheet

    private var scanSheet: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Button("Cancel") {
                    viewModel.stopScanning()
                    viewModel.showingScanSheet = false
                }

                Spacer()

                Text("Scan for Sensors")
                    .font(.headline)

                Spacer()

                Button {
                    viewModel.startScanning()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(viewModel.isScanning)
            }
            .padding()

            Divider()

            // Content
            ScrollView {
                VStack(spacing: 16) {
                    if viewModel.isScanning {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Scanning for sensors...")
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 20)
                    }

                    if !viewModel.discoveredDevices.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Discovered Devices")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal)

                            ForEach(viewModel.discoveredDevices) { device in
                                Button {
                                    viewModel.connectToDevice(device)
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: device.sensorType?.sfSymbol ?? "questionmark.circle")
                                            .foregroundStyle(.tint)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(device.name)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                            if let type = device.sensorType {
                                                Text(type.displayName)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }

                                        Spacer()

                                        Text("\(device.rssi) dBm")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)

                                        signalStrengthIcon(rssi: device.rssi)
                                    }
                                    .padding(.horizontal)
                                    .padding(.vertical, 8)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else if !viewModel.isScanning {
                        VStack(spacing: 8) {
                            Text("No devices found")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text("Make sure your sensor is active and within range.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.top, 30)
                    }

                    Spacer(minLength: 20)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(minWidth: 400, minHeight: 300)
    }

    // MARK: - Helpers

    private var pairingErrorDescription: String {
        let base = viewModel.pairingErrorMessage ?? "A pairing error occurred."
        #if os(macOS)
        return base + "\n\nTo fix this:\n1. On the other device (phone/tablet), go to Bluetooth settings and forget/unpair the sensor.\n2. On this Mac, open Bluetooth Settings and remove the sensor if it appears.\n3. Then try connecting again."
        #else
        return base + "\n\nTo fix this:\n1. On the other device (phone/tablet), go to Bluetooth settings and forget/unpair the sensor.\n2. On this device, go to Settings > Bluetooth and forget the sensor if it appears.\n3. Then try connecting again."
        #endif
    }

    private var activeSensors: [SensorInfo] {
        viewModel.sensors.filter { $0.isActive }
    }

    private var inactiveSensors: [SensorInfo] {
        viewModel.sensors.filter { !$0.isActive }
    }

    private var connectionColor: Color {
        switch viewModel.connectionState {
        case .connected: return .green
        case .connecting, .scanning: return .blue
        case .disconnected:
            // If broadcast scanning is receiving data, show cyan instead of gray
            if viewModel.isBroadcastScanning && viewModel.lastBroadcastGlucose != nil {
                return .cyan
            }
            return .gray
        case .error: return .red
        }
    }

    private var connectionLabel: String {
        switch viewModel.connectionState {
        case .connected: return "Connected"
        case .connecting: return "Connecting..."
        case .scanning: return "Scanning..."
        case .disconnected:
            if viewModel.isBroadcastScanning && viewModel.lastBroadcastGlucose != nil {
                return "Receiving Broadcasts"
            }
            if viewModel.isBroadcastScanning {
                return "Broadcast Scanning..."
            }
            return "Disconnected"
        case .error(let msg): return "Error: \(msg)"
        }
    }

    private func glucoseColor(_ value: Float) -> Color {
        if value < 70 { return .red }
        if value > 180 { return .orange }
        return .green
    }

    private func signalStrengthIcon(rssi: Int) -> some View {
        let bars: Int
        switch rssi {
        case (-50)...: bars = 4
        case (-65)...: bars = 3
        case (-80)...: bars = 2
        default: bars = 1
        }

        return HStack(spacing: 1) {
            ForEach(1...4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    #if os(iOS)
                    .fill(i <= bars ? Color.accentColor : Color(.systemGray4))
                    #else
                    .fill(i <= bars ? Color.accentColor : Color.gray.opacity(0.3))
                    #endif
                    .frame(width: 3, height: CGFloat(i) * 4)
            }
        }
    }

    private func calibrationRow(_ cal: PersistedCalibration) -> some View {
        let displayValue = viewModel.unit.convert(cal.referenceValue)
        let displayText = viewModel.unit.format(displayValue) + " " + viewModel.unit.label

        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(displayText)
                    .font(.subheadline.weight(.medium))

                if cal.isFromSensor {
                    Text("#\(cal.calibrationIndex)")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.blue.opacity(0.2))
                        .foregroundStyle(.blue)
                        .clipShape(Capsule())
                }

                Spacer()

                Text(cal.timestamp, style: .relative)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if cal.isFromSensor {
                HStack(spacing: 12) {
                    Text("CF: \(cal.cf, specifier: "%.2f")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Offset: \(cal.calibrationOffset, specifier: "%.2f")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if cal.timeOffsetMinutes > 0 {
                        Text("@\(cal.timeOffsetMinutes)min")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private func chartModeRow(title: String, isOn: Binding<Bool>, mode: DashboardPrimaryDisplayMode) -> some View {
        HStack(spacing: 12) {
            Toggle(isOn: isOn) {
                Text(title)
            }
            .toggleStyle(.checkbox)

            Spacer(minLength: 8)

            if isOn.wrappedValue {
                Button {
                    viewModel.setPrimaryDisplayMode(mode)
                } label: {
                    Text(viewModel.primaryDisplayMode == mode ? "MAIN" : "Set Main")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(viewModel.primaryDisplayMode == mode ? Color.accentColor : Color.secondary.opacity(0.14))
                        .foregroundStyle(viewModel.primaryDisplayMode == mode ? Color.white : Color.secondary)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
