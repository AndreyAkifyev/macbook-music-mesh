import AppKit
import MeshCore
import SwiftUI

// MARK: - WindowVisibilityObserver

/// Lightweight `NSViewRepresentable` that tracks whether the hosting `NSWindow` is
/// actually visible on screen (not closed, not miniaturized, and not fully occluded).
///
/// Used to pause 18 fps `Canvas` / `TimelineView` animations immediately when the user
/// hides, minimizes, switches Spaces away from, or occludes the MeshAudio window,
/// keeping background CPU near 0%.
struct WindowVisibilityObserver: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> WindowObserverNSView {
        let view = WindowObserverNSView()
        view.onVisibilityChange = { visible in
            if isVisible != visible {
                isVisible = visible
            }
        }
        return view
    }

    func updateNSView(_ nsView: WindowObserverNSView, context: Context) {
        nsView.onVisibilityChange = { visible in
            if isVisible != visible {
                isVisible = visible
            }
        }
        nsView.syncVisibilityIfAttached()
    }

    static func dismantleNSView(_ nsView: WindowObserverNSView, coordinator: ()) {
        nsView.onVisibilityChange = nil
        nsView.detachObservers()
    }
}

/// Backing `NSView` that subscribes to `NSWindow` occlusion, miniaturize, and close notifications
/// and tears them down cleanly on window detachment or deallocation.
final class WindowObserverNSView: NSView {
    var onVisibilityChange: ((Bool) -> Void)?

    private weak var observedWindow: NSWindow?
    private var observerTokens: [NSObjectProtocol] = []
    private var lastReportedVisibility: Bool?
    private var isMiniaturizing: Bool = false
    private var isClosing: Bool = false
    private var isAppHiddenFromNotification: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        detachObservers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attach(to: window)
    }

    func syncVisibilityIfAttached() {
        guard let window = observedWindow ?? self.window else { return }
        if observedWindow !== window {
            attach(to: window)
            return
        }
        reportVisibility(evaluateCurrentVisibility(of: window))
    }

    func detachObservers() {
        let center = NotificationCenter.default
        for token in observerTokens {
            center.removeObserver(token)
        }
        observerTokens.removeAll(keepingCapacity: false)
        observedWindow = nil
        isMiniaturizing = false
        isClosing = false
        isAppHiddenFromNotification = false
        lastReportedVisibility = nil
    }

    private func attach(to newWindow: NSWindow?) {
        if observedWindow === newWindow, newWindow != nil, !observerTokens.isEmpty {
            reportVisibility(evaluateCurrentVisibility(of: newWindow))
            return
        }

        detachObservers()

        guard let newWindow else {
            reportVisibility(false)
            return
        }

        observedWindow = newWindow
        let center = NotificationCenter.default

        let occlusionToken = center.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: newWindow,
            queue: .main
        ) { [weak self, weak newWindow] _ in
            guard let self else { return }
            if let newWindow,
               newWindow.isVisible,
               !newWindow.isMiniaturized,
               newWindow.occlusionState.contains(.visible) {
                // Reused closed window ordered back front (e.g. via MenuBarExtra "Show Window").
                self.isClosing = false
            }
            self.reportVisibility(self.evaluateCurrentVisibility(of: newWindow))
        }

        let willMiniaturizeToken = center.addObserver(
            forName: NSWindow.willMiniaturizeNotification,
            object: newWindow,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isMiniaturizing = true
            self.reportVisibility(false)
        }

        let didMiniaturizeToken = center.addObserver(
            forName: NSWindow.didMiniaturizeNotification,
            object: newWindow,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isMiniaturizing = false
            self.reportVisibility(false)
        }

        let didDeminiaturizeToken = center.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: newWindow,
            queue: .main
        ) { [weak self, weak newWindow] _ in
            guard let self else { return }
            self.isMiniaturizing = false
            self.reportVisibility(self.evaluateCurrentVisibility(of: newWindow))
        }

        let willCloseToken = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: newWindow,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isClosing = true
            self.reportVisibility(false)
        }

        let didHideAppToken = center.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isAppHiddenFromNotification = true
            self.reportVisibility(false)
        }

        let didUnhideAppToken = center.addObserver(
            forName: NSApplication.didUnhideNotification,
            object: nil,
            queue: .main
        ) { [weak self, weak newWindow] _ in
            guard let self else { return }
            self.isAppHiddenFromNotification = false
            self.reportVisibility(self.evaluateCurrentVisibility(of: newWindow))
        }

        observerTokens = [
            occlusionToken,
            willMiniaturizeToken,
            didMiniaturizeToken,
            didDeminiaturizeToken,
            willCloseToken,
            didHideAppToken,
            didUnhideAppToken
        ]

        reportVisibility(evaluateCurrentVisibility(of: newWindow))
    }

    private func evaluateCurrentVisibility(of window: NSWindow?) -> Bool {
        Self.evaluateVisibility(
            of: window,
            isMiniaturizing: isMiniaturizing,
            isClosing: isClosing,
            isAppHiddenOverride: isAppHiddenFromNotification
        )
    }

    private func reportVisibility(_ visible: Bool) {
        guard lastReportedVisibility != visible else { return }
        lastReportedVisibility = visible

        // Dispatch asynchronously on MainActor so initial `viewDidMoveToWindow` / `updateNSView`
        // callbacks never mutate SwiftUI `@State` synchronously inside a view update pass.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lastReportedVisibility == visible else { return }
            self.onVisibilityChange?(visible)
        }
    }

    static func evaluateVisibility(
        of window: NSWindow?,
        isMiniaturizing: Bool = false,
        isClosing: Bool = false,
        isAppHiddenOverride: Bool = false
    ) -> Bool {
        guard let window else { return false }
        let appHidden = (NSApp?.isHidden ?? false) || isAppHiddenOverride
        return evaluateVisibility(
            isWindowVisible: window.isVisible,
            isMiniaturized: window.isMiniaturized,
            isOcclusionVisible: window.occlusionState.contains(.visible),
            isAppHidden: appHidden,
            isMiniaturizing: isMiniaturizing,
            isClosing: isClosing
        )
    }

    static func evaluateVisibility(
        isWindowVisible: Bool,
        isMiniaturized: Bool,
        isOcclusionVisible: Bool,
        isAppHidden: Bool,
        isMiniaturizing: Bool,
        isClosing: Bool
    ) -> Bool {
        isWindowVisible
            && !isMiniaturized
            && isOcclusionVisible
            && !isAppHidden
            && !isMiniaturizing
            && !isClosing
    }
}

