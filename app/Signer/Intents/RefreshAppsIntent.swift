import AppIntents

/// Shortcuts action: re-sign and reinstall apps that expire soon.
/// Pair it with a daily automation (and a "Connect VPN" step if needed).
struct RefreshAppsIntent: AppIntent {
    static var title: LocalizedStringResource = "Refresh Apps"
    static var description = IntentDescription(
        "Re-signs and reinstalls apps signed with Signer that expire soon. Your connection (LocalDevVPN, the WireGuard loopback or a proxy app) must be on.")
    static var openAppWhenRun = false

    @Parameter(title: "Expiring within (days)", description: "Use 0 to refresh every app.", default: 3)
    var withinDays: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Refresh apps expiring within \(\.$withinDays) days")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let summary = await AppServices.shared.refresher.runUnattended(
            withinDays: withinDays <= 0 ? nil : withinDays, notify: false)
        return .result(value: summary.message, dialog: IntentDialog(stringLiteral: summary.message))
    }
}

struct SignerShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RefreshAppsIntent(),
            phrases: ["Refresh apps in \(.applicationName)", "Refresh \(.applicationName) apps"],
            shortTitle: "Refresh Apps",
            systemImageName: "arrow.clockwise")
        AppShortcut(
            intent: LaunchWithJITIntent(),
            phrases: ["Launch \(\.$app) with JIT in \(.applicationName)", "Enable JIT with \(.applicationName)"],
            shortTitle: "Launch with JIT",
            systemImageName: "bolt.fill")
        AppShortcut(
            intent: CheckForUpdatesIntent(),
            phrases: ["Check for updates in \(.applicationName)"],
            shortTitle: "Check for Updates",
            systemImageName: "arrow.down.circle")
        AppShortcut(
            intent: UpdateAllAppsIntent(),
            phrases: ["Update all apps in \(.applicationName)"],
            shortTitle: "Update All Apps",
            systemImageName: "square.and.arrow.down.on.square")
    }
}
