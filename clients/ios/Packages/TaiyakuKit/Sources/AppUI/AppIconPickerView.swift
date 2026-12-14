import Foundation
import Observation
#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

/// Curated Taiyaku Home Screen icon styles.
public enum AppIconStyle: String, CaseIterable, Identifiable, Sendable, Hashable {
    case shubun
    case hakubun
    case shuhaku
    case bookplate

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .shubun:
            return "Stamped Shubun"
        case .hakubun:
            return "Carved Hakubun"
        case .shuhaku:
            return "Shuhaku-in"
        case .bookplate:
            return "Bookplate"
        }
    }

    public var styleDescription: String {
        switch self {
        case .shubun:
            return "Carved vermilion hanko stamped onto warm washi paper."
        case .hakubun:
            return "Full-bleed vermilion relief stamp with chiseled frame."
        case .shuhaku:
            return "Two-tone parallel translation seal."
        case .bookplate:
            return "Classic vertical wordmark seal on paper or ink."
        }
    }

    /// Appearance options (Auto, Light, Dark) for this icon style.
    public var options: [AppIconOption] {
        AppIconAppearance.allCases.map { AppIconOption.option(style: self, appearance: $0) }
    }
}

/// Appearance behavior for any Taiyaku Home Screen icon style.
public enum AppIconAppearance: String, CaseIterable, Identifiable, Sendable, Hashable {
    case auto
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto:
            return "Auto"
        case .light:
            return "Light"
        case .dark:
            return "Dark"
        }
    }
}

/// Curated Taiyaku Home Screen icon choices backed by matching `.appiconset` bundles.
public enum AppIconOption: String, CaseIterable, Identifiable, Sendable, Hashable {
    case shubun
    case shubunLight
    case shubunDark
    case hakubun
    case hakubunLight
    case hakubunDark
    case shuhaku
    case shuhakuLight
    case shuhakuDark
    case bookplate
    case bookplateLight
    case bookplateDark

    public var id: String { rawValue }

    public var style: AppIconStyle {
        switch self {
        case .shubun, .shubunLight, .shubunDark:
            return .shubun
        case .hakubun, .hakubunLight, .hakubunDark:
            return .hakubun
        case .shuhaku, .shuhakuLight, .shuhakuDark:
            return .shuhaku
        case .bookplate, .bookplateLight, .bookplateDark:
            return .bookplate
        }
    }

    public var appearance: AppIconAppearance {
        switch self {
        case .shubun, .hakubun, .shuhaku, .bookplate:
            return .auto
        case .shubunLight, .hakubunLight, .shuhakuLight, .bookplateLight:
            return .light
        case .shubunDark, .hakubunDark, .shuhakuDark, .bookplateDark:
            return .dark
        }
    }

    public static func option(style: AppIconStyle, appearance: AppIconAppearance) -> AppIconOption {
        switch (style, appearance) {
        case (.shubun, .auto): return .shubun
        case (.shubun, .light): return .shubunLight
        case (.shubun, .dark): return .shubunDark
        case (.hakubun, .auto): return .hakubun
        case (.hakubun, .light): return .hakubunLight
        case (.hakubun, .dark): return .hakubunDark
        case (.shuhaku, .auto): return .shuhaku
        case (.shuhaku, .light): return .shuhakuLight
        case (.shuhaku, .dark): return .shuhakuDark
        case (.bookplate, .auto): return .bookplate
        case (.bookplate, .light): return .bookplateLight
        case (.bookplate, .dark): return .bookplateDark
        }
    }

    /// Asset name passed to `UIApplication.shared.setAlternateIconName(_:)`.
    /// `nil` selects the primary `AppIcon`.
    public var alternateIconName: String? {
        switch self {
        case .shubun:
            return nil
        case .shubunLight:
            return "AppIconShubunLight"
        case .shubunDark:
            return "AppIconShubunDark"
        case .hakubun:
            return "AppIconHakubun"
        case .hakubunLight:
            return "AppIconHakubunLight"
        case .hakubunDark:
            return "AppIconHakubunDark"
        case .shuhaku:
            return "AppIconShuhaku"
        case .shuhakuLight:
            return "AppIconShuhakuLight"
        case .shuhakuDark:
            return "AppIconShuhakuDark"
        case .bookplate:
            return "AppIconBookplate"
        case .bookplateLight:
            return "AppIconBookplateLight"
        case .bookplateDark:
            return "AppIconBookplateDark"
        }
    }

    /// Preview `.imageset` name inside `Assets.xcassets`.
    public var previewImageName: String {
        "AppIconPreview-\(rawValue)"
    }

    public var displayName: String {
        "\(style.displayName) (\(appearance.displayName))"
    }

    public var subtitle: String {
        switch appearance {
        case .auto:
            return "Follows Light & Dark Home Screen"
        case .light:
            switch style {
            case .shubun:
                return "Always warm washi paper & vermilion"
            case .hakubun:
                return "Always full-bleed vermilion relief stamp"
            case .shuhaku:
                return "Always vermilion & washi parallel seal"
            case .bookplate:
                return "Always classic wordmark seal on paper"
            }
        case .dark:
            switch style {
            case .shubun:
                return "Always deep ink & coral"
            case .hakubun:
                return "Always deep ink & coral relief stamp"
            case .shuhaku:
                return "Always coral & deep ink parallel seal"
            case .bookplate:
                return "Always classic wordmark seal on ink"
            }
        }
    }

