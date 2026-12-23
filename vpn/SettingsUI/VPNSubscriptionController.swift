import Foundation
import UIKit
import Display
import AsyncDisplayKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import SwiftSignalKit

public func vpnSubscriptionController(context: AccountContext) -> ViewController {
    return VPNSubscriptionController(context: context)
}

private enum VPNRow {
    case card(VPNSubscription)
    case note(String, Bool)
    case addButton
    case server(subscriptionId: String, config: VLESSServerConfig)
    case emptyServers
    case checkAllPings
}

private func vpnColor(_ rgb: UInt32, alpha: CGFloat = 1.0) -> UIColor {
    return UIColor(red: CGFloat((rgb >> 16) & 0xff) / 255.0, green: CGFloat((rgb >> 8) & 0xff) / 255.0, blue: CGFloat(rgb & 0xff) / 255.0, alpha: alpha)
}

private let vpnHintText = "Подписка — это ссылка https://… или deep-link happ://, v2raytun://, signbox://. Отдельную ссылку vless:// можно добавить напрямую. Поддерживается VLESS поверх TCP, WebSocket и HTTPUpgrade с TLS или без; REALITY, Vision и gRPC пока нет. Через выбранный сервер идёт трафик Telegram, пока приложение запущено."

private final class VPNCardCell: UITableViewCell {
    private let card = UIView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let chevronLabel = UILabel()
    private let trackView = UIView()
    private let fillLayer = CAGradientLayer()
    private let usageLabel = UILabel()
    private let expireLabel = UILabel()
    private var hasTraffic = false
    private var fillFraction: CGFloat = 0.0

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        self.backgroundColor = .clear
        self.contentView.backgroundColor = .clear
        self.selectionStyle = .none

        self.card.layer.cornerRadius = 20.0
        self.card.layer.cornerCurve = .continuous
        self.card.clipsToBounds = true
        self.contentView.addSubview(self.card)

        self.titleLabel.font = UIFont.systemFont(ofSize: 20.0, weight: .semibold)
        self.titleLabel.lineBreakMode = .byTruncatingTail
        self.subtitleLabel.font = UIFont.systemFont(ofSize: 14.0, weight: .regular)
        self.subtitleLabel.lineBreakMode = .byTruncatingTail
        self.chevronLabel.font = UIFont.systemFont(ofSize: 24.0, weight: .regular)
        self.chevronLabel.textAlignment = .right
        self.chevronLabel.text = "›"
        self.usageLabel.font = UIFont.systemFont(ofSize: 17.0, weight: .semibold)
        self.expireLabel.font = UIFont.systemFont(ofSize: 14.0, weight: .regular)
        self.expireLabel.textAlignment = .right

        self.trackView.layer.cornerRadius = 5.0
        self.trackView.layer.cornerCurve = .continuous
        self.trackView.clipsToBounds = true
        self.fillLayer.cornerRadius = 5.0
        self.fillLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        self.fillLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        self.fillLayer.colors = [vpnColor(0xc56cf0).cgColor, vpnColor(0xf08be8).cgColor]
        self.trackView.layer.addSublayer(self.fillLayer)

