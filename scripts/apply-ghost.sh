#!/usr/bin/env bash
# Applies the Blatomatica ghost-mode patch series to an upstream Telegram-iOS checkout.
# Every edit is an exact-text replacement that fails loudly if upstream moved.
# Usage: apply-ghost.sh <checkout-dir>
set -euo pipefail

src="${1:?usage: apply-ghost.sh <checkout-dir>}"
overlay="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

core="$src/submodules/TelegramCore/Sources"
ui="$src/submodules/TelegramUI"
settings_ui="$src/submodules/SettingsUI/Sources"
strings_file="$src/Telegram/Telegram-iOS/en.lproj/Localizable.strings"
postbox_allowlist="$src/submodules/Postbox/AllowedPostboxAccess.txt"
postbox_importers="$src/submodules/Postbox/AllowedImporters.txt"
settings_build="$src/submodules/SettingsUI/BUILD"

for f in \
  "$core/SyncCore/SyncCore_Namespaces.swift" \
  "$core/State/SynchronizePeerReadState.swift" \
  "$core/State/Core/SyncCoreReadStateExecutors.swift" \
  "$core/State/ManagedLocalInputActivities.swift" \
  "$core/State/ManagedAccountPresence.swift" \
  "$core/Account/Account.swift" \
  "$core/TelegramEngine/Messages/Stories.swift" \
  "$core/PendingMessages/EnqueueMessage.swift" \
  "$ui/Components/PeerInfo/PeerInfoScreen/Sources/PeerInfoSettingsItems.swift" \
  "$ui/Components/PeerInfo/PeerInfoScreen/Sources/PeerInfoScreen.swift" \
  "$ui/Components/PeerInfo/PeerInfoScreen/Sources/PeerInfoScreenSettingsActions.swift" \
  "$ui/Components/PeerInfo/PeerInfoScreen/Sources/PeerInfoScreenPerformButtonAction.swift" \
  "$strings_file" \
  "$postbox_allowlist" \
  "$postbox_importers" \
  "$settings_build" \
  "$src/submodules/Postbox/BUILD" \
  "$settings_ui/ArchiveSettingsController.swift"; do
  [ -f "$f" ] || { echo "missing file: $f" >&2; exit 1; }
done

cp "$overlay/ghost/TelegramCore/GhostSettings.swift" "$core/Settings/GhostSettings.swift"
cp "$overlay/ghost/SettingsUI/GhostSettingsController.swift" "$settings_ui/GhostSettingsController.swift"

python3 - "$src" <<'PY'
import pathlib
import sys

src = pathlib.Path(sys.argv[1])
core = src / "submodules/TelegramCore/Sources"
ui = src / "submodules/TelegramUI"
strings_file = src / "Telegram/Telegram-iOS/en.lproj/Localizable.strings"
postbox_allowlist = src / "submodules/Postbox/AllowedPostboxAccess.txt"
postbox_importers = src / "submodules/Postbox/AllowedImporters.txt"
settings_build = src / "submodules/SettingsUI/BUILD"


def patch(path: pathlib.Path, replacements, encoding="utf-8"):
    text = path.read_text(encoding=encoding)
    for anchor, replacement in replacements:
        if anchor not in text:
            raise SystemExit("anchor not found in %s:\n%s" % (path, anchor[:200]))
        if text.count(anchor) != 1:
            raise SystemExit("anchor is not unique in %s:\n%s" % (path, anchor[:200]))
        text = text.replace(anchor, replacement, 1)
    path.write_text(text, encoding=encoding)


# 1. Preferences key for the settings.
patch(core / "SyncCore/SyncCore_Namespaces.swift", [
    ("    case pendingEphemeralSendPeers = 57\n}",
     "    case pendingEphemeralSendPeers = 57\n    case ghostSettings = 58\n}"),
    ("""    public static let pendingEphemeralSendPeers: ValueBoxKey = {
        let key = ValueBoxKey(length: 4)
        key.setInt32(0, value: PreferencesKeyValues.pendingEphemeralSendPeers.rawValue)
        return key
    }()""",
     """    public static let pendingEphemeralSendPeers: ValueBoxKey = {
        let key = ValueBoxKey(length: 4)
        key.setInt32(0, value: PreferencesKeyValues.pendingEphemeralSendPeers.rawValue)
        return key
    }()
    /// `GhostSettings`: Blatomatica ghost mode, global switches and per-chat overrides (`Settings/GhostSettings.swift`).
    public static let ghostSettings: ValueBoxKey = {
        let key = ValueBoxKey(length: 4)
        key.setInt32(0, value: PreferencesKeyValues.ghostSettings.rawValue)
        return key
    }()"""),
])

