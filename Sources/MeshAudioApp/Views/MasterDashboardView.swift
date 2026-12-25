import AppKit
import MeshAudioIO
import MeshCore
import SwiftUI

struct MasterDashboardView: View {
    @ObservedObject var coordinator: MeshCoordinator

    @State private var copiedAddress: Bool = false
    @State private var copyFeedbackToken: UInt64 = 0
    @State private var showDSPDetails: Bool = false
    @State private var showClickPulse: Bool = false
    @State private var clickFeedbackToken: UInt64 = 0
    @State private var showDiagnostics: Bool = false
    @State private var isWindowVisible: Bool = true
    @State private var isNowPlayingHintDismissed: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
                .padding(.horizontal, 18)
                .padding(.vertical, 12)

            Divider()

            ScrollView {
                VStack(spacing: 14) {
                    if let errorMessage = coordinator.errorMessage {
                        bannerView(
                            text: errorMessage,
                            icon: "exclamationmark.triangle.fill",
                            color: .orange,
                            actionTitle: coordinator.canRetryMaster ? "Повторить" : nil,
                            onAction: coordinator.canRetryMaster ? { coordinator.retryMaster() } : nil,
                            dismissible: true
                        ) {
                            coordinator.errorMessage = nil
                        }
                    }

                    if let statusBanner = coordinator.statusBanner {
                        bannerView(
                            text: statusBanner,
                            icon: "info.circle.fill",
                            color: .accentColor,
                            actionTitle: nil,
                            onAction: nil,
                            dismissible: false,
                            onDismiss: nil
                        )
                    }

                    if let weakWiFiBanner = coordinator.autoWeakWiFiBanner {
                        bannerView(
                            text: weakWiFiBanner,
                            icon: "wifi.exclamationmark",
                            color: .orange,
                            actionTitle: nil,
                            onAction: nil,
                            dismissible: true
                        ) {
                            coordinator.dismissAutoWeakWiFiBanner()
                        }
                    }

                    if coordinator.nowPlayingSyncEnabled {
                        nowPlayingCard
                    }

                    SpatialStageView(
                        mode: .interactive,
                        snapshot: coordinator.stageLayoutSnapshot,
                        telemetryStore: coordinator.telemetryStore,
                        highlightedNodeId: coordinator.highlightedStageNodeId,
                        highlightToken: coordinator.stageHighlightToken,
                        isWindowVisible: isWindowVisible,
                        isAudioActive: coordinator.isMasterRunning && !coordinator.masterMuted && !coordinator.isCalibrating,
                        isCalibrating: coordinator.isCalibrating,
                        canTestClick: coordinator.isMasterRunning && !coordinator.isCalibrating,
                        audioLevelProvider: { coordinator.sampleCurrentAudioLevels() },
                        onDragNode: { peerId, point, isFinished in
                            coordinator.moveStageNode(peerId: peerId, to: point, isFinished: isFinished)
                        },
                        onPingNode: { peerId in
                            coordinator.pingSpeaker(peerId: peerId)
                        },
                        onResetPositions: {
                            coordinator.resetStagePositions()
                        },
                        onTestClick: {
                            coordinator.triggerTestClick()
                            triggerClickVisualFeedback()
                        }
                    )

                    quickControlsCard

                    if shouldShowCalibrationResultsCard {
                        calibrationResultsCard
                    }

                    layoutAndDSPCard
                    speakersSection
                }
                .padding(18)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .trackWindowVisibility($isWindowVisible)
        .onChange(of: coordinator.nowPlayingHint) { _ in
            isNowPlayingHintDismissed = false
        }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView(
                coordinator: coordinator,
                telemetryStore: coordinator.telemetryStore
            )
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(masterHeaderDotColor)
                    .frame(width: 9, height: 9)
                Text(masterHeaderTitle)
                    .font(.headline)
            }

