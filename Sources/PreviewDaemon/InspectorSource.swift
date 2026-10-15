enum InspectorSource {
    static let swift = ###"""
import Foundation
import UIKit

typealias JSON = [String: Any]

private let agentVersion = "0.1.0"
private let mainThreadStartTimeout: TimeInterval = 2
private let mainThreadWorkTimeout: TimeInterval = 10
private let maxRequestBytes = 1 << 20
private let maxPathDepth = 400

private enum AgentFailure: Error {
    case message(String)
}

/// Entry point called from `boot.c` once the host process is up; starts the socket server exactly once.
@_cdecl("PreviewAgentStart")
public func PreviewAgentStart() {
    guard let raw = ProcessInfo.processInfo.environment["PREVIEW_AGENT_PORT"],
          let port = UInt16(raw), port > 0 else { return }
    AgentServer.shared.start(port: port)
}


private final class MainCall<T> {
    private let lock = NSLock()
    private var state = 0
    private var value: Result<T, AgentFailure>?

    /// Runs `work` on the main queue and waits for it, giving up if the main thread never picks it up or never finishes.
    static func run(_ work: @escaping () throws -> T) -> Result<T, AgentFailure> {
        let call = MainCall<T>()
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            call.lock.lock()
            if call.state == 3 { call.lock.unlock(); return }
            call.state = 1
            call.lock.unlock()
            started.signal()
            let outcome: Result<T, AgentFailure>
            do {
                outcome = .success(try work())
            } catch AgentFailure.message(let text) {
                outcome = .failure(.message(text))
            } catch {
                outcome = .failure(.message("\(error)"))
            }
            call.lock.lock()
            call.value = outcome
            call.state = 2
            call.lock.unlock()
            finished.signal()
        }
        if started.wait(timeout: .now() + mainThreadStartTimeout) == .timedOut {
            call.lock.lock()
            if call.state == 0 {
                call.state = 3
                call.lock.unlock()
                return .failure(.message("main thread did not respond within \(Int(mainThreadStartTimeout))s"))
            }
            call.lock.unlock()
        }
        if finished.wait(timeout: .now() + mainThreadWorkTimeout) == .timedOut {
            return .failure(.message("main thread work did not finish within \(Int(mainThreadWorkTimeout))s"))
        }
        call.lock.lock()
        defer { call.lock.unlock() }
        return call.value ?? .failure(.message("no result"))
    }
}


private final class AgentServer {
    static let shared = AgentServer()

    private let lock = NSLock()
    private var running = false

    func start(port: UInt16) {
        lock.lock()
        if running { lock.unlock(); return }
        running = true
        lock.unlock()
        let thread = Thread { [self] in serve(port: port) }
        thread.name = "PreviewAgent.server"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func serve(port: UInt16) {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { return fail("socket() failed errno=\(errno)") }
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { close(listener); return fail("bind(\(port)) failed errno=\(errno)") }
        guard listen(listener, 4) == 0 else { close(listener); return fail("listen() failed errno=\(errno)") }
        NSLog("PreviewAgent %@ listening on 127.0.0.1:%d", agentVersion, Int(port))
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 { if errno == EINTR { continue }; return fail("accept() failed errno=\(errno)") }
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            handle(client: client, listener: listener)
        }
    }

    private func fail(_ text: String) {
        NSLog("PreviewAgent: %@", text)
        lock.lock()
        running = false
        lock.unlock()
    }

