import AppKit
import MeshCore
import SwiftUI

struct DiagnosticsView: View {
    @ObservedObject var coordinator: MeshCoordinator
    @ObservedObject var telemetryStore: TelemetryStore
    @Environment(\.dismiss) private var dismiss

    @State private var copiedReport: Bool = false
    @State private var copyFeedbackToken: UInt64 = 0

    private static let hardwareLabel: String = {
        let model = DeviceClass.currentModelIdentifier()
        if let product = DeviceClass.currentProductName(), !product.isEmpty {
            return "\(product) (\(model))"
        }
        return model
    }()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

            Divider()

            VStack(spacing: 12) {
                healthStripCard

                if coordinator.mode == .master {
                    streamStripCard
                    peerDiagnosticsCard
                } else if coordinator.mode == .client {
                    clientLinkCard
                }

                logTailCard
            }
            .padding(16)

            Divider()

            footerBar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .frame(minWidth: 540, idealWidth: 640, minHeight: 520, idealHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            telemetryStore.isDiagnosticsSheetOpen = true
            telemetryStore.refreshDiagnosticsNow()
        }
        .onDisappear {
            telemetryStore.isDiagnosticsSheetOpen = false
        }
        .task {
            // Keep CPU, RAM, thermal state, and live log tail refreshing at 1 Hz even
            // when neither Master nor Client session telemetry timer is active (e.g.
            // idle mode selector, Client browsing screen, or failed Master startup).
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { break }
                if !coordinator.isTelemetryTimerActive {
                    telemetryStore.refreshDiagnosticsNow()
                }
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg")
                .font(.headline)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 1) {
                Text("Диагностика и логи")
                    .font(.headline)
                Text(Self.hardwareLabel)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Text(coordinator.conciseStatusText)
                .font(.caption.weight(.medium))
                .foregroundColor(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    Capsule()
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
        }
    }

    // MARK: - Health Strip

    private var healthStripCard: some View {
        let health = telemetryStore.processHealth
        let thermalColor = thermalPillColor(for: health.thermalState)

        return HStack(spacing: 10) {
            metricCell(
                title: "CPU",
                value: String(format: "%.1f%%", health.cpuUsagePercent),
                color: health.cpuUsagePercent > 20.0 ? .orange : .primary
            )
            metricDivider
            metricCell(
                title: "RAM",
                value: String(format: "%.0f МБ", health.memoryResidentMB),
                color: .primary
            )
            metricDivider
            metricCell(
                title: "Потоки",
                value: "\(health.threadCount)",
                color: .primary
            )
            metricDivider
            VStack(spacing: 3) {
                Text("Нагрев")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text(health.thermalState)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(thermalColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(thermalColor.opacity(0.16)))
                    .fixedSize()
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    // MARK: - Master Stream Strip

    private var streamStripCard: some View {
        HStack(spacing: 10) {
            metricCell(
                title: "Кодек",
                value: coordinator.audioCodecMode.shortName,
                color: .accentColor
            )
            metricDivider
            metricCell(
                title: "TX Битрейт",
                value: String(format: "%.0f кбит/с", telemetryStore.streamBitrateKbps),
                color: .primary
            )
            metricDivider
            metricCell(
                title: "Пакеты",
                value: String(format: "%.1f пак/с", telemetryStore.streamPacketRateHz),
                color: .primary
            )
            metricDivider
            metricCell(
                title: "Задержка",
                value: "\(coordinator.latencyMode.targetLatencyMs) мс",
                color: coordinator.latencyMode == .weakWiFi ? .orange : .primary
            )
            metricDivider
            metricCell(
                title: "Колонки",
                value: "\(coordinator.connectedPeers.count)",
                color: coordinator.connectedPeers.isEmpty ? .secondary : .green
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    // MARK: - Peer Diagnostics List (Master)

    private var peerDiagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Сетевые метрики колонок")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Text("Обновление 1 Гц")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            if coordinator.connectedPeers.isEmpty {
                Text("Нет подключённых колонок.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(coordinator.connectedPeers) { peer in
                            peerDiagnosticRow(for: peer)
                        }
                    }
                }
                .frame(maxHeight: 136)
            }
        }
        .padding(10)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private func peerDiagnosticRow(for peer: PeerIdentity) -> some View {
        let tel = telemetryStore.peerTelemetry[peer.id]
        let diag = telemetryStore.peerNetworkDiagnostics[peer.id]
        let iface = diag?.interfaceLabel ?? "Other"
        let endpoint = diag.flatMap { $0.remoteEndpoint.isEmpty ? nil : $0.remoteEndpoint } ?? "—"
        let drops = diag?.droppedChunks ?? 0
        let inFlight = diag?.inFlightChunks ?? 0
        let underruns = tel?.underrunCount ?? 0
        let sentMB = Double(diag?.bytesSent ?? 0) / (1024.0 * 1024.0)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(peer.name)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)

                interfacePill(iface)

                Text(endpoint)
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(String(format: "%.2f МБ", sentMB))
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 10) {
                miniStat("RTT", tel?.clockSynced == true ? String(format: "%.1f мс", tel?.rttMs ?? 0) : "—")
                miniStat("Jitter", tel?.clockSynced == true ? String(format: "%.1f мс", tel?.jitterMs ?? 0) : "—")
                miniStat("Буф", String(format: "%.0f мс", tel?.bufferFillMs ?? 0))
                miniStat("Дрейф", tel?.clockSynced == true ? String(format: "%+.0f ppm", tel?.driftPpm ?? 0) : "—")
                miniStat("InFlight", "\(inFlight)")
                miniStat(
                    "Drops",
                    "\(drops)",
                    color: drops > 0 ? (drops >= 5 ? .red : .orange) : .secondary
                )
                miniStat(
                    "Обрывы",
                    "\(underruns)",
                    color: underruns > 0 ? (underruns >= 5 ? .red : .orange) : .secondary
                )
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
    }

    // MARK: - Client Link Info

    private var clientLinkCard: some View {
        let tel = telemetryStore.clientTelemetry
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Канал связи с Мастером")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                interfacePill(telemetryStore.clientInterfaceLabel)
                Text(coordinator.activeClientCodec.shortName)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                Text("Цель \(coordinator.activeClientLatencyMs) мс")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                Spacer()
            }

            HStack(spacing: 10) {
                metricCell(
                    title: "Часы",
                    value: tel.clockSynced ? "Синхр." : "Поиск…",
                    color: tel.clockSynced ? .green : .orange
                )
                metricDivider
                metricCell(
                    title: "RTT",
                    value: tel.clockSynced ? String(format: "%.1f мс", tel.rttMs) : "—",
                    color: tel.clockSynced && tel.rttMs > 30 ? .orange : .primary
                )
                metricDivider
                metricCell(
                    title: "Jitter",
                    value: tel.clockSynced ? String(format: "%.1f мс", tel.jitterMs) : "—",
                    color: tel.clockSynced && tel.jitterMs > 15 ? .orange : .primary
                )
                metricDivider
                metricCell(
                    title: "Буфер",
                    value: String(format: "%.0f мс", tel.bufferFillMs),
                    color: tel.clockSynced && tel.bufferFillMs < 35 ? .orange : .primary
                )
                metricDivider
                metricCell(
                    title: "Дрейф",
                    value: tel.clockSynced ? String(format: "%+.0f ppm", tel.driftPpm) : "—",
                    color: .primary
                )
                metricDivider
                metricCell(
                    title: "Обрывы",
                    value: "\(tel.underrunCount)",
                    color: tel.underrunCount > 0 ? .orange : .secondary
                )
            }
        }
        .padding(10)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    // MARK: - Live Log Tail