            if let address = coordinator.primaryManualAddress {
                Button {
                    copyAddressToPasteboard(address)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: copiedAddress ? "checkmark" : "doc.on.doc")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(copiedAddress ? .green : .secondary)
                        Text(copiedAddress ? "Скопировано" : address)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(copiedAddress ? .green : .primary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        Capsule()
                            .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help("Нажмите, чтобы скопировать IP:порт для ручного подключения")
            }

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

    private var masterHeaderDotColor: Color {
        if coordinator.isMasterRunning {
            return .green
        }
        return coordinator.isMasterStarting ? .orange : .red
    }

    private var masterHeaderTitle: String {
        if coordinator.isMasterRunning {
            return "Мастер активен"
        }
        return coordinator.isMasterStarting ? "Запуск мастера…" : "Мастер не запущен"
    }

    // MARK: - Now Playing Strip

    @ViewBuilder
    private var nowPlayingCard: some View {
        let visibleHint: String? = isNowPlayingHintDismissed ? nil : coordinator.nowPlayingHint

        if coordinator.masterNowPlaying != nil || coordinator.isMasterRunning || visibleHint != nil {
            VStack(spacing: 6) {
                if let track = coordinator.masterNowPlaying {
                    MasterNowPlayingStripView(
                        track: track,
                        artworkData: coordinator.masterNowPlayingArtwork,
                        isWindowVisible: isWindowVisible,
                        isAudioActive: coordinator.isMasterRunning && !coordinator.masterMuted && track.isPlaying,
                        audioLevelProvider: { coordinator.sampleCurrentAudioLevels() }
                    )
                } else if coordinator.isMasterRunning {
                    HStack(spacing: 8) {
                        Image(systemName: "music.note")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                        Text("Сейчас играет: ожидание музыки (Spotify / Яндекс Музыка)…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button {
                            coordinator.setNowPlayingSyncEnabled(false)
                        } label: {
                            Image(systemName: "eye.slash")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Скрыть и отключить трансляцию текущего трека на колонки")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }

                if let hint = visibleHint {
                    nowPlayingHintBanner(hint)
                }
            }
        }
    }

    private func nowPlayingHintBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lightbulb.fill")
                .font(.caption.weight(.semibold))
                .foregroundColor(.orange)

            Text(text)
                .font(.caption)
                .foregroundColor(.primary.opacity(0.9))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Button {
                isNowPlayingHintDismissed = true
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.secondary)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .help("Скрыть подсказку")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.orange.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.orange.opacity(0.24), lineWidth: 1)
        )
    }

    // MARK: - Quick Controls Card

    private var quickControlsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Capture source selector
            HStack {
                Text("Источник звука")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Picker(
                    "Источник звука",
                    selection: Binding(
                        get: { coordinator.captureAllSystem },
                        set: { coordinator.setCaptureAllSystem($0) }
                    )
                ) {
                    Text("Весь звук").tag(true)
                    Text("Выбранные приложения").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 280)
            }

            // App checklist when capturing selected apps
            if !coordinator.captureAllSystem {
                appSelectorBox
            }

            Divider()

            // Broadcast-only, Codec & Latency Mode
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Toggle(
                        "Молчать на мастере",
                        isOn: Binding(
                            get: { coordinator.masterBroadcastOnly },
                            set: { coordinator.setMasterBroadcastOnly($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(coordinator.isCalibrating)
                    .help("Отключает локальное воспроизведение на Мастере и передаёт звук только на колонки")

                    Spacer(minLength: 4)

                    HStack(spacing: 8) {
                        Text("Кодек")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)

                        Picker(
                            "Кодек",
                            selection: Binding(
                                get: { coordinator.audioCodecMode },
                                set: { coordinator.setAudioCodecMode($0) }
                            )
                        ) {
                            Text("AAC 256 (Wi-Fi)").tag(AudioCodecMode.aac256)
                            Text("PCM (Lossless)").tag(AudioCodecMode.pcm16)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 240)
                        .help("AAC 256 снижает нагрузку на Wi-Fi в ~6 раз; PCM передаёт несжатый 48 кГц/16-бит поток")
                    }
                }

                HStack(spacing: 10) {
                    Text("Задержка")
                        .font(.caption.weight(.medium))
                        .foregroundColor(.secondary)

                    Spacer(minLength: 4)

                    Picker(
                        "Задержка",
                        selection: Binding(
                            get: { coordinator.latencyMode },
                            set: { coordinator.setLatencyMode($0) }
                        )
                    ) {
                        Text("Видео 100 мс").tag(LatencyMode.video)
                        Text("Музыка 350 мс").tag(LatencyMode.music)
                        Text("Слабый Wi-Fi 500 мс").tag(LatencyMode.weakWiFi)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 380)
                    .disabled(coordinator.isCalibrating)
                }

                HStack(spacing: 10) {
                    Toggle(
                        "Транслировать трек",
                        isOn: Binding(
                            get: { coordinator.nowPlayingSyncEnabled },
                            set: { coordinator.setNowPlayingSyncEnabled($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .help("Определять текущий трек (Spotify, Яндекс Музыка, Apple Music) и передавать обложку на колонки")

                    Spacer(minLength: 4)

                    Text("Spotify · Яндекс Музыка · Apple Music")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Divider()

            // Calibration Controls: Test Click + Auto-Calibration (Microphone)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Button {
                        coordinator.triggerTestClick()
                        triggerClickVisualFeedback()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: showClickPulse ? "checkmark.circle.fill" : "metronome.fill")
                                .foregroundColor(showClickPulse ? .green : .accentColor)
                            Text("Тестовый клик")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!coordinator.isMasterRunning || coordinator.isCalibrating)
                    .help("Отправляет синхронный 1000 Гц клик на все устройства для проверки и калибровки задержки")

                    if coordinator.isCalibrating {
                        Button {
                            coordinator.cancelAcousticCalibration()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "stop.circle.fill")
                                    .foregroundColor(.red)
                                Text("Отменить")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Прервать автокалибровку и вернуть воспроизведение музыки")
                    } else {
                        Button {
                            coordinator.runAcousticCalibration()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "mic.fill")
                                    .foregroundColor(coordinator.canRunAcousticCalibration ? .accentColor : .secondary)
                                Text("Автокалибровка (микрофон)")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!coordinator.canRunAcousticCalibration)
                        .help(
                            coordinator.canRunAcousticCalibration
                                ? "Автоматически измерит акустическую задержку всех колонок через микрофон этого Mac"
                                : "Для автокалибровки нужно минимум 2 активные колонки"
                        )
                    }

                    Spacer(minLength: 4)
                }

                if coordinator.isCalibrating {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(coordinator.calibrationProgressText.isEmpty ? "Калибровка…" : coordinator.calibrationProgressText)
                                .font(.caption)
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Spacer()
                            Text("\(Int((coordinator.calibrationProgressFraction * 100.0).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                        ProgressView(value: coordinator.calibrationProgressFraction, total: 1.0)
                            .progressViewStyle(.linear)
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.accentColor.opacity(0.08))
                    )
                }
            }

            Divider()

            // Volume Sync & Lock (F11/F12)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Toggle(
                        "Синхронизация и замок громкости (F11/F12)",
                        isOn: Binding(
                            get: { coordinator.volumeSyncLockEnabled },
                            set: { coordinator.setVolumeSyncLockEnabled($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    Spacer(minLength: 4)

                    if coordinator.volumeSyncLockEnabled {
                        HStack(spacing: 4) {
                            Image(systemName: coordinator.syncedSystemMuted ? "speaker.slash.fill" : "lock.fill")
                                .font(.caption2)
                            Text(
                                coordinator.syncedSystemMuted
                                    ? "Тихо"
                                    : "\(Int((coordinator.syncedSystemVolume * 100.0).rounded()))%"
                            )
                            .font(.caption.monospacedDigit().weight(.medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill((coordinator.syncedSystemMuted ? Color.orange : Color.accentColor).opacity(0.14))
                        )
                        .foregroundColor(coordinator.syncedSystemMuted ? .orange : .accentColor)
                        .fixedSize()
                    }
                }

                Text(volumeSyncSubtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if coordinator.volumeSyncLockEnabled && coordinator.masterBroadcastOnly {
                    HStack(spacing: 10) {
                        Button {
                            coordinator.setSyncedSystemMuted(!coordinator.syncedSystemMuted)
                        } label: {
                            Image(systemName: coordinator.syncedSystemMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(coordinator.syncedSystemMuted ? .red : .primary)
                                .frame(width: 26, height: 22)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help(coordinator.syncedSystemMuted ? "Включить системный звук на колонках" : "Заглушить системный звук на колонках")

                        Text("Громкость колонок")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)

                        Slider(
                            value: Binding(
                                get: { Double(coordinator.syncedSystemVolume) },
                                set: { coordinator.setSyncedSystemVolume(Float($0)) }
                            ),
                            in: 0.0...1.0,
                            step: 0.02
                        )

                        Text("\(Int((coordinator.syncedSystemVolume * 100.0).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(coordinator.syncedSystemMuted ? .secondary : .primary)
                            .frame(width: 42, alignment: .trailing)
                    }
                    .padding(.top, 2)
                }
            }

            Divider()

            // Master Mute & Master Volume Slider
            HStack(spacing: 10) {
                Button {
                    coordinator.setMasterMuted(!coordinator.masterMuted)
                } label: {
                    Image(systemName: coordinator.masterMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(coordinator.masterMuted ? .red : .primary)
                        .frame(width: 28, height: 24)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(coordinator.masterMuted ? "Включить общий звук" : "Выключить общий звук на всех MacBook")

                Text("Общая громкость")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.secondary)

                Slider(
                    value: Binding(
                        get: { coordinator.masterGainDb },
                        set: { coordinator.setMasterGainDb($0) }
                    ),
                    in: AudioConstants.minGainDb...AudioConstants.maxGainDb,
                    step: 0.5
                )

                Text(formatDb(coordinator.masterGainDb))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(coordinator.masterMuted ? .secondary : .primary)
                    .frame(width: 56, alignment: .trailing)

                Button("0") {
                    coordinator.setMasterGainDb(0.0)
                }
                .buttonStyle(.borderless)
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .disabled(abs(coordinator.masterGainDb) < 0.05)
                .help("Сбросить общую громкость на 0.0 дБ")
            }
        }
        .padding(14)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var appSelectorBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Приложения (\(coordinator.selectedAppPIDs.count) выбрано)")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    coordinator.refreshAudioApps()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                        Text("Обновить")
                    }
                    .font(.caption)
                }
                .buttonStyle(.borderless)
            }

            if coordinator.availableAudioApps.isEmpty {
                Text("Нет активных аудиоприложений. Запустите плеер или браузер и нажмите «Обновить».")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(coordinator.availableAudioApps) { app in
                            let isSelected = coordinator.selectedAppPIDs.contains(app.id)
                            Button {
                                coordinator.toggleSelectedApp(app.id)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                        .foregroundColor(isSelected ? .accentColor : .secondary)
                                    Circle()
                                        .fill(app.isPlayingAudio ? Color.green : Color.secondary.opacity(0.25))
                                        .frame(width: 7, height: 7)
                                    Text(app.name)
                                        .font(.caption)
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    if app.isPlayingAudio {
                                        Text("Играет")
                                            .font(.caption2)
                                            .foregroundColor(.green)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 126)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private var volumeSyncSubtitle: String {
        if !coordinator.volumeSyncLockEnabled {
            return "Каждый Mac регулирует системную громкость независимо"
        }
        if coordinator.masterBroadcastOnly {
            return "Клавиши этого Mac свободны для работы"
        }
        return "Клавиши F11/F12 на этом Mac управляют громкостью всех колонок; на Air кнопки заблокированы"
    }

    private var shouldShowCalibrationResultsCard: Bool {
        coordinator.calibrationNoiseReport != nil
            || !coordinator.calibrationResults.isEmpty
            || coordinator.calibrationError != nil
            || coordinator.calibrationWarning != nil
    }

    // MARK: - Calibration Results Card

    private var calibrationResultsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)

                Text("Акустическая калибровка")
                    .font(.subheadline.weight(.semibold))

                Spacer(minLength: 4)

                if let report = coordinator.calibrationNoiseReport {
                    let badgeColor = noiseBadgeColor(for: report)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(badgeColor)
                            .frame(width: 6, height: 6)
                        Text("\(report.environmentLabel) • \(Int(report.rmsDbFS.rounded())) дБ")
                            .font(.caption2.monospacedDigit().weight(.medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(badgeColor.opacity(0.14)))
                    .foregroundColor(badgeColor)
                }
            }

            if let error = coordinator.calibrationError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.12))
                )
            }

            if let warning = coordinator.calibrationWarning {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundColor(.orange)
                    Text(warning)
                        .font(.caption)
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
            }

            if !coordinator.calibrationResults.isEmpty {
                VStack(spacing: 6) {
                    ForEach(coordinator.calibrationResults) { result in
                        calibrationResultRow(result)
                    }
                }
            }

            if !coordinator.isCalibrating {
                HStack(spacing: 8) {
                    if coordinator.preCalibrationDelays != nil && !coordinator.calibrationAppliedDelays.isEmpty {
                        Button {
                            coordinator.revertCalibrationDelays()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.uturn.backward")
                                Text("Откатить задержки")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Spacer()

                    Button("Скрыть") {
                        coordinator.dismissCalibrationResults()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
            }
        }
        .padding(14)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private func calibrationResultRow(_ result: SpeakerCalibrationResult) -> some View {
        HStack(spacing: 8) {
            Image(systemName: result.status == .ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundColor(result.status == .ok ? .green : .orange)

            Text(result.peerName)
                .font(.caption.weight(.medium))
                .lineLimit(1)

            Spacer(minLength: 4)

            switch result.status {
            case .ok:
                if let delay = coordinator.calibrationAppliedDelays[result.peerId] {
                    Text(abs(delay) < 0.05 ? "0.0 мс (база)" : String(format: "+%.1f мс", delay))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundColor(abs(delay) < 0.05 ? .secondary : .accentColor)
                        .fixedSize()
                }

                Text(String(format: "SNR %.0f дБ", result.confidenceSnrDb))
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                    .fixedSize()

                Text("\(result.acceptedTrials)/\(result.totalTrials)")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                    .frame(width: 24, alignment: .trailing)

            case .tooNoisy:
                Text("Слишком шумно")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.14)))
                    .fixedSize()

                Text("\(result.acceptedTrials)/\(result.totalTrials)")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                    .frame(width: 24, alignment: .trailing)

            case .skipped:
                Text("Отключена")
                    .font(.caption2.weight(.medium))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                    .fixedSize()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
    }

    private func noiseBadgeColor(for report: NoiseFloorReport) -> Color {
        if report.rmsDbFS < -48.0 {
            return .green
        } else if report.rmsDbFS < -34.0 {
            return .orange
        } else {
            return .red
        }
    }

    // MARK: - Layout & DSP Card

    private var layoutAndDSPCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    coordinator.setLayoutPreset(.auto)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "wand.and.stars")
                            .font(.caption.weight(.semibold))
                        Text("Авто")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(
                                coordinator.layoutPreset == .auto
                                    ? Color.accentColor
                                    : Color.primary.opacity(0.08)
                            )
                    )
                    .foregroundColor(coordinator.layoutPreset == .auto ? .white : .primary)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 2) {
                    Text(coordinator.autoLayoutSummary)
                        .font(.caption)
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()
            }

            DisclosureGroup("Ручная настройка пресетов и кроссовера", isExpanded: $showDSPDetails) {
                VStack(alignment: .leading, spacing: 12) {
                    // Preset selector buttons
                    HStack(spacing: 6) {
                        presetButton(.auto, title: "Авто")
                        presetButton(.system21, title: "2.1")
                        presetButton(.stereoWithBass, title: "Стерео + бас")
                        presetButton(.allFull, title: "Все Full")
                        presetButton(.manual, title: "Ручная")
                    }

                    // Crossover frequency slider (80–220 Hz)
                    HStack(spacing: 10) {
                        Text("Кроссовер (Linkwitz-Riley 24 дБ/окт)")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        Slider(
                            value: Binding(
                                get: { coordinator.crossoverHz },
                                set: { coordinator.setCrossoverHz($0) }
                            ),
                            in: AudioConstants.minCrossoverHz...AudioConstants.maxCrossoverHz,
                            step: 5.0
                        )

                        Text("\(Int(coordinator.crossoverHz.rounded())) Гц")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .frame(width: 54, alignment: .trailing)

                        Button("140") {
                            coordinator.setCrossoverHz(AudioConstants.defaultCrossoverHz)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                        .disabled(abs(coordinator.crossoverHz - AudioConstants.defaultCrossoverHz) < 0.5)
                        .help("Сбросить кроссовер на 140 Гц")
                    }
                }
                .padding(.top, 8)
            }
            .font(.caption.weight(.medium))
            .foregroundColor(.secondary)
        }
        .padding(14)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private func presetButton(_ preset: LayoutPreset, title: String) -> some View {
        let isSelected = coordinator.layoutPreset == preset
        return Button {
            coordinator.setLayoutPreset(preset)
        } label: {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.06))
                )
                .foregroundColor(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Speakers Section

    private var speakersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Колонки в системе")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("Всего: \(1 + coordinator.connectedPeers.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }

            // Master Speaker Card first
            SpeakerRowCard(
                peer: coordinator.localIdentity,
                config: coordinator.speakerConfigs[coordinator.localIdentity.id]
                    ?? SpeakerConfig(crossoverHz: coordinator.crossoverHz),
                crossoverHz: coordinator.crossoverHz,
                isLocalMaster: true,
                isBroadcastOnlyMaster: coordinator.masterBroadcastOnly,
                isHighlighted: coordinator.highlightedStageNodeId == coordinator.localIdentity.id,
                canPing: coordinator.isMasterRunning && !coordinator.isCalibrating,
                telemetryStore: nil,
                onPing: {
                    coordinator.pingSpeaker(peerId: coordinator.localIdentity.id)
                },
                onUpdate: { transform in
                    coordinator.updateSpeakerConfig(for: coordinator.localIdentity.id, transform: transform)
                }
            )

            if coordinator.connectedPeers.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "wifi")
                        .font(.title3)
                        .foregroundColor(.accentColor)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Ожидание подключения колонок")
                            .font(.subheadline.weight(.medium))
                        Text("Откройте MeshAudio в режиме «Колонка» на MacBook Air — они появятся здесь автоматически.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                }
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.accentColor.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.accentColor.opacity(0.18), lineWidth: 1)
                )
            } else {
                ForEach(coordinator.connectedPeers) { peer in
                    SpeakerRowCard(
                        peer: peer,
                        config: coordinator.speakerConfigs[peer.id]
                            ?? SpeakerConfig(crossoverHz: coordinator.crossoverHz),
                        crossoverHz: coordinator.crossoverHz,
                        isLocalMaster: false,
                        isBroadcastOnlyMaster: false,
                        isHighlighted: coordinator.highlightedStageNodeId == peer.id,
                        canPing: coordinator.isMasterRunning && !coordinator.isCalibrating,
                        telemetryStore: coordinator.telemetryStore,
                        onPing: {
                            coordinator.pingSpeaker(peerId: peer.id)
                        },
                        onUpdate: { transform in
                            coordinator.updateSpeakerConfig(for: peer.id, transform: transform)
                        }
                    )
                }
            }
        }
    }

    // MARK: - Helpers

    private func bannerView(
        text: String,
        icon: String,
        color: Color,
        actionTitle: String?,
        onAction: (() -> Void)?,
        dismissible: Bool,
        onDismiss: (() -> Void)?
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(color)
            Text(text)
                .font(.caption)
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if let actionTitle, let onAction {
                Button(actionTitle, action: onAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            if dismissible, let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(color.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(color.opacity(0.3), lineWidth: 1)
        )
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
    }

    private func copyAddressToPasteboard(_ address: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(address, forType: .string)
        copyFeedbackToken &+= 1
        let token = copyFeedbackToken
        copiedAddress = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if copyFeedbackToken == token {
                copiedAddress = false
            }
        }
    }

    private func triggerClickVisualFeedback() {
        clickFeedbackToken &+= 1
        let token = clickFeedbackToken
        showClickPulse = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            if clickFeedbackToken == token {
                showClickPulse = false
            }
        }
    }

    private func formatDb(_ value: Double) -> String {
        if abs(value) < 0.05 {
            return "0.0 дБ"
        }
        return String(format: "%+.1f дБ", value)
    }
}

