import Foundation

/// Tells a running app that the extension changed the database. GRDB only sees changes made
/// through its own connection, and the extension is another process, so it posts a Darwin
/// notification after saving and the app reloads its list.
public enum ChangeSignal {
    static let darwinName = "com.matheusataide.cliplet.db-changed" as CFString
    /// Posted on `NotificationCenter.default` in the app when the signal arrives.
    public static let didChange = Notification.Name("ClipletDatabaseDidChange")

    public static func post() {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(darwinName), nil, nil, true)
    }

    /// Forwards the Darwin notification to `didChange`. Call once, at app start.
    public static func startForwarding() {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: ChangeSignal.didChange, object: nil)
                }
            },
            darwinName, nil, .deliverImmediately)
    }
}