    /// Serves one connection until it closes; a newer connection waiting on the listener replaces it.
    private func handle(client: Int32, listener: Int32) {
        defer { close(client) }
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            var fds = [
                pollfd(fd: client, events: Int16(POLLIN), revents: 0),
                pollfd(fd: listener, events: Int16(POLLIN), revents: 0),
            ]
            let ready = poll(&fds, 2, -1)
            if ready < 0 { if errno == EINTR { continue }; return }
            if fds[1].revents & Int16(POLLIN) != 0 { return }
            if fds[0].revents & Int16(POLLIN | POLLHUP | POLLERR) == 0 { continue }
            let count = recv(client, &chunk, chunk.count, 0)
            if count <= 0 { return }
            pending.append(chunk, count: count)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending.subdata(in: pending.startIndex..<newline)
                pending.removeSubrange(pending.startIndex...newline)
                if line.isEmpty { continue }
                let response = respond(to: line)
                if !send(response, to: client) { return }
            }
            if pending.count > maxRequestBytes { return }
        }
    }

    private func send(_ data: Data, to client: Int32) -> Bool {
        var out = data
        out.append(0x0A)
        return out.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.send(client, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                if written <= 0 { if errno == EINTR { continue }; return false }
                offset += written
            }
            return true
        }
    }

    private func respond(to line: Data) -> Data {
        var identifier: Any = NSNull()
        var reply: JSON
        do {
            guard let request = try JSONSerialization.jsonObject(with: line) as? JSON else {
                throw AgentFailure.message("request must be a JSON object")
            }
            identifier = request["id"] ?? NSNull()
            guard let op = request["op"] as? String else { throw AgentFailure.message("missing op") }
            reply = try Dispatcher.perform(op: op, request: request)
            reply["ok"] = true
        } catch AgentFailure.message(let text) {
            reply = ["ok": false, "error": text]
        } catch {
            reply = ["ok": false, "error": "\(error)"]
        }
        reply["id"] = identifier
        if let data = try? JSONSerialization.data(withJSONObject: reply) { return data }
        let fallback: JSON = ["id": identifier, "ok": false, "error": "response was not serializable"]
        return (try? JSONSerialization.data(withJSONObject: fallback)) ?? Data("{\"ok\":false}".utf8)
    }
}


private enum Dispatcher {
    static func perform(op: String, request: JSON) throws -> JSON {
        switch op {
        case "ping":
            return [:]
        case "hello":
            return try onMain { try Inspector.hello() }
        case "tree":
            let depth = intValue(request["maxDepth"]) ?? 12
            let nodes = intValue(request["maxNodes"]) ?? 1500
            return try onMain { try Inspector.tree(maxDepth: max(0, depth), maxNodes: max(1, nodes)) }
        case "hit":
            guard let x = doubleValue(request["x"]), let y = doubleValue(request["y"]) else {
                throw AgentFailure.message("hit needs numeric x and y")
            }
            return try onMain { try Inspector.hit(x: x, y: y) }
        case "audit":
            let limit = intValue(request["maxFindings"]) ?? 500
            let strict = (request["strict"] as? Bool) ?? false
            return try onMain { try Auditor.run(maxFindings: max(1, limit), strict: strict) }
        default:
            throw AgentFailure.message("unknown op \(op)")
        }
    }

    private static func onMain(_ work: @escaping () throws -> JSON) throws -> JSON {
        switch MainCall<JSON>.run(work) {
        case .success(let value): return value
        case .failure(let failure): throw failure
        }
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let n = any as? NSNumber { return n.intValue }
        return nil
    }

    private static func doubleValue(_ any: Any?) -> Double? {
        if let n = any as? NSNumber { return n.doubleValue }
        return nil
    }
}


private func num(_ value: CGFloat) -> Double {
    let d = Double(value)
    guard d.isFinite else { return 0 }
    return (d * 100).rounded() / 100
}

private func num(_ value: Double) -> Double {
    guard value.isFinite else { return 0 }
    return (value * 100).rounded() / 100
}

private func shortClassName(_ object: AnyObject) -> String {
    let full = NSStringFromClass(type(of: object))
    guard let dot = full.lastIndex(of: ".") else { return full }
    return String(full[full.index(after: dot)...])
}

private func nonEmpty(_ text: String?) -> String? {
    guard let text = text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return text
}

private func clipped(_ text: String, limit: Int = 500) -> String {
    text.count > limit ? String(text.prefix(limit)) : text
}

private func orNull(_ value: Any?) -> Any { value ?? NSNull() }

private struct RGBA {
    var r: Double
    var g: Double
    var b: Double
    var a: Double

    var hex: String {
        func byte(_ x: Double) -> Int { Int((min(max(x, 0), 1) * 255).rounded()) }
        let base = String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
        return a < 0.999 ? base + String(format: "%02X", byte(a)) : base
    }

