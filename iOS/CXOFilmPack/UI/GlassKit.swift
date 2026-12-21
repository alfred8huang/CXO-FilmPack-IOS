import SwiftUI
import UIKit

// Liquid Glass on iOS 26, translucent material before that.
extension View {
    @ViewBuilder
    func glass<S: Shape>(in shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(Self.makeGlass(interactive: interactive, tint: tint), in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.12), lineWidth: 0.5))
        }
    }

    func glass(interactive: Bool = false) -> some View {
        glass(in: Capsule(), interactive: interactive)
    }

    @available(iOS 26.0, *)
    private static func makeGlass(interactive: Bool, tint: Color?) -> Glass {
        var g = Glass.regular
        if let tint { g = g.tint(tint) }
        if interactive { g = g.interactive() }
        return g
    }

    @ViewBuilder
    func glassSheetBackground() -> some View {
        if #available(iOS 26.0, *) { self } else { self.presentationBackground(.ultraThinMaterial) }
    }
}

struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content() }
        } else {
            content()
        }
    }
}

/// Adaptive safe-area clearance for LiveContainer and iPadOS/iOS top bars.
/// Native installs already report full `safeAreaInsets.top` (so only a small breathing gap is added),
/// while LiveContainer sessions where `safeAreaInsets.top` collapses to 0 automatically get pushed
/// below the system time/battery status bar and iPadOS window controls.
enum LayoutSafeClearance {
    @MainActor
    static func top(safeAreaTop: CGFloat, isPad: Bool, breathingRoom: CGFloat = 8) -> CGFloat {
        let activeScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        let keyWindow = activeScene?.windows.first(where: { $0.isKeyWindow }) ?? activeScene?.windows.first
        let statusBarHeight = activeScene?.statusBarManager?.statusBarFrame.height ?? 0
        let windowSafeTop = keyWindow?.safeAreaInsets.top ?? 0
        let windowSafeBottom = keyWindow?.safeAreaInsets.bottom ?? 0
        let effectiveSafeTop = max(safeAreaTop, 0)

        let minFloor: CGFloat
        if isPad {
            // Clears 24pt status bar + iPadOS multitasking / window controls (~32-34pt).
            minFloor = 34
        } else if effectiveSafeTop >= 18 && windowSafeBottom == 0 {
            // Classic home-button iPhone with valid status bar inset.
            minFloor = 24
        } else {
            // Modern Face ID / Dynamic Island iPhone (or collapsed LiveContainer window).
            minFloor = 54
        }

        let requiredTop = max(statusBarHeight, windowSafeTop, minFloor)
        let deficit = max(0, requiredTop - effectiveSafeTop)
        return deficit + breathingRoom
    }

    @MainActor
    static func bottom(safeAreaBottom: CGFloat, isPad: Bool, defaultPadding: CGFloat = 8) -> CGFloat {
        if safeAreaBottom > 0 { return defaultPadding }
        // If LiveContainer collapses bottom safe area to 0 on a home-indicator device, keep clear of the bar.
        let screen = UIScreen.main.bounds
        let isLikelyHomeIndicator = isPad || max(screen.width, screen.height) >= 812
        return isLikelyHomeIndicator ? max(defaultPadding, 16) : defaultPadding
    }
}

struct GlassIconButton: View {
    let systemName: String
    var prominent = false
    var size: CGFloat = 44
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size >= 42 ? 17 : 15, weight: .semibold))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glass(in: Circle(), interactive: true, tint: prominent ? Color.accentColor : nil)
    }
}

struct GlassTextButton: View {
    let title: String
    var systemName: String?
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemName { Image(systemName: systemName) }
                Text(title)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16).padding(.vertical, 11)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glass(in: Capsule(), interactive: true, tint: prominent ? Color.accentColor : nil)
    }
}

private struct SliderEditingChangedKey: EnvironmentKey {
    static let defaultValue: (@MainActor (Bool) -> Void)? = nil
}

extension EnvironmentValues {
    var onSliderEditingChanged: (@MainActor (Bool) -> Void)? {
        get { self[SliderEditingChangedKey.self] }
        set { self[SliderEditingChangedKey.self] = newValue }
    }
}

struct ParamSlider: View {
    @Environment(\.onSliderEditingChanged) private var onSliderEditingChanged
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var defaultValue: Double = 0
    var format: (Double) -> String = { String(Int($0.rounded())) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                Spacer()
                Text(format(value)).monospacedDigit().foregroundStyle(.secondary)
                // Touch has no double-click: a visible reset button appears once the value moves off default.
                Button { value = defaultValue } label: {
                    Image(systemName: "arrow.counterclockwise").font(.footnote.weight(.semibold))
                        .frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(abs(value - defaultValue) > 0.0001 ? 1 : 0)
                .disabled(abs(value - defaultValue) <= 0.0001)
            }
            .font(.footnote)
            Slider(value: $value, in: range, step: step, onEditingChanged: { editing in
                onSliderEditingChanged?(editing)
            })
                .frame(minHeight: 44)   // comfortable finger target
        }
    }
}

struct CompactParamSlider: View {
    @Environment(\.onSliderEditingChanged) private var onSliderEditingChanged
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var defaultValue: Double = 0
    var format: (Double) -> String = { String(Int($0.rounded())) }
    var onModify: (() -> Void)? = nil

    private var isModified: Bool { abs(value - defaultValue) > 0.0001 }

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Button {
                    guard isModified else { return }
                    value = defaultValue
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    Text(format(value))
                        .font(.caption.weight(isModified ? .semibold : .regular))
                        .monospacedDigit()
                        .foregroundStyle(isModified ? Color.accentColor : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Slider(value: Binding(
                get: { value },
                set: { newValue in
                    value = newValue
                    onModify?()
                }
            ), in: range, step: step, onEditingChanged: { editing in
                onSliderEditingChanged?(editing)
            })
            .controlSize(.small)
            .frame(height: 26)
        }
    }
}

struct PanelSection<Content: View>: View {
    let title: String
    var action: (title: String, run: () -> Void)?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                if let action { Button(action.title, action: action.run).font(.footnote) }
            }
            content()
        }
        .padding(14)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
