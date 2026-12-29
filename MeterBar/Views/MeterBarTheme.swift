import AppKit
import MeterBarShared
import SwiftUI

/// Color tokens for MeterBar.
///
/// MeterBar relies on semantic system colors and native containers so the UI
/// adapts to light/dark, the user's accent, Increase Contrast, and Reduce
/// Transparency. The only custom colors are the per-provider brand accents and
/// quota status — and those are kept appearance-adaptive too.
enum MeterBarTheme {
  // MARK: - Radius scale

  /// Corner-radius scale. Raw radii across the views snap to the nearest step
  /// so cards, chips, and bars read as one system instead of a dozen ad-hoc
  /// values. `shell` is the companion popover / detail-panel shell.
  enum Radius {
    /// Chart bars, legend swatches, inline quota-bar caps/markers. Geometry
    /// often clamps this below 4 on thin (≤2–7pt) shapes, which is intended.
    static let small: CGFloat = 4
    /// Buttons, compact tiles, the API-usage card.
    static let medium: CGFloat = 8
    /// Standard dashboard card.
    static let card: CGFloat = 12
    /// Companion popover + detail-panel shell. Sized so a `card` sitting one
    /// `Spacing.md` (the popover's inset) inside it is concentric: 12 + 12.
    /// macOS 26's own panels carry corners this generous; a 16pt shell with
    /// 12pt cards a full 12pt inside it left the two curves visibly unparallel.
    static let shell: CGFloat = 24

    /// Concentric-radius rule: a rounded child inset by `inset` from a rounded
    /// parent keeps visually parallel corners when its radius is the parent's
    /// radius minus that inset. Used to derive nested-card radii below.
    static func concentric(outer: CGFloat, inset: CGFloat) -> CGFloat {
      max(0, outer - inset)
    }
  }

  /// A card nested inside the companion shell (24) reads as concentric one
  /// popover inset (`Spacing.md`) in → 12 (== `Radius.card`).
  static let detailCardRadius = Radius.concentric(outer: Radius.shell, inset: Spacing.md)

  /// A card nested inside a standard dashboard card (12) reads as concentric one
  /// spacing step in → 8 (== `Radius.medium`). Used by the API-usage card.
  static let apiCardRadius = Radius.concentric(outer: Radius.card, inset: Spacing.xs)

  /// The companion popover and detail-panel shell radius.
  static let companionShellRadius: CGFloat = Radius.shell

  // MARK: - Spacing scale

  /// 4pt spacing grid for padding. Raw padding values snap to the nearest step;
  /// exact ties round up. Replaces the ~15 ad-hoc padding literals in the views.
  ///
  /// `nonisolated` because the scale is plain geometry — `CardPadding` and other
  /// pure helpers derive from it outside the main actor.
  nonisolated enum Spacing {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 20
    static let xxl: CGFloat = 24
  }

  /// Card padding named by the surface the card sits on, not by number.
  ///
  /// Every card in the app is a `DashboardTile`, and its inset used to be a bare
  /// `CGFloat` — so call sites reached for whatever looked right and the popover
  /// ended up with cards at 8, 11, 12, 14, and 16. Naming the surface instead of
  /// the number is what makes "is it all the same?" answerable: two cards on the
  /// same surface are padded identically by construction, and an off-grid value
  /// is no longer expressible.
  ///
  /// `nonisolated` so the token is readable from tests and from any non-MainActor
  /// layout math, matching `ServiceSupport` and the other pure helpers.
  nonisolated enum CardPadding: CaseIterable {
    /// A tile drawn inside another card (readiness rows, API-usage sub-tiles).
    /// Tighter so the two insets don't stack into a visible gutter.
    case nested
    /// Cards in the menu-bar popover and the settings/detail panes, where width
    /// is scarce and the shell already contributes its own inset.
    case popover
    /// Top-level dashboard cards, which sit directly on the window background.
    case standard

    var value: CGFloat {
      switch self {
      case .nested: return Spacing.sm
      case .popover: return Spacing.md
      case .standard: return Spacing.lg
      }
    }
  }

  // MARK: - Fill / stroke opacity

  /// Opacity tokens for the recurring tinted fills and hairline strokes on
  /// chips, badges, and quota bars. One-off decorative gradients (the cost-card
  /// shimmer) intentionally keep their own literals.
  enum Fill {
    /// Tinted chip / badge / bar background.
    static let subtle: Double = 0.14
    /// Hairline stroke around a tinted chip / badge.
    static let hairline: Double = 0.18
  }