        self.card.addSubview(self.titleLabel)
        self.card.addSubview(self.subtitleLabel)
        self.card.addSubview(self.chevronLabel)
        self.card.addSubview(self.trackView)
        self.card.addSubview(self.usageLabel)
        self.card.addSubview(self.expireLabel)
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(subscription: VPNSubscription, theme: PresentationTheme, busy: Bool) {
        let list = theme.list
        self.card.backgroundColor = list.itemBlocksBackgroundColor
        self.titleLabel.textColor = list.itemPrimaryTextColor
        self.subtitleLabel.textColor = list.itemSecondaryTextColor
        self.chevronLabel.textColor = list.itemSecondaryTextColor
        self.usageLabel.textColor = list.itemPrimaryTextColor
        self.expireLabel.textColor = list.itemSecondaryTextColor
        self.trackView.backgroundColor = vpnColor(0xffffff, alpha: 0.10)

        self.titleLabel.text = subscription.title
        var subtitleParts: [String] = ["серверов: \(subscription.servers.count)"]
        if busy {
            subtitleParts = ["обновление…"]
        } else {
            subtitleParts.append("обновлено \(VPNFormat.updated(subscription.updatedAt))")
        }
        self.subtitleLabel.text = subtitleParts.joined(separator: " · ")

        if let info = subscription.userInfo {
            self.hasTraffic = true
            if info.total > 0 {
                let fraction = CGFloat(info.used) / CGFloat(info.total)
                self.fillFraction = max(0.0, min(1.0, fraction))
            } else {
                self.fillFraction = info.used > 0 ? 1.0 : 0.0
            }
            self.usageLabel.text = "\(VPNFormat.bytes(info.used)) / \(VPNFormat.bytes(info.total))"
            if let expiry = VPNFormat.expiry(info.expire) {
                self.expireLabel.text = "до \(expiry)"
            } else {
                self.expireLabel.text = ""
            }
        } else {
            self.hasTraffic = false
            self.fillFraction = 0.0
            self.usageLabel.text = nil
            self.expireLabel.text = nil
        }
        self.trackView.isHidden = !self.hasTraffic
        self.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.contentView.bounds
        self.card.frame = CGRect(x: 16.0, y: 8.0, width: max(0.0, bounds.width - 32.0), height: max(0.0, bounds.height - 16.0))
        let inner = self.card.bounds
        let left: CGFloat = 16.0
        let right: CGFloat = 16.0
        let contentWidth = max(0.0, inner.width - left - right)
        self.titleLabel.frame = CGRect(x: left, y: 15.0, width: max(0.0, contentWidth - 18.0), height: 26.0)
        self.chevronLabel.frame = CGRect(x: inner.width - right - 14.0, y: 15.0, width: 14.0, height: 26.0)
        self.subtitleLabel.frame = CGRect(x: left, y: 43.0, width: contentWidth, height: 18.0)
        if self.hasTraffic {
            let trackY: CGFloat = 74.0
            self.trackView.frame = CGRect(x: left, y: trackY, width: contentWidth, height: 10.0)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.fillLayer.frame = CGRect(x: 0.0, y: 0.0, width: self.trackView.bounds.width * self.fillFraction, height: 10.0)
            CATransaction.commit()
            let usageY = trackY + 10.0 + 10.0
            self.usageLabel.frame = CGRect(x: left, y: usageY, width: contentWidth * 0.6, height: 22.0)
            self.expireLabel.frame = CGRect(x: left + contentWidth * 0.5, y: usageY, width: contentWidth * 0.5, height: 22.0)
        }
    }
}