// MARK: - MasterNowPlayingStripView

/// Compact translucent Now Playing bar tinted with the active track's album-art accent palette.
///
/// Decodes `NSImage(data:)` only when `artworkData` changes so scrolling or unrelated state
/// updates never re-decode JPEG artwork bytes.
private struct MasterNowPlayingStripView: View {
    let track: NowPlayingInfo
    let artworkData: Data?
    let isWindowVisible: Bool
    let isAudioActive: Bool
    let audioLevelProvider: () -> AudioLevelSnapshot

    @State private var decodedArtwork: NSImage? = nil
    @State private var lastDecodedArtworkData: Data? = nil
    @State private var hasDecodedOnce: Bool = false

    private var primaryColor: Color {
        Color.fromRGB(track.accentPrimaryRGB, fallback: .accentColor)
    }

    private var secondaryColor: Color {
        Color.fromRGB(track.accentSecondaryRGB, fallback: MeshVisualTheme.subAccent)
    }

    private var subtitleText: String {
        let parts = [track.artist, track.album]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            artworkTile

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                if !subtitleText.isEmpty {
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            HStack(spacing: 8) {
                if !track.sourceApp.isEmpty {
                    Text(track.sourceApp)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(primaryColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(primaryColor.opacity(0.14))
                        )
                        .overlay(
                            Capsule()
                                .stroke(primaryColor.opacity(0.28), lineWidth: 0.75)
                        )
                        .fixedSize()
                }

                MiniEqualizerBars(
                    isAnimating: isWindowVisible && isAudioActive,
                    accentColor: primaryColor,
                    audioLevelProvider: audioLevelProvider
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                primaryColor.opacity(0.16),
                                secondaryColor.opacity(0.08),
                                Color.clear
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(primaryColor.opacity(0.26), lineWidth: 1)
        )
        .onAppear {
            updateDecodedArtwork(from: artworkData)
        }
        .onChange(of: artworkData) { newData in
            updateDecodedArtwork(from: newData)
        }
    }

    @ViewBuilder
    private var artworkTile: some View {
        if let decodedArtwork {
            Image(nsImage: decodedArtwork)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 0.75)
                )
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                primaryColor.opacity(0.85),
                                secondaryColor.opacity(0.75)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "music.note")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white)
            }
            .frame(width: 44, height: 44)
        }
    }

    private func updateDecodedArtwork(from data: Data?) {
        if hasDecodedOnce && lastDecodedArtworkData == data {
            return
        }
        hasDecodedOnce = true
        lastDecodedArtworkData = data
        guard let data, !data.isEmpty else {
            decodedArtwork = nil
            return
        }
        decodedArtwork = NSImage(data: data)
    }
}