    var luminance: Double {
        func lin(_ c: Double) -> Double {
            let v = min(max(c, 0), 1)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    func over(_ base: RGBA) -> RGBA {
        RGBA(
            r: r * a + base.r * (1 - a),
            g: g * a + base.g * (1 - a),
            b: b * a + base.b * (1 - a),
            a: 1
        )
    }
}

private func resolve(_ color: UIColor?, in traits: UITraitCollection) -> RGBA? {
    guard let color = color else { return nil }
    let resolved = color.resolvedColor(with: traits)
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    if resolved.getRed(&r, green: &g, blue: &b, alpha: &a) {
        return RGBA(r: Double(r), g: Double(g), b: Double(b), a: Double(a))
    }
    var w: CGFloat = 0
    if resolved.getWhite(&w, alpha: &a) {
        return RGBA(r: Double(w), g: Double(w), b: Double(w), a: Double(a))
    }
    if let space = CGColorSpace(name: CGColorSpace.sRGB),
       let converted = resolved.cgColor.converted(to: space, intent: .defaultIntent, options: nil),
       let c = converted.components, c.count >= 4 {
        return RGBA(r: Double(c[0]), g: Double(c[1]), b: Double(c[2]), a: Double(c[3]))
    }
    return nil
}

private func hexString(_ color: UIColor?, in traits: UITraitCollection) -> Any {
    guard let rgba = resolve(color, in: traits) else { return NSNull() }
    return rgba.hex
}

private func styleName(_ style: UIUserInterfaceStyle) -> String {
    switch style {
    case .dark: return "dark"
    case .light: return "light"
    default: return "unspecified"
    }
}


private enum Scene {
    static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let ordered = scenes.sorted { lhs, rhs in
            (lhs.activationState == .foregroundActive ? 0 : 1) < (rhs.activationState == .foregroundActive ? 0 : 1)
        }
        for scene in ordered {
            if let key = scene.keyWindow { return key }
            if let key = scene.windows.first(where: { $0.isKeyWindow }) { return key }
        }
        for scene in ordered {
            if let first = scene.windows.first(where: { !$0.isHidden }) { return first }
        }
        return nil
    }

    static func requireKeyWindow() throws -> UIWindow {
        guard let window = keyWindow() else { throw AgentFailure.message("no key window") }
        return window
    }

    static func windowCount() -> Int {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.reduce(0) { $0 + $1.windows.count }
    }
}

private func pathID(of view: UIView, root: UIWindow) -> String? {
    var indices: [Int] = []
    var current = view
    var guardCount = 0
    while current !== root {
        guard let parent = current.superview, let index = parent.subviews.firstIndex(of: current) else { return nil }
        indices.append(index)
        current = parent
        guardCount += 1
        if guardCount > 2000 { return nil }
    }
    return (["0"] + indices.reversed().map(String.init)).joined(separator: ".")
}

private func frameInWindow(_ view: UIView, window: UIWindow) -> CGRect {
    if view === window { return window.bounds }
    return view.convert(view.bounds, to: window)
}

private func frameArray(_ rect: CGRect) -> [Double] {
    [num(rect.origin.x), num(rect.origin.y), num(rect.size.width), num(rect.size.height)]
}

private func isEffectivelyVisible(_ view: UIView) -> Bool {
    var current: UIView? = view
    while let v = current {
        if v.isHidden || v.alpha < 0.01 { return false }
        current = v.superview
    }
    return true
}


private enum Describe {
    static let traitNames: [(UIAccessibilityTraits, String)] = [
        (.button, "button"), (.link, "link"), (.header, "header"), (.image, "image"),
        (.selected, "selected"), (.notEnabled, "notEnabled"), (.staticText, "staticText"),
        (.searchField, "searchField"), (.adjustable, "adjustable"), (.keyboardKey, "keyboardKey"),
        (.summaryElement, "summaryElement"), (.updatesFrequently, "updatesFrequently"),
        (.playsSound, "playsSound"), (.startsMediaSession, "startsMediaSession"),
        (.allowsDirectInteraction, "allowsDirectInteraction"), (.causesPageTurn, "causesPageTurn"),
        (.tabBar, "tabBar"),
    ]

    static func traits(of view: UIView) -> [String] {
        let value = view.accessibilityTraits
        return traitNames.filter { value.contains($0.0) }.map { $0.1 }
    }

    static func isSecure(_ view: UIView) -> Bool {
        if let field = view as? UITextField { return field.isSecureTextEntry }
        if let text = view as? UITextView { return text.isSecureTextEntry }
        return false
    }