private final class VPNServerCell: UITableViewCell {
    private let card = UIView()
    private let checkLabel = UILabel()
    private let nameLabel = UILabel()
    private let statusLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        self.backgroundColor = .clear
        self.contentView.backgroundColor = .clear
        self.selectionStyle = .none
        self.card.layer.cornerRadius = 16.0
        self.card.layer.cornerCurve = .continuous
        self.card.clipsToBounds = true
        self.contentView.addSubview(self.card)
        self.checkLabel.font = UIFont.systemFont(ofSize: 20.0, weight: .semibold)
        self.checkLabel.textAlignment = .center
        self.nameLabel.font = UIFont.systemFont(ofSize: 17.0, weight: .semibold)
        self.nameLabel.lineBreakMode = .byTruncatingTail
        self.statusLabel.font = UIFont.systemFont(ofSize: 13.0, weight: .regular)
        self.statusLabel.lineBreakMode = .byTruncatingTail
        self.card.addSubview(self.checkLabel)
        self.card.addSubview(self.nameLabel)
        self.card.addSubview(self.statusLabel)
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(subscriptionId: String, config: VLESSServerConfig, theme: PresentationTheme, manager: VPNTunnelManager) {
        let list = theme.list
        let isThisSubscriptionActive = manager.activeSubscriptionId == subscriptionId && manager.activeServerId == config.id
        self.card.backgroundColor = list.itemBlocksBackgroundColor
        self.nameLabel.textColor = list.itemPrimaryTextColor
        let trimmedName = config.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.nameLabel.text = trimmedName.isEmpty ? "\(config.address):\(config.port)" : trimmedName
        self.checkLabel.text = isThisSubscriptionActive ? "✓" : ""
        self.checkLabel.textColor = list.itemAccentColor

        var statusText = ""
        var statusColor = list.itemSecondaryTextColor
        if isThisSubscriptionActive {
            switch manager.state {
            case .connecting:
                statusText = "подключение…"
                statusColor = list.itemAccentColor
            case .connected:
                statusText = "подключён"
                statusColor = list.itemAccentColor
            case let .failed(reason):
                statusText = reason
                statusColor = list.itemDestructiveColor
            case .off:
                statusText = ""
            }
        }
        if statusText.isEmpty {
            if let reason = VLESSConnection.unsupportedReason(for: config) {
                statusText = "не поддерживается: \(reason)"
                statusColor = list.itemSecondaryTextColor.withAlphaComponent(0.6)
            } else if let ping = VPNFormat.ping(manager.pings[config.id]) {
                statusText = ping
            } else {
                var parts: [String] = []
                if config.security.lowercased() != "none" {
                    parts.append(config.security.uppercased())
                }
                if !config.network.isEmpty {
                    parts.append(config.network.lowercased())
                }
                statusText = parts.joined(separator: " · ")
            }
        }
        self.statusLabel.text = statusText
        self.statusLabel.textColor = statusColor
        self.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.contentView.bounds
        self.card.frame = CGRect(x: 16.0, y: 4.0, width: max(0.0, bounds.width - 32.0), height: max(0.0, bounds.height - 8.0))
        let inner = self.card.bounds
        self.checkLabel.frame = CGRect(x: 8.0, y: 0.0, width: 30.0, height: inner.height)
        self.nameLabel.frame = CGRect(x: 44.0, y: 12.0, width: max(0.0, inner.width - 44.0 - 12.0), height: 22.0)
        self.statusLabel.frame = CGRect(x: 44.0, y: 35.0, width: max(0.0, inner.width - 44.0 - 12.0), height: 17.0)
    }
}

private final class VPNActionCell: UITableViewCell {
    private let card = UIView()
    private let titleLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        self.backgroundColor = .clear
        self.contentView.backgroundColor = .clear
        self.selectionStyle = .none
        self.card.layer.cornerRadius = 20.0
        self.card.layer.cornerCurve = .continuous
        self.card.clipsToBounds = true
        self.contentView.addSubview(self.card)
        self.titleLabel.font = UIFont.systemFont(ofSize: 18.0, weight: .regular)
        self.card.addSubview(self.titleLabel)
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String, color: UIColor, cardColor: UIColor) {
        self.titleLabel.text = title
        self.titleLabel.textColor = color
        self.card.backgroundColor = cardColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.contentView.bounds
        self.card.frame = CGRect(x: 16.0, y: 8.0, width: max(0.0, bounds.width - 32.0), height: max(0.0, bounds.height - 16.0))
        self.titleLabel.frame = CGRect(x: 16.0, y: 0.0, width: max(0.0, self.card.bounds.width - 32.0), height: self.card.bounds.height)
    }
}

