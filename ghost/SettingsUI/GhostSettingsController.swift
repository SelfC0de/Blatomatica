import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext

private final class GhostSettingsControllerArguments {
    let update: (GhostSettings) -> Void

    init(update: @escaping (GhostSettings) -> Void) {
        self.update = update
    }
}

private enum GhostSettingsSection: Int32 {
    case header
    case read
    case typing
    case presence
    case stories
}

private enum GhostSettingsControllerEntry: ItemListNodeEntry {
    case header(String)
    case intro(String)

    case readTitle(String)
    case readValue(PresentationTheme, String, Bool)
    case readFooter(String)

    case readOnReplyTitle(String)
    case readOnReplyValue(PresentationTheme, String, Bool)
    case readOnReplyFooter(String)

    case typingTitle(String)
    case typingValue(PresentationTheme, String, Bool)
    case typingFooter(String)

    case onlineTitle(String)
    case onlineValue(PresentationTheme, String, Bool)
    case onlineFooter(String)

    case storiesTitle(String)
    case storiesValue(PresentationTheme, String, Bool)
    case storiesFooter(String)

    var section: ItemListSectionId {
        switch self {
        case .header, .intro:
            return GhostSettingsSection.header.rawValue
        case .readTitle, .readValue, .readFooter, .readOnReplyTitle, .readOnReplyValue, .readOnReplyFooter:
            return GhostSettingsSection.read.rawValue
        case .typingTitle, .typingValue, .typingFooter:
            return GhostSettingsSection.typing.rawValue
        case .onlineTitle, .onlineValue, .onlineFooter:
            return GhostSettingsSection.presence.rawValue
        case .storiesTitle, .storiesValue, .storiesFooter:
            return GhostSettingsSection.stories.rawValue
        }
    }

    var stableId: Int32 {
        switch self {
        case .header:
            return 0
        case .intro:
            return 1
        case .readTitle:
            return 2
        case .readValue:
            return 3
        case .readFooter:
            return 4
        case .readOnReplyTitle:
            return 5
        case .readOnReplyValue:
            return 6
        case .readOnReplyFooter:
            return 7
        case .typingTitle:
            return 8
        case .typingValue:
            return 9
        case .typingFooter:
            return 10
        case .onlineTitle:
            return 11
        case .onlineValue:
            return 12
        case .onlineFooter:
            return 13
        case .storiesTitle:
            return 14
        case .storiesValue:
            return 15
        case .storiesFooter:
            return 16
        }
    }

    static func <(lhs: GhostSettingsControllerEntry, rhs: GhostSettingsControllerEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! GhostSettingsControllerArguments
        switch self {
        case let .header(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .intro(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .readTitle(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .readValue(theme, text, value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: text, value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.update(ghostWith(theme: theme) { $0.read = value })
            })
        case let .readFooter(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .readOnReplyTitle(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .readOnReplyValue(theme, text, value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: text, value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.update(ghostWith(theme: theme) { $0.readOnReply = value })
            })
        case let .readOnReplyFooter(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .typingTitle(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .typingValue(theme, text, value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: text, value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.update(ghostWith(theme: theme) { $0.typing = value })
            })
        case let .typingFooter(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .onlineTitle(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .onlineValue(theme, text, value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: text, value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.update(ghostWith(theme: theme) { $0.online = value })
            })
        case let .onlineFooter(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .storiesTitle(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .storiesValue(theme, text, value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: text, value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.update(ghostWith(theme: theme) { $0.stories = value })
            })
        case let .storiesFooter(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

/// The settings last shown, so a switch toggles the value the user saw, and the sink that writes them.
private final class GhostSettingsState {
    static let shared = GhostSettingsState()

    var settings = GhostSettings.defaultSettings
    var update: ((GhostSettings) -> Void)?
}

private func ghostWith(theme: PresentationTheme, _ f: (inout GhostSettings.Global) -> Void) -> GhostSettings {
    var settings = GhostSettingsState.shared.settings
    f(&settings.global)
    return settings
}

private func ghostSettingsControllerEntries(presentationData: PresentationData, settings: GhostSettings) -> [GhostSettingsControllerEntry] {
    GhostSettingsState.shared.settings = settings
    let strings = presentationData.strings
    return [
        .header(strings.GhostSettings_Title),
        .intro(strings.GhostSettings_Intro),

        .readTitle(strings.GhostSettings_ReadHeader),
        .readValue(presentationData.theme, strings.GhostSettings_Read, settings.global.read),
        .readFooter(strings.GhostSettings_ReadFooter),

        .readOnReplyTitle(strings.GhostSettings_ReadOnReplyHeader),
        .readOnReplyValue(presentationData.theme, strings.GhostSettings_ReadOnReply, settings.global.readOnReply),
        .readOnReplyFooter(strings.GhostSettings_ReadOnReplyFooter),

        .typingTitle(strings.GhostSettings_TypingHeader),
        .typingValue(presentationData.theme, strings.GhostSettings_Typing, settings.global.typing),
        .typingFooter(strings.GhostSettings_TypingFooter),

        .onlineTitle(strings.GhostSettings_OnlineHeader),
        .onlineValue(presentationData.theme, strings.GhostSettings_Online, settings.global.online),
        .onlineFooter(strings.GhostSettings_OnlineFooter),

        .storiesTitle(strings.GhostSettings_StoriesHeader),
        .storiesValue(presentationData.theme, strings.GhostSettings_Stories, settings.global.stories),
        .storiesFooter(strings.GhostSettings_StoriesFooter)
    ]
}

public func ghostSettingsController(context: AccountContext) -> ViewController {
    let arguments = GhostSettingsControllerArguments(update: { settings in
        GhostSettingsState.shared.update?(settings)
    })

    let controller = ItemListController(context: context, state: combineLatest(queue: .mainQueue(),
        context.sharedContext.presentationData,
        ghostSettings(postbox: context.account.postbox)
    )
    |> deliverOnMainQueue
    |> map { presentationData, settings -> (ItemListControllerState, (ItemListNodeState, Any)) in
        var presentationData = presentationData
        presentationData = presentationData.withUpdated(theme: presentationData.theme.withModalBlocksBackground())

        let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(presentationData.strings.GhostSettings_Title), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: ghostSettingsControllerEntries(presentationData: presentationData, settings: settings), style: .blocks, animateChanges: true)

        return (controllerState, (listState, arguments))
    })
    controller.navigationPresentation = .modal

    GhostSettingsState.shared.update = { [weak context] settings in
        guard let context else {
            return
        }
        let _ = updateGhostSettingsInteractively(postbox: context.account.postbox, { _ in settings }).start()
    }

    return controller
}