// MARK: - View Modifier

extension View {
    /// Observes the hosting `NSWindow`'s visibility and updates `isVisible` on `@MainActor`.
    func trackWindowVisibility(_ isVisible: Binding<Bool>) -> some View {
        background(
            WindowVisibilityObserver(isVisible: isVisible)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
    }
}

// MARK: - Shared Visual Theme & Role Colors

/// Shared palette and color helpers used consistently across `SpatialStageView`,
/// `MasterDashboardView`, and `ClientView`.
enum MeshVisualTheme {
    /// Rich indigo/purple for subwoofer / sub+center roles.
    static let subAccent = Color(red: 0.45, green: 0.42, blue: 0.96)
    /// Crisp cyan/sky for left channel speakers.
    static let leftAccent = Color(red: 0.16, green: 0.76, blue: 0.92)
    /// Warm coral/pink for right channel speakers.
    static let rightAccent = Color(red: 0.96, green: 0.42, blue: 0.56)
    /// Warm amber for left + mono bass speakers.
    static let leftWithMonoBassAccent = Color(red: 0.96, green: 0.66, blue: 0.22)
    /// Vibrant emerald for full-range speakers.
    static let fullAccent = Color(red: 0.20, green: 0.80, blue: 0.56)

    /// Returns the canonical accent color for a given `SpeakerRole`.
    static func color(for role: SpeakerRole) -> Color {
        switch role {
        case .sub, .subCenter:
            return subAccent
        case .left:
            return leftAccent
        case .right:
            return rightAccent
        case .leftWithMonoBass:
            return leftWithMonoBassAccent
        case .full:
            return fullAccent
        }
    }