private final class VPNTextCell: UITableViewCell {
    private let label = UILabel()
    private var horizontalInset: CGFloat = 16.0

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        self.backgroundColor = .clear
        self.contentView.backgroundColor = .clear
        self.selectionStyle = .none
        self.label.numberOfLines = 0
        self.contentView.addSubview(self.label)
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(text: String, color: UIColor, font: UIFont, centered: Bool, horizontalInset: CGFloat) {
        self.label.text = text
        self.label.textColor = color
        self.label.font = font
        self.label.textAlignment = centered ? .center : .left
        self.horizontalInset = horizontalInset
        self.setNeedsLayout()
    }

    static func height(text: String, width: CGFloat, font: UIFont, horizontalInset: CGFloat) -> CGFloat {
        let available = max(1.0, width - horizontalInset * 2.0)
        let rect = (text as NSString).boundingRect(with: CGSize(width: available, height: CGFloat.greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil)
        return ceil(rect.height) + 20.0
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = self.horizontalInset
        let bounds = self.contentView.bounds
        let height = bounds.height - 16.0
        self.label.frame = CGRect(x: inset, y: 8.0, width: max(0.0, bounds.width - inset * 2.0), height: max(0.0, height))
    }
}

private final class VPNHeaderView: UITableViewHeaderFooterView {
    private let titleLabel = UILabel()
    private let pingButton = UIButton(type: .system)
    private let refreshButton = UIButton(type: .system)
    private var onPing: (() -> Void)?
    private var onRefresh: (() -> Void)?
    private var showsActions = false

    override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)
        self.contentView.backgroundColor = .clear
        let background = UIView()
        background.backgroundColor = .clear
        self.backgroundView = background
        self.titleLabel.font = UIFont.systemFont(ofSize: 13.0, weight: .semibold)
        self.pingButton.titleLabel?.font = UIFont.systemFont(ofSize: 17.0, weight: .regular)
        self.pingButton.setTitle("Пинг", for: .normal)
        self.refreshButton.titleLabel?.font = UIFont.systemFont(ofSize: 17.0, weight: .regular)
        self.refreshButton.setTitle("Обновить", for: .normal)
        self.pingButton.addTarget(self, action: #selector(self.pingPressed), for: .touchUpInside)
        self.refreshButton.addTarget(self, action: #selector(self.refreshPressed), for: .touchUpInside)
        self.contentView.addSubview(self.titleLabel)
        self.contentView.addSubview(self.pingButton)
        self.contentView.addSubview(self.refreshButton)
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String, theme: PresentationTheme, showsActions: Bool, onPing: (() -> Void)?, onRefresh: (() -> Void)?) {
        let list = theme.list
        self.titleLabel.text = title.uppercased()
        self.titleLabel.textColor = list.itemSecondaryTextColor
        self.pingButton.setTitleColor(list.itemAccentColor, for: .normal)
        self.refreshButton.setTitleColor(list.itemAccentColor, for: .normal)
        self.showsActions = showsActions
        self.onPing = onPing
        self.onRefresh = onRefresh
        self.pingButton.isHidden = !showsActions
        self.refreshButton.isHidden = !showsActions
        self.setNeedsLayout()
    }

    @objc private func pingPressed() {
        self.onPing?()
    }

    @objc private func refreshPressed() {
        self.onRefresh?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.contentView.bounds
        let height = bounds.height
        var actionsWidth: CGFloat = 0.0
        if self.showsActions {
            self.refreshButton.sizeToFit()
            let refreshWidth = self.refreshButton.bounds.width
            self.refreshButton.frame = CGRect(x: bounds.width - 16.0 - refreshWidth, y: height - 29.0, width: refreshWidth, height: 24.0)
            self.pingButton.sizeToFit()
            let pingWidth = self.pingButton.bounds.width
            self.pingButton.frame = CGRect(x: bounds.width - 16.0 - refreshWidth - 16.0 - pingWidth, y: height - 29.0, width: pingWidth, height: 24.0)
            actionsWidth = refreshWidth + 16.0 + pingWidth + 16.0
        }
        self.titleLabel.frame = CGRect(x: 32.0, y: height - 26.0, width: max(0.0, bounds.width - 32.0 - 16.0 - actionsWidth), height: 16.0)
    }
}

private final class VPNSubscriptionController: ViewController, UITableViewDataSource, UITableViewDelegate {
    private let context: AccountContext
    private let manager = VPNTunnelManager.shared
    private var presentationData: PresentationData
    private var presentationDataDisposable: Disposable?
    private let tableView = UITableView(frame: .zero, style: .plain)
    private var observer: NSObjectProtocol?
    private var cardRows: [VPNRow] = []
    private var serverRows: [VPNRow] = []
    private var busySubscriptions = Set<String>()
    private var refreshing = false
    private var didSetup = false
    private let hintFont = UIFont.systemFont(ofSize: 13.0, weight: .regular)

