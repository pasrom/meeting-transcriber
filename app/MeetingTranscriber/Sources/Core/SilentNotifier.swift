/// No-op notifier for CLI targets and tests that don't need notifications.
package struct SilentNotifier: AppNotifying {
    package init() {}

    package func notify(title _: String, body _: String, urgency _: NotificationUrgency) {}
}
