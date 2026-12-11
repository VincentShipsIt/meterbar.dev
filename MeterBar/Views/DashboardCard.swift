import AppKit
import MeterBarShared
import SwiftUI

// Shared dashboard chrome extracted from UsageDashboardView.swift (R8 split). Pure move.

/// The one card shell in the app. `padding` takes a named surface rather than a
/// number so two cards on the same surface cannot drift apart — see
/// `MeterBarTheme.CardPadding`.
struct DashboardTile<Content: View>: View {
  let cornerRadius: CGFloat
  let padding: MeterBarTheme.CardPadding
  let minHeight: CGFloat?
  let maxHeight: CGFloat?
  let alignment: Alignment
  @ViewBuilder let content: Content
  @Environment(\.meterBarTileSurface)
  private var surface
  @Environment(\.meterBarThemeTokens)
  private var themeTokens

  init(
    cornerRadius: CGFloat = MeterBarTheme.Radius.card,
    padding: MeterBarTheme.CardPadding = .standard,
    minHeight: CGFloat? = nil,
    maxHeight: CGFloat? = nil,
    alignment: Alignment = .topLeading,
    @ViewBuilder content: () -> Content
  ) {
    self.cornerRadius = cornerRadius
    self.padding = padding
    self.minHeight = minHeight
    self.maxHeight = maxHeight
    self.alignment = alignment
    self.content = content()
  }

  var body: some View {
    let framed = content
      .padding(padding.value)
      .frame(maxWidth: .infinity, minHeight: minHeight, maxHeight: maxHeight, alignment: alignment)
    if let themeTokens {
      // A themed surface is opaque palette colour, never glass.
      framed.background(
        themeTokens.surface.color,
        in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
      )
    } else {
      switch surface {
      case .content:
        framed.meterBarCardSurface(cornerRadius: cornerRadius)
      case .glass:
        framed.meterBarGlassCard(cornerRadius: cornerRadius)
      }
    }
  }
}

struct DashboardCard<Content: View, Trailing: View>: View {
  let title: String
  let trailing: Trailing
  @ViewBuilder let content: Content

  init(
    title: String,
    @ViewBuilder trailing: () -> Trailing,
    @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.trailing = trailing()
    self.content = content()
  }

  var body: some View {
    DashboardTile {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          Text(title)
            .font(.title3)
            .bold()
          Spacer()
          trailing
        }
        content
      }
    }
  }
}

extension DashboardCard where Trailing == DashboardCardCaption {
  init(title: String, trailing: String? = nil, @ViewBuilder content: () -> Content) {
    self.init(title: title) {
      DashboardCardCaption(text: trailing)
    } content: {
      content()
    }
  }
}

struct DashboardCardCaption: View {
  let text: String?

  var body: some View {
    if let text {
      Text(text)
        .font(.caption)
        .foregroundColor(.secondary)
    }
  }
}

struct DashboardMetricTile: View {
  enum Style {
    case regular
    case compact

    var minHeight: CGFloat? {
      switch self {
      case .regular:
        return nil
      case .compact:
        return 104
      }
    }

    var spacing: CGFloat {
      switch self {
      case .regular:
        return 6
      case .compact:
        return 10
      }
    }

    var titleFont: Font {
      .caption
    }

    var titleWeight: Font.Weight? {
      switch self {
      case .regular:
        return nil
      case .compact:
        return .semibold
      }
    }

    var valueFont: Font {
      switch self {
      case .regular:
        return .title2
      case .compact:
        return .title3
      }
    }

    var captionFont: Font {
      switch self {
      case .regular:
        return .caption2
      case .compact:
        return .caption
      }
    }

    var valueMinimumScaleFactor: CGFloat {
      switch self {
      case .regular:
        return 1
      case .compact:
        return 0.72
      }
    }

    var captionMinimumScaleFactor: CGFloat {
      switch self {
      case .regular:
        return 1
      case .compact:
        return 0.8
      }
    }
  }

  let title: String
  let value: String
  let caption: String
  let systemImage: String
  var accessibilityTitle: String?
  var indicatorTint: Color = .secondary
  var style: Style = .regular

  var accessibilityLabelText: String { accessibilityTitle ?? title }

  var body: some View {
    DashboardTile(minHeight: style.minHeight) {
      VStack(alignment: .leading, spacing: style.spacing) {
        Label {
          Text(title)
            .foregroundStyle(.secondary)
        } icon: {
          Image(systemName: systemImage)
            .foregroundStyle(indicatorTint)
            .imageScale(.medium)
            .symbolRenderingMode(.hierarchical)
        }
          .font(style.titleFont)
          .fontWeight(style.titleWeight)
          .labelStyle(.titleAndIcon)
          .lineLimit(1)

        Text(value)
          .font(style.valueFont)
          .fontWeight(.semibold)
          .foregroundStyle(.primary)
          .lineLimit(1)
          .minimumScaleFactor(style.valueMinimumScaleFactor)
          .contentTransition(.numericText())

        Text(caption)
          .font(style.captionFont)
          .foregroundColor(.secondary)
          .lineLimit(1)
          .minimumScaleFactor(style.captionMinimumScaleFactor)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(accessibilityLabelText)
    .accessibilityValue("\(value), \(caption)")
  }
}