// MARK: - SpeakerRowCard

private struct SpeakerRowCard: View {
    let peer: PeerIdentity
    let config: SpeakerConfig
    let crossoverHz: Double
    let isLocalMaster: Bool
    let isBroadcastOnlyMaster: Bool
    let isHighlighted: Bool
    let canPing: Bool
    /// Non-observed reference passed down strictly to leaf telemetry badges so
    /// `SpeakerRowCard` and its sliders never re-layout on 1 Hz telemetry ticks.
    let telemetryStore: TelemetryStore?
    let onPing: () -> Void
    let onUpdate: ((inout SpeakerConfig) -> Void) -> Void

    private var shortDeviceBadge: String {
        switch peer.deviceClass {
        case .macBookPro:
            return "Pro"
        case .macBookAir:
            return "Air"
        case .other:
            return "Mac"
        }
    }

    private var isEffectivelySilent: Bool {
        isBroadcastOnlyMaster || config.muted
    }

    private var roleAccentColor: Color {
        config.role.accentColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top Row: Identity, Role Accent Pill, Badges, Isolated Telemetry Health, Locate & Mute Buttons
            HStack(spacing: 8) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(isEffectivelySilent ? .secondary : roleAccentColor)

                Text(peer.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)

                pillBadge(
                    shortDeviceBadge,
                    bg: peer.deviceClass == .macBookPro ? Color.purple.opacity(0.16) : Color.blue.opacity(0.14),
                    fg: peer.deviceClass == .macBookPro ? .purple : .blue
                )

                if !isBroadcastOnlyMaster {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(roleAccentColor)
                            .frame(width: 6, height: 6)
                        Text(config.role.shortName)
                            .font(.caption2.weight(.semibold))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(roleAccentColor.opacity(0.15)))
                    .foregroundColor(roleAccentColor)
                    .fixedSize()
                }

