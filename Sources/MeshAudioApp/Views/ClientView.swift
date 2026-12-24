import MeshCore
import MeshNet
import SwiftUI

struct ClientView: View {
    @ObservedObject var coordinator: MeshCoordinator

    @State private var showManualConnect: Bool = false
    @State private var showDiagnostics: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
                .padding(.horizontal, 18)
                .padding(.vertical, 12)

            Divider()

            ScrollView {
                VStack(spacing: 16) {
                    if let errorMessage = coordinator.errorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button {
                                coordinator.errorMessage = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.orange.opacity(0.12))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.orange.opacity(0.32), lineWidth: 1)
                        )
                    }

                    if case .disconnected = coordinator.clientState {
                        browsingSection
                    } else {
                        activeConnectionSection
                    }
                }
                .padding(18)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView(
                coordinator: coordinator,
                telemetryStore: coordinator.telemetryStore
            )
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 9, height: 9)
                Text("Колонка")
                    .font(.headline)
            }

            HStack(spacing: 5) {
                Text(coordinator.localIdentity.deviceClass.displayName)
                    .font(.caption.weight(.semibold))
                Text("·")
                    .foregroundColor(.secondary)
                Text(coordinator.localIdentity.name)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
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

            Spacer()

            Button {
                showDiagnostics = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.caption.weight(.semibold))
                    Text("Диагностика")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Открыть окно диагностики, сетевых метрик и логов")

            Button {
                coordinator.returnToModeSelector()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                    Text("Назад")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var statusDotColor: Color {
        switch coordinator.clientState {
        case .disconnected:
            return .secondary
        case .connecting, .reconnecting:
            return .orange
        case .connected:
            return .green
        }
    }

    // MARK: - Disconnected / Browsing State

    private var browsingSection: some View {
        VStack(spacing: 14) {
            // Browsing status card
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Поиск мастера по Wi-Fi и AirDrop/AWDL…")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                }

                if coordinator.discoveredMasters.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 28))
                            .foregroundColor(.secondary.opacity(0.6))
                        Text("Мастер пока не найден")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.secondary)
                        Text("Откройте MeshAudio на основном MacBook в режиме «Мастер» — он появится в этом списке автоматически.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
                } else {
                    VStack(spacing: 8) {
                        ForEach(coordinator.discoveredMasters) { master in
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.accentColor.opacity(0.14))
                                        .frame(width: 40, height: 40)
                                    Image(systemName: "laptopcomputer")
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundColor(.accentColor)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(master.name)
                                        .font(.subheadline.weight(.semibold))
                                    Text("Bonjour / AWDL · готов к подключению")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                Spacer()

                                Button("Подключиться") {
                                    coordinator.connectToMaster(master)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.regular)
                            }
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.primary.opacity(0.035))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                            )
                        }
                    }
                }
            }
            .padding(16)
            .background(cardBackground)
            .overlay(cardBorder)

            // Manual IP fallback
            VStack(alignment: .leading, spacing: 0) {
                DisclosureGroup("Подключиться по IP вручную", isExpanded: $showManualConnect) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Скопируйте IP:порт из верхней панели Мастера, если в сети заблокирован mDNS/Bonjour.")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        HStack(spacing: 8) {
                            TextField("IP-адрес или IP:порт", text: $coordinator.manualHost)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    if !isManualConnectDisabled {
                                        coordinator.connectManually()
                                    }
                                }

                            TextField("Порт", text: $coordinator.manualPortText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                                .onSubmit {
                                    if !isManualConnectDisabled {
                                        coordinator.connectManually()
                                    }
                                }

                            Button("Подключиться") {
                                coordinator.connectManually()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isManualConnectDisabled)
                        }
                    }
                    .padding(.top, 10)
                }
                .font(.subheadline.weight(.medium))
            }
            .padding(14)
            .background(cardBackground)
            .overlay(cardBorder)
        }
    }

    private var isManualConnectDisabled: Bool {
        !ManualEndpointParser.hasSubmittableInput(
            hostInput: coordinator.manualHost,
            portInput: coordinator.manualPortText
        )
    }

    // MARK: - Active Connection State

    private var activeConnectionSection: some View {
        VStack(spacing: 16) {
            if coordinator.activeClientCalibrationBypass {
                calibrationBypassBanner
            }
            if coordinator.clientVolumeRevertNotice {
                volumeRevertNoticeBanner
            }
            heroStatusCard
            ClientTelemetryStripView(telemetryStore: coordinator.telemetryStore)
            actionButtonsRow
        }
    }

    private var calibrationBypassBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "mic.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.accentColor)
            Text("Идёт акустическая калибровка задержек… Пожалуйста, не шумите 5–8 сек.")
                .font(.caption.weight(.medium))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            ProgressView()
                .controlSize(.small)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.accentColor.opacity(0.32), lineWidth: 1)
        )
    }

    private var volumeRevertNoticeBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.caption.weight(.semibold))
                .foregroundColor(.accentColor)
            Text("Системная громкость заблокирована Мастером")
                .font(.caption.weight(.medium))
                .foregroundColor(.primary)
            Spacer()
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.accentColor.opacity(0.30), lineWidth: 1)
        )
    }

    private var heroStatusCard: some View {
        VStack(spacing: 14) {
            switch coordinator.clientState {
            case .connecting(let target):
                ProgressView()
                    .controlSize(.large)
                Text("Подключение к \(target)…")
                    .font(.title3.weight(.semibold))
                Text("Установка канала передачи звука и синхронизации часов")
                    .font(.caption)
                    .foregroundColor(.secondary)

            case .reconnecting(let attempt, let reason):
                ZStack {
                    Circle()
                        .fill(Color.orange.opacity(0.15))
                        .frame(width: 64, height: 64)
                    ProgressView()
                        .controlSize(.regular)
                }
                Text("Переподключение (попытка \(attempt))…")
                    .font(.title3.weight(.semibold))
                    .foregroundColor(.orange)
                Text(reason)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

            case .connected(let master):
                let config = coordinator.activeClientConfig
                let isMutedHere = coordinator.clientLocalMuted
                let isMutedByMaster = coordinator.activeClientMasterMuted || (config?.muted ?? false)

                ZStack {
                    Circle()
                        .fill((isMutedHere || isMutedByMaster ? Color.orange : Color.green).opacity(0.15))
                        .frame(width: 68, height: 68)
                    Image(systemName: (isMutedHere || isMutedByMaster) ? "speaker.slash.fill" : "hifispeaker.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundColor((isMutedHere || isMutedByMaster) ? .orange : .green)
                }

                VStack(spacing: 5) {
                    Text(config?.role.displayName ?? "Ожидание конфигурации…")
                        .font(.system(size: 24, weight: .bold, design: .rounded))

                    Text("Мастер: \(master.name)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }

                HStack(spacing: 8) {
                    if let config {
                        if config.hpfEnabled {
                            statusPill(
                                "HPF \(Int(config.crossoverHz.rounded())) Гц включён",
                                icon: "waveform.path.ecg",
                                color: .blue
                            )
                        } else {
                            statusPill(
                                "Полный спектр",
                                icon: "waveform",
                                color: .accentColor
                            )
                        }
                    }

                    statusPill(
                        "Буфер \(coordinator.activeClientLatencyMs) мс",
                        icon: "clock",
                        color: .secondary
                    )

                    statusPill(
                        coordinator.activeClientCodec.shortName,
                        icon: "waveform.circle",
                        color: .secondary
                    )
                }

                if coordinator.clientVolumeLocked {
                    if coordinator.clientSyncedMuted {
                        statusPill("🔇 Заглушено Мастером", icon: "lock.fill", color: .orange)
                    } else {
                        let pct = Int(((coordinator.clientSyncedVolume ?? 0.5) * 100.0).rounded())
                        statusPill(
                            "🔒 Громкость синхронизирована с Мастером (\(pct)%)",
                            icon: "speaker.wave.2.fill",
                            color: .accentColor
                        )
                    }
                }

                if isMutedHere {
                    statusPill("Звук выключен локально на этом Mac", icon: "speaker.slash.fill", color: .orange)
                } else if isMutedByMaster {
                    statusPill("Звук приглушён Мастером", icon: "speaker.slash.fill", color: .orange)
                }

            case .disconnected:
                EmptyView()
            }
        }
        .padding(.vertical, 24)
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var actionButtonsRow: some View {
        HStack(spacing: 12) {
            Button {
                coordinator.setClientLocalMuted(!coordinator.clientLocalMuted)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: coordinator.clientLocalMuted ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    Text(coordinator.clientLocalMuted ? "Включить звук" : "Выключить звук здесь")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(coordinator.clientLocalMuted ? .green : .orange)
            .controlSize(.large)

            Button {
                coordinator.disconnectClient()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "xmark.circle")
                    Text("Отключиться")
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 6)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }

    // MARK: - Helpers

    private func statusPill(_ text: String, icon: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
            Text(text)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.14)))
        .foregroundColor(color)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
    }
}

// MARK: - Isolated Client Telemetry Strip

/// Isolated view observing ONLY `TelemetryStore` so `ClientView` remains completely idle
/// between discrete state/config changes while telemetry updates at 1 Hz.
private struct ClientTelemetryStripView: View {
    @ObservedObject var telemetryStore: TelemetryStore

    var body: some View {
        let t = telemetryStore.clientTelemetry
        let iface = telemetryStore.clientInterfaceLabel
        let ifaceColor: Color = {
            switch iface {
            case "AWDL": return .purple
            case "Wi-Fi": return .blue
            case "Ethernet": return .green
            case "Local": return .teal
            default: return .secondary
            }
        }()

        return HStack(spacing: 8) {
            telemetryCell(
                title: "Сеть",
                value: iface,
                color: ifaceColor
            )
            telemetryCell(
                title: "Часы",
                value: t.clockSynced ? "Синхр." : "Поиск…",
                color: t.clockSynced ? .green : .orange
            )
            telemetryCell(
                title: "RTT",
                value: t.clockSynced ? String(format: "%.1f мс", t.rttMs) : "—",
                color: t.clockSynced && t.rttMs > 25 ? .orange : .primary
            )
            telemetryCell(
                title: "Буфер",
                value: String(format: "%.0f мс", t.bufferFillMs),
                color: t.clockSynced && t.bufferFillMs < 35 ? .orange : .primary
            )
            telemetryCell(
                title: "Дрейф",
                value: t.clockSynced ? String(format: "%+.0f ppm", t.driftPpm) : "—",
                color: .primary
            )
            telemetryCell(
                title: "Обрывы",
                value: "\(t.underrunCount)",
                color: t.underrunCount > 0 ? .orange : .secondary
            )
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func telemetryCell(title: String, value: String, color: Color) -> some View {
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
}
