import Foundation
import UIKit
import TelegramCore
import TelegramUIPreferences

// The Blatomatica palette, ported from the desktop fork's `themes/blatomatica-palette.txt`.
//
// The desktop palette keys are mapped onto the fields of the iOS theme that carry the same meaning:
// window/dialog background -> page and chat list backgrounds, `windowBgActive` -> the accent, the
// `history*` pairs -> the message bubbles and their texts, `menu*`/`box*` -> sheets and popups.
// The result is a fixed dark theme: the user's chosen accent still lands on top of it, but the page,
// the cards and the bubbles keep the fork's own colours instead of Telegram's defaults.

private func blatomaticaColor(_ rgb: UInt32, alpha: CGFloat = 1.0) -> UIColor {
    return UIColor(rgb: rgb).withAlphaComponent(alpha)
}

private let blatomaticaBackground = blatomaticaColor(0x0d0e12)
private let blatomaticaChrome = blatomaticaColor(0x0b0b0d)
private let blatomaticaSheet = blatomaticaColor(0x141417)
private let blatomaticaCard = blatomaticaColor(0x17171a)
private let blatomaticaCardActive = blatomaticaColor(0x1f1f23)
private let blatomaticaDivider = blatomaticaColor(0xffffff, alpha: 0.08)
private let blatomaticaDividerSoft = blatomaticaColor(0xffffff, alpha: 0.05)
private let blatomaticaText = blatomaticaColor(0xd9d9de)
private let blatomaticaTextBright = blatomaticaColor(0xf2f2f4)
private let blatomaticaTextDim = blatomaticaColor(0x969696)
private let blatomaticaTextFaint = blatomaticaColor(0x969696, alpha: 0.75)
private let blatomaticaAccent = blatomaticaColor(0x4e7dff)
private let blatomaticaAccentBright = blatomaticaColor(0x6b92ff)
private let blatomaticaAccentDim = blatomaticaColor(0x4471ef)
private let blatomaticaDanger = blatomaticaColor(0xfca5a5)
private let blatomaticaGood = blatomaticaColor(0x6ee7b7)
private let blatomaticaBadge = blatomaticaColor(0x4e7dff)
private let blatomaticaIncoming = blatomaticaColor(0x1a1a1e)
private let blatomaticaIncomingSelected = blatomaticaColor(0x26262a)
private let blatomaticaOutgoing = blatomaticaColor(0x3761e6)
private let blatomaticaOutgoingSelected = blatomaticaColor(0x4a72f0)
private let blatomaticaOutgoingText = blatomaticaColor(0xffffff)
private let blatomaticaOutgoingDim = blatomaticaColor(0xc9d4ff)

private func blatomaticaBubble(fill: UIColor, highlighted: UIColor) -> PresentationThemeBubbleColor {
    let components = PresentationThemeBubbleColorComponents(
        fill: [fill],
        highlightedFill: highlighted,
        stroke: .clear,
        shadow: nil,
        reactionInactiveBackground: blatomaticaCardActive,
        reactionInactiveForeground: blatomaticaText,
        reactionActiveBackground: blatomaticaAccent,
        reactionActiveForeground: .white,
        reactionStarsInactiveBackground: blatomaticaCardActive,
        reactionStarsInactiveForeground: blatomaticaText,
        reactionStarsActiveBackground: blatomaticaAccent,
        reactionStarsActiveForeground: .white,
        reactionInactiveMediaPlaceholder: blatomaticaCard,
        reactionActiveMediaPlaceholder: blatomaticaAccent
    )
    return PresentationThemeBubbleColor(withWallpaper: components, withoutWallpaper: components)
}

private func blatomaticaIncomingMessage(_ theme: PresentationThemePartedColors) -> PresentationThemePartedColors {
    return theme.withUpdated(
        bubble: blatomaticaBubble(fill: blatomaticaIncoming, highlighted: blatomaticaIncomingSelected),
        primaryTextColor: blatomaticaText,
        secondaryTextColor: blatomaticaTextDim,
        linkTextColor: blatomaticaAccentBright,
        linkHighlightColor: blatomaticaAccent,
        scamColor: blatomaticaDanger,
        accentTextColor: blatomaticaAccentBright,
        accentControlColor: blatomaticaAccent,
        accentControlDisabledColor: blatomaticaTextFaint,
        mediaActiveControlColor: .white,
        mediaInactiveControlColor: blatomaticaTextFaint,
        pendingActivityColor: blatomaticaAccentBright,
        fileTitleColor: blatomaticaText,
        fileDescriptionColor: blatomaticaTextDim,
        fileDurationColor: blatomaticaTextDim,
        mediaPlaceholderColor: blatomaticaCardActive,
        textSelectionColor: blatomaticaColor(0x4e7dff, alpha: 0.2),
        textSelectionKnobColor: blatomaticaAccent
    )
}

