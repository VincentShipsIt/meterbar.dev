import Foundation
import MeterBarShared

/// Cheap disk-evidence probe backing `CostSummary`'s "already scanned" gate
/// (issue #517).
///
/// The gate used to trust `lastScanDate` for the rest of the calendar day —
/// so a scan at 12:55 permanently froze the sparkline even after hundreds of
/// megatokens landed at 15:11, because "a scan ran today" is not the same
/// claim as "the cache is current." This probe answers the real question:
/// has anything on disk changed since the last scan?
///
/// Issue #545: the walk below prunes by directory modification date before
/// touching a single file, and its caller (`CostTracker.evidenceOfNewTranscripts`)
/// runs it off the main actor — the popover's own `.task` used to block on a
/// full ~10 GB / ~10k-file corpus walk because this ran synchronously inside
/// `MainActor.run`.
nonisolated enum CostScanFreshnessProbe {
    /// Whether any enabled provider's transcripts changed after `lastScanDate`.
    ///
    /// Resolves the same roots each provider's scanner would, so this is the probe
    /// `CostTracker.refreshMissingDaysInBackground` hands to
    /// `CostTracker.evidenceOfNewTranscripts`. Callers are expected to run
    /// this off the main actor; it does no actor hopping itself so it stays
    /// trivially callable from a plain background queue.
    ///
    /// The account lists arrive as values captured on the main actor rather
    /// than being read from `ClaudeCodeAccountStore` / `GrokAccountStore`
    /// here: those stores are main-actor state that Settings can mutate while
    /// this walk runs on the scan queue.
    ///
    /// - Returns: `true`/`false` when every enabled provider's roots could be
    ///   walked in full; `nil` when at least one could not (an unreadable
    ///   directory) — callers fall back to a time-based staleness threshold
    ///   in that case.
    static func hasNewTranscripts(
        since lastScanDate: Date,
        enabledServices: Set<ServiceType>,
        claudeAccounts: [ClaudeCodeAccount],
        grokAccounts: [GrokAccount],
        logHome: URL = URL(fileURLWithPath: ServiceSupport.realHomeDirectory(), isDirectory: true)
    ) -> Bool? {
        let providers = CostScanProvider.allCases.filter { enabledServices.contains($0.service) }
        guard !providers.isEmpty else { return false }

        var sawIncompleteWalk = false
        for provider in providers {
            let roots = roots(
                for: provider,
                claudeAccounts: claudeAccounts,
                grokAccounts: grokAccounts,
                logHome: logHome
            )
            if !roots.isComplete { sawIncompleteWalk = true }
            let evidence = hasNewTranscripts(
                in: roots.urls,
                since: lastScanDate,
                fileNames: fileNames(for: provider),
                prunesUnchangedDirectories: prunesUnchangedDirectories(for: provider)
            )
            switch evidence {
            case .some(true):
                return true
            case .some(false):
                continue
            case nil:
                sawIncompleteWalk = true
            }
        }
        return sawIncompleteWalk ? nil : false
    }

    /// The root-walking half of the probe, kept separate from provider/account
    /// resolution so it is testable against a temp directory instead of the
    /// developer's real `~/.claude` / `~/.codex` / `~/.grok`.
    ///
    /// - Returns: `true` when a root holds a file modified after `date`,
    ///   `false` when every root was walked in full and none did, `nil` when
    ///   a root could not be walked (an unreadable directory, or one whose
    ///   existence could not be checked) — the caller
    ///   cannot tell whether that root is hiding new evidence.
    static func hasNewTranscripts(
        in roots: [URL],
        since date: Date,
        fileNames: Set<String>? = nil,
        prunesUnchangedDirectories: Bool = true
    ) -> Bool? {
        var sawIncompleteWalk = false
        for root in roots {
            guard CostScanFileSystem.isLocalDirectory(root) else {
                if CostScanFileSystem.isUncheckable(root) { sawIncompleteWalk = true }
                continue
            }
            switch walk(
                root,
                since: date,
                fileNames: fileNames,
                prunesUnchangedDirectories: prunesUnchangedDirectories
            ) {
            case .foundEvidence:
                return true
            case .noEvidence:
                continue
            case .incomplete:
                sawIncompleteWalk = true
            }
        }
        return sawIncompleteWalk ? nil : false
    }

    private enum WalkOutcome {
        /// A `.jsonl` modified at or after `date` was found — the caller can
        /// stop looking at every other root too.
        case foundEvidence
        /// The whole subtree was walked and nothing qualified.
        case noEvidence
        /// Part of the tree could not be walked (an unreadable directory, or
        /// a file whose modification date could not be read), so this root
        /// cannot vouch for `.noEvidence`.
        case incomplete
    }

    /// Walks `root` for the first `.jsonl` modified at or after `date`,
    /// pruning by directory modification date before stat-ing a single file
    /// (issue #545).
    ///
    /// A directory's own `contentModificationDate` only moves when an entry
    /// is added, removed, or renamed directly inside it — appending to an
    /// already-existing file never touches its parent's mtime, on APFS or
    /// any other filesystem this app runs on. So a directory untouched since
    /// `date` cannot have *gained* a transcript since `date`, and its whole
    /// subtree — however large — is skipped with `skipDescendants()` before
    /// a single file inside it is opened or stat'd. That is precisely the
    /// "worst when idle" case the bug report describes: nothing on disk is
    /// changing, so nothing needs a stat.
    ///
    /// What this does **not** catch: an existing, still-open transcript that
    /// keeps growing without any sibling ever being created nearby — its
    /// directory's mtime stays frozen even while the file's own mtime moves.
    /// Every provider this probe watches starts a fresh file per session
    /// (Claude nests one per subagent run too), so ongoing work keeps
    /// bumping directory mtimes on its own in the common case; a directory
    /// that goes fully quiet — no new files *and* no further writes to old
    /// ones — is exactly the corpus this pruning is for. This is the same
    /// class of tradeoff mtime-based change detection always carries (the
    /// "racy git" problem), not a correctness regression of #517: the
    /// decision this probe feeds still comes from real disk evidence, never
    /// from the calendar.
    private static func walk(
        _ root: URL,
        since date: Date,
        fileNames: Set<String>?,
        prunesUnchangedDirectories: Bool
    ) -> WalkOutcome {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey]
        let keySet = Set(keys)
        let status = CostScanWalkStatus()
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in
                status.markIncomplete()
                return true
            }
        ) else {
            return .incomplete
        }

        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: keySet) else {
                status.markIncomplete()
                continue
            }
            if values.isDirectory == true {
                // A stale mtime proves nothing was added, removed, or
                // renamed here since `date` — prune without descending. An
                // unreadable mtime is treated as "must check," not pruned.
                if prunesUnchangedDirectories, let modified = values.contentModificationDate, modified < date {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true, url.pathExtension == "jsonl" else { continue }
            if let fileNames, !fileNames.contains(url.lastPathComponent) { continue }
            guard let modified = values.contentModificationDate else {
                status.markIncomplete()
                continue
            }
            if modified >= date { return .foundEvidence }
        }
        return status.isComplete ? .noEvidence : .incomplete
    }

    /// The roots to walk, and whether finding them read every folder it had to.
    private static func roots(
        for provider: CostScanProvider,
        claudeAccounts: [ClaudeCodeAccount],
        grokAccounts: [GrokAccount],
        logHome: URL
    ) -> (urls: [URL], isComplete: Bool) {
        switch provider {
        case .claude:
            return (ClaudeCostScanner.projectRoots(accounts: claudeAccounts), true)
        case .codex:
            return (CodexCostScanner.rolloutDirectories(
                in: URL(fileURLWithPath: CodexHomeDirectory.path(), isDirectory: true)
            ), true)
        case .grok:
            return (GrokCostScanner.sessionRoots(accounts: grokAccounts), true)
        case .antigravity:
            let logs = AntigravityCostScanner.logRoots(home: logHome)
            return (logs.directories, logs.isComplete)
        case .muse:
            return (MuseCostScanner.sessionRoots(home: logHome), true)
        }
    }

    /// Muse files sessions under `YYYY/MM/DD/<session>/`, so a new session bumps
    /// only its day's directory: pruning at an unchanged `YYYY` would hide it.
    /// The corpus is small enough to walk in full.
    ///
    /// Antigravity needs no exception. Its roots are the per-conversation log
    /// directories, and a root itself is never pruned.
    private static func prunesUnchangedDirectories(for provider: CostScanProvider) -> Bool {
        switch provider {
        case .claude, .codex, .grok, .antigravity: true
        case .muse: false
        }
    }

    /// Mirrors the name filter each scanner applies to its own roots (issue
    /// #372's Grok scan only ever reads `updates.jsonl`); without it the probe
    /// would treat an unrelated file in the same directory as evidence.
    private static func fileNames(for provider: CostScanProvider) -> Set<String>? {
        switch provider {
        case .claude, .codex, .muse: nil
        case .antigravity: [AntigravityCostScanner.transcriptFileName]
        case .grok: ["updates.jsonl"]
        }
    }
}
