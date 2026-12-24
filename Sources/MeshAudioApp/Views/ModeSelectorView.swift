import MeshCore
import SwiftUI

struct ModeSelectorView: View {
    @ObservedObject var coordinator: MeshCoordinator

    var body: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 8)

            // App Hero Header
            VStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 68, height: 68)
                    Image(systemName: "hifispeaker.2.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundColor(.accentColor)
                }

                Text("MeshAudio")
                    .font(.system(size: 28, weight: .bold, design: .rounded))

                Text("Синхронная беспроводная аудиосистема из ваших MacBook")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                // Hardware Detection Badge
                HStack(spacing: 6) {
                    Image(systemName: "laptopcomputer")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                    Text(coordinator.localIdentity.deviceClass.displayName)
                        .font(.caption.weight(.semibold))
                    Text("·")
                        .foregroundColor(.secondary)
                    Text(coordinator.localIdentity.name)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    Capsule()
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }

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
                        .stroke(Color.orange.opacity(0.35), lineWidth: 1)
                )
            }

            // Two Interactive Mode Cards
            VStack(spacing: 14) {
                ModeOptionCard(
                    title: "Мастер (Раздавать звук)",
                    subtitle: coordinator.canHostMaster
                        ? "Захватывает звук всей системы или выбранных приложений и синхронизирует все подключённые MacBook."
                        : "Недоступно на этой версии системы: для захвата системного звука требуется macOS 14.2 или новее.",
                    systemImage: "dot.radiowaves.left.and.right",
                    accentColor: .accentColor,
                    badgeText: coordinator.localIdentity.deviceClass == .macBookPro ? "Рекомендуется" : nil,
                    isDisabled: !coordinator.canHostMaster
                ) {
                    coordinator.enterMasterMode()
                }

                ModeOptionCard(
                    title: "Колонка (Подключиться)",
                    subtitle: "Автоматически находит Мастер по Wi-Fi или AirDrop/AWDL и синхронно воспроизводит назначенный канал.",
                    systemImage: "hifispeaker.fill",
                    accentColor: .green,
                    badgeText: coordinator.localIdentity.deviceClass == .macBookAir ? "Рекомендуется" : nil,
                    isDisabled: false
                ) {
                    coordinator.enterClientMode()
                }
            }

            Spacer(minLength: 8)

            // Footer Hint
            Text("Оба MacBook должны находиться в одной сети Wi-Fi или рядом с включённым Wi-Fi (AWDL).")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.bottom, 4)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - ModeOptionCard

private struct ModeOptionCard: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let accentColor: Color
    let badgeText: String?
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(isDisabled ? Color.secondary.opacity(0.12) : accentColor.opacity(0.14))
                        .frame(width: 52, height: 52)
                    Image(systemName: systemImage)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(isDisabled ? .secondary : accentColor)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.headline)
                            .foregroundColor(isDisabled ? .secondary : .primary)

                        if let badgeText, !isDisabled {
                            Text(badgeText)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(accentColor.opacity(0.16))
                                )
                                .foregroundColor(accentColor)
                        }
                    }

                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(isDisabled ? .secondary.opacity(0.4) : .secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(
                        isHovered && !isDisabled
                            ? accentColor.opacity(0.55)
                            : Color.primary.opacity(0.08),
                        lineWidth: isHovered && !isDisabled ? 1.5 : 1
                    )
            )
            .shadow(
                color: Color.black.opacity(isHovered && !isDisabled ? 0.08 : 0.03),
                radius: isHovered && !isDisabled ? 8 : 3,
                y: 2
            )
            .opacity(isDisabled ? 0.65 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
