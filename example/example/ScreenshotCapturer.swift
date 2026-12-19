#if DEBUG
import AppKit
import RxAgentSDK
import SwiftUI

@MainActor
enum ScreenshotCapturer {
    static var outputDirectory: URL? {
        guard let path = UserDefaults.standard.string(forKey: "RXAgentCaptureDir"),
              !path.isEmpty else { return nil }
        return URL(filePath: path)
    }

    static func run(
        model: AgentTestbedModel,
        openClientsSheet: @escaping @MainActor () -> Void
    ) async {
        guard let directory = outputDirectory else { return }
        fputs("[capture] starting capture into \(directory.path)\n", stderr)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.activate(ignoringOtherApps: true)

        guard let window = await waitForMainWindow() else {
            fputs("[capture] no main window found\n", stderr)
            NSApp.terminate(nil)
            return
        }
        fputs("[capture] found window: \(window.title) frame=\(window.frame)\n", stderr)
        fputs("[capture] usesShowcaseMode=\(model.usesShowcaseMode) clients=\(model.agent.clients.map(\.displayName))\n", stderr)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 1060, height: 700))
        window.center()
        window.makeKeyAndOrderFront(nil)

        // Wait for models, reasoning levels, and git branch to populate.
        fputs("[capture] refreshing options...\n", stderr)
        await model.agent.refreshClientOptions()
        fputs("[capture] refreshing all client models...\n", stderr)
        await model.agent.refreshAllClientModels()
        fputs("[capture] sleeping 900ms...\n", stderr)
        try? await Task.sleep(for: .milliseconds(900))
        fputs("[capture] capturing example.png...\n", stderr)

        // 1. Welcome / empty state chat UI
        captureWindow(window, to: directory.appending(path: "example.png"))
        fputs("[capture] saved example.png\n", stderr)

        // 2. Open model picker popover (Thinking level slider + Fast mode + Account chip)
        let pickerNotification = Notification.Name("RxAgentSDK.DebugModelPicker")
        NotificationCenter.default.post(
            name: pickerNotification,
            object: nil,
            userInfo: ["presented": true, "choosingModel": false]
        )
        try? await Task.sleep(for: .milliseconds(700))
        fputs("[capture] childWindows for model-picker: \((window.childWindows ?? []).count), appWindows: \(NSApp.windows.count)\n", stderr)
        captureWindow(window, to: directory.appending(path: "model-picker.png"))
        fputs("[capture] saved model-picker.png\n", stderr)

        // 3. Navigate into Select model grouped list
        NotificationCenter.default.post(
            name: pickerNotification,
            object: nil,
            userInfo: ["presented": true, "choosingModel": true]
        )
        try? await Task.sleep(for: .milliseconds(500))
        captureWindow(window, to: directory.appending(path: "model-list.png"))
        fputs("[capture] saved model-list.png\n", stderr)

        // Close popover before sending a message.
        NotificationCenter.default.post(
            name: pickerNotification,
            object: nil,
            userInfo: ["presented": false, "choosingModel": false]
        )
        try? await Task.sleep(for: .milliseconds(400))

        // 4. Send a message and capture the active chat with grouped tool calls & diff
        model.agent.send("Clean up the greeting")
        for _ in 0 ..< 100 {
            try? await Task.sleep(for: .milliseconds(100))
            if !model.agent.phase.isBusy && !model.agent.thread.messages.isEmpty {
                break
            }
        }
        try? await Task.sleep(for: .milliseconds(600))
        captureWindow(window, to: directory.appending(path: "chat.png"))
        fputs("[capture] saved chat.png\n", stderr)

        // 5. Open Manage Clients settings sheet
        openClientsSheet()
        try? await Task.sleep(for: .milliseconds(700))
        captureWindow(window, to: directory.appending(path: "clients.png"))
        fputs("[capture] saved clients.png\n", stderr)

        try? await Task.sleep(for: .milliseconds(150))
        exit(0)
    }

    private static func waitForMainWindow() async -> NSWindow? {
        for _ in 0 ..< 40 {
            if let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) {
                return window
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return NSApp.windows.first(where: { $0.contentView != nil })
    }

    @discardableResult
    private static func pressElement(identifier: String, in windows: [NSWindow]) -> Bool {
        var visited = Set<ObjectIdentifier>()
        for window in windows {
            if let match = findElement(identifier: identifier, root: window, visited: &visited) {
                return match.accessibilityPerformPress()
            }
        }
        return false
    }

    private static func findElement(
        identifier: String,
        root: AnyObject,
        visited: inout Set<ObjectIdentifier>
    ) -> NSAccessibilityProtocol? {
        let oid = ObjectIdentifier(root)
        guard visited.insert(oid).inserted else { return nil }

        if let element = root as? NSAccessibilityProtocol {
            if element.accessibilityIdentifier() == identifier {
                return element
            }
            if let children = element.accessibilityChildren() {
                for child in children {
                    if let found = findElement(identifier: identifier, root: child as AnyObject, visited: &visited) {
                        return found
                    }
                }
            }
        }
        if let view = root as? NSView {
            for subview in view.subviews {
                if let found = findElement(identifier: identifier, root: subview, visited: &visited) {
                    return found
                }
            }
        }
        if let window = root as? NSWindow, let content = window.contentView {
            if let superview = content.superview,
               let found = findElement(identifier: identifier, root: superview, visited: &visited) {
                return found
            }
            if let found = findElement(identifier: identifier, root: content, visited: &visited) {
                return found
            }
        }
        return nil
    }

    private static func captureWindow(_ window: NSWindow, to url: URL) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        guard let rootView = window.contentView?.superview ?? window.contentView else { return }
        let darkAppearance = NSAppearance(named: .darkAqua)
        window.appearance = darkAppearance
        rootView.appearance = darkAppearance
        rootView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let scale = window.backingScaleFactor
        let bounds = rootView.bounds
        let pixelWidth = Int((bounds.width * scale).rounded())
        let pixelHeight = Int((bounds.height * scale).rounded())
        guard pixelWidth > 0, pixelHeight > 0 else { return }

        guard let baseRep = rootView.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        darkAppearance?.performAsCurrentDrawingAppearance {
            rootView.cacheDisplay(in: bounds, to: baseRep)
        }

        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        context.scaleBy(x: scale, y: scale)

        // Clip to standard macOS window rounded rectangle so corners are crisp.
        let windowPath = CGPath(roundedRect: bounds, cornerWidth: 16, cornerHeight: 16, transform: nil)
        context.addPath(windowPath)
        context.clip()

        if let baseCG = baseRep.cgImage {
            context.draw(baseCG, in: bounds)
        }

        let attachedSheet = window.attachedSheet
        let popoverWindows = NSApp.windows.filter {
            $0.isVisible && $0 !== window && String(describing: type(of: $0)).localizedCaseInsensitiveContains("popover")
        }
        let overlays = ((window.childWindows ?? []) + popoverWindows + (attachedSheet.map { [$0] } ?? []))
            .filter { $0.isVisible && $0 !== window }
        var seenOverlay = Set<ObjectIdentifier>()

        for overlay in overlays where seenOverlay.insert(ObjectIdentifier(overlay)).inserted {
            let isPopover = String(describing: type(of: overlay)).localizedCaseInsensitiveContains("popover")
            overlay.appearance = darkAppearance

            if isPopover, let contentView = overlay.contentView {
                // Capture only the SwiftUI content view so macOS 26 Liquid Glass
                // normal-map frames do not bleed into offscreen cacheDisplay.
                contentView.appearance = darkAppearance
                contentView.layoutSubtreeIfNeeded()
                let contentBounds = contentView.bounds
                guard let contentRep = contentView.bitmapImageRepForCachingDisplay(in: contentBounds) else { continue }
                darkAppearance?.performAsCurrentDrawingAppearance {
                    contentView.cacheDisplay(in: contentBounds, to: contentRep)
                }
                guard let contentCG = contentRep.cgImage else { continue }

                let contentInWindow = overlay.convertToScreen(contentView.convert(contentBounds, to: nil))
                let contentRect = CGRect(
                    x: contentInWindow.origin.x - window.frame.origin.x,
                    y: contentInWindow.origin.y - window.frame.origin.y,
                    width: contentInWindow.width,
                    height: contentInWindow.height
                )

                let arrowWidth: CGFloat = 22
                let arrowHeight: CGFloat = 10
                let radius: CGFloat = 16
                let bubblePath = popoverBubblePath(
                    rect: contentRect,
                    cornerRadius: radius,
                    arrowWidth: arrowWidth,
                    arrowHeight: arrowHeight
                )

                context.saveGState()
                context.setShadow(
                    offset: CGSize(width: 0, height: -8),
                    blur: 24,
                    color: NSColor.black.withAlphaComponent(0.55).cgColor
                )
                context.addPath(bubblePath)
                context.setFillColor(NSColor(srgbRed: 0.21, green: 0.21, blue: 0.20, alpha: 0.96).cgColor)
                context.fillPath()
                context.restoreGState()

                context.saveGState()
                context.addPath(bubblePath)
                context.clip()
                context.draw(contentCG, in: contentRect)
                context.restoreGState()

                context.saveGState()
                context.addPath(bubblePath)
                context.setStrokeColor(NSColor.white.withAlphaComponent(0.20).cgColor)
                context.setLineWidth(1)
                context.strokePath()
                context.restoreGState()
                continue
            }

            guard let overlayView = overlay.contentView?.superview ?? overlay.contentView else { continue }
            overlayView.appearance = darkAppearance
            overlayView.layoutSubtreeIfNeeded()
            overlay.displayIfNeeded()
            let overlayBounds = overlayView.bounds
            guard let overlayRep = overlayView.bitmapImageRepForCachingDisplay(in: overlayBounds) else { continue }
            darkAppearance?.performAsCurrentDrawingAppearance {
                overlayView.cacheDisplay(in: overlayBounds, to: overlayRep)
            }
            guard let overlayCG = overlayRep.cgImage else { continue }

            if overlay === attachedSheet {
                context.setFillColor(NSColor.black.withAlphaComponent(0.32).cgColor)
                context.fill(bounds)
            }

            let relativeRect = CGRect(
                x: overlay.frame.origin.x - window.frame.origin.x,
                y: overlay.frame.origin.y - window.frame.origin.y,
                width: overlay.frame.width,
                height: overlay.frame.height
            )

            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: -8),
                blur: 24,
                color: NSColor.black.withAlphaComponent(0.45).cgColor
            )
            context.draw(overlayCG, in: relativeRect)
            context.restoreGState()
        }

        guard let finalImage = context.makeImage() else { return }
        let finalRep = NSBitmapImageRep(cgImage: finalImage)
        finalRep.size = bounds.size
        guard let png = finalRep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }

    /// Rounded popover path with a centered downward-pointing arrow matching macOS NSPopover.
    private static func popoverBubblePath(
        rect: CGRect,
        cornerRadius r: CGFloat,
        arrowWidth: CGFloat,
        arrowHeight: CGFloat
    ) -> CGPath {
        let path = CGMutablePath()
        let minX = rect.minX
        let maxX = rect.maxX
        let minY = rect.minY
        let maxY = rect.maxY
        let midX = rect.midX
        let halfArrow = arrowWidth / 2

        path.move(to: CGPoint(x: minX + r, y: minY))
        // Bottom edge up to arrow
        path.addLine(to: CGPoint(x: midX - halfArrow, y: minY))
        path.addQuadCurve(
            to: CGPoint(x: midX - 2, y: minY - arrowHeight + 1.5),
            control: CGPoint(x: midX - halfArrow * 0.45, y: minY)
        )
        path.addQuadCurve(
            to: CGPoint(x: midX + 2, y: minY - arrowHeight + 1.5),
            control: CGPoint(x: midX, y: minY - arrowHeight - 0.5)
        )
        path.addQuadCurve(
            to: CGPoint(x: midX + halfArrow, y: minY),
            control: CGPoint(x: midX + halfArrow * 0.45, y: minY)
        )
        // Bottom-right corner
        path.addLine(to: CGPoint(x: maxX - r, y: minY))
        path.addArc(tangent1End: CGPoint(x: maxX, y: minY), tangent2End: CGPoint(x: maxX, y: minY + r), radius: r)
        // Right edge & top-right corner
        path.addLine(to: CGPoint(x: maxX, y: maxY - r))
        path.addArc(tangent1End: CGPoint(x: maxX, y: maxY), tangent2End: CGPoint(x: maxX - r, y: maxY), radius: r)
        // Top edge & top-left corner
        path.addLine(to: CGPoint(x: minX + r, y: maxY))
        path.addArc(tangent1End: CGPoint(x: minX, y: maxY), tangent2End: CGPoint(x: minX, y: maxY - r), radius: r)
        // Left edge & bottom-left corner
        path.addLine(to: CGPoint(x: minX, y: minY + r))
        path.addArc(tangent1End: CGPoint(x: minX, y: minY), tangent2End: CGPoint(x: minX + r, y: minY), radius: r)
        path.closeSubpath()
        return path
    }
}
#endif