    public static func from(alternateIconName: String?) -> AppIconOption {
        guard let alternateIconName else { return .shubun }
        return allCases.first { $0.alternateIconName == alternateIconName } ?? .shubun
    }
}

/// Abstraction over `UIApplication` alternate-icon APIs for deterministic unit testing.
@MainActor
public protocol AppIconControlling: AnyObject {
    var supportsAlternateIcons: Bool { get }
    var currentAlternateIconName: String? { get }
    func setAlternateIconName(_ iconName: String?) async throws
}

/// Drives the Settings App Icon row and picker, keeping selection synced with iOS.
@MainActor
@Observable
public final class AppIconPickerModel {
    public private(set) var selectedIcon: AppIconOption
    public private(set) var isUpdating = false
    public var errorMessage: String?

    private let controller: any AppIconControlling

    public init(controller: any AppIconControlling) {
        self.controller = controller
        self.selectedIcon = AppIconOption.from(alternateIconName: controller.currentAlternateIconName)
    }

    public var supportsAlternateIcons: Bool {
        controller.supportsAlternateIcons
    }

    public func refresh() {
        selectedIcon = AppIconOption.from(alternateIconName: controller.currentAlternateIconName)
    }

    public func select(_ option: AppIconOption) async {
        guard controller.supportsAlternateIcons else { return }
        guard !isUpdating else { return }
        guard option != selectedIcon else { return }

        isUpdating = true
        errorMessage = nil
        defer { isUpdating = false }

        do {
            try await controller.setAlternateIconName(option.alternateIconName)
            selectedIcon = AppIconOption.from(alternateIconName: controller.currentAlternateIconName)
        } catch {
            selectedIcon = AppIconOption.from(alternateIconName: controller.currentAlternateIconName)
            errorMessage = error.localizedDescription
        }
    }
}

#if canImport(UIKit)
@MainActor
public final class SystemAppIconController: AppIconControlling {
    public init() {}

    public var supportsAlternateIcons: Bool {
        UIApplication.shared.supportsAlternateIcons
    }

    public var currentAlternateIconName: String? {
        UIApplication.shared.alternateIconName
    }

    public func setAlternateIconName(_ iconName: String?) async throws {
        try await UIApplication.shared.setAlternateIconName(iconName)
    }
}

/// Rounded-square preview thumbnail for an `AppIconOption`.
@MainActor
struct AppIconPreviewThumbnail: View {
    let option: AppIconOption
    let size: CGFloat

    var body: some View {
        let radius = size * 0.2237
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        Group {
            if UIImage(named: option.previewImageName) != nil {
                Image(option.previewImageName)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color(red: 0.953, green: 0.933, blue: 0.890)
                    Text("対\n訳")
                        .font(.system(size: size * 0.28, weight: .bold, design: .serif))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color(red: 0.690, green: 0.212, blue: 0.114))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
        .accessibilityHidden(true)
    }
}

/// In-app Home Screen icon picker pushed from Settings.
@MainActor
public struct AppIconPickerView: View {
    @Environment(AppEnvironment.self) private var environment: AppEnvironment?
    @Bindable var model: AppIconPickerModel
    @State private var alertModalID: UUID?

    public init(model: AppIconPickerModel) {
        self.model = model
    }

    public var body: some View {
        List {
            ForEach(AppIconStyle.allCases) { style in
                Section {
                    HStack(spacing: 12) {
                        ForEach(style.options) { option in
                            appearanceTile(option)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text(style.displayName)
                } footer: {
                    sectionFooter(for: style)
                }
            }
        }
        .navigationTitle("App Icon")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            model.refresh()
        }
        .alert(
            "Unable to Change App Icon",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                model.errorMessage = nil
            }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .coordinatedChildModal(
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            ),
            activeModalID: $alertModalID,
            environment: environment
        )
    }

    @ViewBuilder
    private func sectionFooter(for style: AppIconStyle) -> some View {
        if style == AppIconStyle.allCases.first, !model.supportsAlternateIcons {
            Text("Alternate app icons are not supported on this device.")
        } else if style == AppIconStyle.allCases.last {
            Text("\(style.styleDescription) Auto follows your Home Screen's Light, Dark, and Tinted appearance; Light and Dark lock the icon color.")
        } else {
            Text(style.styleDescription)
        }
    }

    private func appearanceTile(_ option: AppIconOption) -> some View {
        let isSelected = model.selectedIcon == option
        let iconSize: CGFloat = 64
        let cornerRadius = iconSize * 0.2237

        return Button {
            Task {
                await model.select(option)
            }
        } label: {
            VStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    AppIconPreviewThumbnail(option: option, size: iconSize)
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(
                                    isSelected ? Color.accentColor : Color.clear,
                                    lineWidth: 2.5
                                )
                        )

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .background(
                                Circle()
                                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                                    .padding(-1.5)
                            )
                            .offset(x: 5, y: 5)
                    }
                }
                .padding(3)

                Text(option.appearance.displayName)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(model.isUpdating || !model.supportsAlternateIcons)
        .accessibilityLabel(option.displayName)
        .accessibilityHint(option.subtitle)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
#endif