# 2. Read receipts, old synchronizer path: keep the local mark, skip the push.
patch(core / "State/SynchronizePeerReadState.swift", [
    ("""private func pushPeerReadState(network: Network, postbox: Postbox, stateManager: AccountStateManager, peerId: PeerId, readState: PeerReadState) -> Signal<PeerReadState, PeerReadStateValidationError> {
    if peerId.namespace == Namespaces.Peer.SecretChat {""",
     """private func pushPeerReadState(network: Network, postbox: Postbox, stateManager: AccountStateManager, peerId: PeerId, readState: PeerReadState) -> Signal<PeerReadState, PeerReadStateValidationError> {
    // Ghost mode: the mark already moved locally in the trigger transaction; only the server is left uninformed.
    // `.single` here is the same answer a send gives, so the outer push still confirms and drops the operation.
    return postbox.transaction { transaction -> Bool in
        return ghostSuppressesReads(transaction: transaction, peerId: peerId)
    }
    |> castError(PeerReadStateValidationError.self)
    |> mapToSignal { suppressed -> Signal<PeerReadState, PeerReadStateValidationError> in
        if suppressed {
            return .single(readState)
        }
        return pushPeerReadStateUngated(network: network, postbox: postbox, stateManager: stateManager, peerId: peerId, readState: readState)
    }
}

private func pushPeerReadStateUngated(network: Network, postbox: Postbox, stateManager: AccountStateManager, peerId: PeerId, readState: PeerReadState) -> Signal<PeerReadState, PeerReadStateValidationError> {
    if peerId.namespace == Namespaces.Peer.SecretChat {"""),
])

# 3. Read receipts, lean-core path.
patch(core / "State/Core/SyncCoreReadStateExecutors.swift", [
    ("""    return postbox.transaction { transaction -> (Peer?, (MessageId.Namespace, PeerReadState)?) in
        return (transaction.getPeer(peerId), syncCoreLocalReadState(transaction: transaction, peerId: peerId))
    }
    |> mapToSignal { peer, local -> Signal<SyncCoreReadStateAnswer, NoError> in""",
     """    return postbox.transaction { transaction -> (Peer?, (MessageId.Namespace, PeerReadState)?, Bool) in
        return (transaction.getPeer(peerId), syncCoreLocalReadState(transaction: transaction, peerId: peerId), ghostSuppressesReads(transaction: transaction, peerId: peerId))
    }
    |> mapToSignal { peer, local, suppressed -> Signal<SyncCoreReadStateAnswer, NoError> in"""),
    ("""        let pushed = SyncCoreReadStateAnswerBox(.pushed(namespace: namespace, state: readState))
        let sent: Signal<Void, SyncCoreRequestError>""",
     """        let pushed = SyncCoreReadStateAnswerBox(.pushed(namespace: namespace, state: readState))
        if suppressed {
            // Ghost mode: `.pushed` settles the operation with nothing sent, as a chat with nothing to push.
            return .single(.pushed(content: pushed))
        }
        let sent: Signal<Void, SyncCoreRequestError>"""),
])

# 4. Typing action.
patch(core / "State/ManagedLocalInputActivities.swift", [
    ("""        if let peer = transaction.getPeer(peerId) {
            if peerId == accountPeerId {
                return .complete()
            }""",
     """        if let peer = transaction.getPeer(peerId) {
            if peerId == accountPeerId {
                return .complete()
            }
            // Ghost mode leaves the local activity alone (the UI still shows the draft); only the action is withheld.
            // Group-call speaking is not a typing action and still goes out.
            if ghostSuppressesTyping(transaction: transaction, peerId: peerId) {
                if let activity = activity, case .speakingInGroupCall = activity {
                } else {
                    return .complete()
                }
            }"""),
])

