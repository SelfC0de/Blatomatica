# tg.ui: панели и элементы

API для скриптов Blatomatica. Работает без пересборки приложения: сохранил `.js` — скрипт перезапустился.
Нужен грант `ui` (спрашивается один раз на странице скрипта).

Правила простые: **панель сама подстраивается под содержимое**, стоит в безопасной зоне, пропускает тапы
мимо себя и не сдвигает интерфейс Telegram. Экран узкий — панель ужмётся и начнёт прокручиваться.

## Быстрый старт

```js
export default defineScript({
  name: 'My panel',
  version: '1.0.0',
  grants: ['ui'],
  setup(tg) {
    const panel = tg.ui.panel({ title: 'Привет', zone: 'bottom' });
    const label = tg.ui.text('Мир');
    const button = tg.ui.button('Нажми', { onTap: () => tg.log('нажато') });
    tg.ui.add(panel, label, button);
    return () => tg.ui.clear();   // убрать всё со экрана
  },
});
```

## Панели

```js
tg.ui.panel({ title, zone, draggable, width, maxHeight, padding, spacing, background, cornerRadius, blur })
```

| Зона | Где стоит |
| --- | --- |
| `top` | сверху по центру, ниже чёлки |
| `top-left` / `top-right` | угол сверху |
| `bottom` | снизу по центру, над таб-баром (по умолчанию) |
| `left` / `right` | по центру боковой кромки |
| `center` | по центру экрана |
| `fill` | на весь экран |
| `free` | где скажешь через `x`/`y`, обычно с `draggable: true` |

Короткие формы: `tg.ui.top()`, `bottom()`, `center()`, `left()`, `right()`, `floating()`.
`x`/`y` сдвигают панель от выбранной зоны, у `free` — это сама позиция. `draggable: true` таскает панель за
заголовок. Крестик в заголовке скрывает панель и зовёт `onClose`.

## Контейнеры

`tg.ui.card`, `column`, `row`, `scroll`, `tabs([{ title, children: [handle, ...] }])`.
`children` можно передать и панели: `tg.ui.panel({ title, children: [a, b] })`.

```js
const tabs = tg.ui.tabs([
  { title: 'Основное', children: [tg.ui.toggle('Автоответ')] },
  { title: 'Ещё', children: [tg.ui.caption('пусто')] },
]);
```

Позже добавить: `tg.ui.add(parent, a, b)`.

## Текст

`tg.ui.text`, `label`, `title`, `caption`, `badge`, `chip`.
Длинный текст переносится сам, панель не вылезет за экран.

```js
tg.ui.text('Обычный текст', { color: 'secondary' });
tg.ui.title('Заголовок');
tg.ui.badge('new');
```

## Элементы управления

```js
tg.ui.button('Сохранить', { onTap: () => save() });
tg.ui.toggle('Звук', { value: true, onChange: v => tg.log(v) });
tg.ui.checkbox('Запомнить', { onChange: v => tg.log(v) });   // тап по всей строке
tg.ui.chip('Тег', { selected: false, onChange: v => tg.log(v) });
tg.ui.slider('Громкость', { min: 0, max: 100, value: 40, onChange: v => tg.log(v) });
tg.ui.field('', { placeholder: 'Имя', onSubmit: v => tg.log(v) });
tg.ui.segmented(['Светлая', 'Тёмная'], { onChange: i => tg.log(i) });
tg.ui.bind(toggleHandle, 'storage-key');   // значение само ляжет в хранилище и вернётся после перезапуска
```

## Картинки и раскладка

```js
tg.ui.image('sf:star');                 // системная иконка
tg.ui.image('logo.png');                // файл рядом со скриптом
tg.ui.divider();
tg.ui.spacer();
tg.ui.progress(0.4);
tg.ui.icon('sf:xmark', { onTap: close });
```

## Правка после создания

```js
tg.ui.set(handle, { text: 'новый текст', color: 'danger' });
tg.ui.on(handle, 'tap', fn);            // tap / change / input / submit / close
tg.ui.value(handle);                    // текущее значение
tg.ui.setValue(handle, true);
tg.ui.show(handle); tg.ui.hide(handle);
tg.ui.alpha(handle, 0.5);
tg.ui.animate(handle, { opacity: 1, y: -10, scale: 1 }, 200);
tg.ui.setFrame(handle, { x: 20, y: 200, width: 200, height: 80 });
tg.ui.frame(handle); tg.ui.measure(handle); tg.ui.describe(handle);
tg.ui.remove(handle); tg.ui.clear();
```

## Цвета и тема

Строки `#rrggbb`, `#rrggbbaa` или токены: `text`, `secondary`, `accent`, `background`, `card`, `elevated`,
`separator`, `danger`. Токены берут цвета текущей темы Telegram: светлая/тёмная подхватывается сама.
`tg.ui.palette()` возвращает тему в виде JSON, `tg.ui.screen()` — размер экрана и безопасные отступы.

## Живые элементы приложения

```js
const items = tg.ui.find({ class: 'StoryPeerListComponent', max: 20 });
const first = tg.ui.findOne({ text: 'Закрепить' });
const later = await tg.ui.waitFor({ id: 'chat.input' }, 5000);
tg.ui.hide(items[0]); tg.ui.show(items[0]); tg.ui.alpha(items[0], 0.3);
tg.ui.textOf(items[0], 'Привет'); tg.ui.background(items[0], '#333333');
tg.ui.tap(first); tg.ui.setFrame(items[0], { x: 0, y: 100 });
```