  // MARK: - Surface vocabulary

  /// MeterBar's surface tokens, codifying Apple's intended two-layer model.
  ///
  /// **Layer 1 — CHROME (glass).** Window and panel shells, headers, floating
  /// controls, and badges that *overlay* content. Rendered with Liquid Glass
  /// (`.glassEffect`) via ``MeterBarCompanionSurface`` and, for detail panes,
  /// ``MeterBarDetailBackground``. Glass belongs to structure that floats above
  /// content — it is deliberately **never** used as a content-card fill (more
  /// glass is not the goal; consistency is). Under Reduce Transparency both
  /// collapse to ``chromeOpaqueFallback`` — good citizenship, preserved.
  ///
  /// **Layer 2 — CONTENT.** ``content`` is the single neutral fill for every
  /// dashboard, settings, and popover card: a hue-free translucent lift over
  /// whatever chrome sits behind it, never a product wash and never an opaque
  /// slab. Both layers are graphite on purpose — a tinted shell around neutral
  /// cards reads as two competing surface systems in one window.
  ///
  /// The existing "glass shell containing flat-fill cards" structure is the
  /// correct Apple pattern; these tokens make it deliberate rather than
  /// accidental. Radius / spacing / opacity tokens are a separate concern and
  /// intentionally live elsewhere — this enum is fills only.
  enum Surface {
    /// **Layer 1 — chrome.** The Liquid Glass surface (tinted with
    /// ``MeterBarTheme/companionTint``). Use for window / panel shells,
    /// headers, and floating overlays — never for a content card. Preferred
    /// over constructing ``MeterBarCompanionSurface`` directly so the
    /// vocabulary stays the single entry point.
    static func chrome(
      radius: CGFloat = MeterBarTheme.companionShellRadius
    ) -> MeterBarCompanionSurface {
      MeterBarCompanionSurface(radius: radius)
    }

    /// **Layer 1 — chrome fallback.** The opaque fill glass collapses to under
    /// Reduce Transparency. Named so the fallback is deliberate and testable;
    /// consumed by ``MeterBarDetailBackground``.
    static let chromeOpaqueFallback = Color(nsColor: .windowBackgroundColor)

