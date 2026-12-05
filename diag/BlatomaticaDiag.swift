import Foundation
import UIKit

/// On-screen startup trace for sideload debugging. A white screen with no alert means the launch
/// stalled somewhere before the interface exists; this overlay shows how far it got, and the same
/// lines land in the system log. Debug-only, removed by deleting the install call.
public final class BlatomaticaDiag {
    private static var lines: [String] = []
    private static var installed = false
    private static let textView = UITextView()

    public static func install(in window: UIWindow) {
        guard !installed else {
            return
        }
        installed = true

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.backgroundColor = UIColor.white
        textView.textColor = UIColor.black
        textView.font = UIFont.monospacedSystemFont(ofSize: 11.0, weight: .regular)
        textView.isEditable = false
        textView.alwaysBounceVertical = true
        textView.textContainerInset = UIEdgeInsets(top: 56.0, left: 12.0, bottom: 12.0, right: 12.0)
        window.addSubview(textView)
        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: window.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: window.trailingAnchor),
            textView.topAnchor.constraint(equalTo: window.topAnchor),
            textView.bottomAnchor.constraint(equalTo: window.bottomAnchor)
        ])
        log("create window")
    }

    public static func log(_ message: String) {
        NSLog("BLATOMATICA-DIAG %@", message)
        let stamp = String(format: "%.2f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000.0))
        lines.append(stamp + " " + message)
        let text = lines.suffix(30).joined(separator: "\n")
        DispatchQueue.main.async {
            textView.text = text
        }
    }
}

public func blatDiag(_ message: String) {
    BlatomaticaDiag.log(message)
}
