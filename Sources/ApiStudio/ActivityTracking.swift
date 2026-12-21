#if canImport(UIKit) && !os(watchOS)
import ObjectiveC
import UIKit

/// Finds out which screen appeared and what was tapped, by wrapping `viewDidAppear` and
/// `sendEvent`. Installed once, when analytics or the activity trail is on, and both always call the original.
/// Taps are recorded only for the activity trail.
enum ActivityTracking {
    private static var installed = false // main thread only

    static func install() {
        DispatchQueue.main.async {
            guard !installed else { return }
            installed = true
            swap(UIViewController.self, #selector(UIViewController.viewDidAppear(_:)), #selector(UIViewController.apiStudio_viewDidAppear(_:)))
            swap(UIApplication.self, #selector(UIApplication.sendEvent(_:)), #selector(UIApplication.apiStudio_sendEvent(_:)))
        }
    }

    private static func swap(_ type: AnyClass, _ original: Selector, _ replacement: Selector) {
        guard let from = class_getInstanceMethod(type, original), let to = class_getInstanceMethod(type, replacement) else { return }
        method_exchangeImplementations(from, to)
    }

    // MARK: Screens

    static func appeared(_ controller: UIViewController) {
        guard let client = ApiStudio.client, isScreen(controller) else { return }
        let name = String(describing: type(of: controller))
        if client.trail?.options.trackViewControllers == true {
            ApiStudio.trackScreen(name) // the trail and analytics
        } else {
            client.trackScreen(name) // analytics only
        }
    }

    /// The app's own controllers, not containers, system screens (share sheet, alerts) or parts of a screen.
    static func isScreen(_ controller: UIViewController) -> Bool {
        if controller is UINavigationController || controller is UITabBarController || controller is UISplitViewController
            || controller is UIPageViewController || controller is UIAlertController { return false }
        if String(describing: type(of: controller)).contains("HostingController") { return false } // SwiftUI: trackScreen
        if Bundle(for: type(of: controller)).bundleIdentifier?.hasPrefix("com.apple.") == true { return false }
        guard let parent = controller.parent else { return true }
        return parent is UINavigationController || parent is UITabBarController || parent is UISplitViewController || parent is UIPageViewController
    }

    // MARK: Taps

    private static var start: CGPoint?
    private static weak var touched: UIView?

    static func handle(_ event: UIEvent) {
        guard event.type == .touches, let trail = ApiStudio.client?.trail, trail.options.trackTaps,
              let touches = event.allTouches, touches.count == 1, let touch = touches.first else { return }
        switch touch.phase {
        case .began:
            start = touch.location(in: nil)
            touched = touch.view
        case .ended:
            defer { start = nil }
            guard let start = start, let view = touched, let window = view.window else { return }
            let end = touch.location(in: nil)
            if abs(end.x - start.x) > 10 || abs(end.y - start.y) > 10 { return } // a scroll or swipe
            let windowName = String(describing: type(of: window))
            if windowName.contains("Keyboard") || windowName.contains("TextEffects") { return } // never what is typed
            if let control = control(for: view) { ApiStudio.trackTap(describe(control, useText: trail.options.recordTapText)) }
        case .cancelled: start = nil
        default: break
        }
    }

    static func control(for view: UIView) -> UIView? {
        var current: UIView? = view
        while let candidate = current {
            if String(describing: type(of: candidate)).contains("HostingView") { return nil } // SwiftUI: trackTap
            if let control = candidate as? UIControl { return control.isEnabled ? control : nil }
            if candidate is UITableViewCell || candidate is UICollectionViewCell || candidate is UITextView { return candidate }
            if candidate.gestureRecognizers?.contains(where: { $0 is UITapGestureRecognizer && $0.isEnabled }) == true, !(candidate is UIWindow) {
                return candidate
            }
            current = candidate.superview
        }
        return nil
    }

    /// Type, label and accessibility identifier. What the user typed is never read.
    static func describe(_ view: UIView, useText: Bool) -> String {
        var name = String(describing: type(of: view))
        if let label = useText ? label(of: view) : nil { name += " \"\(label)\"" }
        if let id = view.accessibilityIdentifier, !id.isEmpty { name += " #\(id)" }
        return name
    }

    private static func label(of view: UIView) -> String? {
        let text: String?
        if let field = view as? UITextField { text = field.placeholder }
        else if view is UITextView { text = nil }
        else { text = view.accessibilityLabel ?? (view as? UIButton)?.currentTitle ?? firstLabel(in: view) }
        let label = text?.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") ?? ""
        // One character is most likely a key of the app's own PIN pad.
        return label.count > 1 ? label.cut(80) : nil
    }

    private static func firstLabel(in view: UIView) -> String? {
        for child in view.subviews where !child.isHidden && !(child is UITextField) && !(child is UITextView) {
            if let text = (child as? UILabel)?.text, !text.isEmpty { return text }
            if let text = firstLabel(in: child) { return text }
        }
        return nil
    }
}

extension UIViewController {
    @objc fileprivate dynamic func apiStudio_viewDidAppear(_ animated: Bool) {
        apiStudio_viewDidAppear(animated) // the original, after the swap
        ActivityTracking.appeared(self)
    }
}

extension UIApplication {
    @objc fileprivate dynamic func apiStudio_sendEvent(_ event: UIEvent) {
        ActivityTracking.handle(event)
        apiStudio_sendEvent(event) // the original, after the swap
    }
}

// MARK: - Sharing

extension ApiStudio {
    /// Asks the user what went wrong, then shares the problem report as one PDF. Call it from a
    /// "Report a problem" button. Needs `options.activityTrail`. `controller` defaults to the one on top.
    public static func reportProblem(from controller: UIViewController? = nil) {
        DispatchQueue.main.async {
            guard client?.trail != nil, let presenter = controller ?? topController() else {
                print("[API Studio] reportProblem needs options.activityTrail and a visible window.")
                return
            }
            let alert = UIAlertController(title: "Report a problem",
                                          message: "The report includes your recent screens, taps and app requests.", preferredStyle: .alert)
            alert.addTextField {
                $0.placeholder = "What went wrong?"
                $0.autocapitalizationType = .sentences
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Send", style: .default) { [weak alert] _ in
                shareSupportReport(ReportOptions(note: alert?.textFields?.first?.text), from: presenter)
            })
            presenter.present(alert, animated: true)
        }
    }

    /// Shares the problem report without asking anything, for when you have your own form.
    public static func shareSupportReport(_ options: ReportOptions = ReportOptions(), from controller: UIViewController? = nil) {
        buildSupportReport(options) { result in
            let file = Result { () throws -> URL in
                let report = try result.get()
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ApiStudioReports", isDirectory: true)
                try? FileManager.default.removeItem(at: folder) // the last report
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent(report.fileName)
                try report.pdf.write(to: url, options: .atomic)
                return url
            }
            DispatchQueue.main.async {
                guard let presenter = controller ?? topController() else { return }
                switch file {
                case .success(let url):
                    let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                    // iPad shows it as a popover, which must point somewhere.
                    sheet.popoverPresentationController?.sourceView = presenter.view
                    sheet.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
                    sheet.popoverPresentationController?.permittedArrowDirections = []
                    presenter.present(sheet, animated: true)
                case .failure:
                    let alert = UIAlertController(title: "The report could not be made", message: nil, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "OK", style: .default))
                    presenter.present(alert, animated: true)
                }
            }
        }
    }

    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = (scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first)?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
#endif
