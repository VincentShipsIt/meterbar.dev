import Foundation
import MeterBarShared

/// What one vial in the Fill popover says, worked out from a snapshot with no
/// SwiftUI attached so every rule is directly assertable.
///
/// A vial's fill height is the share of quota left. The dashed marker is where
/// even pace would put the level right now, so a fill below the marker is
/// burning faster than the window allows. An exhausted account is a hollow
/// vial (or, past six vials, a chip) that counts down to its refill.
struct FillVialContent: Equatable, Identifiable {
    enum State: Equatable {
        /// A measured percentage. `evenPaceLeft` is the share that would be
        /// left at even pace, when the window's length and reset are known.
        case measured(fractionLeft: Double, evenPaceLeft: Double?)
        /// Exhausted, back at `resetAt`.
        case refilling(resetAt: Date)
        /// No percentage to draw: a currency remainder or a status word.
        case unmeasured
    }

    let id: String
    let service: ServiceType
    let providerName: String
    /// The account ("genfeedai", "shipshitdev").
    let title: String
    /// The plan ("Ultra", "Pro Lite"), which tells same-named accounts apart.
    let planLabel: String?
    let state: State
    let windowTitle: String?
    let companion: PopoverTileContent.WindowChip?
    /// Whole-number percent left for a measured or refilling vial.
    let percentLeft: Int?
    /// "52% left", "$4.10 left", or a status word. Spoken and shown on chips.
    let headline: String
    /// "Out by Fri 10 PM", "Lasts until reset" for a running window.
    let caption: String?
    /// The same outlook cut to fit under a vial: "Out Fri 6p", "On pace",
    /// "Refilling". The full wording is in the tooltip and VoiceOver.
    let shortOutlook: String?
    /// True when `caption` warns that the window runs dry before it resets.
    let isShortfall: Bool
    /// "3h 7m" until a refilling vial is back.
    let countdown: String?
    /// "Fri 11:49 AM", when a refilling vial is back.
    let refillClock: String?
    /// Why the account shows a status word instead of numbers (for example
    /// the reason its last refresh failed). Shown on hover.
    let detail: String?

    init(snapshot: ProviderSnapshot, now: Date = Date(), locale: Locale = .current) {
        let tile = PopoverTileContent(snapshot: snapshot, now: now)
        id = snapshot.id
        service = snapshot.service
        // A Cursor-only xAI snapshot has no Grok account.
        providerName = snapshot.service == .xai && snapshot.accountID != nil ? "Grok" : snapshot.service.shortName
        title = tile.title
        planLabel = tile.planLabel
        detail = snapshot.authNotice?.detail

        let primary = snapshot.presentationPrimaryLimit(now: now)
        windowTitle = tile.windowTitle
        // Use the tile's filtered readings so stale and signed-out accounts
        // cannot expose cached numbers. Model-specific pools stay in details.
        companion = tile.otherWindows.first { chip in
            snapshot.limits.contains { $0.id == chip.id && $0.isProviderBlocking }
        }

        if snapshot.hasExhaustedLimit, snapshot.showsQuotaReset,
           let reset = primary?.usageLimit.resetTime, reset > now {
            let remaining = UsageDurationText.short(seconds: reset.timeIntervalSince(now))
            state = .refilling(resetAt: reset)
            percentLeft = 0
            headline = tile.headline
            caption = nil
            shortOutlook = "Refilling"
            isShortfall = false
            countdown = remaining
            refillClock = Self.clock(reset, locale: locale)
            return
        }

        countdown = nil
        refillClock = nil
        headline = tile.headline
        caption = tile.outlook
        isShortfall = tile.outlookIsShortfall
        if let percent = tile.percentLeft, let fraction = tile.fractionLeft {
            percentLeft = percent
            shortOutlook = primary.flatMap { Self.shortOutlook(for: $0.usageLimit, now: now, locale: locale) }
            state = .measured(
                fractionLeft: fraction,
                evenPaceLeft: primary.flatMap { Self.evenPaceLeft(for: $0.usageLimit, now: now) }
            )
        } else {
            percentLeft = nil
            shortOutlook = nil
            state = .unmeasured
        }
    }

    /// The account and its plan, as one line: "Work · Max". Chips show it, and
    /// VoiceOver reads it for a vial so two accounts of one provider differ.
    var displayTitle: String {
        [title, planLabel].compactMap { $0 }.joined(separator: " · ")
    }

    var accountName: String? {
        let isBlank = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return isBlank || title == service.shortName || title == providerName ? nil : title
    }

    /// The one name under a vial. The logo already names the provider, so the
    /// provider name only stands in when the account has none of its own.
    var vialName: String { accountName ?? providerName }

    /// Everything the vial leaves out, one fact per line.
    var hoverText: String {
        let other = companion.map { "\($0.title): \($0.valueText)" }
        let outlook = countdown.map { "Back in \($0)" } ?? caption
        return [vialLabel, other, outlook, detail].compactMap { $0 }.joined(separator: "\n")
    }