private func blatomaticaOutgoingMessage(_ theme: PresentationThemePartedColors) -> PresentationThemePartedColors {
    return theme.withUpdated(
        bubble: blatomaticaBubble(fill: blatomaticaOutgoing, highlighted: blatomaticaOutgoingSelected),
        primaryTextColor: blatomaticaOutgoingText,
        secondaryTextColor: blatomaticaOutgoingDim,
        linkTextColor: blatomaticaColor(0x9eb8ff),
        linkHighlightColor: .white,
        accentTextColor: .white,
        accentControlColor: .white,
        accentControlDisabledColor: blatomaticaColor(0xffffff, alpha: 0.5),
        pendingActivityColor: .white,
        fileTitleColor: .white,
        fileDescriptionColor: blatomaticaOutgoingDim,
        mediaPlaceholderColor: blatomaticaColor(0x4a72f0),
        textSelectionColor: blatomaticaColor(0xffffff, alpha: 0.24),
        textSelectionKnobColor: .white
    )
}

private func blatomaticaInputField(_ field: PresentationInputFieldTheme) -> PresentationInputFieldTheme {
    return field.withUpdated(
        backgroundColor: blatomaticaCardActive,
        strokeColor: blatomaticaDivider,
        placeholderColor: blatomaticaTextDim,
        primaryColor: blatomaticaText,
        controlColor: blatomaticaTextDim
    )
}

