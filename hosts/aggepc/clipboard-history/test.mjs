// Tests the 30-day expiry patch (expiry.patch) against the real, patched
// Clipboard Indicator code, with GNOME Shell's modules stubbed out.
// Usage: node test.mjs <extension dir>
import assert from 'node:assert/strict';
import { register } from 'node:module';
import { test } from 'node:test';
import { pathToFileURL } from 'node:url';

const dir = process.argv[2];
const DAY = 24 * 60 * 60 * 1000;

// Stands in for any GNOME object: every property, call and construction
// yields itself. 'then' stays undefined so it isn't mistaken for a promise.
const anything = new Proxy(function () {}, {
    get: (target, key) => key === 'then' ? undefined
        : key === Symbol.toPrimitive ? () => 0 : anything,
    apply: () => anything,
    construct: () => anything,
});
const withFallback = object => new Proxy(object, {
    get: (target, key, receiver) =>
        key in target ? Reflect.get(target, key, receiver) : anything,
});

// An in-memory file system for the registry file
const files = new Map();
const fakeFile = path => ({
    query_info_async: (attributes, flags, priority, cancellable, callback) =>
        callback(fakeFile(path), null),
    query_info_finish: () => ({ get_size: () => files.get(path).length }),
    load_contents_async: (cancellable, callback) => callback(fakeFile(path), null),
    load_contents_finish: () => [true, files.get(path)],
    move: () => {},
});

// PanelMenu.Button: the indicator it creates falls back to stand-ins for
// whatever GNOME members the code touches (menus, actors, settings)
class Button {
    constructor () {
        return withFallback(Object.create(new.target.prototype));
    }

    destroy () {}
}

const gi = {
    GLib: withFallback({
        file_test: path => files.has(path),
        FileTest: { EXISTS: 1 },
        PRIORITY_DEFAULT: 0,
        get_user_cache_dir: () => '/cache',
    }),
    Gio: withFallback({ file_new_for_path: fakeFile }),
    GObject: withFallback({ registerClass: (meta, klass) => klass ?? meta }),
};
const shell = {
    Extension: class { getSettings () { return anything; } },
    gettext: text => text,
    Button,
    PACKAGE_VERSION: '51.0',
};
globalThis.global = anything;  // GNOME Shell's global
globalThis.__stubs = {
    gi: name => gi[name] ?? anything,
    shell: name => shell[name] ?? anything,
};

register('./test-hooks.mjs', import.meta.url);
const { Registry, ClipboardEntry } = await import(pathToFileURL(`${dir}/registry.js`));
const { default: ClipboardIndicatorExtension } =
    await import(pathToFileURL(`${dir}/extension.js`));

const textEntry = (text, { favorite = false, age = 0 } = {}) => {
    const entry = new ClipboardEntry('text/plain;charset=utf-8',
                                     new TextEncoder().encode(text), favorite);
    entry.setCopiedAt(Date.now() - age);
    return entry;
};

// An indicator as enable() creates it, with a history of the given entries
function makeIndicator (entries) {
    const extension = new ClipboardIndicatorExtension();
    extension.enable();
    const indicator = extension.clipboardIndicator;
    const writes = [];

    indicator._destroyed = false;
    indicator.registry = withFallback({ write: entries => writes.push(entries) });
    indicator.clipItemsRadioGroup = entries.map(entry => withFallback({
        entry,
        destroyed: false,
        destroy () { this.destroyed = true; },
    }));
    return { indicator, writes, texts: () =>
        indicator.clipItemsRadioGroup.map(item => item.entry.getStringValue()) };
}

test('drops unpinned entries copied more than 30 days ago, keeps the rest', () => {
    const { indicator, writes, texts } = makeIndicator([
        textEntry('old', { age: 31 * DAY }),
        textEntry('old but pinned', { favorite: true, age: 400 * DAY }),
        textEntry('recent', { age: 29 * DAY }),
    ]);
    const [oldItem] = indicator.clipItemsRadioGroup;

    indicator._removeExpiredEntries();

    assert.deepEqual(texts(), ['old but pinned', 'recent']);
    assert.ok(oldItem.destroyed, 'the expired menu item is destroyed');
    assert.deepEqual(writes.map(w => w.map(e => e.getStringValue())),
                     [['old but pinned', 'recent']], 'the saved history is rewritten once');
});

