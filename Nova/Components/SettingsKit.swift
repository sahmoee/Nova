//
//  SettingsKit.swift
//  Nova
//
//  Shared settings surfaces and controls. Focus and type are adapted
//  for touch, pointer, and the Apple TV remote.
//

import SwiftUI

// MARK: - Metrics

/// Platform-tuned sizing. iPhone/iPad use standard iOS Settings proportions; tvOS
/// scales everything up for the 10-foot living-room layout.
enum SettingsMetrics {
    #if os(tvOS)
    static let title: CGFloat = 28
    static let detail: CGFloat = 23
    static let header: CGFloat = 23
    static let symbol: CGFloat = 26
    static let tile: CGFloat = 54
    static let tileRadius: CGFloat = 13
    static let chevron: CGFloat = 22
    static let rowVPad: CGFloat = 16
    static let rowSpacing: CGFloat = 18
    static let groupRadius: CGFloat = 18
    static let dividerInset: CGFloat = 86
    #elseif os(macOS)
    static let title: CGFloat = 15
    static let detail: CGFloat = 14
    static let header: CGFloat = 14
    static let symbol: CGFloat = 14
    static let tile: CGFloat = 28
    static let tileRadius: CGFloat = 8
    static let chevron: CGFloat = 12
    static let rowVPad: CGFloat = 9
    static let rowSpacing: CGFloat = 12
    static let groupRadius: CGFloat = 14
    static let dividerInset: CGFloat = 54
    #else
    static let title: CGFloat = 17
    static let detail: CGFloat = 15
    static let header: CGFloat = 15
    static let symbol: CGFloat = 15
    static let tile: CGFloat = 30
    static let tileRadius: CGFloat = 10
    static let chevron: CGFloat = 14
    static let rowVPad: CGFloat = 11
    static let rowSpacing: CGFloat = 12
    static let groupRadius: CGFloat = 16
    static let dividerInset: CGFloat = 58
    #endif
}

enum SettingsStyle {
    /// The elevated gray each grouped card sits on (iOS Settings cell color over black).
    static let groupBackground = Theme.Colors.card
    static let divider = Color.primary.opacity(0.12)
}

// MARK: - Icon tile