# 5. Presence: a second switch that forces offline and cancels the keepalive.
patch(core / "State/ManagedAccountPresence.swift", [
    ("""    init(queue: Queue, shouldKeepOnlinePresence: Signal<Bool, NoError>, network: Network) {
        self.queue = queue
        self.network = network
        
        self.shouldKeepOnlinePresenceDisposable = (shouldKeepOnlinePresence
        |> distinctUntilChanged""",
     """    init(queue: Queue, shouldKeepOnlinePresence: Signal<Bool, NoError>, ghostOnline: Signal<Bool, NoError>, network: Network) {
        self.queue = queue
        self.network = network
        
        // Ghost mode answers `false` whatever the app's foreground state is, so the account goes offline when it
        // turns on and stays there (the keepalive timer is cancelled by the offline branch of `updatePresence`).
        self.shouldKeepOnlinePresenceDisposable = (combineLatest(shouldKeepOnlinePresence, ghostOnline)
        |> map { keep, ghost -> Bool in
            return keep && !ghost
        }
        |> distinctUntilChanged"""),
    ("""    init(shouldKeepOnlinePresence: Signal<Bool, NoError>, network: Network) {
        let queue = self.queue
        self.impl = QueueLocalObject(queue: self.queue, generate: {
            return AccountPresenceManagerImpl(queue: queue, shouldKeepOnlinePresence: shouldKeepOnlinePresence, network: network)
        })
    }""",
     """    init(shouldKeepOnlinePresence: Signal<Bool, NoError>, ghostOnline: Signal<Bool, NoError>, network: Network) {
        let queue = self.queue
        self.impl = QueueLocalObject(queue: self.queue, generate: {
            return AccountPresenceManagerImpl(queue: queue, shouldKeepOnlinePresence: shouldKeepOnlinePresence, ghostOnline: ghostOnline, network: network)
        })
    }"""),
])

patch(core / "Account/Account.swift", [
    ("""        self.accountPresenceManager = AccountPresenceManager(shouldKeepOnlinePresence: self.shouldKeepOnlinePresence.get(), network: network)""",
     """        self.accountPresenceManager = AccountPresenceManager(shouldKeepOnlinePresence: self.shouldKeepOnlinePresence.get(), ghostOnline: ghostSettings(postbox: postbox) |> map { $0.global.online }, network: network)"""),
    ("""        network.isUserOnline.set(self.shouldKeepOnlinePresence.get())""",
     """        network.isUserOnline.set(combineLatest(self.shouldKeepOnlinePresence.get(), ghostSettings(postbox: postbox) |> map { $0.global.online }) |> map { keep, ghost in keep && !ghost })"""),
])

# 6. Stories: neither a view nor a read goes out.
patch(core / "TelegramEngine/Messages/Stories.swift", [
    ("""func _internal_markStoryAsSeen(account: Account, peerId: PeerId, id: Int32, asPinned: Bool) -> Signal<Never, NoError> {
    if asPinned {""",
     """func _internal_markStoryAsSeen(account: Account, peerId: PeerId, id: Int32, asPinned: Bool) -> Signal<Never, NoError> {
    // Ghost mode: the story stays unread on the server, and a pinned one is not counted as a view either.
    return account.postbox.transaction { transaction -> Bool in
        return ghostSuppressesStories(transaction: transaction, peerId: peerId)
    }
    |> mapToSignal { suppressed -> Signal<Never, NoError> in
        if suppressed {
            return .complete()
        }
        return _internal_markStoryAsSeenUngated(account: account, peerId: peerId, id: id, asPinned: asPinned)
    }
}

private func _internal_markStoryAsSeenUngated(account: Account, peerId: PeerId, id: Int32, asPinned: Bool) -> Signal<Never, NoError> {
    if asPinned {"""),
])