                if isLocalMaster {
                    pillBadge("Этот Mac", bg: Color.accentColor.opacity(0.14), fg: .accentColor)
                }

                if isBroadcastOnlyMaster {
                    pillBadge("Молчит", bg: Color.orange.opacity(0.16), fg: .orange)
                } else if let telemetryStore {
                    PeerLocalMutedBadgeView(peerId: peer.id, telemetryStore: telemetryStore)
                }

                Spacer(minLength: 4)

                if let telemetryStore {
                    PeerTelemetryBadgeView(peerId: peer.id, telemetryStore: telemetryStore)
                }

                Button {
                    onPing()
                } label: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(isHighlighted ? roleAccentColor : .primary)
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canPing)
                .help("Подать мягкий звуковой сигнал и подсветить этот MacBook")

                Button {
                    onUpdate { $0.muted.toggle() }
                } label: {
                    Image(systemName: (config.muted || isBroadcastOnlyMaster) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor((config.muted || isBroadcastOnlyMaster) ? .red : .primary)
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBroadcastOnlyMaster)
                .help(config.muted ? "Включить эту колонку" : "Заглушить эту колонку")
            }

            // Middle Row: Role Picker & HPF Toggle
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("Роль")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Picker(
                        "Роль",
                        selection: Binding(
                            get: { config.role },
                            set: { newRole in
                                onUpdate { $0.role = newRole }
                            }
                        )
                    ) {
                        ForEach(SpeakerRole.allCases, id: \.self) { role in
                            Text(role.displayName).tag(role)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 175)
                }

                Spacer()

                Toggle(
                    "HPF \(Int(crossoverHz.rounded())) Гц",
                    isOn: Binding(
                        get: { config.hpfEnabled },
                        set: { enabled in
                            onUpdate { $0.hpfEnabled = enabled }
                        }
                    )
                )
                .toggleStyle(.checkbox)
                .font(.caption)
                .help("Срезает низкие частоты ниже кроссовера (Linkwitz-Riley 4-го порядка), защищая динамики Air от перегрузки")
            }
            .disabled(isBroadcastOnlyMaster)

            // Bottom Sliders: Gain & Delay Offset
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Text("Громкость")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(width: 68, alignment: .leading)

                    Slider(
                        value: Binding(
                            get: { config.gainDb },
                            set: { newGain in
                                onUpdate { $0.gainDb = newGain }
                            }
                        ),
                        in: AudioConstants.minGainDb...AudioConstants.maxGainDb,
                        step: 0.5
                    )

                    Text(formatDb(config.gainDb))
                        .font(.caption.monospacedDigit())
                        .frame(width: 56, alignment: .trailing)

                    Button("0") {
                        onUpdate { $0.gainDb = 0.0 }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                    .frame(width: 20)
                    .disabled(abs(config.gainDb) < 0.05)
                    .help("Сбросить громкость на 0.0 дБ")
                }

                HStack(spacing: 8) {
                    Text("Задержка")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(width: 68, alignment: .leading)

                    Slider(
                        value: Binding(
                            get: { config.delayOffsetMs },
                            set: { newDelay in
                                onUpdate { $0.delayOffsetMs = newDelay }
                            }
                        ),
                        in: AudioConstants.minDelayOffsetMs...AudioConstants.maxDelayOffsetMs,
                        step: 0.5
                    )

                    Text(formatMs(config.delayOffsetMs))
                        .font(.caption.monospacedDigit())
                        .frame(width: 56, alignment: .trailing)

                    Button("0") {
                        onUpdate { $0.delayOffsetMs = 0.0 }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                    .frame(width: 20)
                    .disabled(abs(config.delayOffsetMs) < 0.05)
                    .help("Сбросить задержку на 0.0 мс")
                }
            }
            .disabled(isBroadcastOnlyMaster)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    isHighlighted
                        ? roleAccentColor.opacity(0.85)
                        : (isLocalMaster ? roleAccentColor.opacity(0.32) : Color.primary.opacity(0.08)),
                    lineWidth: isHighlighted ? 1.8 : 1
                )
        )
        .shadow(color: isHighlighted ? roleAccentColor.opacity(0.22) : .clear, radius: 8, x: 0, y: 2)
        .opacity(isBroadcastOnlyMaster ? 0.72 : 1.0)
        .animation(.easeOut(duration: 0.18), value: isHighlighted)
    }

    private func pillBadge(_ text: String, bg: Color, fg: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(bg))
            .foregroundColor(fg)
            .fixedSize()
    }

    private func formatDb(_ value: Double) -> String {
        if abs(value) < 0.05 {
            return "0.0 дБ"
        }
        return String(format: "%+.1f дБ", value)
    }

    private func formatMs(_ value: Double) -> String {
        if abs(value) < 0.05 {
            return "0.0 мс"
        }
        return String(format: "%+.1f мс", value)
    }
}

