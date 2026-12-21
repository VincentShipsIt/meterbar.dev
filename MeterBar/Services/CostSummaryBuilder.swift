import Foundation
import MeterBarShared
import os

/// Runs the per-provider scanners and folds their windows into the published
/// `CostSummary`. Split out of `CostTracker` (audit C1d) so the summary shape
/// can be exercised without an `ObservableObject`.
enum CostSummaryBuilder {
    /// A summary plus whether the refresh that produced it saw the whole corpus.
    nonisolated struct CostSummaryScan: Sendable {
        let summary: CostSummary

        /// The providers whose corpus still has unread files, because the budget
        /// ran out or the refresh was cancelled. The summary is correct as far
        /// as it goes — every number in it comes from bytes actually accounted
        /// for — but it is not yet the whole corpus.
        ///
        /// Named per provider rather than as one flag so the caller can pair
        /// each with that provider's own persist outcome; see
        /// `CostTracker.shouldRunAnotherSlice`.
        let deferredProviders: Set<CostScanProvider>

        var isComplete: Bool { deferredProviders.isEmpty }

        init(summary: CostSummary, deferredProviders: Set<CostScanProvider> = []) {
            self.deferredProviders = deferredProviders
            self.summary = summary.recordingLocalScanCompletion(deferredProviders.isEmpty)
        }
    }

    /// One budgeted slice of the corpus scan.
    ///
    /// Reads only what `session`'s budget allows, resuming each transcript from
    /// the byte offset the last slice committed. Files it does not reach still
    /// contribute their cached totals, so the summary is
    /// complete-as-of-what-has-been-read from the very first slice rather than
    /// only after the last one.
    ///
    /// The published summary is the visible period only. Lifetime totals used
    /// to force a walk of every archived transcript; they are no longer filled.
    ///
    /// `enabledProviders` is a set rather than one `Bool` per provider, so the
    /// order at the call site carries no meaning and another provider does not
    /// lengthen the argument list.
    ///
    /// `logHome` is the home directory Antigravity and Muse Code logs sit under.
    /// Both use fixed locations with no account list, so tests inject a home.
    ///
    /// `usageLedger` carries the providers that have no corpus to scan at all.
    /// OpenRouter, GitHub Copilot and Claude Platform publish a running spend
    /// counter and no session log, so their rows come from MeterBar's own poll history rather than from disk —
    /// see `ProviderUsageLedger`. It arrives pre-filtered to the enabled
    /// services (there is no `CostScanProvider` case to test against, and adding
    /// one would drag a poll into the byte-offset deferral machinery it has no
    /// use for).
    ///
    /// `baseline` is the last summary from a completed scan. A provider whose
    /// logs could not all be listed keeps its rows from there: what is still
    /// readable is an undercount, and publishing it would replace a fuller total
    /// with a lower one (issue #724).
    nonisolated static func makeScan(
        days: Int,
        enabledProviders: Set<CostScanProvider>,
        claudeAccounts: [ClaudeCodeAccount],
        grokAccounts: [GrokAccount],
        session: CostScanSession,
        claudeProjectRoots: [URL]? = nil,
        logHome: URL = URL(fileURLWithPath: ServiceSupport.realHomeDirectory(), isDirectory: true),
        usageLedger: ProviderUsageLedger = ProviderUsageLedger(),
        baseline: CostSummary? = nil
    ) -> CostSummaryScan {
        var scan = ScanWindows(
            period: CostScanResult(),
            lifetime: CostScanResult(),
            cutoff: session.cutoff
        )

        var incompleteListings: [CostSummary.IncompleteListing] = []

        // An exhaustive switch, so a new `CostScanProvider` case cannot compile
        // without being read here.
        for provider in CostScanProvider.allCases where enabledProviders.contains(provider) {
            var result = CostScanResult()
            switch provider {
            case .claude:
                let roots = claudeProjectRoots ?? ClaudeCostScanner.projectRoots(accounts: claudeAccounts)
                let claude = ClaudeCostScanner.scanRoots(roots, session: session)
                result.append(ClaudeCostScanner.makeCost(from: claude.period, windowStart: session.cutoff))
                result.record(claude.period.pricing)
            case .codex:
                let codex = CodexCostScanner.scanSessions(session: session)
                result.append(CodexCostScanner.makeCost(from: codex.period))
                result.record(codex.period.pricing)
            case .grok:
                // No `record(...)` pass: Grok bills each turn itself, so its
                // rows are never priced from the local table and have no
                // provenance to report.
                let roots = GrokCostScanner.sessionRoots(accounts: grokAccounts)
                let grok = GrokCostScanner.scanRoots(roots, session: session)
                result.append(GrokCostScanner.makeCost(from: grok.period))
            case .antigravity:
                let antigravity = AntigravityCostScanner.scan(
                    AntigravityCostScanner.logRoots(home: logHome),
                    session: session
                )
                result.append(AntigravityCostScanner.makeCost(from: antigravity.period))
                result.record(antigravity.period.pricing)
            case .muse:
                let muse = MuseCostScanner.scanRoots(MuseCostScanner.sessionRoots(home: logHome), session: session)
                result.append(MuseCostScanner.makeCost(from: muse.period))
                result.record(muse.period.pricing)
            }

            if session.incompletelyListedProviders.contains(provider) {
                let carried = baseline?.lastCompleteResult(for: provider.service, periodDays: days)
                incompleteListings.append(CostSummary.IncompleteListing(
                    provider: provider.service,
                    totals: carried == nil ? .partial : .lastComplete
                ))
                result = carried ?? result
            }
            scan.period.merge(result)
        }

        // No pricing pass either: these totals arrive already denominated in
        // dollars by the provider, so no local rate priced them and there is no
        // provenance to report. Providers denominated in requests never reach
        // here — `usdProviders` is the guard, and it is the only one between a
        // Cursor request count and `estimatedCostUSD`.
        for provider in usageLedger.usdProviders {
            scan.period.append(
                ProviderUsageCostBuilder.makeCost(
                    from: usageLedger,
                    provider: provider,
                    windowStart: session.cutoff
                )
            )
        }

        // Events older than every entry in the table were priced at the oldest
        // known rate — a documented guess, so say so rather than let it pass as
        // a verified figure (issue #339). Private because the note names models
        // read from the user's logs.
        if let note = scan.period.pricing.diagnosticNote {
            AppLog.cost.warning("Pricing table gap: \(note, privacy: .private)")
        }

        let costs = scan.period.costs
        return CostSummaryScan(
            summary: CostSummary(
                costs: costs,
                totalCostUSD: costs.reduce(0) { $0 + $1.estimatedCostUSD },
                totalTokens: costs.reduce(0) { $0 + $1.totalTokens },
                periodDays: days,
                dailyUsage: scan.period.dailyUsage.sorted { $0.date < $1.date },
                hourlyUsage: scan.period.hourlyUsage.sorted { lhs, rhs in
                    if lhs.date != rhs.date { return lhs.date < rhs.date }
                    return lhs.provider.rawValue < rhs.provider.rawValue
                },
                lifetime: nil,
                pricing: scan.period.pricing.isEmpty ? nil : scan.period.pricing
            ).recordingIncompleteListings(incompleteListings),
            deferredProviders: session.deferredProviders
        )
    }
}