    init(context: AccountContext) {
        self.context = context
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        super.init(navigationBarPresentationData: NavigationBarPresentationData(presentationData: self.presentationData))
        self.title = "VPN по подписке"
        self.statusBar.statusBarStyle = self.presentationData.theme.rootController.statusBarStyle.style
        self.navigationItem.backBarButtonItem = UIBarButtonItem(title: self.presentationData.strings.Common_Back, style: .plain, target: nil, action: nil)
        self.presentationDataDisposable = (context.sharedContext.presentationData
            |> deliverOnMainQueue).start(next: { [weak self] presentationData in
                guard let self else {
                    return
                }
                let previous = self.presentationData
                self.presentationData = presentationData
                if previous.theme !== presentationData.theme {
                    self.applyTheme()
                }
            })
        self.observer = NotificationCenter.default.addObserver(forName: .vpnTunnelStateChanged, object: nil, queue: .main, using: { [weak self] _ in
            self?.reload()
        })
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.presentationDataDisposable?.dispose()
        if let observer = self.observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNodeDidLoad()
    }

    private func setupIfNeeded() {
        guard !self.didSetup else {
            return
        }
        self.didSetup = true
        self.tableView.dataSource = self
        self.tableView.delegate = self
        self.tableView.separatorStyle = .none
        self.tableView.backgroundColor = .clear
        self.tableView.keyboardDismissMode = .onDrag
        self.tableView.register(VPNCardCell.self, forCellReuseIdentifier: "card")
        self.tableView.register(VPNServerCell.self, forCellReuseIdentifier: "server")
        self.tableView.register(VPNActionCell.self, forCellReuseIdentifier: "action")
        self.tableView.register(VPNTextCell.self, forCellReuseIdentifier: "text")
        self.tableView.register(VPNHeaderView.self, forHeaderFooterViewReuseIdentifier: "header")
        self.tableView.register(VPNHeaderView.self, forHeaderFooterViewReuseIdentifier: "plainHeader")
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(self.handleRefresh), for: .valueChanged)
        self.tableView.refreshControl = refresh
        self.view.addSubview(self.tableView)
        self.applyTheme()
        self.reload()
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.setupIfNeeded()
        let navigationLayout = self.navigationLayout(layout: layout)
        let top = navigationLayout.navigationFrame.maxY
        let frame = CGRect(x: 0.0, y: top, width: layout.size.width, height: max(0.0, layout.size.height - top))
        if self.tableView.frame != frame {
            self.tableView.frame = frame
        }
    }

    private func applyTheme() {
        let theme = self.presentationData.theme
        self.statusBar.statusBarStyle = theme.rootController.statusBarStyle.style
        self.navigationBar?.updatePresentationData(NavigationBarPresentationData(presentationData: self.presentationData), transition: .immediate)
        self.displayNode.backgroundColor = theme.list.blocksBackgroundColor
        self.view.backgroundColor = theme.list.blocksBackgroundColor
        self.tableView.backgroundColor = theme.list.blocksBackgroundColor
        self.tableView.reloadData()
    }

    // MARK: - Data