# 7. Outgoing reply with `readOnReply`: owe and queue the receipt.
patch(core / "PendingMessages/EnqueueMessage.swift", [
    ("""    if let peer = transaction.getPeer(peerId), let accountPeer = transaction.getPeer(account.peerId) {
        let peerPresence = transaction.getPeerPresence(peerId: peerId)""",
     """    let ghostReplyTo = messages.compactMap { _, message -> MessageId? in
        if case let .message(_, _, _, _, _, replyToMessageId, _, _, _, _) = message {
            return replyToMessageId?.messageId
        }
        return nil
    }.first
    if ghostReplyTo != nil, ghostReadsOnReply(transaction: transaction, peerId: peerId) {
        ghostApplyReplyRead(transaction: transaction, stateManager: account.stateManager, peerId: peerId, replyTo: ghostReplyTo)
    }
    
    if let peer = transaction.getPeer(peerId), let accountPeer = transaction.getPeer(account.peerId) {
        let peerPresence = transaction.getPeerPresence(peerId: peerId)"""),
])

# 7b. Per-chat entry: "Ghost Mode" in the peer info "..." menu opens the same screen for this chat.
patch(ui / "Components/PeerInfo/PeerInfoScreen/Sources/PeerInfoScreenPerformButtonAction.swift", [
    ("""import WalletSendScreen
import PeerInfoData""",
     """import WalletSendScreen
import PeerInfoData
import SettingsUI"""),
    ("""                guard let strongSelf = self else {
                    return .single(items)
                }
                
                let allHeaderButtons = Set(""",
     """                guard let strongSelf = self else {
                    return .single(items)
                }
                
                items.append(.action(ContextMenuActionItem(text: strongSelf.presentationData.strings.GhostSettings_Title, icon: { theme in
                    generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Muted"), color: theme.contextMenu.primaryColor)
                }, action: { [weak self] _, f in
                    f(.dismissWithoutContent)
                    guard let strongSelf = self else {
                        return
                    }
                    strongSelf.controller?.push(ghostSettingsController(context: strongSelf.context, peerId: strongSelf.peerId))
                })))
                
                let allHeaderButtons = Set("""),
])

# 8. Settings row (Settings -> Advanced) and its action.
patch(ui / "Components/PeerInfo/PeerInfoScreen/Sources/PeerInfoSettingsItems.swift", [
    ("""    items[.advanced]!.append(PeerInfoScreenDisclosureItem(id: 1, text: presentationData.strings.Settings_PrivacySettings, icon: PresentationResourcesSettings.security, action: {
        interaction.openSettings(.privacyAndSecurity)
    }))""",
     """    items[.advanced]!.append(PeerInfoScreenDisclosureItem(id: 1, text: presentationData.strings.Settings_PrivacySettings, icon: PresentationResourcesSettings.security, action: {
        interaction.openSettings(.privacyAndSecurity)
    }))
    items[.advanced]!.append(PeerInfoScreenDisclosureItem(id: 5, text: presentationData.strings.GhostSettings_Title, icon: PresentationResourcesSettings.privateChats, action: {
        interaction.openSettings(.ghost)
    }))"""),
])

patch(ui / "Components/PeerInfo/PeerInfoScreen/Sources/PeerInfoScreen.swift", [
    ("    case privacyAndSecurity\n", "    case privacyAndSecurity\n    case ghost\n"),
])

patch(ui / "Components/PeerInfo/PeerInfoScreen/Sources/PeerInfoScreenSettingsActions.swift", [
    ("""        case .privacyAndSecurity:""",
     """        case .ghost:
            push(ghostSettingsController(context: self.context))
        case .privacyAndSecurity:"""),
])

