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

## VPN по подписке

Settings → Data and Storage → Proxy → **VPN по подписке (VPS)** (`scripts/apply-vpn.sh`,
исходники в `vpn/SettingsUI/`):

- принимает ссылку подписки `https://…`, deep-link клиентов `happ://`, `v2raytun://`, `signbox://`
  (в том числе с base64- и percent-encoded нагрузкой) и отдельную ссылку `vless://…`;
- разбирает base64/plain-списки ссылок, sing-box JSON и Xray JSON, читает
  `Subscription-Userinfo` (трафик/срок) и `Profile-Title`;
- встроенный VLESS-клиент (Network.framework, без NetworkExtension): VLESS поверх TCP / WebSocket /
  HTTPUpgrade с TLS или без; локальный SOCKS5 `127.0.0.1:10808…10820`, на который переключаются
  прокси-настройки аккаунта Telegram; при выключении прежний прокси возвращается;
- ping-проверка реальным VLESS-подключением ко всем серверам, авто-обновление активного туннеля при
  запуске приложения;
- не поддерживаются (помечаются в списке): REALITY, `flow=xtls-rprx-vision`, gRPC/XHTTP/KCP/QUIC;
- deep-link также открываются системно: схемы `happ`, `v2raytun`, `signbox` зарегистрированы в
  `CFBundleURLTypes` (`Telegram/BUILD`) и перехватываются в `AppDelegate.handleOpenURL`.

Диагностика и список исправлений/оптимизаций — `docs/review.md`.

## Оформление

- Палитра десктопного форка (	hemes/blatomatica-palette.txt) перенесена в тему iOS:
  тёмный фон, синий акцент, пузыри и меню из палитры; применяется ко всем темам.
- Экран настроек получает фирменный фиолетовый градиент в шапке, карточки — тонкую рамку.
- Иконки настроек и нижних вкладок заменены на линейные Lucide (ISC).
- При запуске 3,6 с показывается анимация: логотип и по буквам собирающееся имя Blatomatica.
- В нижней панели после шестерёнки — вкладки Ghost и Extensions.
- Экран Ghost Mode двуязычный: описания на английском и русском.
- Extensions: папка Blatomatica/Extensions в Documents (видна в Файлах), список скриптов,
  переключатели, редактор, журнал и установка из файла или по ссылке. Скрипты на JavaScript
  через JavaScriptCore с API tg (log, ghost, storage, fs, options, fetch) — те же правила
  загрузки/выгрузки, что и в desktop-приложении.
- Новый скрипт не требует пересборки приложения: файл кладётся в папку, пишется во встроенном
  редакторе или создаётся кнопкой «Новый скрипт». Общие JS-хелперы API лежат в
  Blatomatica/api/glue.js и подхватываются всеми скриптами; их сохранение перезапускает запущенные
  скрипты, так что новые возможности тоже не требуют новой сборки.
Проверено в сборке пока только компиляцией; скриншоты с устройства добавятся после установки.

## Проверенные сборки

Сборка с VPN по подписке, всеми Lucide-иконками меню и фиксами расширений:
workflow-ран `51312317362` (зелёный), коммит `addf524`, build 7004068, версия 7.4.7,
`Blatomatica.ipa` 85 191 597 байт,
SHA-256 `3171449350D52C3ABFE79A6658F7BACC1A483AD816F25142659F0062806DD391`.
Проверено по содержимому IPA: `CFBundleIdentifier` = `com.selfc0de.blatomatica`,
версия 7.4.7 (7004068), `MinimumOSVersion` = 15.0, все 6 расширений на месте,
в `CFBundleURLSchemes` появились `happ`, `v2raytun`, `signbox`,
символы `VPNTunnelManager` / `VLESSConnection` / `LocalSOCKS5Server` / `VPNSubscriptionController`
есть в `TelegramUIFramework`, `Assets.car` пересобран (12,4 МБ).

Первая сборка с Ghost Mode: [релиз `ios-v7.4.7`](https://github.com/SelfC0de/Blatomatica/releases/tag/ios-v7.4.7),
файл `Blatomatica.ipa`, сборка 7.4.7 / 7004017, 84 739 640 байт,
SHA-256 `2F3EEA89D50BD9FF88380345668C0B36177EFC4428ED63F91F61193B8EF96454`,
workflow-ран `47487457191` (зелёный).

Что проверено по содержимому этого IPA:

- `CFBundleIdentifier` = `com.selfc0de.blatomatica`, `CFBundleDisplayName` / `CFBundleName` = `Blatomatica`;
- версия 7.4.7 (build 7004017), `MinimumOSVersion` = `15.0` и у приложения, и у всех 6 расширений;
- расширения на месте и подписаны: BroadcastUpload, Intents, NotificationContent, NotificationService,
  Share, Widget — все с bundle id `com.selfc0de.blatomatica.<имя>`;
- иконка — белый фон с тёмным крылатым черепом (белые углы, ~21% тёмных пикселей на 120×120);
- подпись ad-hoc: `_CodeSignature/CodeResources` у приложения и каждого расширения, профиль
  `Blatomatica Ad Hoc Telegram` с нашим bundle id, архитектура arm64;
- ghost-код реально в бинарниках: символы `GhostSettings.defaultSettings` / `withMode` / `isEnabled` /
  `updateGhostSettingsInteractively` в `TelegramCoreFramework`, приватные типы `GhostSettingsController*`
  в `TelegramUIFramework`, 20 ключей `GhostSettings.*` в `en.lproj`.

Проверено на устройстве (iPhone 16 Pro Max, iOS 27.3, установка Sideloadly): приложение
запускается, Settings → Advanced → Ghost Mode открывается, тумблеры переключаются, пункт
Ghost Mode есть в меню чата, и на живом чате прочтение не отправляется, «печатает» не
показывается, онлайн скрывается.

Скриншоты экрана Ghost Mode ещё не сняты.

## Ограничения

- Это не Telegram Desktop: JS-скрипты из десктопной Blatomatica (`UserDump.js`, `Time.js` и т.д.)
  на iOS не работают — там другой движок и другая архитектура.
- API ID/HASH берутся из `config/ios-configuration.json` (те же, что в десктопной сборке).
- Сборка подписана ad-hoc; в App Store её не залить без сертификата и профилей Apple.

## Лицензия

Код Telegram-iOS — GPLv3 (см. `LICENSE` в upstream). Патчи и обвязка этого репозитория
распространяются на тех же условиях.