    /// **Layer 2 — content.** The single content-card fill, everywhere, in
    /// every transparency mode: a neutral translucent lift over the chrome
    /// behind it. Neutral because color belongs to provider/status indicators,
    /// not to surfaces. Translucent because an opaque fill punches a visibly
    /// different surface into the shell — in dark mode `controlBackgroundColor`
    /// is *darker* than the material around it, so cards read as recessed gray
    /// slabs instead of lifted content. This is a flat alpha wash, not
    /// vibrancy, so it stays correct under Reduce Transparency without a
    /// separate fallback token. Applied via
    /// ``SwiftUI/View/meterBarCardSurface(cornerRadius:)`` — the one source of
    /// truth for card fills.
    static let content = Color.adaptive(
      light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.55),
      dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08),
      lightHighContrast: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85),
      darkHighContrast: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14)
    )
  }

  // MARK: - Brand accents (semantic indicators only; adapt to light/dark)

  /// The dark half of every brand accent, named so something rendering
  /// *outside* an appearance can still reach it.
  ///
  /// `Color.adaptive` resolves against whatever appearance is current, and the
  /// share cards are rasterized by `ImageRenderer` into a fixed near-black PNG
  /// that gets posted onto someone else's timeline. That bitmap has no
  /// appearance to follow, and following the exporting Mac's would put
  /// light-mode accents — chosen for contrast against white — on a black card.
  /// `SocialCardPalette.provider(_:)` therefore pins these values directly,
  /// which only stays truthful as long as the adaptive tokens below are built
  /// from the same constants rather than from a second copy of them.
  enum BrandAccentDark {
    static let codex = NSColor(srgbRed: 100 / 255, green: 210 / 255, blue: 255 / 255, alpha: 1)
    static let claude = NSColor(srgbRed: 209 / 255, green: 134 / 255, blue: 101 / 255, alpha: 1)
    static let openai = NSColor(srgbRed: 106 / 255, green: 216 / 255, blue: 185 / 255, alpha: 1)
    static let openRouter = NSColor(srgbRed: 177 / 255, green: 159 / 255, blue: 255 / 255, alpha: 1)
    static let xai = NSColor(srgbRed: 108 / 255, green: 170 / 255, blue: 255 / 255, alpha: 1)
    static let kimiCode = NSColor(srgbRed: 255 / 255, green: 120 / 255, blue: 150 / 255, alpha: 1)
    static let zaiCodingPlan = NSColor(srgbRed: 240 / 255, green: 196 / 255, blue: 64 / 255, alpha: 1)
    static let githubCopilot = NSColor(srgbRed: 196 / 255, green: 203 / 255, blue: 226 / 255, alpha: 1)
    static let museCode = NSColor(srgbRed: 168 / 255, green: 176 / 255, blue: 255 / 255, alpha: 1)
    static let museApp = NSColor(srgbRed: 64 / 255, green: 156 / 255, blue: 255 / 255, alpha: 1)
    static let claudePlatform = NSColor(srgbRed: 226 / 255, green: 172 / 255, blue: 96 / 255, alpha: 1)
    static let antigravity = NSColor(srgbRed: 120 / 255, green: 190 / 255, blue: 255 / 255, alpha: 1)
  }

  static let codexAccent = Color.adaptive(
    light: NSColor(srgbRed: 0 / 255, green: 122 / 255, blue: 168 / 255, alpha: 1),
    dark: BrandAccentDark.codex
  )
  static let claudeAccent = Color.adaptive(
    light: NSColor(srgbRed: 176 / 255, green: 86 / 255, blue: 52 / 255, alpha: 1),
    dark: BrandAccentDark.claude
  )
  static let openaiAccent = Color.adaptive(
    light: NSColor(srgbRed: 16 / 255, green: 163 / 255, blue: 127 / 255, alpha: 1),
    dark: BrandAccentDark.openai
  )
  static let openRouterAccent = Color.adaptive(
    light: NSColor(srgbRed: 105 / 255, green: 82 / 255, blue: 188 / 255, alpha: 1),
    dark: BrandAccentDark.openRouter
  )
  static let xaiAccent = Color.adaptive(
    light: NSColor(srgbRed: 33 / 255, green: 103 / 255, blue: 209 / 255, alpha: 1),
    dark: BrandAccentDark.xai
  )
  static let kimiCodeAccent = Color.adaptive(
    light: NSColor(srgbRed: 196 / 255, green: 40 / 255, blue: 88 / 255, alpha: 1),
    dark: BrandAccentDark.kimiCode
  )
  static let zaiCodingPlanAccent = Color.adaptive(
    light: NSColor(srgbRed: 158 / 255, green: 118 / 255, blue: 0 / 255, alpha: 1),
    dark: BrandAccentDark.zaiCodingPlan
  )
  static let githubCopilotAccent = Color.adaptive(
    light: NSColor(srgbRed: 87 / 255, green: 96 / 255, blue: 122 / 255, alpha: 1),
    dark: BrandAccentDark.githubCopilot
  )
  static let museCodeAccent = Color.adaptive(
    light: NSColor(srgbRed: 72 / 255, green: 64 / 255, blue: 176 / 255, alpha: 1),
    dark: BrandAccentDark.museCode
  )
  static let museAppAccent = Color.adaptive(
    light: NSColor(srgbRed: 0 / 255, green: 88 / 255, blue: 204 / 255, alpha: 1),
    dark: BrandAccentDark.museApp
  )
  static let claudePlatformAccent = Color.adaptive(
    light: NSColor(srgbRed: 150 / 255, green: 96 / 255, blue: 24 / 255, alpha: 1),
    dark: BrandAccentDark.claudePlatform
  )
  static let antigravityAccent = Color.adaptive(
    light: NSColor(srgbRed: 28 / 255, green: 100 / 255, blue: 190 / 255, alpha: 1),
    dark: BrandAccentDark.antigravity
  )

  /// The app's own accent. Follows the user's system accent color.
  static let appAccent = Color.accentColor

  static let sidebarMenuTint = Color.adaptive(
    light: NSColor(srgbRed: 82 / 255, green: 108 / 255, blue: 118 / 255, alpha: 1),
    dark: NSColor(srgbRed: 112 / 255, green: 143 / 255, blue: 154 / 255, alpha: 1),
    lightHighContrast: NSColor(srgbRed: 50 / 255, green: 78 / 255, blue: 90 / 255, alpha: 1),
    darkHighContrast: NSColor(srgbRed: 145 / 255, green: 176 / 255, blue: 188 / 255, alpha: 1)
  )

  /// Glass tint for the popover / detail-panel shell. Deliberately hue-free:
  /// chrome carries no product color, so the neutral cards inside it read as
  /// the same surface system instead of gray slabs dropped into a teal window.
  /// Luminance matches the tint this replaced, so the shell keeps its weight.
  static let companionTint = Color.adaptive(
    light: NSColor(srgbRed: 0.64, green: 0.64, blue: 0.64, alpha: 0.16),
    dark: NSColor(srgbRed: 0.16, green: 0.16, blue: 0.16, alpha: 0.18),
    lightHighContrast: NSColor(srgbRed: 0.64, green: 0.64, blue: 0.64, alpha: 0.20),
    darkHighContrast: NSColor(srgbRed: 0.16, green: 0.16, blue: 0.16, alpha: 0.20)
  )

  // MARK: - Quota status (adapt to appearance + Increase Contrast)

  // Dark mode uses the system colours; light mode uses `StatusTextLight`, whose
  // darker shades stay readable as caption text on white.
  static let success = Color.adaptive(light: StatusTextLight.success.nsColor, dark: .systemGreen)
  // Orange (not yellow) keeps the amber "Tight" band visually distinct from
  // green/red at caption sizes (PR #33).
  static let warning = Color.adaptive(light: StatusTextLight.warning.nsColor, dark: .systemOrange)
  static let danger = Color.adaptive(light: StatusTextLight.danger.nsColor, dark: .systemRed)

  // MARK: - Pace overlay (drawn *over* a provider accent, so contrast is by luminance)

  /// The "ahead of pace" band in ``UsageBar``, mirroring the red deficit band.
  /// It sits on top of the accent fill rather than on the empty track, so plain
  /// ``success`` is unusable: Cursor (34,150,92) and OpenAI (16,163,127) are
  /// already green, and a green-on-green band disappears. Both steps are
  /// therefore *lighter* than every accent in their appearance — a mid mint over
  /// the mid-dark light accents, a near-white mint over the pastel dark ones —
  /// which also keeps the band distinct from the track on its other edge, so the
  /// fill's end stays readable. `UsageBarContrastTests` pins the margin.
  static let reserveBand = Color.adaptive(
    light: NSColor(srgbRed: 115 / 255, green: 209 / 255, blue: 143 / 255, alpha: 1),
    dark: NSColor(srgbRed: 184 / 255, green: 250 / 255, blue: 204 / 255, alpha: 1),
    lightHighContrast: NSColor(srgbRed: 146 / 255, green: 232 / 255, blue: 172 / 255, alpha: 1),
    darkHighContrast: NSColor(srgbRed: 208 / 255, green: 255 / 255, blue: 222 / 255, alpha: 1)
  )

  /// Casing drawn on both sides of the pace marker's colored core. The marker
  /// lands *inside* the fill whenever the user is ahead of pace, so the core
  /// alone has no guaranteed contrast against the accent underneath it; the
  /// casing supplies it in the one direction every accent leaves open — light on
  /// the dark light-appearance accents, dark on the pale dark-appearance ones.
  static let paceMarkerCasing = Color.adaptive(
    light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
    dark: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
  )

  static let glassCardStroke = Color.adaptive(
    light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.08),
    dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10),
    lightHighContrast: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.16),
    darkHighContrast: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.20)
  )

  static func accent(for service: ServiceType) -> Color {
    switch service {
    case .claudeCode:
      return claudeAccent
    case .codexCli:
      return codexAccent
    case .openRouter:
      return openRouterAccent
    case .xai:
      return xaiAccent
    case .kimiCode:
      return kimiCodeAccent
    case .zaiCodingPlan:
      return zaiCodingPlanAccent
    case .githubCopilot:
      return githubCopilotAccent
    case .museCode:
      return museCodeAccent
    case .museApp:
      return museAppAccent
    case .claudePlatform:
      return claudePlatformAccent
    case .antigravity:
      return antigravityAccent
    }
  }

  static func accent(for provider: ApiProvider) -> Color {
    switch provider {
    case .anthropic:
      return claudeAccent
    case .openai:
      return openaiAccent
    }
  }

  static func quotaStatusColor(percentLeft: Int) -> Color {
    QuotaBand.forPercentLeft(percentLeft).color
  }

  // MARK: - Motion (shared animation vocabulary)

  /// The single place MeterBar's animation curves and structural-swap
  /// transitions live. Views reach for these tokens instead of hand-rolling
  /// `.snappy`/`.smooth`/`.easeInOut` so motion stays consistent and Reduce
  /// Motion is honored in one spot. Drive `.animation(_, value:)` off a
  /// *structural* key for the transitions; value ticks (a number rolling on a
  /// refresh) are handled separately by `.contentTransition(.numericText())`.
  enum Motion {
    /// Row expand/collapse and other quick toggles.
    static let quick: Animation = .snappy(duration: 0.18)

    /// In-place status/day disclosure rows (same feel as `quick`, named for intent).
    static let disclosure: Animation = .snappy(duration: 0.18)

    /// Content swaps, status-text changes, `glassEffectID` morphs, and the
    /// popover/card structural state swaps.
    static let standard: Animation = .smooth(duration: 0.32)

    /// Window resize / panel fade.
    static let panel: Animation = .smooth(duration: 0.22)

    // Menu-chrome (AppKit NSPanel) durations, in seconds — used with
    // NSAnimationContext for show/hide/resize. Kept short so the menu bar still
    // feels instant while frame/alpha changes read as a glide, not a snap.
    /// Popover/detail frame resize (expand/collapse, provider appearing).
    static let panelResize: TimeInterval = 0.2
    /// Fade in when a panel is ordered front.
    static let panelFadeIn: TimeInterval = 0.15
    /// Fade out before a panel is ordered out.
    static let panelFadeOut: TimeInterval = 0.12
    /// Status-item alpha change for the parse-health attention state.
    static let statusItemAlpha: TimeInterval = 0.2

    /// Numeric-text rolls and progress-bar fills reacting to a refresh.
    static let standardCurve: Animation = .smooth(duration: 0.35)

    /// Icon/state swaps (chevrons, symbol replace, spinner crossfade).
    static let snappyCurve: Animation = .smooth(duration: 0.22)

    /// Card content swaps (loading / loaded / empty): the outgoing branch softens
    /// out as the incoming one resolves in, no positional jump.
    static let cardPhase = AnyTransition(.blurReplace)

    /// Tiles entering/leaving the popover column: fade while sliding from the top
    /// edge so cards slide+fade rather than pop in place.
    static let popoverTile: AnyTransition = .opacity.combined(with: .move(edge: .top))

    /// Returns `base`, or `nil` under Reduce Motion (an instant, motion-free
    /// update). Plugs straight into `withAnimation(_:)` / `.animation(_:value:)`.
    static func resolve(_ base: Animation, reduceMotion: Bool) -> Animation? {
      reduceMotion ? nil : base
    }

    /// Quicker icon/state-swap curve, or `nil` under Reduce Motion.
    static func snappy(reduceMotion: Bool) -> Animation? {
      reduceMotion ? nil : snappyCurve
    }
  }
}