    static func text(of view: UIView) -> String? {
        if isSecure(view) { return nil }
        switch view {
        case let label as UILabel:
            return nonEmpty(label.attributedText?.string ?? label.text)
        case let field as UITextField:
            return nonEmpty(field.text)
        case let text as UITextView:
            return nonEmpty(text.text)
        case let button as UIButton:
            return nonEmpty(
                button.currentTitle ?? button.currentAttributedTitle?.string
                    ?? button.configuration?.title ?? button.configuration?.attributedTitle.map { String($0.characters) }
            )
        default:
            return nil
        }
    }

    static func textColor(of view: UIView) -> UIColor? {
        switch view {
        case let label as UILabel: return label.textColor
        case let field as UITextField: return field.textColor
        case let text as UITextView: return text.textColor
        case let button as UIButton: return button.currentTitleColor
        default: return nil
        }
    }

    static func font(of view: UIView) -> UIFont? {
        switch view {
        case let label as UILabel: return label.font
        case let field as UITextField: return field.font
        case let text as UITextView: return text.font
        case let button as UIButton: return button.titleLabel?.font
        default: return nil
        }
    }

    static func controlTargets(_ control: UIControl) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for target in control.allTargets {
            let object: Any? = (target.base is NSNull) ? nil : target.base
            for event in [UIControl.Event.touchUpInside, .primaryActionTriggered] {
                for action in control.actions(forTarget: object, forControlEvent: event) ?? [] where seen.insert(action).inserted {
                    ordered.append(action)
                }
            }
        }
        return ordered
    }

    static func node(for view: UIView, id: String, window: UIWindow) -> JSON {
        let traitsCollection = view.traitCollection
        var node: JSON = [
            "id": id,
            "class": shortClassName(view),
            "frame": frameArray(frameInWindow(view, window: window)),
            "hidden": view.isHidden,
            "alpha": num(view.alpha),
            "clips": view.clipsToBounds,
            "interactive": view.isUserInteractionEnabled,
            "childCount": view.subviews.count,
        ]
        node["text"] = orNull(text(of: view).map { clipped($0) })
        var placeholder: String?
        if let field = view as? UITextField { placeholder = nonEmpty(field.placeholder ?? field.attributedPlaceholder?.string) }
        node["placeholder"] = orNull(placeholder)
        node["accessibility"] = [
            "label": orNull(nonEmpty(view.accessibilityLabel).map { clipped($0) }),
            "identifier": orNull(nonEmpty(view.accessibilityIdentifier)),
            "hint": orNull(nonEmpty(view.accessibilityHint).map { clipped($0) }),
            "value": orNull(nonEmpty(isSecure(view) ? nil : view.accessibilityValue).map { clipped($0) }),
            "traits": traits(of: view),
            "isElement": view.isAccessibilityElement,
        ] as JSON
        node["background"] = hexString(view.backgroundColor, in: traitsCollection)
        node["textColor"] = text(of: view) != nil || view is UITextField || view is UITextView
            ? hexString(textColor(of: view), in: traitsCollection) : NSNull()
        if let font = font(of: view) {
            node["font"] = ["name": font.fontName, "size": num(font.pointSize)] as JSON
        } else {
            node["font"] = NSNull()
        }
        if let control = view as? UIControl {
            node["enabled"] = control.isEnabled
            node["controlTargets"] = controlTargets(control)
        }
        return node
    }
}


private enum Inspector {
    static func hello() throws -> JSON {
        let window = try Scene.requireKeyWindow()
        let info = Bundle.main.infoDictionary ?? [:]
        let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? ProcessInfo.processInfo.processName
        let insets = window.safeAreaInsets
        let traits = window.traitCollection
        return [
            "agentVersion": agentVersion,
            "app": name,
            "bundleId": orNull(Bundle.main.bundleIdentifier),
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "window": ["width": num(window.bounds.width), "height": num(window.bounds.height)] as JSON,
            "scale": num(window.screen.scale),
            "safeArea": [
                "top": num(insets.top), "left": num(insets.left),
                "bottom": num(insets.bottom), "right": num(insets.right),
            ] as JSON,
            "userInterfaceStyle": styleName(traits.userInterfaceStyle),
            "preferredContentSizeCategory": traits.preferredContentSizeCategory.rawValue,
            "windowCount": Scene.windowCount(),
            "ops": ["hello", "ping", "tree", "hit", "audit"],
        ]
    }

