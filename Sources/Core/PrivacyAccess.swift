import AppKit
import Foundation

/// macOS privacy protection (TCC): folders such as other apps' containers, Mail or Safari are
/// closed to any app the user has not granted Full Disk Access, whatever the POSIX permissions
/// say. The kernel reports that as `EPERM`, where a plain permission problem is `EACCES`.
enum PrivacyAccess {
    /// Whether `error`, or anything it wraps, is the privacy refusal rather than an ordinary
    /// permission one.
    static func isPrivacyDenial(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let error = current {
            if error.domain == NSPOSIXErrorDomain, error.code == Int(EPERM) { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// The Full Disk Access list in System Settings. Apps cannot grant themselves access;
    /// the most they can do is open the page where the user does.
    static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    static func openSettings() {
        NSWorkspace.shared.open(settingsURL)
    }

    /// Asked once per run, so walking past several protected folders is not a string of
    /// dialogs; the footer keeps offering the way to settings after that.
    @MainActor private static var hasAsked = false

    @MainActor static func ask(about url: URL) {
        guard !hasAsked else { return }
        hasAsked = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "macOS is blocking access to this folder"
        alert.informativeText = """
            \(url.path)

            To open protected folders like this one, turn on shl-commander under \
            Privacy & Security › Full Disk Access, then relaunch the app.
            """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn { openSettings() }
    }
}