extension QuotaBand {
  /// Appearance-adaptive color for the band (single place where severity
  /// maps to color, shared by every surface).
  var color: Color {
    switch self {
    case .healthy: return MeterBarTheme.success
    case .tight: return MeterBarTheme.warning
    case .critical, .exhausted: return MeterBarTheme.danger
    }
  }
}

extension UsageStatus {
  /// The same map as `QuotaBand.color`, reached from the shared widget vocabulary
  /// rather than from a band. The widget preview used to carry its own private
  /// `.green`/`.orange`/`.red` switch, so a theme change moved every card and
  /// left the preview behind.
  var color: Color {
    switch self {
    case .good: return MeterBarTheme.success
    case .warning: return MeterBarTheme.warning
    case .critical: return MeterBarTheme.danger
    }
  }
}

struct MeterBarDetailBackground: View {
  @Environment(\.accessibilityReduceTransparency)
  private var reduceTransparency
  @Environment(\.meterBarThemeTokens)
  private var themeTokens

  var body: some View {
    Group {
      if let themeTokens {
        // The chosen palette's ground, full-bleed like the material it replaces.
        themeTokens.ground.color
      } else if reduceTransparency {
        // Opaque fallback fills the whole window, bar region included.
        MeterBarTheme.Surface.chromeOpaqueFallback
      } else {
        // Plain material, full-bleed through the hidden toolbar's safe area so
        // AppKit never exposes a separate titlebar strip. No accent wash: a
        // product-tinted window around neutral content cards is two surface
        // systems fighting, and color here belongs to status indicators only.
        Color.clear
          .background(.regularMaterial)
      }
    }
    .ignoresSafeArea()
  }
}