    static func tree(maxDepth: Int, maxNodes: Int) throws -> JSON {
        let window = try Scene.requireKeyWindow()
        var count = 0
        var deepest = 0
        var truncated = false

        func build(_ view: UIView, id: String, depth: Int) -> JSON {
            count += 1
            deepest = max(deepest, depth)
            var node = Describe.node(for: view, id: id, window: window)
            var children: [JSON] = []
            let subviews = view.subviews
            if depth >= maxDepth {
                if !subviews.isEmpty { node["truncated"] = true; truncated = true }
            } else {
                for (index, child) in subviews.enumerated() {
                    if count >= maxNodes { node["truncated"] = true; truncated = true; break }
                    children.append(build(child, id: "\(id).\(index)", depth: depth + 1))
                }
            }
            node["children"] = children
            return node
        }

        let root = build(window, id: "0", depth: 0)
        return ["root": root, "nodeCount": count, "depth": deepest, "truncated": truncated]
    }

    static func hit(x: Double, y: Double) throws -> JSON {
        let window = try Scene.requireKeyWindow()
        let point = CGPoint(x: x, y: y)
        guard window.bounds.contains(point) else {
            return ["path": [String](), "node": NSNull(), "touchTarget": NSNull()]
        }
        var chain: [(UIView, String)] = [(window, "0")]
        var current: UIView = window
        var descended = true
        while descended && chain.count < maxPathDepth {
            descended = false
            for (index, child) in current.subviews.enumerated().reversed() {
                guard !child.isHidden, child.alpha >= 0.01, child.isUserInteractionEnabled else { continue }
                let local = child.convert(point, from: window)
                guard child.point(inside: local, with: nil), child.hitTest(local, with: nil) != nil else { continue }
                chain.append((child, "\(chain.last!.1).\(index)"))
                current = child
                descended = true
                break
            }
        }
        let (view, id) = chain.last!
        var reply: JSON = [
            "path": chain.map { $0.1 },
            "node": Describe.node(for: view, id: id, window: window).merging(["children": [JSON]()]) { a, _ in a },
        ]
        if let real = window.hitTest(point, with: nil), let realID = pathID(of: real, root: window) {
            reply["touchTarget"] = ["id": realID, "class": shortClassName(real)] as JSON
        } else {
            reply["touchTarget"] = NSNull()
        }
        return reply
    }
}


private enum Auditor {
    static let minTarget: CGFloat = 44
    static let aaNormal = 4.5
    static let aaLarge = 3.0
    static let skipAncestors: [AnyClass] = [UISegmentedControl.self, UIDatePicker.self, UIPickerView.self, UISearchBar.self]

    private static var strict = false
    private static var trustedSystemColors = 0

    private static let systemTextColors: [UIColor] = [
        .label, .secondaryLabel, .tertiaryLabel, .quaternaryLabel, .placeholderText, .link,
        .systemBlue, .systemRed, .systemGreen, .systemOrange, .systemYellow, .systemPink,
        .systemPurple, .systemTeal, .systemIndigo, .systemMint, .systemCyan, .systemBrown,
    ]

    /// Apple's own semantic text colors are trusted unless the request is strict: they are chosen by the platform, not the app.
    private static func isSystemTextColor(_ color: UIColor?, in traits: UITraitCollection) -> Bool {
        guard let mine = resolve(color, in: traits) else { return false }
        return systemTextColors.contains { system in
            guard let other = resolve(system, in: traits) else { return false }
            return abs(mine.r - other.r) < 0.004 && abs(mine.g - other.g) < 0.004
                && abs(mine.b - other.b) < 0.004 && abs(mine.a - other.a) < 0.004
        }
    }

    static func run(maxFindings: Int, strict: Bool) throws -> JSON {
        self.strict = strict
        trustedSystemColors = 0
        let window = try Scene.requireKeyWindow()
        var findings: [JSON] = []
        var visited = 0
        let limit = 6000

        func visit(_ view: UIView, id: String) {
            visited += 1
            if findings.count < maxFindings {
                findings.append(contentsOf: audit(view, id: id, window: window))
            }
            guard visited < limit else { return }
            for (index, child) in view.subviews.enumerated() where !child.isHidden && child.alpha >= 0.01 {
                visit(child, id: "\(id).\(index)")
            }
        }
        visit(window, id: "0")

        let capped = Array(findings.prefix(maxFindings))
        var counts: [String: Int] = [:]
        for finding in capped { counts[finding["kind"] as? String ?? "?", default: 0] += 1 }
        return [
            "findings": capped,
            "counts": counts,
            "nodesVisited": visited,
            "trustedSystemColors": trustedSystemColors,
            "truncated": findings.count > maxFindings || visited >= limit,
        ]
    }

