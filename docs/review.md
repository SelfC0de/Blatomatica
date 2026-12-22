# Диагностика и оптимизации (iOS-обвязка)

Полный прогон всех патчей (`apply-branding` → `verify-branding` → `apply-theme` → `apply-ghost` →
`apply-extensions` → `apply-vpn` → `apply-sideload` → `apply-diag`) на чистом upstream
`4334a025cfdfcbf10ed5d98d5f07914797e7c19f` проходит без ошибок; весь overlay-Swift проверен
синтаксическим парсером (tree-sitter-swift) — 0 ошибок.

## Что исправлено

| Файл | Проблема | Исправление |
|------|----------|-------------|
| `scripts/apply-diag.sh` | В Python-строках с `\(...)` (Swift-интерполяция) на Python 3.12+ — `SyntaxWarning: invalid escape sequence` на каждый запуск | Экранирование `\\(` в пяти строках; вывод в Swift-файл не изменился |
| `extensions/SettingsUI/ExtensionStore.swift` | `manifest(in:)` искал ключ `name:` подстрокой и мог поймать `filename:`/`username:` в `defineScript({...})` → неверное имя скрипта | Поиск ключа регуляркой с границей идентификатора (`(?<![A-Za-z0-9_$])`) |
| `extensions/SettingsUI/ExtensionManager.swift` | Одноразовый таймер первого `checkUpdates(first: 60)` не сохранялся: его нельзя было отменить в `stop()`, и он не срабатывал в режимах трекинга runloop (скролл) | Таймер хранится в `firstUpdateTimer`, добавляется в `.common`, снимается в `stop()` |
| `extensions/SettingsUI/ExtensionManager.swift` | Каждая строка лога (`appendLog`) и каждый скан синхронно дёргают `NotificationCenter` → открытые экраны перезагружаются на каждый чих скрипта | `notify()` коалесцируется: не более одного поста на тик runloop, вызовы не с main-потока переносятся на main |

## Что оптимизировано

| Файл | Было | Стало |
|------|------|-------|
| `ExtensionManager` watcher | Каждые 1.5 с на главном потоке `scripts()` открывал и читал первые 8 КБ **каждого** скрипта (и каждого `index.js` папки) | `ExtensionStore.peek` кэширует разобранную шапку по ключу `путь + размер + mtime`; при неизменённых файлах чтения с диска нет |
| `ExtensionStore.peek` | `FileHandle` + `readData(8192)` + разбор манифеста на каждый вызов `scripts()`/`script(id:)` | Кэш (до 256 записей), сброс при переполнении |

Остальные места просмотрены и оставлены как есть: сеть/диск в рантайме скриптов идут через
`DispatchQueue.main.async`, подписки на `NotificationCenter` снимаются в `deinit`,
`URLSession`-задачи ограничены по размеру (1 МБ для скриптов, 4 МБ для подписок).

## Новое: VPN по подписке (VLESS)

Экран **Settings → Data and Storage → Proxy → «VPN по подписке (VPS)»** (файлы `vpn/SettingsUI/*.swift`,
патчи — `scripts/apply-vpn.sh`).

- Вход: `https://…` (подписка), `happ://`, `v2raytun://`, `signbox://` (deep-link, в т.ч. с base64-полезной
  нагрузкой и `?url=`), отдельный `vless://…`. Deep-link также принимаются системно: схемы
  зарегистрированы в `CFBundleURLTypes` и перехватываются в `AppDelegate.handleOpenURL`.
- Содержимое подписки: base64-список ссылок, plain-список, sing-box JSON (`outbounds[].type == "vless"`),
  Xray JSON (`outbounds[].protocol == "vless"`). Заголовки `Subscription-Userinfo`, `Profile-Title`.
- Туннель: встроенный VLESS-клиент (Network.framework, без NetworkExtension и платного Apple ID):
  VLESS v0 / TCP-команда поверх TCP / WebSocket / HTTPUpgrade, TLS (SNI, ALPN, `allowInsecure`) или без TLS.
  Локальный SOCKS5 на `127.0.0.1:10808…10820` получает трафик от `ProxySettings` Telegram (SOCKS5) и
  проксирует его через VLESS. Перед переключением проверяется реальное подключение к серверу.
- При выключении VPN исходные настройки прокси аккаунта восстанавливаются.
- Пинг: «Пинг» в шапке / «Проверить пинг у всех» — реальная проверка установлением VLESS-соединения.
- Хранилище: `Documents/Blatomatica/vpn.json` (видно в Файлах), предыдущий прокси — в `UserDefaults`.

Ограничения текущей версии клиента: REALITY, `flow=xtls-rprx-vision`, gRPC/XHTTP/KCP/QUIC и
`tcp+headerType=http` не поддерживаются — такие серверы помечаются «не поддерживается: …» и не подключаются
(парсер их распознаёт и сохраняет).

## Иконки

- Все 96 шаблонных иконок меню `Item List/Icons` заменены на линейные Lucide (ISC): файлы в
  `assets/lucide/itemlist/<Imageset>/<имя из Contents.json>`, `apply-theme.sh` копирует их циклом.
- Внешние иконки вкладок/экранов — в `assets/lucide/*.pdf` (как и раньше). Удалён мусор
  (`*.pdf.png`) и устаревшие дубликаты.
- Примеры соответствий: `Proxy → shield-check`, `Earnings → banknote`, `Business → briefcase`,
  `Data → database`, `Language → globe`, `PowerSaving → battery-charging`, `Stories → circle-plus`,
  `Reactions → heart`, `Premium → crown`, `Gram → gem`, `Stats → chart-column`, `Warning → triangle-alert`.
- Генератор PDF из SVG Lucide лежит вне репозитория: `BlatomaticaBuild/temp/genicons2.py`
  (lucide-static 0.468.0).
