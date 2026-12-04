# Blatomatica iOS

Сборка **Blatomatica** для iPhone/iPad из исходников [Telegram-iOS](https://github.com/TelegramMessenger/Telegram-iOS).

- Минимальная версия iOS: **15.0**
- Bundle ID: `com.selfc0de.blatomatica`
- Брендинг: отображаемое имя, имена бандлов и иконка (интерфейс остаётся телеграмовским)
- Подпись: **ad-hoc** (без сертификата Apple). IPA ставится через Sideloadly / AltStore / SideStore со своим Apple ID
- Сборка: GitHub Actions, раннер `xcode-27` (macOS 27, Xcode 27.1)

Репозиторий хранит только обвязку. Сами исходники Telegram-iOS не вендорятся, а клонируются
workflow'ом по закреплённому коммиту `4334a025cfdfcbf10ed5d98d5f07914797e7c19f`
(параметры `versions.json`: app 13.5, Xcode 27.1, Bazel 9.2.0). Перед сборкой
`scripts/apply-branding.sh` меняет имя на Blatomatica и ставит версию Blatomatica.

## Запуск сборки

1. Actions → **iOS Release** → Run workflow.
2. При необходимости задать `build_number` (по умолчанию `7004000 + номер запуска`).
3. Дождаться окончания (первая сборка может идти 1–3 часа, лимит job — 6 часов).
4. Скачать артефакт `Blatomatica-ipa-<run>`.

Релиз с IPA создаётся автоматически при пуше тега `ios-v*`:

```bash
git tag ios-v7.4.7
git push origin ios-v7.4.7
```

## Установка

IPA без подписи. Варианты:

- **Sideloadly** (Windows/macOS) — перетащить IPA, указать Apple ID, установить.
- **AltStore / SideStore** — положить IPA в источник или установить вручную.

Ограничения бесплатного Apple ID: приложение живёт 7 дней, затем нужна переподпись;
лимит одновременно подписанных приложений — 3. С платным аккаунтом разработчика срок — 1 год.

Расширения (Share, уведомления с медиа, виджеты) включены по умолчанию. Под них на лету
генерируются ad-hoc профили; при переподписи своим Apple ID Sideloadly заменяет их на свои.
На бесплатном Apple ID App Groups и push-расширения могут не работать — тогда запускай workflow
с `disable_extensions = true`.

## Что меняется в upstream

`scripts/apply-branding.sh`:

- `Telegram/BUILD`: все `<string>Telegram</string>` → `<string>Blatomatica</string>`
  (CFBundleDisplayName, CFBundleName, имена расширений), подмена набора иконок на
  `BlatomaticaIcons.xcassets`;
- `assets/BlatomaticaIcons.xcassets`: иконка Blatomatica во всех размерах iPhone/iPad (готовые PNG);
- `versions.json`: `app` → 7.4.7;
- `build-system/Make/Make.py`: у команды `build` добавляются флаги
  `--disableExtensions` и `--disableProvisioningProfiles` (в upstream они есть только у
  `generateProject`, а `--bazelArguments` не используется). `--disableProvisioningProfiles`
  подставляет ad-hoc identity `-`, профили приходят из `scripts/make-provisioning.py`;
- `Info.plist`, `InfoBazel.plist`: `${APP_NAME}` → `Blatomatica`;
- проверяет, что `minimum_os_version` остался `15.0`.

`scripts/apply-ghost.sh` — порт «режима призрака» из десктопной Blatomatica:

- `Settings/GhostSettings.swift` (TelegramCore): настройки в preferences аккаунта —
  глобальные переключатели и переопределения по чатам (`default` / `always` / `never`);
- «Не отправлять прочтение»: локальная отметка в чате снимается, но `messages.readHistory` /
  `channels.readHistory` не уходят (оба пути синхронизации — старый и lean-core);
- «Отправлять прочтение при ответе»: на исходящий ответ чат ставится в очередь, и только
  тогда прочтение уходит;
- «Не отправлять набор текста» (`messages.setTyping`), «всегда офлайн»
  (`account.updateStatus` без keepalive-таймера), «смотреть сторис невидимо»
  (ни `stories.readStories`, ни просмотра);
- экран «Режим призрака» в Settings → Advanced (`SettingsUI`) на английских строках
  `Localizable.strings`; русские подтянет langpack.

## Ограничения

- Это не Telegram Desktop: JS-скрипты из десктопной Blatomatica (`UserDump.js`, `Time.js` и т.д.)
  на iOS не работают — там другой движок и другая архитектура.
- API ID/HASH берутся из `config/ios-configuration.json` (те же, что в десктопной сборке).
- Сборка подписана ad-hoc; в App Store её не залить без сертификата и профилей Apple.

## Лицензия

Код Telegram-iOS — GPLv3 (см. `LICENSE` в upstream). Патчи и обвязка этого репозитория
распространяются на тех же условиях.