    var vialLabel: String {
        [providerName, accountName, planLabel].compactMap { $0 }.joined(separator: " · ")
    }

    var accessibilityValue: String {
        let other = companion.map { "\($0.title), \($0.valueText)" }
        let outlook = countdown.map { "Back in \($0)" } ?? caption
        return [windowTitle, headline, outlook, other].compactMap { $0 }.joined(separator: ", ")
    }

    var opacity: Double {
        if case .measured(let fraction, _) = state, fraction == 0 { return 0.6 }
        return isRefilling ? 0.6 : 1
    }

    var isRefilling: Bool {
        if case .refilling = state { return true }
        return false
    }

    var isMeasured: Bool {
        if case .measured = state { return true }
        return false
    }

    /// The share that even pace would leave now: the share of the window still
    /// to run. `nil` without a reset time and window length.
    static func evenPaceLeft(for limit: UsageLimit, now: Date) -> Double? {
        guard let reset = limit.resetTime, let window = limit.windowSeconds, window > 0 else { return nil }
        return min(1, max(0, reset.timeIntervalSince(now) / window))
    }

    static func shortOutlook(for limit: UsageLimit, now: Date, locale: Locale) -> String? {
        if let runway = RunwayContent(limit: limit, now: now) {
            return runway.emptyAt.map { "Out \(shortClock($0, locale: locale))" } ?? "On pace"
        }
        guard !limit.isAtLimit, let reset = limit.resetTime, reset > now else { return nil }
        // The largest unit only: "2d 3h" does not fit a compact vial.
        let duration = UsageDurationText.short(seconds: reset.timeIntervalSince(now))
        return duration.split(separator: " ").first.map { "Resets \($0)" }
    }

    /// "Fri 6p": the hour with a narrow day period set tight against it.
    private static func shortClock(_ date: Date, locale: Locale) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).hour(.defaultDigits(amPM: .narrow)).locale(locale))
            .replacingOccurrences(of: #"(?<=\d)\s+(?=\p{L}$)"#, with: "", options: .regularExpression)
    }

    static func clock(_ date: Date, locale: Locale) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).hour().minute().locale(locale))
    }
}

/// How the Fill popover deals its vials as the account count grows.
///
/// - 1 to 3 vials: large vials.
/// - 4 to 6: one row; exhausted accounts stay as hollow vials.
/// - 7 or more: accounts that can take work keep their vials, and exhausted
///   ones collapse into a "Refilling" strip of chips, so the popover stops
///   growing taller with every account added.
///
/// Group vials by provider in order of their lowest measured share left.
/// Within each group, refills follow measured accounts, soonest back first.
enum FillVialLayout {
    enum Size: Equatable {
        case single
        case pair
        case triple
        case regular
        case compact
    }

    struct Plan: Equatable {
        let vialIDs: [String]
        let refillingChipIDs: [String]
        let otherChipIDs: [String]
        let size: Size
        /// Vials per row.
        let columns: Int
    }

    /// The most vials one row holds, and the count past which exhausted
    /// accounts leave the row for the strip.
    static let maxVialsPerRow = 6

    static func plan(for items: [FillVialContent]) -> Plan {
        let measured = items.enumerated()
            .filter { $0.element.isMeasured }
            .sorted { lhs, rhs in
                let left = lhs.element.percentLeft ?? 0
                let right = rhs.element.percentLeft ?? 0
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .map(\.element)
        let refilling = items.enumerated()
            .compactMap { offset, item -> (offset: Int, item: FillVialContent, reset: Date)? in
                guard case let .refilling(resetAt) = item.state else { return nil }
                return (offset, item, resetAt)
            }
            .sorted { $0.reset == $1.reset ? $0.offset < $1.offset : $0.reset < $1.reset }
            .map(\.item)
        let others = items.filter { $0.state == .unmeasured }.map(\.id)

        let collapses = measured.count + refilling.count > maxVialsPerRow && !measured.isEmpty
        let vials = collapses ? measured : measured + refilling
        let groups = Dictionary(grouping: vials, by: \.service)
        var seen = Set<ServiceType>()
        let providers = vials.map(\.service).filter { seen.insert($0).inserted }
        return Plan(
            vialIDs: providers.flatMap { groups[$0, default: []].map(\.id) },
            refillingChipIDs: collapses ? refilling.map(\.id) : [],
            otherChipIDs: others,
            size: size(forVialCount: vials.count),
            columns: max(1, min(vials.count, maxVialsPerRow))
        )
    }

    static func size(forVialCount count: Int) -> Size {
        switch count {
        case ...1: .single
        case 2: .pair
        case 3: .triple
        case 4, 5: .regular
        default: .compact
        }
    }
}