    private func reload() {
        self.rebuildRows()
        if self.didSetup {
            self.tableView.reloadData()
        }
    }

    private func rebuildRows() {
        var cards: [VPNRow] = []
        for subscription in self.manager.subscriptions {
            cards.append(.card(subscription))
            if let error = subscription.lastError {
                cards.append(.note(error, true))
            }
        }
        if let message = self.manager.lastImportMessage {
            cards.append(.note(message, self.manager.lastImportIsError))
        }
        if self.refreshing {
            cards.append(.note("Обновление подписок…", false))
        }
        cards.append(.addButton)

        var servers: [VPNRow] = []
        for subscription in self.manager.subscriptions {
            for config in subscription.servers {
                servers.append(.server(subscriptionId: subscription.id, config: config))
            }
        }
        if servers.isEmpty {
            servers.append(.emptyServers)
        } else {
            servers.append(.checkAllPings)
        }
        self.cardRows = cards
        self.serverRows = servers
    }

    func numberOfSections(in tableView: UITableView) -> Int {
        return 3
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0:
            return self.cardRows.count
        case 1:
            return self.serverRows.count
        default:
            return 1
        }
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let theme = self.presentationData.theme
        switch section {
        case 0:
            let header = tableView.dequeueReusableHeaderFooterView(withIdentifier: "header") as! VPNHeaderView
            header.configure(title: "VPN по подписке", theme: theme, showsActions: true, onPing: { [weak self] in
                self?.manager.pingAll()
            }, onRefresh: { [weak self] in
                self?.handleRefresh()
            })
            return header
        case 1:
            let header = tableView.dequeueReusableHeaderFooterView(withIdentifier: "plainHeader") as! VPNHeaderView
            header.configure(title: "Серверы", theme: theme, showsActions: false, onPing: nil, onRefresh: nil)
            return header
        default:
            return nil
        }
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        switch section {
        case 0:
            return 46.0
        case 1:
            return 38.0
        default:
            return 0.0
        }
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        switch indexPath.section {
        case 0:
            switch self.cardRows[indexPath.row] {
            case let .card(subscription):
                return subscription.userInfo == nil ? 94.0 : 148.0
            case let .note(message, _):
                return VPNTextCell.height(text: message, width: tableView.bounds.width, font: UIFont.systemFont(ofSize: 15.0), horizontalInset: 32.0)
            case .addButton:
                return 68.0
            default:
                return 44.0
            }
        case 1:
            switch self.serverRows[indexPath.row] {
            case .server:
                return 72.0
            case .checkAllPings:
                return 64.0
            default:
                return VPNTextCell.height(text: "Серверов пока нет. Добавьте подписку или отдельную ссылку vless://.", width: tableView.bounds.width, font: UIFont.systemFont(ofSize: 16.0), horizontalInset: 32.0)
            }
        default:
            return VPNTextCell.height(text: vpnHintText, width: tableView.bounds.width, font: self.hintFont, horizontalInset: 32.0)
        }
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let theme = self.presentationData.theme
        let list = theme.list
        switch indexPath.section {
        case 0:
            switch self.cardRows[indexPath.row] {
            case let .card(subscription):
                let cell = tableView.dequeueReusableCell(withIdentifier: "card", for: indexPath) as! VPNCardCell
                cell.configure(subscription: subscription, theme: theme, busy: self.busySubscriptions.contains(subscription.id))
                return cell
            case let .note(message, isError):
                let cell = tableView.dequeueReusableCell(withIdentifier: "text", for: indexPath) as! VPNTextCell
                cell.configure(text: message, color: isError ? list.itemDestructiveColor : list.itemSecondaryTextColor, font: UIFont.systemFont(ofSize: 15.0), centered: isError, horizontalInset: 32.0)
                return cell
            case .addButton:
                let cell = tableView.dequeueReusableCell(withIdentifier: "action", for: indexPath) as! VPNActionCell
                cell.configure(title: "+  Добавить подписку", color: list.itemAccentColor, cardColor: list.itemBlocksBackgroundColor)
                return cell
            default:
                return UITableViewCell()
            }
        case 1:
            switch self.serverRows[indexPath.row] {
            case let .server(subscriptionId, config):
                let cell = tableView.dequeueReusableCell(withIdentifier: "server", for: indexPath) as! VPNServerCell
                cell.configure(subscriptionId: subscriptionId, config: config, theme: theme, manager: self.manager)
                return cell
            case .checkAllPings:
                let cell = tableView.dequeueReusableCell(withIdentifier: "action", for: indexPath) as! VPNActionCell
                cell.configure(title: "Проверить пинг у всех", color: list.itemAccentColor, cardColor: list.itemBlocksBackgroundColor)
                return cell
            default:
                let cell = tableView.dequeueReusableCell(withIdentifier: "text", for: indexPath) as! VPNTextCell
                cell.configure(text: "Серверов пока нет. Добавьте подписку или отдельную ссылку vless://.", color: list.itemSecondaryTextColor, font: UIFont.systemFont(ofSize: 16.0), centered: true, horizontalInset: 32.0)
                return cell
            }
        default:
            let cell = tableView.dequeueReusableCell(withIdentifier: "text", for: indexPath) as! VPNTextCell
            cell.configure(text: vpnHintText, color: list.itemSecondaryTextColor.withAlphaComponent(0.8), font: self.hintFont, centered: false, horizontalInset: 32.0)
            return cell
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch indexPath.section {
        case 0:
            switch self.cardRows[indexPath.row] {
            case .addButton:
                self.promptAdd()
            case let .card(subscription):
                self.refresh(subscriptionId: subscription.id)
            default:
                break
            }
        case 1:
            switch self.serverRows[indexPath.row] {
            case let .server(subscriptionId, config):
                let isActiveServer = self.manager.activeSubscriptionId == subscriptionId && self.manager.activeServerId == config.id
                let isRunning: Bool
                switch self.manager.state {
                case .connected, .connecting:
                    isRunning = true
                case .off, .failed:
                    isRunning = false
                }
                if isActiveServer && isRunning {
                    self.manager.disconnect()
                } else {
                    self.manager.connect(subscriptionId: subscriptionId, serverId: config.id)
                }
            case .checkAllPings:
                self.manager.pingAll()
            default:
                break
            }
        default:
            break
        }
    }