/// Recolours a theme to the Blatomatica palette. Applied to every theme the app builds, so the look
/// holds for builtin, cloud and chat themes; only the accent colours chosen on top survive.
public func applyBlatomaticaPalette(_ theme: PresentationTheme) -> PresentationTheme {
    let intro = theme.intro.withUpdated(
        statusBarStyle: .white,
        primaryTextColor: blatomaticaTextBright,
        accentTextColor: blatomaticaAccentBright,
        disabledTextColor: blatomaticaTextDim,
        startButtonColor: blatomaticaAccent,
        dotColor: blatomaticaAccentBright
    )

    let passcode = theme.passcode.withUpdated(
        backgroundColors: PresentationThemeGradientColors(topColor: blatomaticaChrome, bottomColor: blatomaticaBackground),
        buttonColor: blatomaticaAccent
    )

    let rootController = theme.rootController.withUpdated(
        statusBarStyle: .white,
        tabBar: theme.rootController.tabBar.withUpdated(
            backgroundColor: blatomaticaChrome,
            separatorColor: blatomaticaDivider,
            iconColor: blatomaticaTextDim,
            selectedIconColor: blatomaticaAccentBright,
            textColor: blatomaticaTextDim,
            selectedTextColor: blatomaticaAccentBright,
            badgeBackgroundColor: blatomaticaBadge,
            badgeTextColor: .white
        ),
        navigationBar: theme.rootController.navigationBar.withUpdated(
            buttonColor: blatomaticaAccentBright,
            disabledButtonColor: blatomaticaTextFaint,
            primaryTextColor: blatomaticaTextBright,
            secondaryTextColor: blatomaticaTextDim,
            controlColor: blatomaticaText,
            accentTextColor: blatomaticaAccentBright,
            blurredBackgroundColor: blatomaticaChrome,
            opaqueBackgroundColor: blatomaticaChrome,
            separatorColor: blatomaticaDivider
        ),
        navigationSearchBar: theme.rootController.navigationSearchBar.withUpdated(
            backgroundColor: blatomaticaChrome,
            accentColor: blatomaticaAccent,
            inputFillColor: blatomaticaCardActive,
            inputTextColor: blatomaticaText,
            inputPlaceholderTextColor: blatomaticaTextDim,
            inputIconColor: blatomaticaTextDim,
            inputClearButtonColor: blatomaticaTextDim,
            separatorColor: blatomaticaDivider
        ),
        keyboardColor: .dark
    )

    let itemSwitch = theme.list.itemSwitchColors.withUpdated(
        frameColor: blatomaticaCardActive,
        handleColor: blatomaticaTextBright,
        positiveColor: blatomaticaAccent,
        negativeColor: blatomaticaDanger
    )

    let itemCheck = theme.list.itemCheckColors.withUpdated(
        fillColor: blatomaticaAccent,
        strokeColor: blatomaticaAccent,
        foregroundColor: .white
    )

    let itemDisclosure = theme.list.itemDisclosureActions.withUpdated(
        neutral1: theme.list.itemDisclosureActions.neutral1.withUpdated(fillColor: blatomaticaCardActive, foregroundColor: blatomaticaText),
        neutral2: theme.list.itemDisclosureActions.neutral2.withUpdated(fillColor: blatomaticaCardActive, foregroundColor: blatomaticaText),
        destructive: theme.list.itemDisclosureActions.destructive.withUpdated(fillColor: blatomaticaDanger, foregroundColor: blatomaticaColor(0x3a0d0d)),
        constructive: theme.list.itemDisclosureActions.constructive.withUpdated(fillColor: blatomaticaGood, foregroundColor: blatomaticaColor(0x06281c)),
        accent: theme.list.itemDisclosureActions.accent.withUpdated(fillColor: blatomaticaAccent, foregroundColor: .white),
        warning: theme.list.itemDisclosureActions.warning.withUpdated(fillColor: blatomaticaColor(0xfbbf24), foregroundColor: blatomaticaColor(0x2a1c00)),
        inactive: theme.list.itemDisclosureActions.inactive.withUpdated(fillColor: blatomaticaCardActive, foregroundColor: blatomaticaTextFaint)
    )

    let list = theme.list.withUpdated(
        blocksBackgroundColor: blatomaticaBackground,
        modalBlocksBackgroundColor: blatomaticaBackground,
        plainBackgroundColor: blatomaticaBackground,
        modalPlainBackgroundColor: blatomaticaBackground,
        itemPrimaryTextColor: blatomaticaText,
        itemSecondaryTextColor: blatomaticaTextDim,
        itemDisabledTextColor: blatomaticaTextFaint,
        itemAccentColor: blatomaticaAccentBright,
        itemHighlightedColor: blatomaticaAccentBright,
        itemDestructiveColor: blatomaticaDanger,
        itemPlaceholderTextColor: blatomaticaTextDim,
        itemBlocksBackgroundColor: blatomaticaCard,
        itemModalBlocksBackgroundColor: blatomaticaCard,
        itemHighlightedBackgroundColor: blatomaticaCardActive,
        itemBlocksSeparatorColor: blatomaticaDivider,
        itemPlainSeparatorColor: blatomaticaDivider,
        disclosureArrowColor: blatomaticaTextDim,
        sectionHeaderTextColor: blatomaticaTextDim,
        freeTextColor: blatomaticaText,
        freeTextErrorColor: blatomaticaDanger,
        freeTextSuccessColor: blatomaticaGood,
        freeMonoIconColor: blatomaticaTextDim,
        itemSwitchColors: itemSwitch,
        itemDisclosureActions: itemDisclosure,
        itemCheckColors: itemCheck,
        controlSecondaryColor: blatomaticaTextDim,
        freeInputField: blatomaticaInputField(theme.list.freeInputField),
        freePlainInputField: blatomaticaInputField(theme.list.freePlainInputField),
        mediaPlaceholderColor: blatomaticaCardActive,
        scrollIndicatorColor: blatomaticaColor(0xffffff, alpha: 0.16),
        pageIndicatorInactiveColor: blatomaticaColor(0xffffff, alpha: 0.2),
        inputClearButtonColor: blatomaticaTextDim,
        itemBarChart: theme.list.itemBarChart.withUpdated(color1: blatomaticaAccent, color2: blatomaticaAccentBright, color3: blatomaticaColor(0x3b5bd6)),
        itemInputField: blatomaticaInputField(theme.list.itemInputField)
    )

    let chatList = theme.chatList.withUpdated(
        backgroundColor: blatomaticaChrome,
        itemSeparatorColor: blatomaticaDivider,
        itemBackgroundColor: blatomaticaChrome,
        pinnedItemBackgroundColor: blatomaticaColor(0x111114),
        itemHighlightedBackgroundColor: blatomaticaCardActive,
        pinnedItemHighlightedBackgroundColor: blatomaticaCardActive,
        itemSelectedBackgroundColor: blatomaticaColor(0xffffff, alpha: 0.1),
        titleColor: blatomaticaTextBright,
        secretTitleColor: blatomaticaGood,
        dateTextColor: blatomaticaTextDim,
        authorNameColor: blatomaticaAccentBright,
        messageTextColor: blatomaticaTextDim,
        messageHighlightedTextColor: blatomaticaText,
        messageDraftTextColor: blatomaticaDanger,
        checkmarkColor: blatomaticaAccentBright,
        pendingIndicatorColor: blatomaticaAccentBright,
        failedFillColor: blatomaticaColor(0xe5484d),
        failedForegroundColor: .white,
        muteIconColor: blatomaticaTextFaint,
        unreadBadgeActiveBackgroundColor: blatomaticaBadge,
        unreadBadgeActiveTextColor: .white,
        unreadBadgeInactiveBackgroundColor: blatomaticaColor(0xffffff, alpha: 0.16),
        unreadBadgeInactiveTextColor: .white,
        reactionBadgeActiveBackgroundColor: blatomaticaCardActive,
        pinnedBadgeColor: blatomaticaAccentBright,
        pinnedSearchBarColor: blatomaticaCard,
        regularSearchBarColor: blatomaticaCardActive,
        sectionHeaderFillColor: blatomaticaChrome,
        sectionHeaderTextColor: blatomaticaTextDim,
        verifiedIconFillColor: blatomaticaAccent,
        verifiedIconForegroundColor: .white,
        secretIconColor: blatomaticaGood,
        onlineDotColor: blatomaticaGood
    )

    let chat = theme.chat.withUpdated(
        defaultWallpaper: .color(0x0d0e12),
        animateMessageColors: false,
        message: theme.chat.message.withUpdated(
            incoming: blatomaticaIncomingMessage(theme.chat.message.incoming),
            outgoing: blatomaticaOutgoingMessage(theme.chat.message.outgoing),
            freeform: blatomaticaBubble(fill: blatomaticaIncoming, highlighted: blatomaticaIncomingSelected),
            infoPrimaryTextColor: blatomaticaAccentBright,
            infoLinkTextColor: blatomaticaAccentBright,
            outgoingCheckColor: blatomaticaOutgoingDim,
            mediaDateAndStatusFillColor: blatomaticaColor(0x000000, alpha: 0.4),
            mediaDateAndStatusTextColor: .white,
            selectionControlColors: PresentationThemeFillStrokeForeground(fillColor: blatomaticaAccent, strokeColor: .white, foregroundColor: .white),
            deliveryFailedColors: PresentationThemeFillForeground(fillColor: blatomaticaColor(0xe5484d), foregroundColor: .white),
            mediaHighlightOverlayColor: blatomaticaColor(0x4e7dff, alpha: 0.2)
        ),
        serviceMessage: theme.chat.serviceMessage.withUpdated(
            unreadBarFillColor: blatomaticaSheet,
            unreadBarStrokeColor: blatomaticaDivider,
            unreadBarTextColor: blatomaticaText,
            dateTextColor: PresentationThemeVariableColor(color: blatomaticaTextDim)
        ),
        inputPanel: theme.chat.inputPanel.withUpdated(
            panelBackgroundColor: blatomaticaCard,
            panelBackgroundColorNoWallpaper: blatomaticaCard,
            panelSeparatorColor: blatomaticaDivider,
            panelControlAccentColor: blatomaticaAccent,
            panelControlColor: blatomaticaTextDim,
            panelControlDisabledColor: blatomaticaTextFaint,
            panelControlDestructiveColor: blatomaticaDanger,
            inputBackgroundColor: blatomaticaChrome,
            inputStrokeColor: blatomaticaDivider,
            inputPlaceholderColor: blatomaticaTextDim,
            inputTextColor: blatomaticaText,
            inputControlColor: blatomaticaTextDim,
            actionControlFillColor: blatomaticaAccent,
            actionControlForegroundColor: .white,
            primaryTextColor: blatomaticaText,
            secondaryTextColor: blatomaticaTextDim,
            mediaRecordingDotColor: blatomaticaDanger,
            mediaRecordingControl: theme.chat.inputPanel.mediaRecordingControl.withUpdated(buttonColor: blatomaticaAccent, micLevelColor: blatomaticaAccentBright, activeIconColor: .white)
        ),
        inputMediaPanel: theme.chat.inputMediaPanel.withUpdated(
            panelSeparatorColor: blatomaticaDivider,
            panelIconColor: blatomaticaTextDim,
            panelHighlightedIconBackgroundColor: blatomaticaCardActive,
            panelHighlightedIconColor: blatomaticaTextBright,
            stickersBackgroundColor: blatomaticaSheet,
            stickersSectionTextColor: blatomaticaTextDim,
            stickersSearchBackgroundColor: blatomaticaChrome,
            stickersSearchPlaceholderColor: blatomaticaTextDim,
            stickersSearchPrimaryColor: blatomaticaText,
            stickersSearchControlColor: blatomaticaTextDim,
            gifsBackgroundColor: blatomaticaSheet,
            backgroundColor: blatomaticaSheet
        ),
        inputButtonPanel: theme.chat.inputButtonPanel.withUpdated(
            panelSeparatorColor: blatomaticaDivider,
            panelBackgroundColor: blatomaticaSheet,
            buttonFillColor: blatomaticaCard,
            buttonHighlightColor: blatomaticaCardActive,
            buttonStrokeColor: blatomaticaDividerSoft,
            buttonHighlightedFillColor: blatomaticaCardActive,
            buttonHighlightedStrokeColor: blatomaticaDivider,
            buttonTextColor: blatomaticaAccentBright
        ),
        historyNavigation: theme.chat.historyNavigation.withUpdated(
            fillColor: blatomaticaSheet,
            strokeColor: blatomaticaDivider,
            foregroundColor: blatomaticaText,
            badgeBackgroundColor: blatomaticaAccent,
            badgeTextColor: .white
        )
    )

    let actionSheet = theme.actionSheet.withUpdated(
        dimColor: blatomaticaColor(0x000000, alpha: 0.5),
        opaqueItemBackgroundColor: blatomaticaSheet,
        itemBackgroundColor: blatomaticaColor(0x141417, alpha: 0.92),
        opaqueItemHighlightedBackgroundColor: blatomaticaCardActive,
        itemHighlightedBackgroundColor: blatomaticaCardActive,
        opaqueItemSeparatorColor: blatomaticaDivider,
        standardActionTextColor: blatomaticaAccentBright,
        destructiveActionTextColor: blatomaticaDanger,
        disabledActionTextColor: blatomaticaTextFaint,
        primaryTextColor: blatomaticaText,
        secondaryTextColor: blatomaticaTextDim,
        controlAccentColor: blatomaticaAccent,
        inputBackgroundColor: blatomaticaCard,
        inputHollowBackgroundColor: .clear,
        inputBorderColor: blatomaticaDivider,
        inputPlaceholderColor: blatomaticaTextDim,
        inputTextColor: blatomaticaText,
        inputClearButtonColor: blatomaticaTextDim,
        checkContentColor: .white
    )

    let contextMenu = theme.contextMenu.withUpdated(
        dimColor: blatomaticaColor(0x000000, alpha: 0.5),
        backgroundColor: blatomaticaSheet,
        itemSeparatorColor: blatomaticaDivider,
        sectionSeparatorColor: blatomaticaDivider,
        itemBackgroundColor: blatomaticaColor(0x141417, alpha: 0.92),
        itemHighlightedBackgroundColor: blatomaticaCardActive,
        primaryColor: blatomaticaText,
        secondaryColor: blatomaticaTextDim,
        destructiveColor: blatomaticaDanger
    )

    let inAppNotification = theme.inAppNotification.withUpdated(
        fillColor: blatomaticaSheet,
        primaryTextColor: blatomaticaText
    )

    let chart = theme.chart.withUpdated(
        labelsColor: blatomaticaTextDim,
        helperLinesColor: blatomaticaDividerSoft,
        strongLinesColor: blatomaticaDivider,
        barStrongLinesColor: blatomaticaTextFaint,
        detailsTextColor: blatomaticaText,
        detailsArrowColor: blatomaticaAccentBright,
        detailsViewColor: blatomaticaSheet,
        rangeViewFrameColor: blatomaticaAccent,
        rangeViewMarkerColor: blatomaticaAccentBright
    )

    let result = PresentationTheme(
        name: theme.name,
        index: theme.index,
        referenceTheme: theme.referenceTheme,
        overallDarkAppearance: true,
        intro: intro,
        passcode: passcode,
        rootController: rootController,
        list: list,
        chatList: chatList,
        chat: chat,
        actionSheet: actionSheet,
        contextMenu: contextMenu,
        inAppNotification: inAppNotification,
        chart: chart,
        preview: theme.preview
    )
    return result
}