    private static func audit(_ view: UIView, id: String, window: UIWindow) -> [JSON] {
        var out: [JSON] = []
        let frame = frameInWindow(view, window: window)
        guard frame.width > 0, frame.height > 0, isEffectivelyVisible(view) else { return out }
        if let finding = contrast(view, id: id) { out.append(finding) }
        if let finding = tapTarget(view, id: id, frame: frame) { out.append(finding) }
        if let finding = truncation(view, id: id) { out.append(finding) }
        if let finding = missingLabel(view, id: id) { out.append(finding) }
        return out
    }

    private static func finding(
        kind: String, severity: String, id: String, view: UIView, text: String?,
        message: String, measured: Any, required: Any
    ) -> JSON {
        [
            "kind": kind, "severity": severity, "nodeId": id, "class": shortClassName(view),
            "text": orNull(text.map { clipped($0, limit: 120) }), "message": message,
            "measured": measured, "required": required,
        ]
    }

    private static func isSkippedContainer(_ view: UIView) -> Bool {
        skipAncestors.contains { view.isKind(of: $0) }
    }

    private static func hasAncestor(of view: UIView, matching test: (UIView) -> Bool) -> Bool {
        var current = view.superview
        while let v = current {
            if test(v) { return true }
            current = v.superview
        }
        return false
    }

    /// The button this label draws the title of, so a title finding lands on the control a person taps.
    private static func owner(of view: UIView) -> UIView {
        if let button = view.superview as? UIButton, button.titleLabel === view { return button }
        return view
    }


