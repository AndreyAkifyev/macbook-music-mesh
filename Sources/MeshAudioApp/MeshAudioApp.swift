import AppKit
import Darwin
import MeshCore
import SwiftUI

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var teardownHandler: (@MainActor () -> Void)?

    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?
    private var hasTornDown: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        installSignalHandlers()
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            if let mainWindow = NSApp.windows.first(where: { $0.title == "MeshAudio" && $0.canBecomeKey }) {
                mainWindow.makeKeyAndOrderFront(nil)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep streaming/receiving in the MenuBarExtra when the user closes the main window.
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        performTeardownIfNeeded()
    }

    private func performTeardownIfNeeded() {
        guard !hasTornDown else { return }
        hasTornDown = true
        Self.teardownHandler?()
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { [weak self] in
            self?.handleTerminationSignal()
        }
        termSource.resume()
        sigtermSource = termSource

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler { [weak self] in
            self?.handleTerminationSignal()
        }
        intSource.resume()
        sigintSource = intSource
    }

    private func handleTerminationSignal() {
        performTeardownIfNeeded()
        NSApp.terminate(nil)
    }
}

// MARK: - MeshAudioApp

@main
struct MeshAudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var coordinator: MeshCoordinator

    init() {
        let sharedCoordinator = MeshCoordinator()
        _coordinator = StateObject(wrappedValue: sharedCoordinator)
        AppDelegate.teardownHandler = { [weak sharedCoordinator] in
            sharedCoordinator?.stopAll()
        }
    }

    var body: some Scene {
        Window("MeshAudio", id: "main") {
            RootContentView(coordinator: coordinator)
                .frame(minWidth: 540, idealWidth: 620, minHeight: 560, idealHeight: 680)
        }
        .defaultSize(width: 620, height: 680)

        MenuBarExtra {
            MenuBarContentView(coordinator: coordinator)
        } label: {
            Image(systemName: coordinator.isSessionActive ? "hifispeaker.2.fill" : "hifispeaker.2")
        }
    }
}

// MARK: - RootContentView

private struct RootContentView: View {
    @ObservedObject var coordinator: MeshCoordinator

    var body: some View {
        Group {
            switch coordinator.mode {
            case .selecting:
                ModeSelectorView(coordinator: coordinator)
            case .master:
                MasterDashboardView(coordinator: coordinator)
            case .client:
                ClientView(coordinator: coordinator)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - MenuBarContentView

private struct MenuBarContentView: View {
    @ObservedObject var coordinator: MeshCoordinator
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text("MeshAudio · \(coordinator.conciseStatusText)")

        Divider()

        if coordinator.mode == .master {
            Button(coordinator.masterMuted ? "Включить общий звук" : "Выключить общий звук") {
                coordinator.setMasterMuted(!coordinator.masterMuted)
            }
            .disabled(!coordinator.isMasterRunning)

            Button(coordinator.masterBroadcastOnly ? "Включить звук на мастере" : "Молчать на мастере") {
                coordinator.setMasterBroadcastOnly(!coordinator.masterBroadcastOnly)
            }
            .disabled(!coordinator.isMasterRunning || coordinator.isCalibrating)

            Menu("Задержка: \(coordinator.latencyMode.displayName)") {
                ForEach(LatencyMode.allCases, id: \.self) { latency in
                    Button {
                        coordinator.setLatencyMode(latency)
                    } label: {
                        if coordinator.latencyMode == latency {
                            Label(latency.displayName, systemImage: "checkmark")
                        } else {
                            Text(latency.displayName)
                        }
                    }
                }
            }
            .disabled(!coordinator.isMasterRunning || coordinator.isCalibrating)

            Menu("Кодек: \(coordinator.audioCodecMode.shortName)") {
                ForEach(AudioCodecMode.allCases, id: \.self) { codec in
                    Button {
                        coordinator.setAudioCodecMode(codec)
                    } label: {
                        if coordinator.audioCodecMode == codec {
                            Label(codec.displayName, systemImage: "checkmark")
                        } else {
                            Text(codec.displayName)
                        }
                    }
                }
            }
            .disabled(!coordinator.isMasterRunning)

            Toggle(
                "Замок громкости (F11/F12)",
                isOn: Binding(
                    get: { coordinator.volumeSyncLockEnabled },
                    set: { coordinator.setVolumeSyncLockEnabled($0) }
                )
            )
            .disabled(!coordinator.isMasterRunning)

            Button("Тестовый клик") {
                coordinator.triggerTestClick()
            }
            .disabled(!coordinator.isMasterRunning || coordinator.isCalibrating)

            if coordinator.isCalibrating {
                Button("Остановить калибровку") {
                    coordinator.cancelAcousticCalibration()
                }
            } else {
                Button("Автокалибровка (микрофон)") {
                    coordinator.runAcousticCalibration()
                }
                .disabled(!coordinator.canRunAcousticCalibration)
            }

            Divider()
        } else if coordinator.mode == .client {
            Button(coordinator.clientLocalMuted ? "Включить звук здесь" : "Выключить звук здесь") {
                coordinator.setClientLocalMuted(!coordinator.clientLocalMuted)
            }

            Divider()
        }

        Button("Показать окно") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "main")
            DispatchQueue.main.async {
                if let mainWindow = NSApp.windows.first(where: { $0.title == "MeshAudio" && $0.canBecomeKey }) {
                    if mainWindow.isMiniaturized {
                        mainWindow.deminiaturize(nil)
                    }
                    mainWindow.makeKeyAndOrderFront(nil)
                }
            }
        }

        if coordinator.mode != .selecting {
            Button("Остановить сессию") {
                coordinator.returnToModeSelector()
            }
        }

        Divider()

        Button("Выйти из MeshAudio") {
            coordinator.stopAll()
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
