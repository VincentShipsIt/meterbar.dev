import MeterBarShared
import XCTest
@testable import MeterBar

/// Focused parity suite for the provider capability registry and the all-provider
/// demo/share fixtures. Adding a `ServiceType` case is a compile error in the
/// exhaustive capability switch, and these tests fail if capabilities or
/// fixtures are left undeclared.
final class ProviderCapabilitiesTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 1_000_000)

    // MARK: - Registry

    func testEveryServiceTypeDeclaresCapabilities() {
        for service in ServiceType.allCases {
            _ = service.capabilities
            XCTAssertEqual(service.capabilities, ProviderCapabilities.of(service), "\(service)")
            XCTAssertEqual(service.hasLocalHistorySource, service.writesLocalTokenLogs, "\(service)")
        }
    }

    func testCurrentCapabilityTruth() {
        XCTAssertEqual(
            ServiceType.claudeCode.capabilities,
            ProviderCapabilities(
                isMultiAccount: true,
                supportsExtraUsage: true,
                supportsResetRedemption: false,
                supportsGuardConfigDirectory: true,
                supportsSessionWake: true,
                hasAccountScopedNotifications: true,
                hasAccountScopedQuotaEvents: true
            )
        )
        XCTAssertEqual(
            ServiceType.codexCli.capabilities,
            ProviderCapabilities(
                isMultiAccount: true,
                supportsExtraUsage: false,
                supportsResetRedemption: true,
                supportsGuardConfigDirectory: true,
                supportsSessionWake: true,
                hasAccountScopedNotifications: true,
                hasAccountScopedQuotaEvents: true
            )
        )
        XCTAssertEqual(
            ServiceType.xai.capabilities,
            ProviderCapabilities(
                isMultiAccount: true,
                supportsExtraUsage: true,
                supportsResetRedemption: true,
                supportsGuardConfigDirectory: true,
                supportsSessionWake: false,
                hasAccountScopedNotifications: true,
                hasAccountScopedQuotaEvents: true
            )
        )
        XCTAssertEqual(
            ServiceType.openRouter.capabilities,
            ProviderCapabilities(
                isMultiAccount: true,
                supportsExtraUsage: false,
                supportsResetRedemption: false,
                supportsGuardConfigDirectory: false,
                supportsSessionWake: false,
                hasAccountScopedNotifications: true,
                hasAccountScopedQuotaEvents: true
            ),
            "openRouter"
        )
    }

    func testKimiCodeIsASingleAccountProviderWithABoosterWallet() {
        XCTAssertEqual(
            ServiceType.kimiCode.capabilities,
            ProviderCapabilities(
                isMultiAccount: false,
                supportsExtraUsage: true,
                supportsResetRedemption: false,
                supportsGuardConfigDirectory: false,
                supportsSessionWake: false,
                hasAccountScopedNotifications: false,
                hasAccountScopedQuotaEvents: false
            )
        )
        XCTAssertFalse(ServiceType.kimiCode.writesLocalTokenLogs)
        XCTAssertTrue(ServiceType.kimiCode.isOptInByDefault)
        XCTAssertFalse(ServiceType.kimiCode.hasStatusPage)
        XCTAssertNil(ServiceType.kimiCode.statusPageURL)
        XCTAssertTrue(UsageNotificationCoordinator.flatNotificationServices.contains(.kimiCode))
        XCTAssertTrue(QuotaEventSnapshotCatalog.flatProviders.contains(.kimiCode))
    }

    func testZaiCodingPlanIsASingleAccountOptInProviderWithoutOverage() {
        XCTAssertEqual(
            ServiceType.zaiCodingPlan.capabilities,
            ProviderCapabilities(
                isMultiAccount: false,
                supportsExtraUsage: false,
                supportsResetRedemption: false,
                supportsGuardConfigDirectory: false,
                supportsSessionWake: false,
                hasAccountScopedNotifications: false,
                hasAccountScopedQuotaEvents: false
            )
        )
        XCTAssertFalse(ServiceType.zaiCodingPlan.writesLocalTokenLogs)
        XCTAssertTrue(ServiceType.zaiCodingPlan.isOptInByDefault)
        XCTAssertFalse(ServiceType.zaiCodingPlan.hasStatusPage)
        XCTAssertNil(ServiceType.zaiCodingPlan.statusPageURL)
        XCTAssertTrue(UsageNotificationCoordinator.flatNotificationServices.contains(.zaiCodingPlan))
        XCTAssertTrue(QuotaEventSnapshotCatalog.flatProviders.contains(.zaiCodingPlan))
    }

    func testGitHubCopilotIsASingleAccountOptInProviderWithAStatusPage() {
        XCTAssertEqual(
            ServiceType.githubCopilot.capabilities,
            ProviderCapabilities(
                isMultiAccount: false,
                supportsExtraUsage: false,
                supportsResetRedemption: false,
                supportsGuardConfigDirectory: false,
                supportsSessionWake: false,
                hasAccountScopedNotifications: false,
                hasAccountScopedQuotaEvents: false
            )
        )
        XCTAssertFalse(ServiceType.githubCopilot.writesLocalTokenLogs)
        XCTAssertTrue(ServiceType.githubCopilot.isOptInByDefault)
        XCTAssertTrue(ServiceType.githubCopilot.hasStatusPage)
        XCTAssertEqual(ServiceType.githubCopilot.statusPageURL?.absoluteString, "https://www.githubstatus.com/")
        XCTAssertTrue(UsageNotificationCoordinator.flatNotificationServices.contains(.githubCopilot))
        XCTAssertTrue(QuotaEventSnapshotCatalog.flatProviders.contains(.githubCopilot))
    }

    func testMuseCodeIsASingleAccountOptInProviderWithoutAStatusPage() {
        XCTAssertEqual(
            ServiceType.museCode.capabilities,
            ProviderCapabilities(
                isMultiAccount: false,
                supportsExtraUsage: false,
                supportsResetRedemption: false,
                supportsGuardConfigDirectory: false,
                supportsSessionWake: false,
                hasAccountScopedNotifications: false,
                hasAccountScopedQuotaEvents: false
            )
        )
        XCTAssertTrue(ServiceType.museCode.writesLocalTokenLogs)
        XCTAssertTrue(ServiceType.museCode.isOptInByDefault)
        XCTAssertFalse(ServiceType.museCode.hasStatusPage)
        XCTAssertNil(ServiceType.museCode.statusPageURL)
        XCTAssertEqual(ServiceType.museCode.cliIdentifier, "muse-code")
        XCTAssertFalse(ServiceType.museCode.assetName.isEmpty)
        XCTAssertTrue(UsageNotificationCoordinator.flatNotificationServices.contains(.museCode))
        XCTAssertTrue(QuotaEventSnapshotCatalog.flatProviders.contains(.museCode))
    }

    func testMuseIsASingleAccountOptInProviderApartFromMuseCode() {
        XCTAssertEqual(
            ServiceType.museApp.capabilities,
            ProviderCapabilities(
                isMultiAccount: false,
                supportsExtraUsage: false,
                supportsResetRedemption: false,
                supportsGuardConfigDirectory: false,
                supportsSessionWake: false,
                hasAccountScopedNotifications: false,
                hasAccountScopedQuotaEvents: false
            )
        )
        XCTAssertFalse(ServiceType.museApp.writesLocalTokenLogs)
        XCTAssertTrue(ServiceType.museApp.isOptInByDefault)
        XCTAssertFalse(ServiceType.museApp.hasStatusPage)
        XCTAssertNil(ServiceType.museApp.statusPageURL)
        XCTAssertTrue(ServiceType.museApp.supportsWorkloadRouting)
        XCTAssertNotEqual(ServiceType.museApp.assetName, ServiceType.museCode.assetName)
        XCTAssertTrue(UsageNotificationCoordinator.flatNotificationServices.contains(.museApp))
        XCTAssertTrue(QuotaEventSnapshotCatalog.flatProviders.contains(.museApp))
    }

    func testClaudePlatformIsASingleAccountOptInCreditProviderWithoutAStatusPage() {
        XCTAssertEqual(
            ServiceType.claudePlatform.capabilities,
            ProviderCapabilities(
                isMultiAccount: false,
                supportsExtraUsage: false,
                supportsResetRedemption: false,
                supportsGuardConfigDirectory: false,
                supportsSessionWake: false,
                hasAccountScopedNotifications: false,
                hasAccountScopedQuotaEvents: false
            )
        )
        XCTAssertFalse(ServiceType.claudePlatform.writesLocalTokenLogs)
        XCTAssertTrue(ServiceType.claudePlatform.isOptInByDefault)
        XCTAssertFalse(ServiceType.claudePlatform.hasStatusPage)
        XCTAssertNil(ServiceType.claudePlatform.statusPageURL)
        XCTAssertTrue(ServiceType.claudePlatform.supportsWorkloadRouting)
        XCTAssertFalse(ServiceType.claudePlatform.assetName.isEmpty)
        XCTAssertTrue(UsageNotificationCoordinator.flatNotificationServices.contains(.claudePlatform))
        XCTAssertTrue(QuotaEventSnapshotCatalog.flatProviders.contains(.claudePlatform))
    }

    func testAntigravityIsASingleAccountOptInProviderWithoutAStatusPage() {
        XCTAssertEqual(
            ServiceType.antigravity.capabilities,
            ProviderCapabilities(
                isMultiAccount: false,
                supportsExtraUsage: false,
                supportsResetRedemption: false,
                supportsGuardConfigDirectory: false,
                supportsSessionWake: false,
                hasAccountScopedNotifications: false,
                hasAccountScopedQuotaEvents: false
            )
        )
        XCTAssertTrue(ServiceType.antigravity.writesLocalTokenLogs)
        XCTAssertTrue(ServiceType.antigravity.isOptInByDefault)
        XCTAssertFalse(ServiceType.antigravity.hasStatusPage)
        XCTAssertNil(ServiceType.antigravity.statusPageURL)
        XCTAssertTrue(ServiceType.antigravity.supportsWorkloadRouting)
        XCTAssertEqual(ServiceType.antigravity.cliIdentifier, "antigravity")
        XCTAssertFalse(ServiceType.antigravity.assetName.isEmpty)
        XCTAssertTrue(UsageNotificationCoordinator.flatNotificationServices.contains(.antigravity))
        XCTAssertTrue(QuotaEventSnapshotCatalog.flatProviders.contains(.antigravity))
    }

    func testSessionWakeIsAnExplicitExceptionForGrok() {
        XCTAssertTrue(ServiceType.xai.isMultiAccount)
        XCTAssertTrue(ServiceType.xai.writesLocalTokenLogs)
        XCTAssertTrue(ServiceType.xai.supportsGuardConfigDirectory)
        XCTAssertTrue(ServiceType.xai.hasAccountScopedNotifications)
        XCTAssertTrue(ServiceType.xai.hasAccountScopedQuotaEvents)
        XCTAssertFalse(ServiceType.xai.supportsSessionWake)
    }

    // MARK: - Generic list helpers

    func testFlatNotificationServicesAreExactlyThoseWithoutAccountScopedNotifications() {
        XCTAssertEqual(
            UsageNotificationCoordinator.flatNotificationServices,
            ServiceType.allCases.filter { !$0.hasAccountScopedNotifications }
        )
        XCTAssertFalse(UsageNotificationCoordinator.flatNotificationServices.contains(.claudeCode))
        XCTAssertFalse(UsageNotificationCoordinator.flatNotificationServices.contains(.codexCli))
        XCTAssertFalse(UsageNotificationCoordinator.flatNotificationServices.contains(.xai))
        XCTAssertFalse(UsageNotificationCoordinator.flatNotificationServices.contains(.openRouter))
        XCTAssertTrue(UsageNotificationCoordinator.flatNotificationServices.contains(.kimiCode))
    }

    func testFlatQuotaEventProvidersAreExactlyThoseWithoutAccountScopedQuotaEvents() {
        XCTAssertEqual(
            QuotaEventSnapshotCatalog.flatProviders,
            ServiceType.allCases.filter { !$0.hasAccountScopedQuotaEvents }
        )
        XCTAssertFalse(QuotaEventSnapshotCatalog.flatProviders.contains(.claudeCode))
        XCTAssertFalse(QuotaEventSnapshotCatalog.flatProviders.contains(.codexCli))
        XCTAssertFalse(QuotaEventSnapshotCatalog.flatProviders.contains(.xai))
    }

    func testGuardConfigDirectoryFollowsTheCapabilityFlag() {
        for service in ServiceType.allCases {
            XCTAssertEqual(
                service.supportsGuardConfigDirectory,
                service.capabilities.supportsGuardConfigDirectory,
                "\(service)"
            )
        }
        XCTAssertTrue(ServiceType.claudeCode.supportsGuardConfigDirectory)
        XCTAssertTrue(ServiceType.codexCli.supportsGuardConfigDirectory)
        XCTAssertTrue(ServiceType.xai.supportsGuardConfigDirectory)
        XCTAssertFalse(ServiceType.kimiCode.supportsGuardConfigDirectory)
        XCTAssertFalse(ServiceType.openRouter.supportsGuardConfigDirectory)
    }

    // MARK: - Demo fixtures

    func testDemoDataCoversEveryServiceType() {
        let metrics = DemoData.metrics(now: now)
        XCTAssertEqual(Set(metrics.keys), Set(ServiceType.allCases))
        for service in ServiceType.allCases {
            let metric = try? XCTUnwrap(metrics[service], "\(service) missing from DemoData")
            XCTAssertEqual(metric?.hasData, true, "\(service) demo must render a supported state")
            XCTAssertEqual(metric?.lastUpdated, now, "\(service)")
        }
    }

    func testDemoFixturesFollowDeclaredCapabilities() {
        let metrics = DemoData.metrics(now: now)
        for service in ServiceType.allCases {
            let metric = try? XCTUnwrap(metrics[service])
            if service.supportsExtraUsage {
                XCTAssertNotNil(metric?.extraUsage, "\(service) supports extra usage")
            }
            if service.supportsResetRedemption {
                XCTAssertNotNil(metric?.resetCreditsAvailable, "\(service) supports reset redemption")
            }
        }
        XCTAssertNil(metrics[.xai]?.sessionLimit, "do not invent a Grok session bar")
        XCTAssertNotNil(metrics[.xai]?.weeklyLimit)
        XCTAssertEqual(
            ServiceType.openRouter.sessionQuotaTitleKey(limitTotal: metrics[.openRouter]?.sessionLimit?.total),
            .keyLimit
        )
        XCTAssertEqual(
            ServiceType.openRouter.weeklyQuotaTitleKey(limitTotal: metrics[.openRouter]?.weeklyLimit?.total),
            .accountCredits
        )
    }

    func testDemoCostDataCoversEveryServiceType() {
        let summary = DemoData.costSummary(now: now)
        XCTAssertEqual(Set(summary.costs.map(\.provider)), Set(ServiceType.allCases))
        for cost in summary.costs where cost.provider.writesLocalTokenLogs {
            XCTAssertFalse(cost.modelBreakdowns.isEmpty, "\(cost.provider)")
            XCTAssertFalse(cost.originBreakdowns.isEmpty, "\(cost.provider)")
        }
    }

    // MARK: - Share provenance

    func testCanonicalFixtureCoversEveryServiceType() {
        let metrics = MetricsFixtures.allProviders()
        XCTAssertEqual(Set(metrics.keys), Set(ServiceType.allCases))
        for service in ServiceType.allCases {
            let metric = try? XCTUnwrap(metrics[service], "\(service) missing from MetricsFixtures")
            XCTAssertEqual(metric?.service, service)
            XCTAssertEqual(metric?.hasData, true, "\(service) fixture must render a supported state")
        }
    }

    func testPopoverAndDashboardRowsCoverEveryProvider() {
        let metrics = MetricsFixtures.allProviders()
        let snapshots = ProviderSnapshotBuilder.snapshots(
            ProviderSnapshotBuilder.Input(
                metrics: metrics,
                claudeAccounts: [.defaultAccount],
                claudeAccountMetrics: [:],
                enabledServices: Set(ServiceType.allCases),
                openRouterAccounts: [.defaultAccount]
            )
        )
        XCTAssertEqual(Set(snapshots.map(\.service)), Set(ServiceType.allCases))
        for snapshot in snapshots {
            XCTAssertTrue(snapshot.hasMetrics, "\(snapshot.service) popover/dashboard row has no metrics")
            XCTAssertFalse(snapshot.limits.isEmpty, "\(snapshot.service) popover/dashboard row is empty")
        }
    }

    func testEveryWidgetFamilyRendersEveryProvider() {
        let metrics = MetricsFixtures.allProviders()
        for service in ServiceType.allCases {
            let providerMetrics = try? XCTUnwrap(metrics[service])
            for family in WidgetPresentationFamily.allCases {
                let presentation = WidgetPresentationPlanner.makePresentation(
                    metrics: providerMetrics.map { [service: $0] } ?? [:],
                    accountMetrics: [],
                    preferences: .defaults,
                    family: family,
                    now: MetricsFixtures.referenceDate
                )
                // A provider may report extra windows (Z.ai's monthly MCP tool
                // allowance), each of which is its own row; what must hold is
                // that every row belongs to this provider and none is dropped.
                XCTAssertEqual(
                    Set(presentation.rows.map(\.service)),
                    [service],
                    "\(family) dropped \(service)"
                )
                XCTAssertNil(presentation.emptyState, "\(family) \(service)")
                XCTAssertFalse(
                    presentation.rows.first?.accessibilityValueText.isEmpty ?? true,
                    "\(family) \(service) has no spoken value"
                )
            }
        }
    }

    func testCLIAndServeEmitEveryProvider() throws {
        let metrics = MetricsFixtures.allProviders()
        let cli = try UsageCLIJSONResponse(metrics: metrics).jsonString()
        for service in ServiceType.allCases {
            XCTAssertTrue(
                cli.contains("\"provider\" : \"\(service.cliIdentifier)\""),
                "CLI JSON omitted \(service.cliIdentifier)"
            )
            XCTAssertTrue(cli.contains(service.displayName), "CLI JSON omitted \(service.displayName)")
        }

        let serve = ServeRouter.handle(
            ServeHTTPRequest(
                method: "GET",
                path: "/usage",
                query: [:],
                authorizationHeader: "Bearer fixture-token"
            ),
            token: "fixture-token",
            dataSource: ServeRouter.DataSource(
                loadUsageMetrics: { metrics },
                loadCostCache: { nil }
            )
        )
        XCTAssertEqual(serve.status, 200)
        XCTAssertEqual(serve.body, try UsageCLIJSONResponse(metrics: metrics).jsonData())
    }

    func testAccountScopedNotificationAndQuotaEventRoutingIsExhaustive() {
        let notificationInputs = UsageNotificationCoordinator.accountScopedPlanInputs(
            metrics: MetricsFixtures.allProviders(),
            isEnabled: { _ in true },
            claude: NotificationAccountBundle(
                accounts: [AccountNotificationIdentity(account: ClaudeCodeAccount.defaultAccount)],
                metrics: [ClaudeCodeAccount.defaultID: MetricsFixtures.claudeCode()],
                defaultID: ClaudeCodeAccount.defaultID
            ),
            codex: NotificationAccountBundle(
                accounts: [AccountNotificationIdentity(account: CodexAccount.defaultAccount)],
                metrics: [CodexAccount.defaultID: MetricsFixtures.codexCli()],
                defaultID: CodexAccount.defaultID
            ),
            grok: NotificationAccountBundle(
                accounts: [AccountNotificationIdentity(account: GrokAccount.defaultAccount)],
                metrics: [GrokAccount.defaultID: MetricsFixtures.grok()],
                defaultID: GrokAccount.defaultID
            ),
            openRouter: NotificationAccountBundle(
                accounts: [AccountNotificationIdentity(account: OpenRouterAccount.defaultAccount)],
                metrics: [OpenRouterAccount.defaultID: MetricsFixtures.openRouter()],
                defaultID: OpenRouterAccount.defaultID
            )
        )
        XCTAssertEqual(
            Set(notificationInputs.map(\.service)),
            Set(ServiceType.allCases.filter(\.hasAccountScopedNotifications))
        )
        for input in notificationInputs {
            XCTAssertFalse(
                input.accounts.isEmpty,
                "\(input.service) account-scoped notification routing has no accounts"
            )
        }

        let selectable = QuotaEventSnapshotCatalog.selectableAccounts(
            claudeAccounts: [.defaultAccount],
            codexAccounts: [.defaultAccount],
            grokAccounts: [.defaultAccount],
            openRouterAccounts: [.defaultAccount]
        )
        for service in ServiceType.allCases {
            XCTAssertTrue(
                selectable.contains { $0.provider == service },
                "\(service) missing from quota-event selectable accounts"
            )
        }
        for service in ServiceType.allCases where service.hasAccountScopedQuotaEvents {
            XCTAssertTrue(
                selectable.contains { $0.provider == service && $0.accountID != "default" },
                "\(service) account-scoped quota events still use the flat default path"
            )
        }
    }

    func testNotificationsAndEventsCoverEveryProvider() {
        let coveredNotifications = Set(UsageNotificationCoordinator.flatNotificationServices)
            .union(ServiceType.allCases.filter(\.hasAccountScopedNotifications))
        XCTAssertEqual(coveredNotifications, Set(ServiceType.allCases))

        let decider = NotificationDecider(preferences: .default)
        for service in ServiceType.allCases {
            let evaluation = decider.evaluate(
                metrics: UsageMetrics(
                    service: service,
                    weeklyLimit: UsageLimit(used: 95, total: 100, resetTime: nil),
                    lastUpdated: MetricsFixtures.referenceDate
                ),
                providerEnabled: true,
                alreadyNotified: [],
                now: MetricsFixtures.referenceDate
            )
            XCTAssertFalse(
                evaluation.notifications.isEmpty,
                "\(service) produced no notification from a critical weekly window"
            )
        }

        let events = QuotaEventSnapshotCatalog.snapshots(
            metrics: MetricsFixtures.allProviders(),
            accounts: QuotaEventAccountInputs(
                claudeAccounts: [.defaultAccount],
                claudeAccountMetrics: [ClaudeCodeAccount.defaultID: MetricsFixtures.claudeCode()],
                codexAccounts: [.defaultAccount],
                codexAccountMetrics: [CodexAccount.defaultID: MetricsFixtures.codexCli()],
                grokAccounts: [.defaultAccount],
                grokAccountMetrics: [GrokAccount.defaultID: MetricsFixtures.grok()],
                openRouterAccounts: [.defaultAccount],
                openRouterAccountMetrics: [OpenRouterAccount.defaultID: MetricsFixtures.openRouter()]
            ),
            enabledServices: Set(ServiceType.allCases)
        )
        XCTAssertEqual(Set(events.map(\.provider)), Set(ServiceType.allCases))
    }

    func testDiagnosticsCoverEveryProvider() {
        let errors = DiagnosticsRunner.refreshErrors(
            claudeDefaultAccountEnabled: true,
            claudeError: .apiError("claude"),
            codexError: .apiError("codex"),
            cursorError: .apiError("cursor"),
            openRouterError: .apiError("openrouter"),
            kimiCodeError: .apiError("kimi"),
            zaiCodingPlanError: .apiError("zai"),
            githubCopilotError: .apiError("copilot"),
            museCodeError: .apiError("muse"),
            museAppError: .apiError("muse-app"),
            claudePlatformError: .apiError("claude-platform"),
            antigravityError: .apiError("antigravity")
        )
        XCTAssertEqual(Set(errors.keys), Set(ServiceType.allCases))
    }

    func testAccessibilityCoversEveryProvider() {
        let snapshots = ProviderSnapshotBuilder.snapshots(
            ProviderSnapshotBuilder.Input(
                metrics: MetricsFixtures.allProviders(),
                claudeAccounts: [.defaultAccount],
                claudeAccountMetrics: [:],
                enabledServices: Set(ServiceType.allCases),
                openRouterAccounts: [.defaultAccount]
            )
        )
        XCTAssertEqual(Set(snapshots.map(\.service)), Set(ServiceType.allCases))
        for snapshot in snapshots {
            XCTAssertFalse(snapshot.accessibilityLabel.isEmpty, "\(snapshot.service) label")
            XCTAssertFalse(snapshot.accessibilityValue.isEmpty, "\(snapshot.service) value")
            for limit in snapshot.limits {
                XCTAssertFalse(limit.accessibilityLabel.isEmpty, "\(snapshot.service) \(limit.id) label")
                XCTAssertFalse(limit.accessibilityValue.isEmpty, "\(snapshot.service) \(limit.id) value")
            }
        }
    }

    /// A provider cannot claim local logs without a scanner, or the reverse.
    func testEveryProviderWithLocalLogsHasExactlyOneCostScanner() {
        let scanned = CostScanProvider.allCases.map(\.service)
        let claimed = ServiceType.allCases.filter { $0.usageHistorySource == .localLogs }

        XCTAssertEqual(Set(scanned), Set(claimed))
        XCTAssertEqual(scanned.count, Set(scanned).count)
    }

    func testProvidersThatPublishASpendCounterUseThePolledLedger() {
        XCTAssertEqual(
            Set(ServiceType.allCases.filter { $0.usageHistorySource == .polledLedger }),
            [.openRouter, .githubCopilot, .claudePlatform]
        )
    }

    func testShareSourceLabelsIncludeEveryLocalLogProvider() {
        let labels = DashboardShareSection.enabledSourceLabels(for: Set(ServiceType.allCases))
        let expected = ServiceType.allCases.compactMap { service -> String? in
            guard service.writesLocalTokenLogs else { return nil }
            return DashboardShareSection.sourceLabel(for: service)
        }
        XCTAssertEqual(labels, expected)
        XCTAssertTrue(labels.contains("Grok JSONL, Cursor local state"))
        XCTAssertTrue(labels.contains("Antigravity logs"))
        XCTAssertTrue(labels.contains("Muse Code logs"))
        XCTAssertFalse(labels.contains(where: { $0.localizedCaseInsensitiveContains("OpenRouter") }))
        XCTAssertEqual(
            DashboardShareSection.enabledSourceLabels(for: [.openRouter]),
            []
        )
        XCTAssertEqual(
            DashboardShareSection.enabledSourceLabels(for: [.xai]),
            ["Grok JSONL, Cursor local state"]
        )
    }
}
