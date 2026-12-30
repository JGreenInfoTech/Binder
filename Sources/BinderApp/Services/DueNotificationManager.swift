import BinderCore
import Foundation
import UserNotifications

/// Delivers native macOS notifications when Binder items hit or are past their due date (`today >= due_date`),
/// respecting Quiet Mode, deduplicating per item per calendar day, and supporting click-to-jump navigation.
@MainActor
final class DueNotificationManager: NSObject, UNUserNotificationCenterDelegate {
    var onSelectDueSection: ((String, String) -> Void)?

    private let defaultsKey = "binder.notifiedDueItemKeys"
    private var inFlightKeys: Set<String> = []
    private var configuredDelegate = false

    private var isBundledApp: Bool {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else {
            return false
        }
        return Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    func installDelegateIfAvailable() {
        guard isBundledApp, !configuredDelegate else { return }
        configuredDelegate = true
        UNUserNotificationCenter.current().delegate = self
    }

    func evaluateAndNotify(projects: [ProjectSummary], quietMode: Bool, now: Date = Date()) {
        installDelegateIfAvailable()

        let stored = Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
        let combinedKnown = stored.union(inFlightKeys)
        let planned = DueNotificationPlanner.plan(
            projects: projects,
            quietMode: quietMode,
            previouslyNotifiedKeys: combinedKnown,
            referenceDate: now
        )

        // Always persist day-rollover pruning of yesterday's keys even when Quiet Mode is active or no new alerts exist.
        let prunedStored = stored.intersection(planned.updatedNotifiedKeys)
        if prunedStored != stored {
            UserDefaults.standard.set(Array(prunedStored).sorted(), forKey: defaultsKey)
        }

        let alerts = planned.alerts
        guard !alerts.isEmpty, isBundledApp else { return }

        let newKeys = Set(alerts.map(\.deduplicationKey))
        inFlightKeys.formUnion(newKeys)

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
            if granted {
                let targetCenter = UNUserNotificationCenter.current()
                for alert in alerts {
                    let content = UNMutableNotificationContent()
                    content.title = alert.title
                    content.subtitle = alert.subtitle
                    content.body = alert.body
                    content.sound = .default
                    content.userInfo = [
                        "project": alert.projectSlug,
                        "section": alert.sectionSlug
                    ]
                    let request = UNNotificationRequest(
                        identifier: alert.id,
                        content: content,
                        trigger: nil
                    )
                    targetCenter.add(request, withCompletionHandler: nil)
                }
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.inFlightKeys.subtract(newKeys)
                if granted {
                    var latest = Set(UserDefaults.standard.stringArray(forKey: self.defaultsKey) ?? [])
                    latest.formUnion(newKeys)
                    UserDefaults.standard.set(Array(latest).sorted(), forKey: self.defaultsKey)
                }
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let project = info["project"] as? String
        let section = info["section"] as? String
        completionHandler()
        if let project, let section {
            Task { @MainActor [weak self] in
                self?.onSelectDueSection?(project, section)
            }
        }
    }
}
