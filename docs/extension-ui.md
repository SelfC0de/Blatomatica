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
```

## Готовые скрипты

В папке скриптов лежат `Utility`, `Calculator`, `No ADS`, `TabVar Switcher`, `Export Database` и `Battery`.
Это рабочие примеры: таймер и секундомер, калькулятор, чистка рекламы и историй, перекраска панели,
сбор контактов из чата и монитор батареи.

## Ошибки

| Что видно | Причина |
| --- | --- |
| `not-granted: ui` | не выдан грант `ui` |
| Панель не появилась | скрипт упал в `setup` — смотри журнал |
| Панель обрезана | задан `height`; убери или увеличь `maxHeight` |
| Тап не проходит | элемент без `onTap` неинтерактивен, это нормально |

## Полный пример

Смотри `Demo Panel.js` в папке скриптов: там вкладки, слайдер, тогл, чекбокс, поле, чипы, прогресс и кнопка.
