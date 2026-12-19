import UIKit

/// Turning the app sideways from a button, even with the iPhone's rotation lock on.
/// The app follows the phone (portrait or landscape) until a button pins one way (`go`). A pin holds until the
/// phone itself is held that way, then following resumes: tapping the screen preview turns the app sideways and
/// keeps it there while you turn the phone, and turning the phone back upright later brings the chat back.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var mask: UIInterfaceOrientationMask = .allButUpsideDown

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        AppDelegate.mask
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Orientation.watch()
        QuestionAlerts.setUp()   // notifications for questions Ollie asks you, answerable from the lock screen
        return true
    }
}

enum Orientation {
    private static var pinned: UIInterfaceOrientationMask?

    /// Turn the app landscape (true) or portrait (false) now.
    static func go(landscape: Bool) {
        let m: UIInterfaceOrientationMask = landscape ? .landscape : .portrait
        pinned = m
        apply(m)
        // Already held that way (or flat on a table for portrait): nothing to wait for.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { settle() }
    }

    static func watch() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { _ in
            settle()
        }
    }

    /// The phone is now held the way the pin says: let it follow the phone again.
    private static func settle() {
        guard let p = pinned else { return }
        let o = UIDevice.current.orientation
        guard (p == .landscape && o.isLandscape) || (p == .portrait && !o.isLandscape) else { return }
        pinned = nil
        AppDelegate.mask = .allButUpsideDown
        root?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    private static var scene: UIWindowScene? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }

    private static var root: UIViewController? {
        scene?.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene?.windows.first?.rootViewController
    }

    private static func apply(_ m: UIInterfaceOrientationMask) {
        AppDelegate.mask = m
        root?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: m)) { _ in }
    }
}