    private static func isLarge(_ font: UIFont?) -> Bool {
        guard let font = font else { return false }
        let size = Double(font.pointSize)
        if size >= 24 { return true }
        let descriptor = font.fontDescriptor
        let weight = (descriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any])?[.weight] as? Double ?? 0
        let bold = descriptor.symbolicTraits.contains(.traitBold) || weight >= Double(UIFont.Weight.bold.rawValue)
        return size >= 18.66 && bold
    }

    private struct Backdrop {
        var color: RGBA
        var assumed: Bool
    }

    /// Composites the translucent backgrounds from `view` up to the first opaque-ish one; nil when the backdrop cannot be known.
    private static func backdrop(of view: UIView) -> Backdrop? {
        var layers: [RGBA] = []
        var opaque = false
        var current: UIView? = view
        while let v = current {
            if v is UIVisualEffectView && v !== view { return nil }
            if let button = v as? UIButton {
                if let configuration = button.configuration {
                    if let bg = resolve(configuration.background.backgroundColor ?? configuration.baseBackgroundColor, in: v.traitCollection) {
                        layers.append(bg)
                        if bg.a >= 0.95 { opaque = true; break }
                    } else if v.backgroundColor == nil {
                        return nil
                    }
                } else if button.currentBackgroundImage != nil && v.backgroundColor == nil {
                    return nil
                }
            }
            if let bg = resolve(v.backgroundColor, in: v.traitCollection) ?? layerColor(v) {
                if bg.a > 0.001 { layers.append(bg) }
                if bg.a >= 0.95 { opaque = true; break }
            }
            current = v.superview
        }
        let dark = view.traitCollection.userInterfaceStyle == .dark
        let base = dark ? RGBA(r: 0, g: 0, b: 0, a: 1) : RGBA(r: 1, g: 1, b: 1, a: 1)
        var result = base
        for layer in layers.reversed() { result = layer.over(result) }
        result.a = 1
        return Backdrop(color: result, assumed: !opaque)
    }

    private static func layerColor(_ view: UIView) -> RGBA? {
        guard let cg = view.layer.backgroundColor else { return nil }
        return resolve(UIColor(cgColor: cg), in: view.traitCollection)
    }

    private static func contrast(_ view: UIView, id: String) -> JSON? {
        guard view is UILabel || view is UITextField || view is UITextView else { return nil }
        guard let text = Describe.text(of: view) else { return nil }
        if hasAncestor(of: view, matching: isSkippedContainer) { return nil }
        if let control = view.superview as? UIControl, !control.isEnabled { return nil }
        if let control = view as? UIControl, !control.isEnabled { return nil }
        guard var foreground = resolve(Describe.textColor(of: view), in: view.traitCollection) else { return nil }
        guard let backdrop = backdrop(of: view) else { return nil }
        var chainAlpha = 1.0
        var walker: UIView? = view
        while let v = walker { chainAlpha *= Double(v.alpha); walker = v.superview }
        foreground.a *= chainAlpha
        let composed = foreground.over(backdrop.color)
        let light = max(composed.luminance, backdrop.color.luminance)
        let dark = min(composed.luminance, backdrop.color.luminance)
        let ratio = (light + 0.05) / (dark + 0.05)
        let large = isLarge(Describe.font(of: view))
        let required = large ? aaLarge : aaNormal
        guard ratio < required else { return nil }
        if !strict && isSystemTextColor(Describe.textColor(of: view), in: view.traitCollection) {
            trustedSystemColors += 1
            return nil
        }
        let target = owner(of: view)
        let message = String(
            format: "Text %@ on %@ has contrast %.2f:1; WCAG AA needs %.1f:1%@",
            RGBA(r: foreground.r, g: foreground.g, b: foreground.b, a: foreground.a).hex,
            backdrop.color.hex, ratio, required,
            backdrop.assumed ? " (no opaque background found, assumed \(view.traitCollection.userInterfaceStyle == .dark ? "black" : "white"))" : ""
        )
        let targetID = target === view ? id : (String(id.split(separator: ".").dropLast().joined(separator: ".")))
        return finding(
            kind: "contrast", severity: backdrop.assumed ? "warn" : "fail", id: targetID, view: target,
            text: text, message: message, measured: num(ratio), required: required
        )
    }


    private static func interactiveElement(_ view: UIView) -> Bool {
        if let control = view as? UIControl { return control.isEnabled && control.isUserInteractionEnabled }
        guard view.isAccessibilityElement else { return false }
        let traits = view.accessibilityTraits
        return traits.contains(.button) || traits.contains(.link) || traits.contains(.adjustable)
    }

    private static func extendedHit(_ view: UIView, horizontal: Bool) -> Bool {
        let b = view.bounds
        let reach: CGFloat = 21.9
        let a = horizontal ? CGPoint(x: b.midX - reach, y: b.midY) : CGPoint(x: b.midX, y: b.midY - reach)
        let c = horizontal ? CGPoint(x: b.midX + reach, y: b.midY) : CGPoint(x: b.midX, y: b.midY + reach)
        return view.point(inside: a, with: nil) && view.point(inside: c, with: nil)
    }

    private static func tapTarget(_ view: UIView, id: String, frame: CGRect) -> JSON? {
        guard interactiveElement(view), !(view is UISwitch) else { return nil }
        if hasAncestor(of: view, matching: { $0 is UIControl || isSkippedContainer($0) }) { return nil }
        let wide = frame.width >= minTarget - 0.01 || extendedHit(view, horizontal: true)
        let tall = frame.height >= minTarget - 0.01 || extendedHit(view, horizontal: false)
        guard !(wide && tall) else { return nil }
        let text = Describe.text(of: view) ?? nonEmpty(view.accessibilityLabel)
        return finding(
            kind: "tapTarget", severity: "fail", id: id, view: view, text: text,
            message: String(format: "Tap target is %.0fx%.0f pt; minimum is 44x44 pt", frame.width, frame.height),
            measured: [num(frame.width), num(frame.height)], required: [44.0, 44.0]
        )
    }


    private static func attributed(_ label: UILabel) -> NSAttributedString? {
        if let attr = label.attributedText, attr.length > 0 { return attr }
        guard let text = nonEmpty(label.text) else { return nil }
        return NSAttributedString(string: text, attributes: [.font: label.font as Any])
    }

    private static func width(of text: NSAttributedString) -> CGFloat {
        let size = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        return ceil(text.boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).width)
    }

    private static func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        let size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        return ceil(text.boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height)
    }

    private static func truncation(_ view: UIView, id: String) -> JSON? {
        if let label = view as? UILabel { return truncatedLabel(label, id: id) }
        if let field = view as? UITextField { return truncatedField(field, id: id) }
        return nil
    }

    private static func lineCount(of text: NSAttributedString, width available: CGFloat) -> Int {
        guard text.length > 0 else { return 0 }
        let one = height(of: NSAttributedString(string: "Hg", attributes: text.attributes(at: 0, effectiveRange: nil)), width: .greatestFiniteMagnitude)
        guard one > 0 else { return 1 }
        return max(1, Int((height(of: text, width: available) / one).rounded()))
    }

    private static func truncatedLabel(_ label: UILabel, id: String) -> JSON? {
        guard let text = attributed(label) else { return nil }
        let bounds = label.bounds
        guard bounds.width >= 1, bounds.height >= 1 else { return nil }
        let fit = label.sizeThatFits(CGSize(width: bounds.width, height: CGFloat.greatestFiniteMagnitude))
        var neededHeight = fit.height
        var neededWidth = bounds.width
        var reasons: [String] = []
        if fit.height > bounds.height + 1 {
            reasons.append(String(format: "needs %.0f pt of height, has %.0f", fit.height, bounds.height))
        }
        if label.numberOfLines > 0 {
            let lines = lineCount(of: text, width: bounds.width)
            if lines > label.numberOfLines {
                neededHeight = max(neededHeight, height(of: text, width: bounds.width))
                reasons.append("needs \(lines) lines, allowed \(label.numberOfLines)")
            }
        }
        if label.numberOfLines == 1 && !label.adjustsFontSizeToFitWidth {
            let wide = width(of: text)
            if wide > bounds.width + 1 {
                neededWidth = wide
                reasons.append(String(format: "needs %.0f pt of width on one line, has %.0f", wide, bounds.width))
            }
        }
        guard !reasons.isEmpty else { return nil }
        let target = owner(of: label)
        let targetID = target === label ? id : String(id.split(separator: ".").dropLast().joined(separator: "."))
        return finding(
            kind: "truncation", severity: "fail", id: targetID, view: target, text: text.string,
            message: "Text is cut off: " + reasons.joined(separator: "; "),
            measured: [num(neededWidth), num(neededHeight)], required: [num(bounds.width), num(bounds.height)]
        )
    }

    private static func truncatedField(_ field: UITextField, id: String) -> JSON? {
        guard !field.isSecureTextEntry, let value = nonEmpty(field.text), let font = field.font else { return nil }
        let available = field.textRect(forBounds: field.bounds)
        guard available.width >= 1 else { return nil }
        let needed = width(of: NSAttributedString(string: value, attributes: [.font: font]))
        guard needed > available.width + 1 else { return nil }
        return finding(
            kind: "truncation", severity: "fail", id: id, view: field, text: value,
            message: String(format: "Text field content needs %.0f pt of width, has %.0f", needed, available.width),
            measured: [num(needed)], required: [num(available.width)]
        )
    }


    private static func missingLabel(_ view: UIView, id: String) -> JSON? {
        let label = nonEmpty(view.accessibilityLabel)
        if let button = view as? UIButton {
            guard label == nil, Describe.text(of: button) == nil else { return nil }
            if hasAncestor(of: view, matching: { $0 is UIControl }) { return nil }
            return finding(
                kind: "missingLabel", severity: "fail", id: id, view: view, text: nil,
                message: "Button has no accessibility label and no title", measured: NSNull(), required: "non-empty accessibilityLabel"
            )
        }
        guard view.isAccessibilityElement, label == nil else { return nil }
        if view is UIImageView {
            return finding(
                kind: "missingLabel", severity: "warn", id: id, view: view, text: nil,
                message: "Image is an accessibility element but has no label", measured: NSNull(), required: "non-empty accessibilityLabel"
            )
        }
        if view is UIControl, !(view is UISwitch), Describe.text(of: view) == nil {
            return finding(
                kind: "missingLabel", severity: "fail", id: id, view: view, text: nil,
                message: "Control is an accessibility element but has no label", measured: NSNull(), required: "non-empty accessibilityLabel"
            )
        }
        return nil
    }
}
"""###

    static let boot = ###"""
#include <dispatch/dispatch.h>
#include <stdlib.h>

extern void PreviewAgentStart(void);

__attribute__((constructor))
static void preview_agent_boot(void) {
    const char *port = getenv("PREVIEW_AGENT_PORT");
    if (port == NULL || port[0] == '\0') {
        return;
    }
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
        ^{ PreviewAgentStart(); }
    );
}
"""###
}