    private var logTailCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Лог событий (последние \(telemetryStore.recentLogs.count) из 200)")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Text(MeshLogger.shared.logFileURL.lastPathComponent)
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if telemetryStore.recentLogs.isEmpty {
                            Text("Записей пока нет.")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                                .padding(6)
                        } else {
                            ForEach(telemetryStore.recentLogs) { entry in
                                Text(entry.formattedLine)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(logColor(for: entry.level))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                                    .id(entry.id)
                            }
                        }
                    }
                    .padding(8)
                }
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
                .onChange(of: telemetryStore.recentLogs.last?.id) { lastId in
                    if let lastId {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxHeight: .infinity)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    // MARK: - Footer Actions

    private var footerBar: some View {
        HStack(spacing: 8) {
            Button {
                copyDiagnosticReport()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: copiedReport ? "checkmark" : "doc.on.doc")
                        .foregroundColor(copiedReport ? .green : .accentColor)
                    Text(copiedReport ? "Скопировано!" : "Скопировать отчёт")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                revealLogInFinder()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder")
                    Text("Открыть лог в Finder")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Очистить") {
                MeshLogger.shared.clear()
                telemetryStore.refreshDiagnosticsNow()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer()

            Button("Закрыть") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .keyboardShortcut(.cancelAction)
        }
    }

    // MARK: - Helpers

    private func copyDiagnosticReport() {
        let report = coordinator.buildDiagnosticReport()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(report, forType: .string)

        copyFeedbackToken &+= 1
        let token = copyFeedbackToken
        copiedReport = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if copyFeedbackToken == token {
                copiedReport = false
            }
        }
    }

    private func revealLogInFinder() {
        let logURL = MeshLogger.shared.logFileURL
        var initializedFile = false
        if !FileManager.default.fileExists(atPath: logURL.path) {
            MeshLogger.shared.info(category: .ui, "Initialized MeshAudio log file from Diagnostics")
            initializedFile = true
        }
        MeshLogger.shared.flushFileWrites()
        if initializedFile {
            telemetryStore.refreshDiagnosticsNow()
        }

        if FileManager.default.fileExists(atPath: logURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([logURL])
        } else {
            let dirURL = logURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dirURL)
        }
    }

    private func metricCell(title: String, value: String, color: Color) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundColor(color)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private func miniStat(_ label: String, _ value: String, color: Color = .primary) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(value)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundColor(color)
        }
        .fixedSize()
    }

    private func interfacePill(_ label: String) -> some View {
        let color: Color = {
            switch label {
            case "AWDL": return .purple
            case "Wi-Fi": return .blue
            case "Ethernet": return .green
            case "Local": return .teal
            default: return .secondary
            }
        }()
        return Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .fixedSize()
    }

    private func thermalPillColor(for thermalState: String) -> Color {
        switch thermalState {
        case "Норма":
            return .green
        case "Тёплый":
            return .yellow
        case "Горячий":
            return .orange
        case "Критический":
            return .red
        default:
            return .secondary
        }
    }

    private func logColor(for level: LogLevel) -> Color {
        switch level {
        case .debug:
            return .secondary
        case .info:
            return .primary
        case .warning:
            return .orange
        case .error:
            return .red
        }
    }

    private var metricDivider: some View {
        Divider()
            .frame(height: 24)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
    }
}
