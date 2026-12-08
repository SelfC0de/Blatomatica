import Foundation
import JavaScriptCore
import UIKit

/// The native side of `tg.ui` (v2).
///
/// Two halves:
/// 1. **Declarative widgets.** A script mounts panels and widgets on a per-script passthrough scene above the
///    key window. Everything is laid out with Auto Layout inside a scrollable body, so a panel sizes itself to
///    its content, never fights the app's own layout and stays usable on narrow screens. Themes come from the
///    live Telegram presentation data, animations are plain UIKit.
/// 2. **App views.** `find` walks the live UIKit tree and adopts views by handle; they can be described, hidden,
///    moved, restyled or tapped without owning them.
///
/// Only panels are hit-tested; the space between them stays transparent, so scrolling and taps reach the app.

// MARK: - Model

struct UIPalette {
    let background: UIColor
    let card: UIColor
    let elevated: UIColor
    let text: UIColor
    let secondary: UIColor
    let accent: UIColor
    let separator: UIColor
    let danger: UIColor

    static let fallback = UIPalette(
        background: UIColor(white: 0.09, alpha: 0.92),
        card: UIColor(white: 0.17, alpha: 0.95),
        elevated: UIColor(white: 0.22, alpha: 1.0),
        text: UIColor.white,
        secondary: UIColor(white: 0.62, alpha: 1.0),
        accent: UIColor(red: 0.20, green: 0.55, blue: 1.0, alpha: 1.0),
        separator: UIColor(white: 1.0, alpha: 0.12),
        danger: UIColor(red: 1.0, green: 0.30, blue: 0.27, alpha: 1.0)
    )
}

private enum UIKind: String {
    case panel, card, column, row, scroll, tabs, label, title, caption, button, icon, image
    case divider, spacer, toggle, checkbox, slider, field, segmented, badge, chip, progress, view

    var isContainer: Bool {
        switch self {
        case .panel, .card, .column, .row, .scroll, .tabs, .view: return true
        default: return false
        }
    }
}

private final class ExtensionUISceneView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        for subview in self.subviews.reversed() where !subview.isHidden && subview.alpha > 0.01 {
            if let hit = subview.hitTest(subview.convert(point, from: self), with: event), hit !== self {
                return hit
            }
        }
        return nil
    }
}

private final class UINode {
    let handle: Int
    let script: String
    let kind: UIKind
    let view: UIWidgetView
    let owned: Bool
    weak var js: JSContext?
    weak var parentView: UIView?
    weak var body: UIView?
    var width: CGFloat?
    var height: CGFloat?
    var maxHeight: CGFloat?
    var widthConstraint: NSLayoutConstraint?
    var heightConstraint: NSLayoutConstraint?
    var zone = "bottom"
    var offset = CGPoint.zero
    var dragOffset = CGPoint.zero
    var draggable = false
    var collapsed = false
    var minWidth: CGFloat = 120
    var minHeight: CGFloat = 40
    var selected = false
    var padding: CGFloat = 12
    var spacing: CGFloat = 8
    var anchor = CGPoint(x: 0.5, y: 1.0)
    var callbacks: [String: JSValue] = [:]
    var tabs: [UIView] = []
    var tabBar: UISegmentedControl?
    var activeTab = 0
    var textValue = ""
    weak var appView: UIView?

    init(handle: Int, script: String, kind: UIKind, view: UIWidgetView, owned: Bool, js: JSContext?) {
        self.handle = handle
        self.script = script
        self.kind = kind
        self.view = view
        self.owned = owned
        self.js = js
    }
}

// MARK: - Widget view

private final class UIWidgetView: UIView {
    let kind: UIKind
    private(set) var body: UIStackView?
    private(set) var content: UIView?
    private(set) var scroll: UIScrollView?
    private(set) var blur: UIVisualEffectView?
    var onNeedsSize: (() -> Void)?

    private(set) var label: UILabel?
    private var field: UITextField?
    private var toggle: UISwitch?
    private var checkbox: UIButton?
    private var slider: UISlider?
    private var sliderValue: UILabel?
    private var progress: UIProgressView?
    private var segmented: UISegmentedControl?
    private var imageView: UIImageView?
    private var header: UIView?
    private(set) var headerHeight: NSLayoutConstraint?
    private var stackView: UIStackView?
    private var insets = UIEdgeInsets.zero
    private var backgroundFill: UIColor?
    private var borderColor: UIColor?
    private var borderWidth: CGFloat = 0