    /// Returns the canonical accent color for a `StageLayoutEngine.DragZone`.
    static func color(for zone: StageLayoutEngine.DragZone) -> Color {
        switch zone {
        case .left:
            return leftAccent
        case .center:
            return fullAccent
        case .right:
            return rightAccent
        }
    }
}

extension SpeakerRole {
    /// Shared studio accent color used across the 2D Sound Stage, speaker cards, and client view.
    var accentColor: Color {
        MeshVisualTheme.color(for: self)
    }
}

extension Color {
    /// Converts a 3-byte `[R, G, B]` array (e.g. from `NowPlayingInfo`) into a SwiftUI `Color`,
    /// falling back to `fallback` when the array is `nil` or malformed.
    static func fromRGB(_ rgb: [UInt8]?, fallback: Color) -> Color {
        guard let rgb, rgb.count == 3 else {
            return fallback
        }
        return Color(
            red: Double(rgb[0]) / 255.0,
            green: Double(rgb[1]) / 255.0,
            blue: Double(rgb[2]) / 255.0
        )
    }
}

// MARK: - MiniEqualizerBars

/// Lightweight 4-bar equalizer rendered inside a `Canvas` at 18 fps.
///
/// Reads `audioLevelProvider()` directly without touching any `@Published` state and
/// unmounts its `TimelineView` completely when `isAnimating == false` so idle CPU is 0%.
struct MiniEqualizerBars: View {
    let isAnimating: Bool
    let accentColor: Color
    let audioLevelProvider: () -> AudioLevelSnapshot

    var body: some View {
        Group {
            if isAnimating {
                TimelineView(.periodic(from: .now, by: 1.0 / 18.0)) { timeline in
                    equalizerCanvas(time: timeline.date.timeIntervalSinceReferenceDate, active: true)
                }
            } else {
                equalizerCanvas(time: 0, active: false)
            }
        }
        .frame(width: 22, height: 16)
        .accessibilityHidden(true)
    }

    private func equalizerCanvas(time: TimeInterval, active: Bool) -> some View {
        Canvas { context, size in
            let barCount = 4
            let spacing: CGFloat = 2.5
            let totalSpacing = spacing * CGFloat(barCount - 1)
            let barWidth = max(2.0, (size.width - totalSpacing) / CGFloat(barCount))
            let minBarHeight: CGFloat = 3.0

            let levels = active ? audioLevelProvider() : .silent
            let avgRms = Double(levels.rmsLeft + levels.rmsRight) * 0.5
            let bass = Double(levels.bassEnergy)
            let peak = Double(levels.peak)

            // Four subtle per-bar harmonic envelopes driven by real RMS/bass/peak levels.
            let rawHeights: [Double]
            if !active {
                rawHeights = [0.22, 0.34, 0.26, 0.18]
            } else {
                let energy = max(avgRms, peak * 0.65)
                let baseFloor = energy > 0.008 ? 0.20 : 0.14
                let weights: [(Double, Double, Double)] = [
                    (max(bass, Double(levels.rmsLeft)), 6.2, 0.0),
                    (max(Double(levels.rmsLeft), peak * 0.85), 7.8, 1.3),
                    (max(Double(levels.rmsRight), peak * 0.85), 7.1, 2.5),
                    (max(Double(levels.rmsRight), avgRms * 0.9), 5.6, 3.7)
                ]
                rawHeights = weights.map { source, freq, phase in
                    let safeSource = source.isFinite ? max(0.0, source) : 0.0
                    let wave = 0.72 + 0.28 * sin(time * freq + phase)
                    let scaled = min(1.0, sqrt(safeSource) * 1.15 * wave)
                    return max(baseFloor, scaled)
                }
            }

            for index in 0..<barCount {
                let x = CGFloat(index) * (barWidth + spacing)
                let height = max(minBarHeight, size.height * CGFloat(rawHeights[index]))
                let rect = CGRect(
                    x: x,
                    y: size.height - height,
                    width: barWidth,
                    height: height
                )
                let path = Path(roundedRect: rect, cornerRadius: barWidth * 0.45)
                let opacity = active ? (0.72 + 0.28 * rawHeights[index]) : 0.32
                context.fill(path, with: .color(accentColor.opacity(opacity)))
            }
        }
    }
}
