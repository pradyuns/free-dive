import AppKit
import FreeDiveMacCore
import WebKit

/// Only the ink layer accepts model data. No script message handlers, network
/// access, focus, mouse input, or navigation beyond the local entry point.
@MainActor
final class InkSurface: NSObject, WKNavigationDelegate {
    let web: WKWebView
    let origin: CGPoint
    let entry: URL
    private(set) var ready = false
    var onReady: (() -> Void)?

    init(frame: CGRect, origin: CGPoint, directory: URL) {
        self.origin = origin
        entry = directory.appendingPathComponent("index.html")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: CGRect(origin: .zero, size: frame.size), configuration: config)
        super.init()
        web.setValue(false, forKey: "drawsBackground")
        web.navigationDelegate = self
        web.loadFileURL(entry, allowingReadAccessTo: directory)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.targetFrame?.isMainFrame == true && action.request.url == entry ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        web.callAsyncJavaScript("window.freeDiveSetDisplayOrigin(x,y); return typeof window.freeDiveDispatch === 'function'",
                                arguments: ["x": origin.x, "y": origin.y], in: nil, in: .page) { [weak self] result in
            guard let self, case .success(let value) = result, value as? Bool == true else { return }
            ready = true
            onReady?()
        }
    }

    func draw(_ command: [String: Any]) {
        guard ready else { return }
        web.callAsyncJavaScript("window.freeDiveDispatch(cmd)", arguments: ["cmd": command], in: nil, in: .page)
    }
}

@MainActor
final class OverlayPanelManager {
    private(set) var panels: [CGDirectDisplayID: NSPanel] = [:]
    private(set) var surfaces: [CGDirectDisplayID: InkSurface] = [:]
    var ownWindowNumbers: Set<Int> { Set(panels.values.map(\.windowNumber)) }

    func install(directory: URL, visible: Bool) {
        removeAll()
        let transform = MacCoordinateTransform.livePrimaryDisplay()
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 else { continue }
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = .statusBar
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            let surface = InkSurface(frame: screen.frame,
                                     origin: transform.topLeftRect(fromAppKit: screen.frame).origin,
                                     directory: directory)
            panel.contentView = surface.web
            panels[id] = panel
            surfaces[id] = surface
            if visible { panel.orderFrontRegardless() }
        }
    }

    func removeAll() {
        for surface in surfaces.values {
            surface.onReady = nil
            surface.web.stopLoading()
        }
        for panel in panels.values { panel.orderOut(nil) }
        panels.removeAll()
        surfaces.removeAll()
    }
}
