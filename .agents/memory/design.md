---
last_verified: 2026-12-11
status: active
---

# Design

Native macOS 26 utility. It should feel like Mail / Finder / System Settings: native containers, system materials, semantic colors, restrained accent.

## Surfaces

- Menu bar popover: immediate quota health, refresh, dashboard.
- Companion window: limits, costs, settings on `NavigationSplitView`.

Keep both lean. No decorative heroes, no nested-card theater, no copy that does not change a decision.

## Themes, not glass

Since 2026-12-11 the popover, hover cards, floating tiles and dashboard background are opaque palette colours, not Liquid Glass. The user picks Light, Dark or System and a palette (Indigo default, Graphite, Ocean, Forest, Rose) in Settings > General > Appearance. Views read `meterBarThemeTokens` (ground, surface, raised, ink, mute, accent) and fall back to the old system surfaces when it is unset. Never hard-code a palette colour in a view; add a token. See [decisions.md](decisions.md).

## Shape and hierarchy

- Concentric corners: `Radius.shell` (24) minus the popover inset (`Spacing.md`, 12) equals `Radius.card` (12). Change one, change the others.
- Popover is **Fill** (2026-12-11): a row of vials dealt by `FillVialLayout` (large for 1–3, one row up to 6, a Refilling strip past 6). Each vial is an equal-height soft tile (2026-12-18): account name and one short outlook ("Out Fri 6p", "On pace", "Refilling") under the vial. The logo names the provider; plan, the other window and the full outlook go in the tooltip and VoiceOver. A hovered or open tile lifts to the raised fill with a provider-accent edge; a tile with nothing to open stays flat. Dim exhausted vials and show the refill countdown once inside each vial. Reveal banked resets only on selection. A selected blocked account with credits uses `ProviderStatusCard` for confirmation.
- Stay awake, Status, Refresh and Dashboard are four identical pills pinned in the bottom `safeAreaInset` (`PopoverActionPills`). `chromeHeight` is their height.
- Every figure names its direction: "52% left" / "48% used", never a bare percent. A bare number beside a ring was misread as usage.
- Right-click a tile: "Add to desktop as widget…" (macOS cannot place widgets itself; it explains the widget gallery and reloads timelines), "Float on screen" (an always-on-top panel, persisted, restored at launch), then the card commands.
- Hover cards are separate surfaces (`HoverCardSurface`), never nested inside another card.
- Hover details grow within the available screen height independently of the main popover cap. One shared viewport scrolls only overflowing content, so the final footer stays reachable.
- Usage hovers end with one compact footer: Extra usage and its read-only switch on the left, service health and its status-page link on the right, using the popover status monitor. Either side can appear alone; omit the footer when neither exists. Peak/off-peak information remains above it.
- Labels, section headers, table column headers and status chips are sentence case, never `.uppercased()` / `.textCase(.uppercase)`. Share-card artwork is the exception.

## Color

Semantic system colors. Never fixed graphite hex.

Custom colors are provider accents, quota status, and the palette tokens in `AppTheme.swift`. Provider accents fill vials, glyphs and chips; palette tokens paint surfaces. Large metrics use the palette ink.

## Type and layout

System SF via SwiftUI font APIs. Regular or heavier on materials. Letter spacing zero. Do not scale type with viewport width.

- Companion: native `NavigationSplitView` sidebar `List`; content `ScrollView` ~22px padding.
- Settings: `Form` + `.formStyle(.grouped)`.
- Popover: one tile overview, not a tab strip.
- Usage bars are remaining-mode: full bar = 100% left. Red segment is the quota that should still exist if usage were on pace.

## Controls

SF Symbols for generic icons. Brand logos only via `ProviderLogoView`. Native button/toggle/field styles. At most one tinted / `.glassProminent` primary action. `ContentUnavailableView` for empty/error. Refresh in the toolbar. Gate retained animation on `accessibilityReduceMotion`.

Disabled providers stop fetching, leave popover and dashboard, leave the menu-bar percentage, and leave local cost estimates.

## Don’t

Force a color scheme the user did not pick. Glass content cards. Generic SF provider icons when a logo exists. Web/shadcn/React. Heavy filesystem scans on first window presentation.
