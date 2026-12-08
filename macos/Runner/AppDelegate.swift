import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
    private var pendingLinks: [String] = []
    private var linksTaken = false

    override func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
        super.applicationWillFinishLaunching(notification)
    }

    override func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.isFileURL {
            let fileExtension = url.pathExtension.lowercased()
            guard fileExtension == "npvt" || fileExtension == "npvs" else { continue }
            deliver(url.absoluteString)
        }
        super.application(application, open: urls)
    }

    @objc private func handleGetURL(
        _ event: NSAppleEventDescriptor,
        withReplyEvent _: NSAppleEventDescriptor
    ) {
        guard let link = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else {
            return
        }
        deliver(link)
    }

    private func deliver(_ link: String) {
        if linksTaken {
            NotificationCenter.default.post(name: .flClashApplicationOpenLink, object: link)
        } else {
            pendingLinks.append(link)
        }
    }

    @objc func takePendingLinks() -> [String] {
        linksTaken = true
        defer { pendingLinks = [] }
        return pendingLinks
    }

    override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        NotificationCenter.default.post(name: .flClashApplicationShouldTerminate, object: nil)
        return .terminateCancel
    }

    override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
      return true
    }

    override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NotificationCenter.default.post(name: .flClashApplicationReopen, object: nil)
        return false
    }
}

// rust_api's window module observes these; the names are fixed there.
extension Notification.Name {
    static let flClashApplicationShouldTerminate = Notification.Name("FlClashApplicationShouldTerminate")
    static let flClashApplicationReopen = Notification.Name("FlClashApplicationReopen")
    static let flClashApplicationOpenLink = Notification.Name("FlClashApplicationOpenLink")
}