struct MeterBarCompanionSurface: View {
  var radius: CGFloat = MeterBarTheme.Radius.shell

  var body: some View {
    Color.clear
      .glassEffect(
        .regular.tint(MeterBarTheme.companionTint),
        in: .rect(cornerRadius: radius, style: .continuous)
      )
  }
}

/// Which fill a `DashboardTile` draws. The menu-bar popover has no shell behind
/// its cards, so each one is its own glass surface; everywhere else a tile is a
/// neutral wash over the chrome it sits on.
enum MeterBarTileSurface {
  case content
  case glass
}

private struct MeterBarTileSurfaceKey: EnvironmentKey {
  static let defaultValue: MeterBarTileSurface = .content
}

extension EnvironmentValues {
  var meterBarTileSurface: MeterBarTileSurface {
    get { self[MeterBarTileSurfaceKey.self] }
    set { self[MeterBarTileSurfaceKey.self] = newValue }
  }
}

extension View {
  /// The free-standing glass card: its own Liquid Glass surface, for use inside a
  /// `GlassEffectContainer` where neighbours blend as they come close.
  func meterBarGlassCard(cornerRadius: CGFloat = MeterBarTheme.Radius.card) -> some View {
    glassEffect(
      .regular.tint(MeterBarTheme.companionTint),
      in: .rect(cornerRadius: cornerRadius, style: .continuous)
    )
  }

