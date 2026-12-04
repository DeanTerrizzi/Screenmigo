import AppKit

/// Developer aid: launched with SCREENMIGO_SNAPSHOT=/path/name.png, the app saves pictures of its
/// main window a few seconds after launch: name.png, then name-2.png scrolled to the bottom.
/// An app may capture its own windows without Screen Recording permission, so this works on a
/// fresh install. SCREENMIGO_SNAPSHOT_DELAY sets the delay in seconds (default 3).
enum WindowSnapshot {
    static func scheduleIfRequested(window: @escaping () -> NSWindow?) {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["SCREENMIGO_SNAPSHOT"], !path.isEmpty else { return }
        let delay = Double(environment["SCREENMIGO_SNAPSHOT_DELAY"] ?? "") ?? 3
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard let window = window() else { return }
            save(window, to: path)
            guard let scrollView = findScrollView(in: window.contentView), let document = scrollView.documentView else { return }
            let visible = scrollView.contentView.bounds.height
            document.scroll(NSPoint(x: 0, y: document.isFlipped ? max(0, document.bounds.height - visible) : 0))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                save(window, to: (path as NSString).deletingPathExtension + "-2.png")
            }
        }
    }

    private static func save(_ window: NSWindow, to path: String) {
        guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
                                                  [.boundsIgnoreFraming, .bestResolution]),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            Log.error("Couldn't capture the window")
            return
        }
        do {
            try data.write(to: URL(fileURLWithPath: path))
            Log.info("Saved a picture of the window to \(path)")
        } catch {
            Log.error("Couldn't save \(path): \(error.localizedDescription)")
        }
    }

    private static func findScrollView(in view: NSView?) -> NSScrollView? {
        guard let view = view else { return nil }
        if let scrollView = view as? NSScrollView { return scrollView }
        for subview in view.subviews {
            if let found = findScrollView(in: subview) { return found }
        }
        return nil
    }
}
