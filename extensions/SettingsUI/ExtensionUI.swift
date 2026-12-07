import Foundation
import JavaScriptCore
import UIKit

/// The native side of `tg.ui`. Scripts build a small view tree that floats above the app, so an extension can
/// draw a clock, a panel or a button without the app being rebuilt. Every view belongs to the script that made
/// it and is dropped together with the script context.
///
/// The tree is hosted in a per-script passthrough root on the key window: empty space lets scrolls and taps go
/// through, only real controls swallow touches.

private final class ExtensionUIRootView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        for subview in self.subviews.reversed() where !subview.isHidden && subview.alpha > 0.01 {
            if let hit = subview.hitTest(subview.convert(point, from: self), with: event), hit !== self {
                return hit
            }
        }
        return nil
    }
}

private final class ExtensionUIElement {
    let handle: Int
    let script: String
    let view: UIView
    weak var parent: UIView?
    weak var js: JSContext?
    var anchor = CGPoint.zero
    var offset = CGPoint.zero
    var dragOffset = CGPoint.zero
    var width: CGFloat?
    var height: CGFloat?
    var draggable = false
    var onTap: JSValue?

    init(handle: Int, script: String, view: UIView, js: JSContext?) {
        self.handle = handle
        self.script = script
        self.view = view
        self.js = js
    }
}

final class ExtensionUIHost: NSObject {
    static let shared = ExtensionUIHost()

    private weak var container: ExtensionUIRootView?
    private weak var host: UIView?
    private var roots: [String: ExtensionUIRootView] = [:]
    private var elements: [Int: ExtensionUIElement] = [:]
    private var next = 1
    private var observer: NSObjectProtocol?
    private var rotationObserver: NSObjectProtocol?