# 9. Strings. Every description carries English and Russian at once, on two paragraphs: the runtime langpack
# does not know these keys, so the screen must translate itself.
extra = """
"GhostSettings.Title" = "Ghost Mode";
"GhostSettings.Tab" = "Ghost";
"GhostSettings.Intro" = "Hide from the other side what you opened, are typing or are online. Each switch works per account, and a chat can override them from its menu.\\n\\nСкрой от собеседника, что прочитал, печатаешь или в сети. Переключатели действуют на аккаунт, а чат может переопределить их в своём меню.";
"GhostSettings.ReadHeader" = "Read Receipts · Прочтения";
"GhostSettings.Read" = "Don't Send Read Receipts";
"GhostSettings.ReadFooter" = "Chats still clear their unread mark here, but the other side never sees the messages read.\\n\\nНепрочитанные всё равно сбрасываются у тебя, но собеседник не увидит, что сообщения прочитаны.";
"GhostSettings.ReadOnReplyHeader" = "When Replying · При ответе";
"GhostSettings.ReadOnReply" = "Send the Receipt When I Reply";
"GhostSettings.ReadOnReplyFooter" = "With read receipts off, sending a reply to a chat still marks its messages read for the other side, and only then.\\n\\nКогда прочтения скрыты, ответ в чат всё равно отмечает его сообщения прочитанными у собеседника — и только в этот момент.";
"GhostSettings.TypingHeader" = "Typing · Печатает";
"GhostSettings.Typing" = "Don't Send Typing";
"GhostSettings.TypingFooter" = "The other side never sees \\"typing...\\" from this account.\\n\\nСобеседник никогда не увидит «печатает…» от этого аккаунта.";
"GhostSettings.OnlineHeader" = "Online Status · Онлайн";
"GhostSettings.Online" = "Always Appear Offline";
"GhostSettings.OnlineFooter" = "The account never reports itself online, even with the app open. Last seen stays at its last value.\\n\\nАккаунт никогда не показывает, что в сети, даже с открытым приложением. «Был(а) в сети» остаётся прежним.";
"GhostSettings.StoriesHeader" = "Stories · Истории";
"GhostSettings.Stories" = "Watch Stories Invisibly";
"GhostSettings.StoriesFooter" = "Opening a story neither marks it seen nor adds a view.\\n\\nОткрытие истории не отмечает её просмотренной и не добавляет просмотр.";
"GhostSettings.ChatIntro" = "Ghost mode for this chat alone. A switch here overrides the global one for this chat and for nothing else.\\n\\nРежим призрака только для этого чата. Переключатель здесь переопределяет общий, но только для этого чата.";
"GhostSettings.FollowGlobal" = "Follow Global Settings";
"GhostSettings.FollowGlobalFooter" = "Drops this chat's overrides: every switch follows the global value again.\\n\\nСбрасывает переопределения чата: все переключатели снова следуют общим значениям.";
"""
text = strings_file.read_text(encoding="utf-8")
if not text.endswith("\n"):
    text += "\n"
strings_file.write_text(text + extra, encoding="utf-8")

# 10. New SettingsUI file still reads preferences through the postbox handle; whitelist it for the
# Postbox -> TelegramEngine lint (build-system/Make/PostboxImportCheck.py).
patch(postbox_allowlist, [
    ("submodules/SettingsUI/Sources/DeleteAccountDataController.swift\n",
     "submodules/SettingsUI/Sources/DeleteAccountDataController.swift\nsubmodules/SettingsUI/Sources/GhostSettingsController.swift\n"),
])

# 11. The SettingsUI target must see Postbox for `PeerId` (the controller abbreviates `peerId: PeerId?`).
# Both the import and the `.postbox` handle are deliberate exceptions to the Postbox -> TelegramEngine lint.
patch(postbox_importers, [
    ("submodules/PremiumUI/Sources/PremiumIntroScreen.swift\nsubmodules/ShareItems/Sources/ShareItems.swift\n",
     "submodules/PremiumUI/Sources/PremiumIntroScreen.swift\nsubmodules/SettingsUI/Sources/GhostSettingsController.swift\nsubmodules/ShareItems/Sources/ShareItems.swift\n"),
])

patch(settings_build, [
    ("""        "//submodules/Display:Display",
        "//submodules/TelegramCore:TelegramCore",""",
     """        "//submodules/Display:Display",
        "//submodules/TelegramCore:TelegramCore",
        "//submodules/Postbox:Postbox","""),
])

# 12. Postbox restricts its dependents to a package group; SettingsUI joins it (sorted).
patch(src / "submodules/Postbox/BUILD", [
    ("""        "//submodules/PremiumUI",
        "//submodules/ShareItems",""",
     """        "//submodules/PremiumUI",
        "//submodules/SettingsUI",
        "//submodules/ShareItems","""),
])
PY

echo "ghost mode applied"
