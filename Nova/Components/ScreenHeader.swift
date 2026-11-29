//
//  ScreenHeader.swift
//  Nova
//
//  Responsive screen title + optional trailing action. On tvOS the title and
//  action sit side by side at full scale. On iPhone the title shrinks to fit a
//  single line and, when an action is present, the action drops below the title
//  so neither gets squeezed into an unreadable sliver.
//

import SwiftUI

/// A large screen title that never wraps to one-character-per-line. It caps to a
/// single line and scales down to fit the available width.
struct ScreenTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.Font.screenTitle())
            .foregroundStyle(Theme.Colors.textPrimary)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A header with a title and an optional trailing action button. Lays out
/// horizontally on tvOS / regular width and vertically on compact (iPhone) width.
struct ScreenHeader<Action: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var action: () -> Action

    var body: some View {
        if Theme.isCompact {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                titleBlock
                action()
            }
        } else {
            HStack(alignment: .center) {
                titleBlock
                Spacer()
                action()
            }
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            ScreenTitle(text: title)
            if let subtitle {
                Text(subtitle)
                    .font(Theme.Font.cardSubtitle())
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
        }
    }
}

extension ScreenHeader where Action == EmptyView {
    /// Convenience for a title-only header.
    init(title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.action = { EmptyView() }
    }
}

/// Compact, artwork-first title treatment shared by Nova's primary destinations.
struct CinematicPageHeader<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var systemImage: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.sm) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .font(.appFont(19, weight: .semibold))
                            .foregroundStyle(Theme.Colors.accent)
                    }
                    Text(title)
                        .font(.appFont(Theme.isCompact ? 32 : 48, weight: .semibold, design: .serif))
                        .screenTitleStyle()
                        .foregroundStyle(Theme.Colors.textPrimary)
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.appFont(14))
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: Theme.Spacing.sm)
            trailing()
        }
    }
}

extension CinematicPageHeader where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, systemImage: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.trailing = { EmptyView() }
    }
}

struct CinematicGlassSurface: ViewModifier {
    var radius: CGFloat = Theme.Radius.card
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .background(Theme.Colors.card.opacity(reduceTransparency ? 1 : 0.96),
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.white.opacity(contrast == .increased ? 0.55 : 0.14), lineWidth: contrast == .increased ? 1.5 : 0.75)
            }
            .shadow(color: Theme.Shadow.color, radius: 16, y: 6)
    }
}

extension View {
    func cinematicGlass(radius: CGFloat = Theme.Radius.card) -> some View {
        modifier(CinematicGlassSurface(radius: radius))
    }
}

/// Three independent slots keep the title at the container's midpoint even when
/// only one side has actions. Equal gutters also prevent the title overlapping
/// those actions. Callers supply the full, symmetrically padded page width.
struct CenteredScreenToolbar: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let leading = subviews[0].sizeThatFits(.unspecified)
        let trailing = subviews[2].sizeThatFits(.unspecified)
        let width = proposal.width ?? leading.width + trailing.width + subviews[1].sizeThatFits(.unspecified).width + spacing * 2
        let titleWidth = Self.titleWidth(in: width, leading: leading.width, trailing: trailing.width, spacing: spacing)
        let title = subviews[1].sizeThatFits(ProposedViewSize(width: titleWidth, height: proposal.height))
        return CGSize(width: width, height: max(44, leading.height, title.height, trailing.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let leading = subviews[0].sizeThatFits(.unspecified)
        let trailing = subviews[2].sizeThatFits(.unspecified)
        let width = Self.titleWidth(in: bounds.width, leading: leading.width, trailing: trailing.width, spacing: spacing)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(leading))
        subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                          proposal: ProposedViewSize(width: width, height: bounds.height))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
                          proposal: ProposedViewSize(trailing))
    }

    static func titleWidth(in width: CGFloat, leading: CGFloat, trailing: CGFloat, spacing: CGFloat) -> CGFloat {
        max(0, width - 2 * (max(leading, trailing) + spacing))
    }
}