    init(kind: UIKind) {
        self.kind = kind
        super.init(frame: .zero)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.isAccessibilityElement = false
        self.build()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Building

    private func build() {
        switch self.kind {
        case .panel, .card, .column, .row, .scroll, .tabs, .view:
            self.buildContainer()
        case .label, .title, .caption, .badge, .chip:
            self.buildLabel()
        case .button:
            self.buildButton()
        case .icon:
            self.buildIcon()
        case .image:
            self.buildImage()
        case .divider:
            self.buildDivider()
        case .spacer:
            self.buildSpacer()
        case .toggle:
            self.buildToggle()
        case .checkbox:
            self.buildCheckbox()
        case .slider:
            self.buildSlider()
        case .field:
            self.buildField()
        case .segmented:
            self.buildSegmented()
        case .progress:
            self.buildProgress()
        }
    }

    private func buildContainer() {
        let axis: NSLayoutConstraint.Axis = self.kind == .row ? .horizontal : .vertical
        if self.kind == .scroll {
            let scroll = UIScrollView()
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.showsVerticalScrollIndicator = true
            scroll.alwaysBounceVertical = true
            self.addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.leadingAnchor.constraint(equalTo: self.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: self.trailingAnchor),
                scroll.topAnchor.constraint(equalTo: self.topAnchor),
                scroll.bottomAnchor.constraint(equalTo: self.bottomAnchor),
            ])
            self.scroll = scroll
            let stack = UIStackView()
            stack.translatesAutoresizingMaskIntoConstraints = false
            stack.axis = .vertical
            stack.alignment = .fill
            stack.spacing = 8
            scroll.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
                stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
                stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
                stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            ])
            self.body = stack
            return
        }

        if self.kind == .panel {
            let header = UIView()
            header.translatesAutoresizingMaskIntoConstraints = false
            self.addSubview(header)
            self.header = header

            let title = UILabel()
            title.translatesAutoresizingMaskIntoConstraints = false
            title.font = .systemFont(ofSize: 17, weight: .semibold)
            title.numberOfLines = 1
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            header.addSubview(title)
            let headerHeight = header.heightAnchor.constraint(equalToConstant: 44)
            self.headerHeight = headerHeight
            NSLayoutConstraint.activate([
                title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
                title.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -44),
                title.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                headerHeight,
                header.topAnchor.constraint(equalTo: self.topAnchor),
                header.leadingAnchor.constraint(equalTo: self.leadingAnchor),
                header.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            ])

            let scroll = UIScrollView()
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.showsVerticalScrollIndicator = true
            scroll.alwaysBounceVertical = false
            scroll.keyboardDismissMode = .interactive
            self.addSubview(scroll)
            self.scroll = scroll
            NSLayoutConstraint.activate([
                scroll.leadingAnchor.constraint(equalTo: self.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: self.trailingAnchor),
                scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
                scroll.bottomAnchor.constraint(equalTo: self.bottomAnchor),
            ])

            let stack = UIStackView()
            stack.translatesAutoresizingMaskIntoConstraints = false
            stack.axis = .vertical
            stack.alignment = .fill
            scroll.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
                stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
                stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
                stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            ])
            self.body = stack
            return
        }

        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = axis
        stack.alignment = .fill
        self.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            stack.topAnchor.constraint(equalTo: self.topAnchor),
            stack.bottomAnchor.constraint(equalTo: self.bottomAnchor),
        ])
        self.stackView = stack
        self.body = stack
    }

    private func padded(_ inner: UIView, insets: UIEdgeInsets) -> UIView {
        let box = UIView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: insets.left),
            inner.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -insets.right),
            inner.topAnchor.constraint(equalTo: box.topAnchor, constant: insets.top),
            inner.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -insets.bottom),
        ])
        self.content = box
        self.addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            box.topAnchor.constraint(equalTo: self.topAnchor),
            box.bottomAnchor.constraint(equalTo: self.bottomAnchor),
        ])
        return box
    }

    private func buildLabel() {
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.numberOfLines = 0
        switch self.kind {
        case .title:
            label.font = .systemFont(ofSize: 20, weight: .semibold)
        case .caption:
            label.font = .systemFont(ofSize: 13, weight: .regular)
        case .badge, .chip:
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.textAlignment = .center
        default:
            label.font = .systemFont(ofSize: 16, weight: .regular)
        }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultHigh, for: .vertical)
        _ = self.padded(label, insets: UIEdgeInsets(top: 2, left: 0, bottom: 2, right: 0))
        self.label = label
        if self.kind == .chip {
            self.contentActionTarget = self
        }
    }

    private func buildButton() {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.titleLabel?.font = .systemFont(ofSize: 16, weight: .medium)
        button.titleLabel?.numberOfLines = 0
        button.titleLabel?.textAlignment = .center
        button.layer.cornerRadius = 10
        button.layer.cornerCurve = .continuous
        _ = self.padded(button, insets: UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 14))
        self.content = button
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        self.contentActionTarget = button
    }

    private func buildIcon() {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        _ = self.padded(button, insets: UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8))
        self.content = button
        self.contentActionTarget = button
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
    }

    private func buildImage() {
        let image = UIImageView()
        image.translatesAutoresizingMaskIntoConstraints = false
        image.contentMode = .scaleAspectFit
        _ = self.padded(image, insets: .zero)
        self.imageView = image
    }

    private func buildDivider() {
        let line = UIView()
        line.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            line.topAnchor.constraint(equalTo: self.topAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
            line.bottomAnchor.constraint(equalTo: self.bottomAnchor),
        ])
        self.content = line
    }

    private func buildSpacer() {
        let box = UIView()
        box.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            box.topAnchor.constraint(equalTo: self.topAnchor),
            box.bottomAnchor.constraint(equalTo: self.bottomAnchor),
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 1),
        ])
        box.setContentHuggingPriority(.defaultLow, for: .vertical)
    }

    private func buildToggle() {
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.numberOfLines = 0
        label.font = .systemFont(ofSize: 16)
        let control = UISwitch()
        control.translatesAutoresizingMaskIntoConstraints = false
        control.transform = CGAffineTransform(scaleX: 0.85, y: 0.85)
        let box = UIView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        box.addSubview(control)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            label.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            label.topAnchor.constraint(greaterThanOrEqualTo: box.topAnchor, constant: 8),
            label.bottomAnchor.constraint(lessThanOrEqualTo: box.bottomAnchor, constant: -8),
            control.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 10),
            control.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            control.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 42),
        ])
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            box.topAnchor.constraint(equalTo: self.topAnchor),
            box.bottomAnchor.constraint(equalTo: self.bottomAnchor),
        ])
        self.label = label
        self.toggle = control
        self.contentActionTarget = control
    }

    private func buildCheckbox() {
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.numberOfLines = 0
        label.font = .systemFont(ofSize: 16)
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        let box = UIView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(button)
        box.addSubview(label)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            button.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 30),
            label.leadingAnchor.constraint(equalTo: button.trailingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            label.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            label.topAnchor.constraint(greaterThanOrEqualTo: box.topAnchor, constant: 6),
            label.bottomAnchor.constraint(lessThanOrEqualTo: box.bottomAnchor, constant: -6),
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            box.topAnchor.constraint(equalTo: self.topAnchor),
            box.bottomAnchor.constraint(equalTo: self.bottomAnchor),
        ])
        self.label = label
        self.checkbox = button
        self.contentActionTarget = button
    }

    private func buildSlider() {
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 15)
        label.numberOfLines = 0
        let value = UILabel()
        value.translatesAutoresizingMaskIntoConstraints = false
        value.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        value.textAlignment = .right
        value.setContentHuggingPriority(.required, for: .horizontal)
        let slider = UISlider()
        slider.translatesAutoresizingMaskIntoConstraints = false
        let box = UIView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        box.addSubview(value)
        box.addSubview(slider)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            label.topAnchor.constraint(equalTo: box.topAnchor),
            value.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            value.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            value.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
            slider.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            slider.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            slider.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 2),
            slider.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            box.topAnchor.constraint(equalTo: self.topAnchor),
            box.bottomAnchor.constraint(equalTo: self.bottomAnchor),
        ])
        self.label = label
        self.slider = slider
        self.sliderValue = value
        self.contentActionTarget = slider
    }

    private func buildField() {
        let field = UITextField()
        field.translatesAutoresizingMaskIntoConstraints = false
        field.font = .systemFont(ofSize: 16)
        field.borderStyle = .none
        field.clearButtonMode = .whileEditing
        field.autocorrectionType = .no
        field.autocapitalizationType = .sentences
        field.returnKeyType = .done
        field.layer.cornerRadius = 9
        field.layer.cornerCurve = .continuous
        field.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        field.leftViewMode = .always
        field.rightView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        field.rightViewMode = .always
        _ = self.padded(field, insets: .zero)
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 38).isActive = true
        self.field = field
        self.contentActionTarget = field
    }

    private func buildSegmented() {
        let control = UISegmentedControl()
        control.translatesAutoresizingMaskIntoConstraints = false
        _ = self.padded(control, insets: .zero)
        control.heightAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true
        self.segmented = control
        self.contentActionTarget = control
    }

    private func buildProgress() {
        let view = UIProgressView(progressViewStyle: .default)
        view.translatesAutoresizingMaskIntoConstraints = false
        _ = self.padded(view, insets: UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0))
        self.progress = view
    }

    // MARK: Styling

    private(set) weak var contentActionTarget: UIView?

    func setInsets(_ insets: UIEdgeInsets) {
        self.insets = insets
        self.body?.layoutMargins = insets
    }

    func setPadding(_ value: CGFloat) {
        let insets = UIEdgeInsets(top: value, left: value, bottom: value, right: value)
        self.setInsets(insets)
        if self.kind == .panel || self.kind == .card {
            self.body?.isLayoutMarginsRelativeArrangement = true
        }
    }

    func setSpacing(_ value: CGFloat) {
        self.body?.spacing = value
    }

    func setBackground(_ color: UIColor?) {
        self.backgroundFill = color
        self.applyBackground()
    }

    func setBorder(_ color: UIColor?, width: CGFloat) {
        self.borderColor = color
        self.borderWidth = width
        self.applyBorder()
    }

    private func applyBackground() {
        self.backgroundColor = self.backgroundFill
    }

    private func applyBorder() {
        self.layer.borderColor = self.borderColor?.cgColor
        self.layer.borderWidth = self.borderWidth
    }

    func setBlur(_ on: Bool, style: UIBlurEffect.Style) {
        if on {
            if self.blur == nil {
                let effect = UIVisualEffectView(effect: UIBlurEffect(style: style))
                effect.translatesAutoresizingMaskIntoConstraints = false
                effect.isUserInteractionEnabled = false
                self.insertSubview(effect, at: 0)
                NSLayoutConstraint.activate([
                    effect.leadingAnchor.constraint(equalTo: self.leadingAnchor),
                    effect.trailingAnchor.constraint(equalTo: self.trailingAnchor),
                    effect.topAnchor.constraint(equalTo: self.topAnchor),
                    effect.bottomAnchor.constraint(equalTo: self.bottomAnchor),
                ])
                self.blur = effect
            }
            self.backgroundColor = nil
            self.applyBorder()
            if let blur = self.blur, blur.layer.cornerRadius != self.layer.cornerRadius {
                blur.layer.cornerRadius = self.layer.cornerRadius
                blur.clipsToBounds = true
            }
        } else {
            self.blur?.removeFromSuperview()
            self.blur = nil
            self.applyBackground()
        }
    }

    func setCorner(_ radius: CGFloat) {
        self.layer.cornerRadius = radius
        self.layer.cornerCurve = .continuous
        self.clipsToBounds = radius > 0
        if let blur = self.blur {
            blur.layer.cornerRadius = radius
            blur.clipsToBounds = true
        }
    }

    func setText(_ text: String) {
        self.label?.text = text
        self.field?.text = text
        if let button = self.contentActionTarget as? UIButton, self.kind == .button {
            button.setTitle(text, for: .normal)
        }
        self.invalidateSize()
    }

    func setFont(size: CGFloat, weight: String?, monospaced: Bool) {
        let weightValue: UIFont.Weight
        switch weight {
        case "medium": weightValue = .medium
        case "semibold": weightValue = .semibold
        case "bold": weightValue = .bold
        case "light": weightValue = .light
        default: weightValue = .regular
        }
        let font = monospaced
            ? UIFont.monospacedDigitSystemFont(ofSize: size, weight: weightValue)
            : UIFont.systemFont(ofSize: size, weight: weightValue)
        self.label?.font = font
        (self.contentActionTarget as? UIButton)?.titleLabel?.font = font
        self.invalidateSize()
    }

    func setTextColor(_ color: UIColor?) {
        self.label?.textColor = color
        if let button = self.contentActionTarget as? UIButton {
            button.setTitleColor(color, for: .normal)
        }
        (self.contentActionTarget as? UITextField)?.textColor = color
        if let value = self.sliderValue, let color {
            value.textColor = color
        }
    }

    func setAlign(_ alignment: NSTextAlignment) {
        self.label?.textAlignment = alignment
    }

    func setLines(_ count: Int) {
        self.label?.numberOfLines = count
    }

    func setFitWidth(_ on: Bool) {
        self.label?.adjustsFontSizeToFitWidth = on
        self.label?.minimumScaleFactor = 0.5
    }

    var textControl: UITextField? { self.field }
    var toggleControl: UISwitch? { self.toggle }
    var checkboxControl: UIButton? { self.checkbox }
    var sliderControl: UISlider? { self.slider }
    var segmentedControl: UISegmentedControl? { self.segmented }
    var progressControl: UIProgressView? { self.progress }
    var imageControl: UIImageView? { self.imageView }
    var headerControl: UIView? { self.header }

    func setSliderText(_ text: String) {
        self.sliderValue?.text = text
    }

    func invalidateSize() {
        self.invalidateIntrinsicContentSize()
        self.onNeedsSize?()
    }
}