    private override init() {
        super.init()
        self.observer = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.attach()
            self?.layout()
        }
        self.rotationObserver = NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async {
                self?.layout()
            }
        }
    }

    deinit {
        if let observer = self.observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if let rotationObserver = self.rotationObserver {
            NotificationCenter.default.removeObserver(rotationObserver)
        }
    }

    // MARK: - Host

    /// Puts the shared container on the current key window. Called again after the app returns from the background.
    func attach() {
        guard let window = Self.keyWindow() else {
            return
        }
        if let container = self.container, container.superview === window.rootViewController?.view {
            self.host = window
            return
        }
        guard let root = window.rootViewController?.view else {
            return
        }
        let container = self.container ?? ExtensionUIRootView()
        container.frame = root.bounds
        container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.backgroundColor = .clear
        root.addSubview(container)
        self.container = container
        self.host = root
        for child in self.roots.values {
            container.addSubview(child)
            child.frame = container.bounds
            child.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
        self.layout()
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where scene.activationState == .foregroundActive {
            if let window = scene.windows.first(where: { $0.isKeyWindow }) {
                return window
            }
        }
        return scenes.first?.windows.first(where: { $0.isKeyWindow }) ?? scenes.first?.windows.first
    }

    private func root(for script: String) -> ExtensionUIRootView {
        self.attach()
        if let root = self.roots[script] {
            return root
        }
        let root = ExtensionUIRootView()
        root.backgroundColor = .clear
        root.frame = self.container?.bounds ?? .zero
        root.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.container?.addSubview(root)
        self.roots[script] = root
        return root
    }

    func destroy(script: String) {
        for (_, element) in self.elements where element.script == script {
            self.removeTree(element.view)
        }
        self.roots.removeValue(forKey: script)?.removeFromSuperview()
    }

    func destroyAll() {
        for script in Array(self.roots.keys) {
            self.destroy(script: script)
        }
    }

    // MARK: - Elements

    func create(script: String, js: JSContext?, options: JSValue) -> Int {
        let root = self.root(for: script)
        let type = Self.string(options, "type") ?? "view"
        let parentHandle = Int(Self.number(options, "parent"))
        let parent: UIView
        if parentHandle > 0, let element = self.elements[parentHandle], element.script == script {
            parent = element.view
        } else {
            parent = root
        }

        let view: UIView
        switch type {
        case "label":
            let label = UILabel()
            label.numberOfLines = 1
            label.textAlignment = Self.alignment(Self.string(options, "align"))
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            view = label
        case "button":
            let button = UIButton(type: .system)
            button.tag = -1
            view = button
        case "stack":
            let stack = UIStackView()
            stack.axis = Self.string(options, "axis") == "row" ? .horizontal : .vertical
            stack.alignment = .fill
            stack.distribution = .fill
            stack.isLayoutMarginsRelativeArrangement = true
            view = stack
        case "image":
            let image = UIImageView()
            image.contentMode = .scaleAspectFit
            view = image
        default:
            view = UIView()
        }
        view.isUserInteractionEnabled = view is UIButton

        self.next += 1
        let element = ExtensionUIElement(handle: self.next, script: script, view: view, js: js)
        element.parent = parent
        parent.addSubview(view)
        self.elements[element.handle] = element
        (view as? UIButton)?.tag = element.handle
        (view as? UIButton)?.addTarget(self, action: #selector(self.tapped(_:)), for: .touchUpInside)

        self.apply(element, options: options)
        self.layout()
        return element.handle
    }

    func update(script: String, handle: Int, options: JSValue) {
        guard let element = self.elements[handle], element.script == script else {
            return
        }
        self.apply(element, options: options)
        self.layout()
    }

    func remove(script: String, handle: Int) {
        guard let element = self.elements[handle], element.script == script else {
            return
        }
        self.removeTree(element.view)
        self.layout()
    }

    func clear(script: String) {
        for (_, element) in self.elements where element.script == script {
            self.removeTree(element.view)
        }
    }

    private func removeTree(_ view: UIView) {
        for subview in view.subviews {
            self.removeTree(subview)
        }
        if let handle = self.elements.first(where: { $0.value.view === view })?.key {
            self.elements.removeValue(forKey: handle)
        }
        view.removeFromSuperview()
    }

    func screen(script _: String) -> String {
        self.attach()
        let bounds = self.host?.bounds ?? self.container?.bounds ?? .zero
        let insets = self.host?.safeAreaInsets ?? .zero
        return "{\"width\":\(bounds.width - insets.left - insets.right),\"height\":\(bounds.height - insets.top - insets.bottom),\"top\":\(insets.top),\"bottom\":\(insets.bottom)}"
    }

    // MARK: - Properties

    private func apply(_ element: ExtensionUIElement, options: JSValue) {
        let view = element.view
        if options.hasProperty("type") {
            // Type is fixed after creation.
        }
        if let anchor = Self.string(options, "anchor") {
            element.anchor = Self.anchor(anchor)
        }
        if options.hasProperty("x") {
            element.offset.x = CGFloat(Self.number(options, "x"))
        }
        if options.hasProperty("y") {
            element.offset.y = CGFloat(Self.number(options, "y"))
        }
        if options.hasProperty("width") {
            element.width = Self.optionalLength(options, "width")
        }
        if options.hasProperty("height") {
            element.height = Self.optionalLength(options, "height")
        }
        if options.hasProperty("draggable") {
            element.draggable = options.objectForKeyedSubscript("draggable")?.toBool() ?? false
            self.installPan(element)
        }
        if let onTap = options.objectForKeyedSubscript("onTap"), onTap.isObject, Self.isFunction(onTap) {
            element.onTap = onTap
            if !(view is UIButton) {
                view.isUserInteractionEnabled = true
                if !(view.gestureRecognizers ?? []).contains(where: { $0 is UITapGestureRecognizer }) {
                    view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.tapped(_:))))
                }
            }
        }
        if let pointer = Self.string(options, "pointerEvents") {
            view.isUserInteractionEnabled = pointer != "none"
        }

        if let background = Self.string(options, "background") {
            view.backgroundColor = Self.color(background)
        }
        if options.hasProperty("opacity") {
            view.alpha = CGFloat(Self.number(options, "opacity"))
        }
        if options.hasProperty("visible") {
            view.isHidden = !(options.objectForKeyedSubscript("visible")?.toBool() ?? true)
        }
        if options.hasProperty("cornerRadius") {
            view.layer.cornerRadius = CGFloat(Self.number(options, "cornerRadius"))
            view.layer.cornerCurve = .continuous
            view.clipsToBounds = true
        }
        if let border = Self.string(options, "borderColor") {
            view.layer.borderColor = Self.color(border)?.cgColor
        }
        if options.hasProperty("borderWidth") {
            view.layer.borderWidth = CGFloat(Self.number(options, "borderWidth"))
        }
        if options.hasProperty("rotation") {
            let radians = CGFloat(Self.number(options, "rotation")) * .pi / 180.0
            view.transform = CGAffineTransform(rotationAngle: radians)
        }

        if let label = view as? UILabel {
            if let text = Self.string(options, "text") {
                label.text = text
            }
            if let fontSize = Self.optionalLength(options, "fontSize") {
                label.font = Self.font(size: fontSize, weight: Self.string(options, "weight"), monospaced: Self.boolean(options, "monospaced"))
            }
            if let color = Self.string(options, "color") {
                label.textColor = Self.color(color)
            }
            if options.hasProperty("align") {
                label.textAlignment = Self.alignment(Self.string(options, "align"))
            }
            if options.hasProperty("lines") {
                label.numberOfLines = Int(Self.number(options, "lines").rounded())
            }
            if options.hasProperty("fitWidth") {
                label.adjustsFontSizeToFitWidth = Self.boolean(options, "fitWidth")
                label.minimumScaleFactor = 0.5
            }
        }
        if let button = view as? UIButton {
            if let title = Self.string(options, "title") ?? Self.string(options, "text") {
                button.setTitle(title, for: .normal)
            }
            if let fontSize = Self.optionalLength(options, "fontSize") {
                button.titleLabel?.font = Self.font(size: fontSize, weight: Self.string(options, "weight"), monospaced: false)
            }
            if let color = Self.string(options, "color") {
                button.setTitleColor(Self.color(color), for: .normal)
            }
        }
        if let stack = view as? UIStackView {
            if options.hasProperty("spacing") {
                stack.spacing = CGFloat(Self.number(options, "spacing"))
            }
            if options.hasProperty("padding") {
                let padding = CGFloat(Self.number(options, "padding"))
                stack.layoutMargins = UIEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
            }
        }
        if let image = view as? UIImageView {
            if let source = Self.string(options, "src") {
                let url = ExtensionStore.shared.area(id: element.script).appendingPathComponent(source.replacingOccurrences(of: "..", with: "__"))
                image.image = UIImage(contentsOfFile: url.path)
            }
            if let scale = Self.string(options, "contentMode") {
                image.contentMode = scale == "fill" ? .scaleAspectFill : (scale == "center" ? .center : .scaleAspectFit)
            }
        }
    }

    private func installPan(_ element: ExtensionUIElement) {
        guard element.draggable, !(element.view.gestureRecognizers ?? []).contains(where: { $0 is UIPanGestureRecognizer }) else {
            return
        }
        element.view.isUserInteractionEnabled = true
        let pan = UIPanGestureRecognizer(target: self, action: #selector(self.panned(_:)))
        element.view.addGestureRecognizer(pan)
    }

    @objc private func tapped(_ sender: Any) {
        let handle: Int
        if let button = sender as? UIButton {
            handle = button.tag
        } else if let recognizer = sender as? UITapGestureRecognizer, let view = recognizer.view {
            handle = self.elements.first(where: { $0.value.view === view })?.key ?? -1
        } else {
            return
        }
        self.elements[handle]?.onTap?.call(withArguments: [])
    }

    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        guard let view = recognizer.view,
              let pair = self.elements.first(where: { $0.value.view === view }) else {
            return
        }
        let translation = recognizer.translation(in: view.superview)
        pair.value.dragOffset = CGPoint(x: pair.value.dragOffset.x + translation.x, y: pair.value.dragOffset.y + translation.y)
        recognizer.setTranslation(.zero, in: view.superview)
        self.layout()
    }

    // MARK: - Layout

    func layout() {
        guard let container = self.container else {
            return
        }
        for (_, root) in self.roots {
            let insets = container.safeAreaInsets
            self.layout(childrenOf: root, in: container.bounds, insets: insets)
        }
    }

    private func layout(childrenOf parent: UIView, in rect: CGRect, insets: UIEdgeInsets) {
        for element in self.elements.values where element.parent === parent {
            let size = self.measure(element)
            let base = CGPoint(
                x: rect.minX + insets.left + (rect.width - insets.left - insets.right) * element.anchor.x,
                y: rect.minY + insets.top + (rect.height - insets.top - insets.bottom) * element.anchor.y
            )
            let origin = CGPoint(
                x: base.x - size.width * element.anchor.x + element.offset.x + element.dragOffset.x,
                y: base.y - size.height * element.anchor.y + element.offset.y + element.dragOffset.y
            )
            element.view.frame = CGRect(origin: origin, size: size)
            self.layout(childrenOf: element.view, in: CGRect(origin: .zero, size: size), insets: .zero)
        }
    }

    private func measure(_ element: ExtensionUIElement) -> CGSize {
        var size = CGSize.zero
        if let width = element.width, let height = element.height {
            return CGSize(width: width, height: height)
        }
        if let width = element.width {
            size.width = width
            size.height = element.view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            return size
        }
        if let height = element.height {
            size.height = height
            size.width = element.view.sizeThatFits(CGSize(width: .greatestFiniteMagnitude, height: height)).width
            return size
        }
        let intrinsic = element.view.intrinsicContentSize
        if intrinsic.width > 0 || intrinsic.height > 0 {
            return intrinsic
        }
        return element.view.sizeThatFits(CGSize(width: 10_000, height: 10_000))
    }

    // MARK: - Parsing

    private static func string(_ options: JSValue, _ key: String) -> String? {
        guard let value = options.objectForKeyedSubscript(key), !value.isUndefined, !value.isNull else {
            return nil
        }
        return value.toString()
    }

    private static func number(_ options: JSValue, _ key: String) -> Double {
        guard let value = options.objectForKeyedSubscript(key), !value.isUndefined, !value.isNull else {
            return 0
        }
        return value.toDouble()
    }

    private static func optionalLength(_ options: JSValue, _ key: String) -> CGFloat? {
        guard let value = options.objectForKeyedSubscript(key), !value.isUndefined, !value.isNull else {
            return nil
        }
        let raw = value.toDouble()
        return raw > 0 ? CGFloat(raw) : nil
    }

    private static func boolean(_ options: JSValue, _ key: String) -> Bool {
        guard let value = options.objectForKeyedSubscript(key), !value.isUndefined, !value.isNull else {
            return false
        }
        return value.toBool()
    }

    private static func isFunction(_ value: JSValue) -> Bool {
        guard let context = value.context else {
            return false
        }
        let key = "__blatomaticaCheckUIValue"
        context.setObject(value, forKeyedSubscript: key as NSString)
        let result = context.evaluateScript("typeof \(key) === 'function'")
        context.setObject(JSValue(undefinedIn: context), forKeyedSubscript: key as NSString)
        return result?.toBool() ?? false
    }

    private static func anchor(_ name: String) -> CGPoint {
        switch name {
        case "top": return CGPoint(x: 0.5, y: 0)
        case "top-right": return CGPoint(x: 1, y: 0)
        case "left": return CGPoint(x: 0, y: 0.5)
        case "center": return CGPoint(x: 0.5, y: 0.5)
        case "right": return CGPoint(x: 1, y: 0.5)
        case "bottom-left": return CGPoint(x: 0, y: 1)
        case "bottom": return CGPoint(x: 0.5, y: 1)
        case "bottom-right": return CGPoint(x: 1, y: 1)
        default: return .zero
        }
    }

    private static func alignment(_ name: String?) -> NSTextAlignment {
        switch name {
        case "center": return .center
        case "right": return .right
        default: return .left
        }
    }

    private static func font(size: CGFloat, weight: String?, monospaced: Bool) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight == "medium" ? .medium : (weight == "semibold" ? .semibold : (weight == "bold" ? .bold : .regular)))
        guard monospaced else {
            return base
        }
        return UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight == "bold" ? .bold : .regular)
    }

    private static func color(_ text: String) -> UIColor? {
        var hex = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") {
            hex.removeFirst()
        }
        guard hex.count == 6 || hex.count == 8, let value = UInt64(hex, radix: 16) else {
            return nil
        }
        let red, green, blue, alpha: CGFloat
        if hex.count == 8 {
            red = CGFloat((value >> 24) & 0xff) / 255.0
            green = CGFloat((value >> 16) & 0xff) / 255.0
            blue = CGFloat((value >> 8) & 0xff) / 255.0
            alpha = CGFloat(value & 0xff) / 255.0
        } else {
            red = CGFloat((value >> 16) & 0xff) / 255.0
            green = CGFloat((value >> 8) & 0xff) / 255.0
            blue = CGFloat(value & 0xff) / 255.0
            alpha = 1.0
        }
        return UIColor(red: red, green: green, blue: blue, alpha: alpha)
    }
}