  func meterBarCardSurface(cornerRadius: CGFloat = MeterBarTheme.Radius.card) -> some View {
    modifier(MeterBarCardSurfaceModifier(cornerRadius: cornerRadius))
  }

  /// The MeterBar switch. AppKit's default switch is noticeably taller than the
  /// segmented controls, steppers, and popup buttons it sits beside in Settings,
  /// so every switch here is `.small`. Three call sites already did this by hand
  /// while the rest kept the oversized default — one modifier so they cannot
  /// drift apart again.
  func meterBarSwitch() -> some View {
    toggleStyle(.switch).controlSize(.small)
  }

  /// Micro-motion for a numeric `Text` that changes on refresh: the digits roll
  /// via `.numericText()` instead of snapping. `value` is what the caller wants
  /// the transition to key off (usually the underlying number or its formatted
  /// string); when it changes, the animation transaction drives the content
  /// transition. Collapses to an instant update under Reduce Motion.
  func numericRefreshTransition(value: some Equatable, reduceMotion: Bool) -> some View {
    contentTransition(.numericText())
      .animation(
        MeterBarTheme.Motion.resolve(MeterBarTheme.Motion.standardCurve, reduceMotion: reduceMotion),
        value: value
      )
  }
}

private struct MeterBarCardSurfaceModifier: ViewModifier {
  let cornerRadius: CGFloat

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

    // Every content card funnels through here. The neutral translucent fill
    // follows the active appearance and accessibility contrast without a
    // product-color wash, and lets the chrome behind it read through so cards
    // lift off the shell rather than punching an opaque hole in it. A hairline
    // provides the boundary without shadows or a second glass layer.
    content
      .background(MeterBarTheme.Surface.content, in: shape)
      .overlay {
        shape.strokeBorder(MeterBarTheme.glassCardStroke, lineWidth: 1)
      }
  }
}

extension Color {
  /// An appearance-adaptive color backed by a dynamic `NSColor`, resolving the
  /// correct value for light / dark (and optionally high-contrast) appearances.
  static func adaptive(
    light: NSColor,
    dark: NSColor,
    lightHighContrast: NSColor? = nil,
    darkHighContrast: NSColor? = nil
  ) -> Color {
    Color(
      nsColor: NSColor(name: nil) { appearance in
        switch appearance.bestMatch(from: [
          .aqua, .darkAqua,
          .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
        ]) {
        case .darkAqua: return dark
        case .accessibilityHighContrastAqua: return lightHighContrast ?? light
        case .accessibilityHighContrastDarkAqua: return darkHighContrast ?? dark
        default: return light
        }
      })
  }
}