// MARK: - Isolated Peer Telemetry Subviews

/// Tiny leaf view observing `TelemetryStore` solely for the peer's local-muted pill.
private struct PeerLocalMutedBadgeView: View {
    let peerId: UUID
    @ObservedObject var telemetryStore: TelemetryStore

    var body: some View {
        if telemetryStore.peerTelemetry[peerId]?.localMuted == true {
            Text("Выкл. на колонке")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.orange.opacity(0.16)))
                .foregroundColor(.orange)
                .fixedSize()
        }
    }
}

/// Isolated leaf view observing ONLY `TelemetryStore` for a single peer's live network &
/// buffer telemetry so `MasterDashboardView` and `SpeakerRowCard` never re-render at 1 Hz.
private struct PeerTelemetryBadgeView: View {
    let peerId: UUID
    @ObservedObject var telemetryStore: TelemetryStore

    var body: some View {
        let telemetry = telemetryStore.peerTelemetry[peerId]
        let diag = telemetryStore.peerNetworkDiagnostics[peerId]
        let drops = diag?.droppedChunks ?? 0

        HStack(spacing: 5) {
            if let iface = diag?.interfaceLabel, !iface.isEmpty, iface != "Other" {
                let ifaceColor: Color = {
                    switch iface {
                    case "AWDL": return .purple
                    case "Wi-Fi": return .blue
                    case "Ethernet": return .green
                    case "Local": return .teal
                    default: return .secondary
                    }
                }()
                Text(iface)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(ifaceColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(ifaceColor.opacity(0.14)))
                    .fixedSize()
            }

            if let telemetry {
                let color: Color = {
                    if !telemetry.clockSynced || telemetry.bufferFillMs < 30 || telemetry.rttMs > 40 {
                        return .red
                    }
                    if telemetry.underrunCount > 0 || telemetry.rttMs > 15 || telemetry.bufferFillMs < 60 {
                        return .orange
                    }
                    return .green
                }()

                HStack(spacing: 5) {
                    Circle()
                        .fill(color)
                        .frame(width: 6, height: 6)
                    Text(
                        telemetry.clockSynced
                            ? String(format: "%.0f мс · буф %.0f мс", telemetry.rttMs, telemetry.bufferFillMs)
                            : String(format: "синхр… · буф %.0f мс", telemetry.bufferFillMs)
                    )
                    .font(.caption2.monospacedDigit())
                    if telemetry.underrunCount > 0 {
                        Text("· ↓\(telemetry.underrunCount)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(color.opacity(0.14)))
                .foregroundColor(color)
                .fixedSize()
                .help("RTT сети, заполнение аудиобуфера и число обрывов")
            }

            if drops > 0 {
                let dropColor: Color = drops >= 5 ? .red : .orange
                Text("drops \(drops)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundColor(dropColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(dropColor.opacity(0.16)))
                    .fixedSize()
                    .help("Аудиопакеты, сброшенные на сервере из-за переполнения очереди медленного Wi-Fi")
            }
        }
    }
}