`find` ищет по классу UIKit, `accessibilityIdentifier` или тексту. `tg.ui.attach()` перевешивает слой,
если приложение перестроило окно.

Соседние элементы: `tg.ui.parent(handle)` — родитель найденной вьюхи, `tg.ui.texts()` — видимые тексты
экрана, `tg.ui.bgColor(handle)` — текущий фон вьюхи.

## Система

Нужен грант `system`.

```js
tg.system.sound('done');                 // done / alert / tick / start
tg.system.vibrate();
tg.system.clipboard.set('текст'); tg.system.clipboard.get();
tg.system.battery();                     // { level, state, low }
tg.system.memory();                      // { used, total } в байтах
tg.system.open('https://telegram.org');
tg.system.notify('Заголовок', 'Текст', 60);   // локальное уведомление через 60 с (0 — сразу)
tg.system.share('текст');                // системный лист «Поделиться»
tg.system.keepAwake(true);               // не гасить экран, пока скрипт включён
tg.system.brightness(); tg.system.setBrightness(0.8);
tg.system.shortcuts([{ id: 'note', title: 'Заметка', symbol: 'note.text' }]);
```

Быстрые действия из `shortcuts` приходят событием `shortcut` с полем `id` (см. «События»).

## События

Нужен грант `chat`.

```js
const sub = tg.events.on('message', m => {
  tg.log(m.peerTitle, m.text, m.outgoing ? 'исходящее' : 'входящее');
});
tg.events.on('chatOpen', c => tg.log('открыт', c.peerId));
tg.events.on('chatClose', () => tg.log('чат закрыт'));
tg.events.on('appActive', () => {});
tg.events.on('shortcut', s => tg.log('быстрое действие', s.id));
sub.dispose();                            // отписка, ещё есть tg.events.once(name, fn)
```

Событие `message` приходит на новое верхнее сообщение любого чата из списка: `peerId`, `peerTitle`, `messageId`,
`namespace`, `text`, `authorId`, `timestamp`, `outgoing`, `threadId`, `media`. Истории и правки не дублируются,
пока открыт экран. Подписка запускает опрос, без подписок он спит.

## Чаты и профили

```js
tg.chat.current();                        // { peerId, threadId } или null
tg.chat.open(peerId);
tg.chat.list(50);                         // [{ id, title, username, kind, unread, muted, pinned, topMessage, ... }]
tg.chat.search('счёт', 20);               // поиск в открытом чате
const sent = await tg.chat.send(peerId, 'Привет', { silent: true });   // { peerId, namespace, id } или null
tg.chat.send(peerId, 'Ответ', { replyTo: sent });
tg.chat.reply(peerId, sent, 'Ответ');     // вместо объекта можно передать просто id
tg.chat.edit(peerId, sent, 'Новый текст');
tg.chat.delete(peerId, [sent]);
tg.chat.forward(sourcePeerId, [sent], targetPeerId);
tg.chat.pin(peerId, sent); tg.chat.pin(peerId, sent, true);
tg.chat.react(peerId, sent, '👍'); tg.chat.react(peerId, sent, '');
tg.peers.get(peerId);                     // { id, title, username, phone, kind, isVerified, isPremium }
tg.peers.me(); tg.peers.folders();        // профили и папки
tg.chat.input(); tg.chat.setInput('черновик');
```

Действия с сообщением принимают объект из `send`/`reply` или голый `id`; для голого `id` берётся облачный namespace. Отправка, правка, удаление и пересылка возвращают Promise (ошибки сети не роняют скрипт).

## Тост, поиск по id и расписание

```js
tg.ui.toast('Готово', 1500);              // всплывает и уходит, тапы не перехватывает
tg.ui.query('chat.input');                // стабильный accessibilityIdentifier
tg.ui.watch({ text: 'Реклама' }, list => tg.log(list.length), 800);   // колбэк только при изменении
tg.schedule.after(5000, () => tg.ui.toast('пять секунд'));
tg.schedule.every(60000, () => tg.log('минута'), 'minute');   // key переживает перезапуск
tg.schedule.clear('minute');
```

## Готовые скрипты

В папке скриптов лежат `Utility`, `Calculator`, `No ADS`, `TabVar Switcher`, `Export Database`, `Battery`,
`Chat Tools`, `Auto Reply` и `Quick Note`. Это рабочие примеры: таймер и секундомер, калькулятор, чистка рекламы
и историй, перекраска панели, сбор контактов из чата, монитор батареи, панель для открытого чата, автоответ
и ежедневные заметки.

`Auto Reply` отвечает не чаще раза в минуту и только в личных чатах; `Quick Note` пишет в `notes/<дата>.txt`
в папке скрипта. Оба можно выключить тумблером на панели.

## Ошибки

| Что видно | Причина |
| --- | --- |
| `not-granted: ui` | не выдан грант `ui` |
| `not-granted: chat` | не выдан грант `chat` (события и чаты) |
| Панель не появилась | скрипт упал в `setup` — смотри журнал |
| Панель обрезана | задан `height`; убери или увеличь `maxHeight` |
| Тап не проходит | элемент без `onTap` неинтерактивен, это нормально |

## Полный пример

Смотри `Demo Panel.js` в папке скриптов: там вкладки, слайдер, тогл, чекбокс, поле, чипы, прогресс и кнопка.