// MARK: - Host

final class ExtensionUIHost: NSObject {
    static let shared = ExtensionUIHost()

    private weak var container: ExtensionUISceneView?
    private var scenes: [String: ExtensionUISceneView] = [:]
    private var nodes: [Int: UINode] = [:]
    private var next = 1
    private var observer: NSObjectProtocol?
    private var rotationObserver: NSObjectProtocol?
    private var pendingLayout = false
    var palette: () -> UIPalette = { UIPalette.fallback }

    private override init() {
        super.init()
        self.observer = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.attach()
            self?.scheduleLayout()
        }
        self.rotationObserver = NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleLayout()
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

    // MARK: Window

    func attach() {
        guard let window = Self.keyWindow(), let root = window.rootViewController?.view else {
            return
        }
        if let container = self.container, container.superview === root {
            return
        }
        let container = self.container ?? ExtensionUISceneView()
        container.frame = root.bounds
        container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.backgroundColor = .clear
        root.addSubview(container)
        self.container = container
        for scene in self.scenes.values {
            container.addSubview(scene)
            scene.frame = container.bounds
            scene.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            scene.subviews.forEach { $0.removeFromSuperview() }
        }
        self.remountAll()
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

    private func scene(for script: String) -> ExtensionUISceneView {
        self.attach()
        if let scene = self.scenes[script] {
            return scene
        }
        let scene = ExtensionUISceneView()
        scene.backgroundColor = .clear
        scene.frame = self.container?.bounds ?? .zero
        scene.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.container?.addSubview(scene)
        self.scenes[script] = scene
        return scene
    }

    /// The window was rebuilt (rotation, reinstall of the root view): put panels back.
    private func remountAll() {
        for (script, scene) in self.scenes {
            for node in self.nodes.values where node.script == script && node.kind == .panel {
                if node.view.superview !== scene {
                    scene.addSubview(node.view)
                }
            }
            scene.setNeedsLayout()
        }
        self.scheduleLayout()
    }

    /// Transient message near the bottom. Not a node: it leaves on its own and never takes touches.
    func toast(script: String, text: String, milliseconds: Double) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !text.isEmpty else { return }
            let scene = self.scene(for: script)
            let box = UIView()
            box.backgroundColor = UIColor.black.withAlphaComponent(0.82)
            box.layer.cornerRadius = 12.0
            box.clipsToBounds = true
            box.isUserInteractionEnabled = false
            box.translatesAutoresizingMaskIntoConstraints = false
            let label = UILabel()
            label.text = text
            label.textColor = .white
            label.font = .systemFont(ofSize: 14.0, weight: .medium)
            label.numberOfLines = 0
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(label)
            scene.addSubview(box)
            NSLayoutConstraint.activate([
                box.centerXAnchor.constraint(equalTo: scene.centerXAnchor),
                box.bottomAnchor.constraint(equalTo: scene.safeAreaLayoutGuide.bottomAnchor, constant: -90.0),
                box.widthAnchor.constraint(lessThanOrEqualTo: scene.widthAnchor, multiplier: 0.85),
                label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14.0),
                label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14.0),
                label.topAnchor.constraint(equalTo: box.topAnchor, constant: 9.0),
                label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -9.0),
            ])
            box.alpha = 0.0
            UIView.animate(withDuration: 0.18) {
                box.alpha = 1.0
            }
            UIView.animate(withDuration: 0.25, delay: max(0.6, milliseconds / 1000.0), options: []) {
                box.alpha = 0.0
            } completion: { _ in
                box.removeFromSuperview()
            }
        }
    }

    func destroy(script: String) {
        self.dropAll(script: script)
        self.scenes.removeValue(forKey: script)?.removeFromSuperview()
    }

    func destroyAll() {
        for script in Array(self.scenes.keys) {
            self.destroy(script: script)
        }
    }

    private func dropAll(script: String) {
        for handle in Array(self.nodes.keys) {
            guard let node = self.nodes[handle], node.script == script else { continue }
            node.callbacks.removeAll()
            self.nodes.removeValue(forKey: handle)
        }
    }

    // MARK: Creation

    private func makeNode(script: String, kind: UIKind, js: JSContext?, owned: Bool, view: UIWidgetView?) -> UINode {
        self.next += 1
        let widget = view ?? UIWidgetView(kind: kind)
        widget.translatesAutoresizingMaskIntoConstraints = (kind == .panel) || !owned
        let node = UINode(handle: self.next, script: script, kind: kind, view: widget, owned: owned, js: js)
        node.body = widget.body
        widget.onNeedsSize = { [weak self] in
            self?.scheduleLayout()
        }
        self.nodes[node.handle] = node
        return node
    }

    @discardableResult
    func create(script: String, js: JSContext?, kind rawKind: String, props: JSValue) -> Int {
        let kind = UIKind(rawValue: rawKind) ?? .view
        let node = self.makeNode(script: script, kind: kind, js: js, owned: true, view: nil)
        let parentHandle = Int(Self.number(props, "parent"))
        let parentNode = parentHandle > 0 ? self.nodes[parentHandle] : nil
        let parent: UIView
        if let parentNode, parentNode.script == script {
            parent = parentNode.body ?? parentNode.view
        } else if kind == .panel {
            parent = self.scene(for: script)
        } else {
            parent = self.defaultPanel(script: script, js: js).body ?? self.scene(for: script)
        }
        if let stack = parent as? UIStackView {
            stack.addArrangedSubview(node.view)
        } else {
            parent.addSubview(node.view)
        }
        node.parentView = parent
        if parent is UIStackView {
            node.view.setContentHuggingPriority(.defaultLow, for: .vertical)
        }
        self.apply(node, props: props)
        self.attachActions(node)
        if kind == .checkbox {
            self.drawCheckbox(node)
        }
        if let children = props.objectForKeyedSubscript("children"), children.isArray, let list = children.toArray(), let container = node.body {
            let body: UIView
            if let stack = container as? UIStackView {
                body = stack
            } else {
                body = container
            }
            for raw in list {
                guard let number = raw as? NSNumber, let child = self.nodes[number.intValue], child.script == script else { continue }
                child.view.removeFromSuperview()
                (body as? UIStackView)?.addArrangedSubview(child.view)
                if !(body is UIStackView) {
                    body.addSubview(child.view)
                }
                child.parentView = body
            }
        }
        self.scheduleLayout()
        return node.handle
    }

    private func defaultPanel(script: String, js: JSContext?) -> UINode {
        if let existing = self.nodes.values.first(where: { $0.script == script && $0.kind == .panel }) {
            return existing
        }
        let node = self.makeNode(script: script, kind: .panel, js: js, owned: true, view: nil)
        self.scene(for: script).addSubview(node.view)
        node.parentView = self.scene(for: script)
        let context = js ?? JSContext()!
        let props = JSValue(newObjectIn: context) ?? JSValue(undefinedIn: context)!
        self.apply(node, props: props)
        self.scheduleLayout()
        return node
    }

    func set(script: String, handle: Int, props: JSValue) {
        guard let node = self.nodes[handle], node.script == script else {
            return
        }
        self.apply(node, props: props)
        self.scheduleLayout()
    }

    func remove(script: String, handle: Int) {
        guard let node = self.nodes[handle], node.script == script else {
            return
        }
        if node.owned {
            for child in Array(self.nodes.values) where child.parentView === node.view || child.parentView === node.body {
                self.remove(script: script, handle: child.handle)
            }
            node.view.removeFromSuperview()
        }
        node.callbacks.removeAll()
        self.nodes.removeValue(forKey: handle)
        if node.owned && node.kind == .panel, self.nodes.values.contains(where: { $0.script == script && $0.kind == .panel }) == false {
            self.scheduleLayout()
        }
        self.scheduleLayout()
    }

    func clear(script: String) {
        for handle in Array(self.nodes.keys) {
            guard let node = self.nodes[handle], node.script == script else { continue }
            if node.owned {
                node.view.removeFromSuperview()
            }
            node.callbacks.removeAll()
            self.nodes.removeValue(forKey: handle)
        }
        self.scheduleLayout()
    }

    // MARK: Values and events

    func value(script: String, handle: Int) -> JSValue? {
        guard let node = self.nodes[handle], node.script == script else {
            return nil
        }
        let view = node.view
        switch node.kind {
        case .toggle: return JSValue(bool: view.toggleControl?.isOn ?? false, in: node.js)
        case .checkbox: return JSValue(bool: view.checkboxControl?.isSelected ?? false, in: node.js)
        case .chip: return JSValue(bool: node.selected, in: node.js)
        case .slider: return JSValue(double: Double(view.sliderControl?.value ?? 0), in: node.js)
        case .field: return JSValue(object: view.textControl?.text ?? "", in: node.js)
        case .segmented: return JSValue(int32: Int32(view.segmentedControl?.selectedSegmentIndex ?? 0), in: node.js)
        default: return JSValue(object: view.label?.text ?? "", in: node.js)
        }
    }

    func setValue(script: String, handle: Int, value: JSValue) {
        guard let node = self.nodes[handle], node.script == script else {
            return
        }
        let view = node.view
        switch node.kind {
        case .toggle:
            view.toggleControl?.setOn(value.toBool(), animated: false)
        case .checkbox:
            view.checkboxControl?.isSelected = value.toBool()
            self.drawCheckbox(node)
        case .chip:
            node.selected = value.toBool()
            self.styleChip(node)
        case .slider:
            view.sliderControl?.value = Float(value.toDouble())
            self.updateSliderLabel(node)
        case .field:
            view.textControl?.text = value.toString()
        case .segmented:
            let index = Int(value.toInt32())
            if index >= 0, index < (view.segmentedControl?.numberOfSegments ?? 0) {
                view.segmentedControl?.selectedSegmentIndex = index
            }
        default:
            view.setText(value.toString() ?? "")
        }
        self.scheduleLayout()
    }

    private func attachActions(_ node: UINode) {
        guard let target = node.view.contentActionTarget else {
            return
        }
        switch node.kind {
        case .button, .icon, .image, .card:
            (target as? UIButton)?.addTarget(self, action: #selector(self.tapped(_:)), for: .touchUpInside)
            if !(target is UIControl) {
                let tap = UITapGestureRecognizer(target: self, action: #selector(self.tappedRecognizer(_:)))
                target.addGestureRecognizer(tap)
                target.isUserInteractionEnabled = true
            }
        case .checkbox:
            // One gesture for the whole row, so the label is tappable too.
            let tap = UITapGestureRecognizer(target: self, action: #selector(self.tappedRecognizer(_:)))
            node.view.addGestureRecognizer(tap)
            node.view.isUserInteractionEnabled = true
        case .chip:
            let tap = UITapGestureRecognizer(target: self, action: #selector(self.tappedRecognizer(_:)))
            node.view.addGestureRecognizer(tap)
            node.view.isUserInteractionEnabled = true
        case .toggle:
            (target as? UISwitch)?.addTarget(self, action: #selector(self.changed(_:)), for: .valueChanged)
        case .slider:
            (target as? UISlider)?.addTarget(self, action: #selector(self.changed(_:)), for: [.valueChanged, .touchUpInside, .touchUpOutside])
        case .field:
            (target as? UITextField)?.addTarget(self, action: #selector(self.edited(_:)), for: [.editingChanged, .editingDidEnd])
            (target as? UITextField)?.delegate = self
        case .segmented:
            (target as? UISegmentedControl)?.addTarget(self, action: #selector(self.changed(_:)), for: .valueChanged)
        default:
            break
        }
    }

    private func node(for view: UIView) -> UINode? {
        return self.nodes.values.first { $0.view === view || $0.view.contentActionTarget === view || $0.appView === view }
    }

    private func target(_ node: UINode) -> UIView {
        return node.appView ?? node.view
    }

    @objc private func tapped(_ sender: UIView) {
        if let node = self.node(for: sender), node.kind == .checkbox {
            if let box = node.view.checkboxControl {
                box.isSelected.toggle()
                self.drawCheckbox(node)
            }
            self.invoke(node, event: "change", payload: self.value(script: node.script, handle: node.handle))
            return
        }
        guard let node = self.node(for: sender) else { return }
        if node.kind == .chip {
            node.selected.toggle()
            self.styleChip(node)
            self.invoke(node, event: "change", payload: self.value(script: node.script, handle: node.handle))
        }
        self.invoke(node, event: "tap", payload: nil)
    }

    private func styleChip(_ node: UINode) {
        let palette = self.palette()
        node.view.setBackground(node.selected ? palette.accent : palette.card)
        node.view.setTextColor(node.selected ? palette.background : palette.text)
    }

    @objc private func tappedRecognizer(_ sender: UITapGestureRecognizer) {
        guard let view = sender.view else { return }
        self.tapped(view)
    }

    @objc private func changed(_ sender: UIView) {
        guard let node = self.node(for: sender) else { return }
        if node.kind == .slider {
            self.updateSliderLabel(node)
        }
        self.invoke(node, event: "change", payload: self.value(script: node.script, handle: node.handle))
    }

    @objc private func edited(_ sender: UITextField) {
        guard let node = self.node(for: sender) else { return }
        let event = (sender.isFirstResponder || (sender.markedTextRange != nil)) ? "input" : "submit"
        self.invoke(node, event: event, payload: self.value(script: node.script, handle: node.handle))
    }

    private func drawCheckbox(_ node: UINode) {
        guard let button = node.view.checkboxControl else { return }
        let on = button.isSelected
        let symbol = on ? "checkmark.square.fill" : "square"
        button.setImage(UIImage(systemName: symbol), for: .normal)
        button.tintColor = on ? self.palette().accent : self.palette().secondary
    }

    private func updateSliderLabel(_ node: UINode) {
        guard let slider = node.view.sliderControl else { return }
        let step = max(1e-6, slider.maximumValue - slider.minimumValue)
        let value = (slider.value - slider.minimumValue) / step
        let text: String
        if slider.maximumValue <= 1.0, slider.minimumValue >= 0.0 {
            text = String(format: "%.0f%%", value * 100)
        } else {
            text = String(format: "%g", slider.value)
        }
        node.view.setSliderText(text)
    }

    private func invoke(_ node: UINode, event: String, payload: JSValue?) {
        guard let callback = node.callbacks[event], node.js != nil else {
            return
        }
        callback.call(withArguments: payload.map { [$0] } ?? [])
    }

    func callback(script: String, handle: Int, event: String, function: JSValue?) {
        guard let node = self.nodes[handle], node.script == script else {
            return
        }
        if let function, function.isObject, Self.isFunction(function) {
            node.callbacks[event] = function
        } else {
            node.callbacks.removeValue(forKey: event)
        }
    }

    // MARK: App views

    func find(script: String, js: JSContext?, query: JSValue) -> [Int] {
        self.attach()
        guard let window = Self.keyWindow(), let root = window.rootViewController?.view else {
            return []
        }
        let needleClass = Self.string(query, "class")?.lowercased()
        let needleId = Self.string(query, "id")
        let needleText = Self.string(query, "text")
        let limit = query.hasProperty("max") ? max(1, min(200, Int(Self.number(query, "max").rounded()))) : 50
        var found: [Int] = []
        var visited = 0

        func matches(_ view: UIView) -> Bool {
            if let needleClass {
                let classes = String(describing: type(of: view)).lowercased() + "|" + (Self.nodeClass(view)?.lowercased() ?? "")
                if !classes.contains(needleClass) {
                    return false
                }
            }
            if let needleId, view.accessibilityIdentifier != needleId {
                return false
            }
            if let needleText {
                let text = [view.accessibilityLabel, view.accessibilityValue, Self.nodeLabel(view), (view as? UILabel)?.text, (view as? UITextField)?.text, (view as? UIButton)?.title(for: .normal)]
                    .compactMap { $0 }
                    .joined(separator: " ")
                if text.range(of: needleText, options: .caseInsensitive) == nil {
                    return false
                }
            }
            return needleClass != nil || needleId != nil || needleText != nil
        }

        func walk(_ view: UIView, isRoot: Bool) {
            guard visited < 20_000, found.count < limit else { return }
            visited += 1
            if !isRoot, !(view is ExtensionUISceneView), matches(view) {
                let handle = self.adopt(view, script: script, js: js)
                if !found.contains(handle) {
                    found.append(handle)
                }
            }
            for subview in view.subviews {
                walk(subview, isRoot: false)
            }
        }

        walk(root, isRoot: true)
        return found
    }

    private func adopt(_ view: UIView, script: String, js: JSContext?) -> Int {
        if let existing = self.nodes.values.first(where: { $0.script == script && $0.appView === view }) {
            return existing.handle
        }
        let node = self.makeNode(script: script, kind: .view, js: js, owned: false, view: UIWidgetView(kind: .view))
        node.appView = view
        node.parentView = view.superview
        return node.handle
    }

    private static func node(_ view: UIView) -> NSObject? {
        guard view.responds(to: NSSelectorFromString("asyncdisplaykit_node")) else { return nil }
        return view.value(forKey: "asyncdisplaykit_node") as? NSObject
    }

    private static func nodeClass(_ view: UIView) -> String? {
        guard let node = self.node(view) else { return nil }
        return String(describing: type(of: node))
    }

    private static func nodeLabel(_ view: UIView) -> String? {
        guard let node = self.node(view), node.responds(to: NSSelectorFromString("accessibilityLabel")) else { return nil }
        return node.value(forKey: "accessibilityLabel") as? String
    }

    func parent(script: String, handle: Int) -> Int {        guard let node = self.nodes[handle], node.script == script, let superview = self.target(node).superview, superview !== self.container else {
            return 0
        }
        return self.adopt(superview, script: script, js: node.js)
    }

    /// Visible strings from the app under our overlay, for scripts that need to scrape the open screen.
    func visibleTexts() -> String {
        guard let window = Self.keyWindow(), let root = window.rootViewController?.view else { return "[]" }
        var seen = Set<String>()
        var out: [String] = []
        func walk(_ view: UIView) {
            if out.count >= 500 { return }
            if view is ExtensionUISceneView || view === self.container || view.isHidden || view.alpha < 0.05 { return }
            var text: String?
            if let label = view as? UILabel {
                text = label.text
            } else if let field = view as? UITextField {
                text = field.text
            } else if let textView = view as? UITextView {
                text = textView.text
            } else {
                text = view.accessibilityLabel
            }
            if let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty, seen.insert(value).inserted {
                out.append(String(value.prefix(2000)))
            } else if let node = Self.nodeLabel(view)?.trimmingCharacters(in: .whitespacesAndNewlines), !node.isEmpty, seen.insert(node).inserted {
                out.append(String(node.prefix(2000)))
            }
            for sub in view.subviews {
                walk(sub)
            }
        }
        walk(root)
        let data = (try? JSONSerialization.data(withJSONObject: out)) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    func describe(script: String, handle: Int) -> String {
        guard let node = self.nodes[handle], node.script == script else { return "" }
        let view = self.target(node)
        let frame = self.frameInfo(script: script, handle: handle)
        let text = [(view as? UILabel)?.text, (view as? UIButton)?.title(for: .normal), Self.nodeLabel(view), view.accessibilityIdentifier, view.accessibilityLabel]
            .compactMap { $0 }
            .first ?? node.textValue
        return "\(Self.nodeClass(view) ?? String(describing: type(of: view)))|\(frame)|\(text)|hidden=\(view.isHidden)|alpha=\(view.alpha)"
    }

    func frameInfo(script: String, handle: Int) -> String {
        guard let node = self.nodes[handle], node.script == script, let window = Self.keyWindow() else { return "" }
        let view = self.target(node)
        let rect = view.convert(view.bounds, to: window)
        return "{\"x\":\(rect.minX),\"y\":\(rect.minY),\"width\":\(rect.width),\"height\":\(rect.height)}"
    }

    func measureInfo(script: String, handle: Int) -> String {
        guard let node = self.nodes[handle], node.script == script else {
            return "{\"width\":0,\"height\":0}"
        }
        let size = self.target(node).systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        return "{\"width\":\(size.width),\"height\":\(size.height)}"
    }

    func setHidden(script: String, handle: Int, hidden: Bool) {
        guard let node = self.nodes[handle], node.script == script else { return }
        self.target(node).isHidden = hidden
        self.scheduleLayout()
    }

    func setAlpha(script: String, handle: Int, alpha: Double) {
        guard let node = self.nodes[handle], node.script == script else { return }
        UIView.animate(withDuration: 0.15) {
            self.target(node).alpha = CGFloat(alpha)
        }
    }

    func setText(script: String, handle: Int, text: String) {
        guard let node = self.nodes[handle], node.script == script else { return }
        node.textValue = text
        if node.owned {
            node.view.setText(text)
        } else if let label = node.appView as? UILabel {
            label.text = text
        } else if let button = node.appView as? UIButton {
            button.setTitle(text, for: .normal)
        } else if let field = node.appView as? UITextField {
            field.text = text
        }
        self.scheduleLayout()
    }

    func setBackground(script: String, handle: Int, color: String?) {
        guard let node = self.nodes[handle], node.script == script else { return }
        if node.owned {
            node.view.setBackground(color.flatMap { Self.color($0) })
        } else {
            self.target(node).backgroundColor = color.flatMap { Self.color($0) }
        }
    }

    func backgroundColor(script: String, handle: Int) -> String {
        guard let node = self.nodes[handle], node.script == script, let color = self.target(node).backgroundColor else { return "" }
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return "" }
        return String(format: "#%02X%02X%02X%02X", Int(red * 255), Int(green * 255), Int(blue * 255), Int(alpha * 255))
    }

    func setFrame(script: String, handle: Int, options: JSValue) {
        guard let node = self.nodes[handle], node.script == script, let window = Self.keyWindow() else { return }
        let view = self.target(node)
        var rect = view.convert(view.bounds, to: window)
        if options.hasProperty("x") { rect.origin.x = CGFloat(Self.number(options, "x")) }
        if options.hasProperty("y") { rect.origin.y = CGFloat(Self.number(options, "y")) }
        if options.hasProperty("width") { rect.size.width = max(0, CGFloat(Self.number(options, "width"))) }
        if options.hasProperty("height") { rect.size.height = max(0, CGFloat(Self.number(options, "height"))) }
        if node.owned, node.kind == .panel {
            node.zone = "free"
            node.offset = CGPoint(x: rect.minX, y: rect.minY)
            node.width = rect.width
            node.height = rect.height
            self.scheduleLayout()
        } else if let superview = view.superview {
            view.translatesAutoresizingMaskIntoConstraints = true
            view.frame = superview.convert(rect, from: window)
        }
    }

    func tap(script: String, handle: Int) {
        guard let node = self.nodes[handle], node.script == script else { return }
        if node.callbacks["tap"] != nil {
            self.invoke(node, event: "tap", payload: nil)
        } else if let control = self.target(node) as? UIControl {
            control.sendActions(for: .touchUpInside)
        }
    }

    func reparent(script: String, handle: Int, into targetHandle: Int) {
        guard let node = self.nodes[handle], node.script == script else { return }
        let target: UIView
        if targetHandle > 0, let parent = self.nodes[targetHandle], parent.script == script {
            target = parent.body ?? parent.view
        } else {
            target = self.scene(for: script)
        }
        node.view.removeFromSuperview()
        if let stack = target as? UIStackView {
            stack.addArrangedSubview(node.view)
        } else {
            target.addSubview(node.view)
        }
        node.parentView = target
        self.scheduleLayout()
    }

    // MARK: Animation

    func animate(script: String, handle: Int, props: JSValue, duration: Double) {
        guard let node = self.nodes[handle], node.script == script else { return }
        let seconds = max(0.0, min(5.0, duration > 0 ? duration : 0.25))
        let alpha = props.hasProperty("opacity") ? CGFloat(Self.number(props, "opacity")) : node.view.alpha
        let y = props.hasProperty("y") ? CGFloat(Self.number(props, "y")) : 0
        let scale = props.hasProperty("scale") ? CGFloat(Self.number(props, "scale")) : 1
        UIView.animate(withDuration: seconds, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
            node.view.alpha = alpha
            node.view.transform = CGAffineTransform(translationX: 0, y: y).scaledBy(x: scale, y: scale)
        }
    }

    func screen(script _: String) -> String {
        self.attach()
        let bounds = self.container?.bounds ?? .zero
        let insets = self.container?.safeAreaInsets ?? .zero
        return "{\"width\":\(bounds.width - insets.left - insets.right),\"height\":\(bounds.height - insets.top - insets.bottom),\"top\":\(insets.top),\"bottom\":\(insets.bottom),\"scale\":\(UIScreen.main.scale)}"
    }

    func paletteJSON() -> String {
        let palette = self.palette()
        func hex(_ color: UIColor) -> String { Self.hex(color) }
        return """
        {"background":"\(hex(palette.background))","card":"\(hex(palette.card))","elevated":"\(hex(palette.elevated))","text":"\(hex(palette.text))","secondary":"\(hex(palette.secondary))","accent":"\(hex(palette.accent))","separator":"\(hex(palette.separator))","danger":"\(hex(palette.danger))"}
        """
    }

    // MARK: Props

    private func applyPresentation(_ node: UINode, props: JSValue) {
        if let zone = Self.string(props, "zone") {
            node.zone = zone
        } else if let anchorName = Self.string(props, "anchor") {
            node.zone = anchorName
        }
        if props.hasProperty("x") { node.offset.x = CGFloat(Self.number(props, "x")) }
        if props.hasProperty("y") { node.offset.y = CGFloat(Self.number(props, "y")) }
        if let anchor = Self.string(props, "anchor") { node.anchor = Self.anchor(anchor) }
        if props.hasProperty("width") { node.width = Self.length(props, "width") }
        if props.hasProperty("height") { node.height = Self.length(props, "height") }
        if props.hasProperty("maxHeight") { node.maxHeight = Self.length(props, "maxHeight") }
        if props.hasProperty("padding") { node.padding = CGFloat(Self.number(props, "padding")) }
        if props.hasProperty("spacing") { node.spacing = CGFloat(Self.number(props, "spacing")) }
        if props.hasProperty("draggable") {
            node.draggable = Self.boolean(props, "draggable")
            self.installPan(node)
        }
        node.view.setPadding(node.padding)
        node.view.setSpacing(node.spacing)
        self.applySize(node)
    }

    private func applySize(_ node: UINode) {
        node.widthConstraint?.isActive = false
        node.widthConstraint = nil
        node.heightConstraint?.isActive = false
        node.heightConstraint = nil
        if !node.view.translatesAutoresizingMaskIntoConstraints {
            if let width = node.width {
                node.widthConstraint = node.view.widthAnchor.constraint(equalToConstant: width)
                node.widthConstraint?.priority = .defaultHigh
                node.widthConstraint?.isActive = true
            }
            if let height = node.height {
                node.heightConstraint = node.view.heightAnchor.constraint(equalToConstant: height)
                node.heightConstraint?.priority = .defaultHigh
                node.heightConstraint?.isActive = true
            }
        }
        node.view.invalidateIntrinsicContentSize()
    }

    private func apply(_ node: UINode, props: JSValue) {
        self.applyPresentation(node, props: props)
        let palette = self.palette()

        if !node.owned, let view = node.appView {
            if let text = Self.string(props, "text") ?? Self.string(props, "title") {
                self.setText(script: node.script, handle: node.handle, text: text)
            }
            if props.hasProperty("hidden") {
                view.isHidden = Self.boolean(props, "hidden")
            }
            if props.hasProperty("opacity") {
                view.alpha = CGFloat(max(0, min(1, Self.number(props, "opacity"))))
            }
            if let background = Self.string(props, "background") {
                view.backgroundColor = Self.color(background, palette: palette)
            }
            if props.hasProperty("cornerRadius") {
                view.layer.cornerRadius = CGFloat(Self.number(props, "cornerRadius"))
                view.clipsToBounds = true
            }
            if let onTap = props.objectForKeyedSubscript("onTap"), onTap.isObject, Self.isFunction(onTap) {
                node.callbacks["tap"] = onTap
                if !(view is UIControl), !(view.gestureRecognizers ?? []).contains(where: { $0 is UITapGestureRecognizer }) {
                    view.isUserInteractionEnabled = true
                    view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.tappedRecognizer(_:))))
                }
            }
            return
        }

        if let text = Self.string(props, "text") ?? Self.string(props, "title") ?? Self.string(props, "label") {
            node.textValue = text
            node.view.setText(text)
        }
        if let color = Self.string(props, "color") {
            node.view.setTextColor(Self.color(color, palette: palette))
        }
        if let background = Self.string(props, "background") {
            node.view.setBackground(Self.color(background, palette: palette))
        }
        if let border = Self.string(props, "borderColor") {
            node.view.setBorder(Self.color(border, palette: palette), width: CGFloat(Self.number(props, "borderWidth")))
        } else if props.hasProperty("borderWidth") {
            node.view.setBorder(nil, width: CGFloat(Self.number(props, "borderWidth")))
        }
        if props.hasProperty("cornerRadius") {
            node.view.setCorner(CGFloat(Self.number(props, "cornerRadius")))
        }
        if props.hasProperty("opacity") {
            node.view.alpha = CGFloat(max(0, min(1, Self.number(props, "opacity"))))
        }
        if props.hasProperty("visible") {
            node.view.isHidden = !Self.boolean(props, "visible")
        }
        if let blur = Self.string(props, "blur") {
            node.view.setBlur(true, style: blur == "light" ? .systemThinMaterialLight : .systemThinMaterialDark)
        }
        if let font = Self.string(props, "font") {
            let size = Self.number(props, "fontSize")
            node.view.setFont(size: size > 0 ? CGFloat(size) : 16, weight: Self.string(props, "weight"), monospaced: font == "mono" || Self.boolean(props, "monospaced"))
        } else if props.hasProperty("fontSize") {
            let size = Self.number(props, "fontSize")
            node.view.setFont(size: size > 0 ? CGFloat(size) : 16, weight: Self.string(props, "weight"), monospaced: Self.boolean(props, "monospaced"))
        }
        if let align = Self.string(props, "align") {
            node.view.setAlign(Self.alignment(align))
        }
        if props.hasProperty("lines") {
            node.view.setLines(Int(Self.number(props, "lines").rounded()))
        }
        if props.hasProperty("fitWidth") {
            node.view.setFitWidth(Self.boolean(props, "fitWidth"))
        }
        if props.hasProperty("secure") {
            node.view.textControl?.isSecureTextEntry = Self.boolean(props, "secure")
        }
        if props.hasProperty("min") || props.hasProperty("max") {
            let min = Float(Self.number(props, "min"))
            let max = Float(Self.number(props, "max"))
            node.view.sliderControl?.minimumValue = min
            node.view.sliderControl?.maximumValue = max > min ? max : min + 1
            self.updateSliderLabel(node)
        }
        if props.hasProperty("value") {
            self.setValue(script: node.script, handle: node.handle, value: props.objectForKeyedSubscript("value") ?? JSValue(undefinedIn: nil)!)
        }
        if let source = Self.string(props, "src") ?? Self.string(props, "symbol") {
            self.applyImage(node, source: source)
        }
        if let items = props.objectForKeyedSubscript("items"), items.isArray {
            self.applyItems(node, items: items)
        }
        if let progress = props.objectForKeyedSubscript("progress"), !progress.isUndefined {
            node.view.progressControl?.progress = Float(progress.toDouble())
        }
        if let tint = Self.string(props, "tint") {
            node.view.contentActionTarget?.tintColor = Self.color(tint, palette: palette)
        }
        if node.kind == .chip {
            node.selected = Self.boolean(props, "selected")
            self.styleChip(node)
        }
        if node.kind == .divider, let color = Self.string(props, "color") {
            node.view.content?.backgroundColor = Self.color(color, palette: palette)
        }
        if node.kind == .badge || node.kind == .chip {
            node.view.setCorner(node.kind == .badge ? 9 : 14)
            if node.kind == .badge {
                node.view.setBackground(Self.color(Self.string(props, "background") ?? "accent", palette: palette))
                node.view.setTextColor(Self.color(Self.string(props, "color") ?? "background", palette: palette))
            }
        }
        if node.kind == .toggle {
            node.view.toggleControl?.onTintColor = palette.accent
            node.view.setTextColor(Self.string(props, "color").flatMap { Self.color($0, palette: palette) } ?? palette.text)
        }
        if node.kind == .button {
            node.view.setCorner(10)
            node.view.setBackground(Self.color(Self.string(props, "background") ?? "card", palette: palette))
            node.view.setTextColor(Self.color(Self.string(props, "color") ?? "text", palette: palette))
        }
        if node.kind == .field {
            node.view.setBackground(Self.color(Self.string(props, "background") ?? "card", palette: palette))
            node.view.setTextColor(Self.string(props, "color").flatMap { Self.color($0, palette: palette) } ?? palette.text)
            node.view.textControl?.attributedPlaceholder = NSAttributedString(string: node.view.textControl?.placeholder ?? "", attributes: [.foregroundColor: palette.secondary])
        }
        if node.kind == .panel {
            node.view.setBackground(Self.color(Self.string(props, "background") ?? "background", palette: palette))
            node.view.setCorner(CGFloat(props.hasProperty("cornerRadius") ? Self.number(props, "cornerRadius") : 18))
            node.view.layer.masksToBounds = false
            node.view.layer.shadowColor = UIColor.black.cgColor
            node.view.layer.shadowOpacity = 0.25
            node.view.layer.shadowRadius = 18
            node.view.layer.shadowOffset = CGSize(width: 0, height: 6)
            if let header = node.view.headerControl {
                let label = header.subviews.compactMap { $0 as? UILabel }.first
                if let title = Self.string(props, "title") {
                    label?.text = title
                }
                label?.textColor = palette.text
                if Self.string(props, "title") != nil, header.subviews.contains(where: { $0 is UIButton }) == false {
                    let close = UIButton(type: .system)
                    close.setImage(UIImage(systemName: "xmark"), for: .normal)
                    close.tintColor = palette.secondary
                    close.addTarget(self, action: #selector(self.closePanel(_:)), for: .touchUpInside)
                    close.translatesAutoresizingMaskIntoConstraints = false
                    header.addSubview(close)
                    NSLayoutConstraint.activate([
                        close.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
                        close.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                        close.widthAnchor.constraint(equalToConstant: 28),
                        close.heightAnchor.constraint(equalToConstant: 28),
                    ])
                }
                let show = !(label?.text ?? "").isEmpty
                if header.isHidden == show {
                    header.isHidden = !show
                    node.view.headerHeight?.constant = show ? 44 : 0
                }
            }
        }
        if node.kind == .card {
            node.view.setBackground(Self.color(Self.string(props, "background") ?? "card", palette: palette))
            node.view.setCorner(CGFloat(props.hasProperty("cornerRadius") ? Self.number(props, "cornerRadius") : 12))
            node.view.setPadding(CGFloat(props.hasProperty("padding") ? Self.number(props, "padding") : 12))
        }
        if node.kind == .column || node.kind == .row || node.kind == .scroll || node.kind == .view {
            node.view.setSpacing(node.spacing)
        }
        if let onTap = props.objectForKeyedSubscript("onTap"), onTap.isObject, Self.isFunction(onTap) {
            node.callbacks["tap"] = onTap
            if node.view.contentActionTarget == nil, (node.view.gestureRecognizers ?? []).contains(where: { $0 is UITapGestureRecognizer }) == false {
                node.view.isUserInteractionEnabled = true
                let tap = UITapGestureRecognizer(target: self, action: #selector(self.tappedRecognizer(_:)))
                node.view.addGestureRecognizer(tap)
            }
        }
        for event in ["change", "input", "submit", "close"] {
            let key = "on" + event.prefix(1).uppercased() + String(event.dropFirst())
            if let value = props.objectForKeyedSubscript(key), value.isObject, Self.isFunction(value) {
                node.callbacks[event] = value
            }
        }
    }

    private func applyImage(_ node: UINode, source: String) {
        guard let image = node.view.imageControl else {
            if let button = node.view.contentActionTarget as? UIButton {
                let name = source.hasPrefix("sf:") ? String(source.dropFirst(3)) : source
                button.setImage(UIImage(systemName: name), for: .normal)
                button.tintColor = self.palette().text
            }
            return
        }
        if source.hasPrefix("sf:") {
            image.image = UIImage(systemName: String(source.dropFirst(3)))
        } else if let data = try? Data(contentsOf: ExtensionStore.shared.area(id: node.script).appendingPathComponent(source)) {
            image.image = UIImage(data: data)
        } else {
            image.image = UIImage(systemName: source)
        }
    }

    private func itemTitle(_ item: JSValue?) -> String {
        guard let item else { return "" }
        if item.isString { return item.toString() ?? "" }
        return Self.string(item, "title") ?? ""
    }

    private func applyItems(_ node: UINode, items: JSValue) {
        if node.kind == .segmented, let control = node.view.segmentedControl {
            control.removeAllSegments()
            let count = Int(items.toArray()?.count ?? 0)
            for index in 0..<count {
                control.insertSegment(withTitle: self.itemTitle(items.atIndex(index)), at: index, animated: false)
            }
            control.selectedSegmentIndex = 0
        }
        if node.kind == .tabs {
            self.buildTabs(node, items: items)
        }
    }

    private func buildTabs(_ node: UINode, items: JSValue) {
        guard let body = node.view.body else { return }
        let bar = UISegmentedControl()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.addTarget(self, action: #selector(self.switchedTab(_:)), for: .valueChanged)
        node.tabBar = bar
        body.addArrangedSubview(bar)
        let count = Int(items.toArray()?.count ?? 0)
        for index in 0..<count {
            let item = items.atIndex(index)
            bar.insertSegment(withTitle: self.itemTitle(item), at: index, animated: false)
            let page = UIView()
            page.translatesAutoresizingMaskIntoConstraints = false
            let stack = UIStackView()
            stack.translatesAutoresizingMaskIntoConstraints = false
            stack.axis = .vertical
            stack.spacing = 8
            page.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: page.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: page.trailingAnchor),
                stack.topAnchor.constraint(equalTo: page.topAnchor),
                stack.bottomAnchor.constraint(equalTo: page.bottomAnchor),
            ])
            body.addArrangedSubview(page)
            page.isHidden = index != 0
            node.tabs.append(page)
            if let children = item?.objectForKeyedSubscript("children"), children.isArray, let list = children.toArray() {
                for raw in list {
                    guard let number = raw as? NSNumber, let child = self.nodes[number.intValue], child.script == node.script else { continue }
                    stack.addArrangedSubview(child.view)
                    child.parentView = stack
                }
            }
        }
        bar.selectedSegmentIndex = 0
        let pages = node.tabs
        DispatchQueue.main.async { [weak node] in
            guard let node, node.tabBar === bar else { return }
            // Inserting segments moves the selection; force the first page once more after layout.
            bar.selectedSegmentIndex = 0
            for (index, page) in pages.enumerated() {
                page.isHidden = index != 0
            }
            node.activeTab = 0
            self.scheduleLayout()
        }
    }

    @objc private func switchedTab(_ sender: UISegmentedControl) {
        guard let node = self.nodes.values.first(where: { $0.tabBar === sender }) else { return }
        for (index, page) in node.tabs.enumerated() {
            page.isHidden = index != sender.selectedSegmentIndex
        }
        node.activeTab = sender.selectedSegmentIndex
        self.invoke(node, event: "change", payload: JSValue(int32: Int32(sender.selectedSegmentIndex), in: node.js))
        self.scheduleLayout()
    }

    @objc private func closePanel(_ sender: UIButton) {
        guard let node = self.nodes.values.first(where: { $0.view.headerControl?.subviews.contains(sender) == true }) else { return }
        node.view.isHidden = true
        self.invoke(node, event: "close", payload: nil)
        self.scheduleLayout()
    }

    // MARK: Drag

    private func installPan(_ node: UINode) {
        guard node.draggable, !(node.view.gestureRecognizers ?? []).contains(where: { $0 is UIPanGestureRecognizer }) else {
            return
        }
        let target = node.view.headerControl ?? node.view
        let pan = UIPanGestureRecognizer(target: self, action: #selector(self.panned(_:)))
        pan.cancelsTouchesInView = false
        target.addGestureRecognizer(pan)
    }

    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        guard let view = recognizer.view, let node = self.node(for: view) ?? self.nodes.values.first(where: { $0.view.headerControl === view }), node.draggable else {
            return
        }
        let translation = recognizer.translation(in: node.view.superview)
        node.dragOffset.x += translation.x
        node.dragOffset.y += translation.y
        recognizer.setTranslation(.zero, in: node.view.superview)
        self.scheduleLayout()
    }

    // MARK: Layout

    private func scheduleLayout() {
        guard !self.pendingLayout else { return }
        self.pendingLayout = true
        DispatchQueue.main.async { [weak self] in
            self?.pendingLayout = false
            self?.layout()
        }
    }

    func layout() {
        guard let container = self.container else { return }
        let bounds = container.bounds
        let insets = container.safeAreaInsets
        for node in self.nodes.values where node.owned && node.kind == .panel {
            guard node.view.superview != nil else { continue }
            let margin: CGFloat = 12
            // The tab bar is not part of the safe area, so the bottom zone clears it by hand.
            let tabBar: CGFloat = 49
            let width = min(node.width ?? 340, bounds.width - insets.left - insets.right - margin * 2)
            let bodyHeight = node.body?.systemLayoutSizeFitting(
                CGSize(width: max(0, width - node.padding * 2), height: 0),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height ?? 0
            let headerShown = node.view.headerControl?.isHidden == false
            let chrome: CGFloat = (headerShown ? 44 : 0) + node.padding * 2
            let maxHeight = node.maxHeight ?? max(160, (bounds.height - insets.top - insets.bottom) * 0.62)
            let natural = chrome + bodyHeight
            let height = min(max(node.minHeight, node.height ?? natural), maxHeight)
            let size = CGSize(width: max(node.minWidth, width), height: height)

            var origin: CGPoint
            switch node.zone {
            case "top":
                origin = CGPoint(x: max(margin, (bounds.width - size.width) * node.anchor.x), y: insets.top + margin)
            case "top-left":
                origin = CGPoint(x: insets.left + margin, y: insets.top + margin)
            case "top-right":
                origin = CGPoint(x: bounds.width - insets.right - margin - size.width, y: insets.top + margin)
            case "left":
                origin = CGPoint(x: insets.left + margin, y: (bounds.height - size.height) * 0.5)
            case "right":
                origin = CGPoint(x: bounds.width - insets.right - margin - size.width, y: (bounds.height - size.height) * 0.5)
            case "center":
                origin = CGPoint(x: (bounds.width - size.width) * 0.5, y: (bounds.height - size.height) * 0.5)
            case "fill":
                origin = CGPoint(x: margin + insets.left, y: insets.top + margin)
            case "free":
                origin = CGPoint(x: node.offset.x, y: node.offset.y)
            default:
                origin = CGPoint(x: (bounds.width - size.width) * 0.5, y: bounds.height - insets.bottom - tabBar - margin - size.height)
            }
            if node.zone != "free" {
                origin.x += node.offset.x
                origin.y += node.offset.y
            }
            origin.x += node.dragOffset.x
            origin.y += node.dragOffset.y
            origin.x = max(margin + insets.left, min(origin.x, bounds.width - insets.right - margin - size.width))
            origin.y = max(insets.top + margin, min(origin.y, bounds.height - insets.bottom - margin - size.height))
            if node.zone == "fill" {
                let fill = CGSize(width: bounds.width - insets.left - insets.right - margin * 2, height: bounds.height - insets.top - insets.bottom - margin * 2)
                node.view.frame = CGRect(origin: origin, size: fill)
            } else {
                node.view.frame = CGRect(origin: origin, size: size)
            }
            if let scroll = node.view.scroll {
                scroll.isScrollEnabled = (node.zone != "fill") && natural > maxHeight
            }
        }
    }

    // MARK: Parsing

    private static func string(_ props: JSValue, _ key: String) -> String? {
        guard let value = props.objectForKeyedSubscript(key), !value.isUndefined, !value.isNull else {
            return nil
        }
        if value.isString {
            return value.toString()
        }
        return nil
    }

    private static func number(_ props: JSValue, _ key: String) -> Double {
        guard let value = props.objectForKeyedSubscript(key), !value.isUndefined, !value.isNull else {
            return 0
        }
        return value.toDouble()
    }

    private static func length(_ props: JSValue, _ key: String) -> CGFloat? {
        guard let value = props.objectForKeyedSubscript(key), !value.isUndefined, !value.isNull else {
            return nil
        }
        let raw = value.toDouble()
        return raw > 0 ? CGFloat(raw) : nil
    }

    private static func boolean(_ props: JSValue, _ key: String) -> Bool {
        guard let value = props.objectForKeyedSubscript(key), !value.isUndefined, !value.isNull else {
            return false
        }
        return value.toBool()
    }

    private static func isFunction(_ value: JSValue) -> Bool {
        guard let context = value.context else { return false }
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

    private static func alignment(_ name: String) -> NSTextAlignment {
        switch name {
        case "center": return .center
        case "right": return .right
        default: return .left
        }
    }

    /// Accepts `#rrggbb`, `#rrggbbaa` and the palette tokens (`text`, `secondary`, `accent`, `background`, `card`,
    /// `separator`, `danger`), so scripts adapt to light and dark themes without hardcoding colours.
    static func color(_ token: String, palette: UIPalette) -> UIColor? {
        switch token {
        case "text": return palette.text
        case "secondary": return palette.secondary
        case "accent": return palette.accent
        case "background": return palette.background
        case "card": return palette.card
        case "elevated": return palette.elevated
        case "separator": return palette.separator
        case "danger": return palette.danger
        case "clear", "none": return .clear
        default: break
        }
        var hex = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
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

    static func color(_ token: String) -> UIColor? {
        return self.color(token, palette: UIPalette.fallback)
    }

    static func blend(_ base: UIColor, with other: UIColor, amount: CGFloat) -> UIColor {
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        var or: CGFloat = 0, og: CGFloat = 0, ob: CGFloat = 0, oa: CGFloat = 0
        base.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        other.getRed(&or, green: &og, blue: &ob, alpha: &oa)
        let ratio = max(0, min(1, amount))
        return UIColor(
            red: br + (or - br) * ratio,
            green: bg + (og - bg) * ratio,
            blue: bb + (ob - bb) * ratio,
            alpha: ba + (oa - ba) * ratio
        )
    }

    static func hex(_ color: UIColor) -> String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        if !color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
            return "#000000"
        }
        return String(format: "#%02X%02X%02X", Int(red * 255), Int(green * 255), Int(blue * 255))
    }
}

extension ExtensionUIHost: UITextFieldDelegate {
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        // Ending editing fires the single `submit` event.
        textField.resignFirstResponder()
        return true
    }
}