/// A restrained monochrome symbol well. The color remains as a subtle identity cue.
struct SettingsIconTile: View {
    let systemImage: String
    let color: Color
    var body: some View {
        Image(systemName: systemImage)
            .font(.appFont(SettingsMetrics.symbol, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: SettingsMetrics.tile, height: SettingsMetrics.tile)
            .background(color.opacity(0.17), in: RoundedRectangle(cornerRadius: SettingsMetrics.tileRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: SettingsMetrics.tileRadius, style: .continuous)
                .strokeBorder(.primary.opacity(0.10), lineWidth: 1))
            .accessibilityHidden(true)
    }
}

// MARK: - Grouped card

/// A rounded, elevated card that renders its rows with inset hairline dividers, like
/// an iOS Settings group. Rows are passed as an array so dividers can be placed
/// between them automatically (and omitted after the last row).
struct SettingsGroup: View {
    var header: String? = nil
    var footer: String? = nil
    let rows: [AnyView]
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing * 0.6) {
            if let header, !header.isEmpty {
                Text(header)
                    .font(.appFont(SettingsMetrics.header, weight: .semibold))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.leading, 2)
            }
            VStack(spacing: 0) {
                ForEach(rows.indices, id: \.self) { i in
                    rows[i]
                    if i != rows.indices.last {
                        Rectangle()
                            .fill(contrast == .increased ? Color.primary.opacity(0.34) : SettingsStyle.divider)
                            .frame(height: contrast == .increased ? 1 : 0.5)
                            .accessibilityHidden(true)
                            .padding(.leading, SettingsMetrics.dividerInset)
                    }
                }
            }
            .background(SettingsStyle.groupBackground,
                        in: RoundedRectangle(cornerRadius: SettingsMetrics.groupRadius, style: .continuous))
            #if !os(tvOS)
            .overlay {
                RoundedRectangle(cornerRadius: SettingsMetrics.groupRadius, style: .continuous)
                    .strokeBorder(.primary.opacity(contrast == .increased ? 0.40 : 0.10))
                    .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: SettingsMetrics.groupRadius, style: .continuous))
            #endif
            if let footer, !footer.isEmpty {
                Text(footer)
                    .font(.appFont(SettingsMetrics.header))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Rows

/// A tappable row: icon tile + title, an optional right-aligned value / status dot,
/// and (by default) a trailing chevron. Wrap in a `NavigationLink` or `Button`.
struct SettingsRow: View {
    let icon: String
    let color: Color
    let title: String
    var detail: String? = nil
    var status: Color? = nil
    var showsChevron: Bool = true
    var tint: Color? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center,
               spacing: SettingsMetrics.rowSpacing) {
            SettingsIconTile(systemImage: icon, color: color)
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    titleLabel
                    if let detail, !detail.isEmpty { detailLabel(detail) }
                }
                Spacer(minLength: 4)
                trailingIndicators
            } else {
                titleLabel
                Spacer(minLength: 8)
                if let detail, !detail.isEmpty { detailLabel(detail) }
                trailingIndicators
            }
        }
        .padding(.horizontal, SettingsMetrics.rowSpacing + 2)
        .padding(.vertical, SettingsMetrics.rowVPad)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private var titleLabel: some View {
        Text(title)
            .font(.appFont(SettingsMetrics.title, weight: .medium))
            .foregroundStyle(tint ?? Theme.Colors.textPrimary)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func detailLabel(_ detail: String) -> some View {
        Text(detail)
            .font(.appFont(SettingsMetrics.detail))
            .foregroundStyle(Theme.Colors.textSecondary)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var trailingIndicators: some View {
        if let status {
            Circle().fill(status)
                .frame(width: SettingsMetrics.header * 0.7, height: SettingsMetrics.header * 0.7)
                .accessibilityHidden(true)
        }
        if showsChevron {
            Image(systemName: "chevron.right")
                .font(.appFont(SettingsMetrics.chevron, weight: .semibold))
                .foregroundStyle(Theme.Colors.textTertiary)
                .accessibilityHidden(true)
        }
    }

    private var accessibilityLabel: String {
        [title, detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// An in-place toggle row (icon tile + title + switch), styled to sit inside a group.
struct SettingsToggleRow: View {
    let icon: String
    let color: Color
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: SettingsMetrics.rowSpacing) {
            SettingsIconTile(systemImage: icon, color: color)
            Toggle(isOn: $isOn) {
                Text(title)
                    .font(.appFont(SettingsMetrics.title))
                    .foregroundStyle(Theme.Colors.textPrimary)
            }
            .tint(Theme.Colors.accent)
        }
        #if os(macOS)
        .frame(maxWidth: .infinity, alignment: .leading)
        #endif
        .padding(.horizontal, SettingsMetrics.rowSpacing + 2)
        .padding(.vertical, SettingsMetrics.rowVPad * 0.7)
        .accessibilityElement(children: .combine)
    }
}

/// An in-place menu-picker row (icon tile + title + trailing menu picker).
struct SettingsPickerRow<T: Hashable>: View {
    let icon: String
    let color: Color
    let title: String
    @Binding var selection: T
    let options: [T]
    let label: (T) -> String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: SettingsMetrics.rowSpacing))
        layout {
            HStack(spacing: SettingsMetrics.rowSpacing) {
            SettingsIconTile(systemImage: icon, color: color)
            Text(title)
                .font(.appFont(SettingsMetrics.title))
                .foregroundStyle(Theme.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            }
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 8) }
            Picker(title, selection: $selection) {
                ForEach(options, id: \.self) { opt in
                    Text(label(opt)).tag(opt)
                }
            }
            .pickerStyle(.menu)
            .tint(Theme.Colors.accent)
            .frame(minHeight: 44)
            .accessibilityValue(label(selection))
        }
        .padding(.horizontal, SettingsMetrics.rowSpacing + 2)
        .padding(.vertical, SettingsMetrics.rowVPad * 0.5)
    }
}

/// A grouped settings row already owns its padding and surface. Add feedback
/// without putting another rounded card inside the group or moving neighboring rows.
struct SettingsRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        #if os(tvOS)
        TVReferenceButtonStyle().makeBody(configuration: configuration)
        #else
        RowBody(configuration: configuration)
        #endif
    }

    private struct RowBody: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        var body: some View {
            configuration.label
                .frame(minHeight: 44)
                .background(Color.primary.opacity(enabled ? (configuration.isPressed ? 0.14 : hovering ? 0.07 : 0) : 0))
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.45)
                #if os(iOS) || os(macOS)
                .onHover { hovering = $0 }
                #endif
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        }
    }
}

/// Free-form explanatory text shown beneath a group (like an iOS footer), but placed
/// as a row so it can live inside a group when helpful.
struct SettingsNote: View {
    let text: String
    var tint: Color? = nil
    init(_ text: String, tint: Color? = nil) { self.text = text; self.tint = tint }

    var body: some View {
        Text(text)
            .font(.appFont(SettingsMetrics.detail))
            .foregroundStyle(tint ?? Theme.Colors.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, SettingsMetrics.rowSpacing + 2)
            .padding(.vertical, SettingsMetrics.rowVPad * 0.6)
    }
}

// MARK: - Screen scaffold

/// The scaffold for a pushed category screen on iOS/iPadOS: a scrolling column of
/// groups over the app background, with a large navigation title.
struct SettingsScreen<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing + 6) {
                content
            }
            .padding(.horizontal, Theme.isCompact ? Theme.Spacing.sm : Theme.Spacing.edge)
            .padding(.vertical, Theme.Spacing.lg)
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.Colors.appBackground.ignoresSafeArea())
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
    }
}