    // MARK: - Actions

    private func promptAdd() {
        let alert = UIAlertController(title: "Добавить подписку", message: "Вставьте ссылку https://, happ://, v2raytun://, signbox:// или vless://", preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "https://…"
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.keyboardType = .URL
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Отмена", style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: "Добавить", style: .default, handler: { [weak self, weak alert] _ in
            let text = alert?.textFields?.first?.text ?? ""
            self?.add(input: text)
        }))
        self.context.sharedContext.applicationBindings.presentNativeController(alert)
    }

    private func add(input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return
        }
        self.manager.addSubscription(input: text, completion: { [weak self] _, _ in
            self?.reload()
        })
    }

    private func refresh(subscriptionId: String) {
        guard !self.busySubscriptions.contains(subscriptionId) else {
            return
        }
        self.busySubscriptions.insert(subscriptionId)
        self.reload()
        self.manager.refresh(subscriptionId: subscriptionId, completion: { [weak self] _ in
            guard let self else {
                return
            }
            self.busySubscriptions.remove(subscriptionId)
            self.reload()
        })
    }

    @objc private func handleRefresh() {
        if self.refreshing {
            self.tableView.refreshControl?.endRefreshing()
            return
        }
        self.refreshing = true
        self.reload()
        self.manager.refreshAll(completion: { [weak self] in
            guard let self else {
                return
            }
            self.refreshing = false
            self.tableView.refreshControl?.endRefreshing()
            self.reload()
        })
    }
}
