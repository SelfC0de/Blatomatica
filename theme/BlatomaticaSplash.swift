import Foundation
import UIKit
import CoreImage
import AppBundle

/// The launch animation: the winged-skull mark over the fork's name, shown for a few seconds while the
/// app builds its root controller. It sits in its own window-level view and removes itself.
final class BlatomaticaSplashView: UIView {
    private let gradient = CAGradientLayer()
    private let glow = UIView()
    private let logo = UIImageView()
    private let wordmark = UIStackView()
    private let subtitle = UILabel()
    private let progressTrack = UIView()
    private let progressFill = UIView()

    private var finished = false

    private static var overlayWindow: UIWindow?
    private static var presentAttempts = 0

    static func present(in window: UIWindow) {
        // A separate high-level window: the root controller installs its own view after this call, and a
        // plain subview of `window` ends up *under* it.
        //
        // The main window is built in `didFinishLaunching`, before any scene exists, and a window made
        // without a scene never displays. Wait for the scene instead of building a dead window.
        guard let scene = window.windowScene ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            presentAttempts += 1
            if presentAttempts < 120 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    present(in: window)
                }
            }
            return
        }
        presentAttempts = 0

        let overlay = UIWindow(windowScene: scene)
        overlay.frame = window.bounds
        overlay.windowLevel = .alert + 1.0
        overlay.backgroundColor = .clear
        let host = UIViewController()
        host.view.backgroundColor = .clear
        overlay.rootViewController = host
        overlay.isHidden = false

        let view = BlatomaticaSplashView(frame: overlay.bounds)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.addSubview(view)

        self.overlayWindow = overlay
        view.start()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.backgroundColor = UIColor(rgb: 0x08080a)
        self.isUserInteractionEnabled = true
        self.accessibilityIdentifier = "BlatomaticaSplash"

        self.gradient.colors = [UIColor(rgb: 0x17102b).cgColor, UIColor(rgb: 0x0b0812).cgColor, UIColor(rgb: 0x08080a).cgColor]
        self.gradient.locations = [0.0, 0.45, 1.0]
        self.layer.addSublayer(self.gradient)

        self.glow.backgroundColor = UIColor(rgb: 0x6d3bd4)
        self.glow.alpha = 0.0
        self.glow.layer.cornerRadius = 90.0
        self.glow.layer.filters = [self.blurFilter(radius: 70.0)]
        self.addSubview(self.glow)

        self.logo.image = UIImage(bundleImageName: "BlatomaticaSplash") ?? UIImage(bundleImageName: "BlatomaticaSplash/Logo")
        self.logo.contentMode = .scaleAspectFit
        self.logo.layer.cornerRadius = 30.0
        self.logo.layer.cornerCurve = .continuous
        self.logo.clipsToBounds = true
        self.logo.alpha = 0.0
        self.logo.transform = CGAffineTransform(scaleX: 0.55, y: 0.55)
        self.addSubview(self.logo)

        self.wordmark.axis = .horizontal
        self.wordmark.alignment = .center
        self.wordmark.spacing = -1.0
        self.addSubview(self.wordmark)

        self.subtitle.text = "GHOST EDITION"
        self.subtitle.font = self.roundedFont(size: 12.0, weight: .semibold)
        self.subtitle.textColor = UIColor(rgb: 0x8ea6ff)
        self.subtitle.alpha = 0.0
        self.addSubview(self.subtitle)

        self.progressTrack.backgroundColor = UIColor(rgb: 0xffffff, alpha: 0.08)
        self.progressTrack.layer.cornerRadius = 1.0
        self.progressTrack.alpha = 0.0
        self.addSubview(self.progressTrack)

        self.progressFill.backgroundColor = UIColor(rgb: 0x6d92ff)
        self.progressFill.layer.cornerRadius = 1.0
        self.addSubview(self.progressFill)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func blurFilter(radius: CGFloat) -> NSObject {
        // A bare NSObject has no `inputRadius` property, so KVC on it throws at launch.
        let filter = CIFilter(name: "CIGaussianBlur") ?? CIFilter()
        filter.setValue(radius, forKey: "inputRadius")
        return filter
    }

    private func roundedFont(size: CGFloat, weight: UIFont.Weight) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        if #available(iOS 13.0, *), let descriptor = base.fontDescriptor.withDesign(.rounded) {
            return UIFont(descriptor: descriptor, size: size)
        }
        return base
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = self.bounds.size
        self.gradient.frame = self.bounds

        let logoSize = min(112.0, size.width * 0.28)
        self.logo.frame = CGRect(x: (size.width - logoSize) / 2.0, y: size.height * 0.24, width: logoSize, height: logoSize)
        self.glow.frame = CGRect(x: (size.width - 180.0) / 2.0, y: self.logo.frame.midY - 90.0, width: 180.0, height: 180.0)

        self.wordmark.layoutIfNeeded()
        let wordSize = self.wordmark.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        self.wordmark.frame = CGRect(x: (size.width - wordSize.width) / 2.0, y: self.logo.frame.maxY + 26.0, width: wordSize.width, height: wordSize.height)

        self.subtitle.sizeToFit()
        self.subtitle.frame = CGRect(x: (size.width - self.subtitle.bounds.width) / 2.0, y: self.wordmark.frame.maxY + 10.0, width: self.subtitle.bounds.width, height: self.subtitle.bounds.height)

        self.progressTrack.frame = CGRect(x: (size.width - 120.0) / 2.0, y: size.height - 86.0, width: 120.0, height: 2.0)
        self.progressFill.frame = CGRect(x: self.progressTrack.frame.minX, y: self.progressTrack.frame.minY, width: 0.0, height: 2.0)
    }

    fileprivate func start() {
        self.layoutIfNeeded()
        self.buildWordmark()

        UIView.animate(withDuration: 0.55, delay: 0.05, usingSpringWithDamping: 0.72, initialSpringVelocity: 0.4, options: [.curveEaseOut]) {
            self.logo.alpha = 1.0
            self.logo.transform = .identity
        }
        UIView.animate(withDuration: 1.1, delay: 0.1, options: [.curveEaseOut]) {
            self.glow.alpha = 0.5
        }

        let letters = self.wordmark.arrangedSubviews
        for (index, letter) in letters.enumerated() {
            letter.alpha = 0.0
            letter.transform = CGAffineTransform(translationX: 0.0, y: 14.0)
            UIView.animate(withDuration: 0.5, delay: 0.35 + Double(index) * 0.055, usingSpringWithDamping: 0.8, initialSpringVelocity: 0.2, options: [.curveEaseOut]) {
                letter.alpha = 1.0
                letter.transform = .identity
            }
        }

        UIView.animate(withDuration: 0.6, delay: 0.5 + Double(letters.count) * 0.055) {
            self.subtitle.alpha = 1.0
            self.progressTrack.alpha = 1.0
        }

        // The pulse keeps the mark alive while the app finishes loading.
        UIView.animate(withDuration: 1.2, delay: 0.7, options: [.autoreverse, .repeat, .allowUserInteraction, .curveEaseInOut]) {
            self.logo.transform = CGAffineTransform(scaleX: 1.04, y: 1.04)
        }

        UIView.animate(withDuration: 4.6, delay: 0.6, options: [.curveEaseInOut]) {
            self.progressFill.frame.size.width = 120.0
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 5.4) {
            self.dismiss()
        }
    }

    private func buildWordmark() {
        guard let text = "Blatomatica".nilIfEmpty else { return }
        let font = self.roundedFont(size: 44.0, weight: .bold)
        for (index, character) in text.enumerated() {
            let label = UILabel()
            label.text = String(character)
            label.font = font
            label.textColor = index < 2 ? UIColor(rgb: 0x9db6ff) : UIColor(rgb: 0xf4f5fb)
            self.wordmark.addArrangedSubview(label)
        }
    }

    private func dismiss() {
        guard !self.finished else { return }
        self.finished = true
        UIView.animate(withDuration: 0.5, delay: 0.0, options: [.curveEaseIn]) {
            self.alpha = 0.0
            self.transform = CGAffineTransform(scaleX: 1.04, y: 1.04)
        } completion: { _ in
            self.removeFromSuperview()
            BlatomaticaSplashView.overlayWindow?.isHidden = true
            BlatomaticaSplashView.overlayWindow = nil
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        return self.isEmpty ? nil : self
    }
}