test('leaves the saved history alone when nothing expired', () => {
    const { indicator, writes, texts } = makeIndicator([textEntry('recent', { age: DAY })]);

    indicator._removeExpiredEntries();

    assert.deepEqual(texts(), ['recent']);
    assert.deepEqual(writes, []);
});

test('checks on start, then hourly, and stops checking when disabled', () => {
    const { indicator, texts } = makeIndicator([textEntry('old', { age: 31 * DAY })]);
    const realSetInterval = globalThis.setInterval;
    const realClearInterval = globalThis.clearInterval;
    const scheduled = [];
    const cleared = [];
    globalThis.setInterval = (callback, ms) => scheduled.push({ callback, ms }) && 'expiry-timer';
    globalThis.clearInterval = id => cleared.push(id);

    try {
        indicator._setupExpiry();
        assert.deepEqual(texts(), [], 'expired entries go as soon as the history loads');
        assert.equal(scheduled.length, 1);
        assert.equal(scheduled[0].ms, 60 * 60 * 1000);

        indicator.clipItemsRadioGroup.push(withFallback({
            entry: textEntry('expired later', { age: 31 * DAY }), destroy () {},
        }));
        scheduled[0].callback();
        assert.deepEqual(texts(), [], 'the hourly check removes newly expired entries');

        indicator.destroy();
        assert.ok(cleared.includes('expiry-timer'), 'disabling the extension stops the timer');
    } finally {
        globalThis.setInterval = realSetInterval;
        globalThis.clearInterval = realClearInterval;
    }
});

test('copying an entry again restarts its 30 days', async () => {
    const { indicator, writes } = makeIndicator([textEntry('again', { age: 29 * DAY })]);
    const bytes = new TextEncoder().encode('again');
    indicator.extension = withFallback({
        clipboard: withFallback({
            get_content: (type, mimetype, callback) => callback(null,
                mimetype === 'text/plain;charset=utf-8'
                    ? { get_size: () => bytes.length, get_data: () => bytes } : null),
        }),
    });

    await indicator._refreshIndicator();

    const [item] = indicator.clipItemsRadioGroup;
    assert.ok(Date.now() - item.entry.copiedAt() < 60 * 1000, 'timestamp is reset to now');
    assert.equal(writes.length, 1, 'the new timestamp is saved');
    assert.equal(indicator.clipItemsRadioGroup.length, 1, 'no duplicate entry is added');
});

test('the saved history keeps timestamps across a restart and drops expired entries on load', async () => {
    const settings = { get_int: key => key === 'history-size' ? 200 : 1 };
    const registry = new Registry({ settings, uuid: 'clipboard-indicator@tudmotu.com' });
    let saved;
    registry.writeToFile = content => { saved = content; };

    registry.write([
        textEntry('old', { age: 31 * DAY }),
        textEntry('old but pinned', { favorite: true, age: 400 * DAY }),
        textEntry('recent', { age: 29 * DAY }),
    ]);
    assert.ok(saved.every(item => Number.isFinite(item.copied)), 'every entry is saved with its time');

    // An entry saved before the patch, without a timestamp
    saved.push({ favorite: false, mimetype: 'text/plain;charset=utf-8', contents: 'from before' });
    files.set(registry.REGISTRY_PATH, new TextEncoder().encode(JSON.stringify(saved)));

    const loaded = await registry.read();

    assert.deepEqual(loaded.map(e => e.getStringValue()), ['old but pinned', 'recent', 'from before']);
    const recent = saved.find(item => item.contents === 'recent');
    assert.equal(loaded[1].copiedAt(), recent.copied, 'the saved time is restored');
    assert.ok(Date.now() - loaded[2].copiedAt() < 60 * 1000,
              'entries without a time count as copied now');
});