nonisolated extension CostSummary {
    /// `provider`'s rows from this summary, when they are a complete total a
    /// later scan of the same window can fall back to.
    ///
    /// `nil` when the provider has no rows here, when they were themselves short
    /// (`.partial`), or when they predate the current daily-row format: carrying
    /// those forward would ask for a backfill on every refresh that an
    /// unreadable folder can never satisfy.
    fileprivate func lastCompleteResult(for provider: ServiceType, periodDays: Int) -> CostScanResult? {
        guard self.periodDays == periodDays,
              localScanCompletion != .incomplete,
              !incompleteListings.contains(where: { $0.provider == provider && $0.totals == .partial }) else {
            return nil
        }
        let costs = costs.filter { $0.provider == provider }
        let dailyUsage = dailyUsage.filter { $0.provider == provider }
        guard !costs.isEmpty, dailyUsage.allSatisfy(\.hasCurrentFormat) else { return nil }
        return CostScanResult(
            costs: costs,
            dailyUsage: dailyUsage,
            hourlyUsage: (hourlyUsage ?? []).filter { $0.provider == provider },
            // The pre-table event count covers the whole summary and cannot be
            // split by provider. The verification dates and the names of
            // estimated models cannot either, but carrying them only adds a caveat.
            pricing: PricingProvenance(
                verificationDates: pricing?.verificationDates ?? [],
                estimatedModels: pricing?.estimatedModels ?? []
            )
        )
    }
}
