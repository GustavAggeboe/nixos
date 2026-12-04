// Tests for the Wispr Flow package (wispr-flow.nix). Built into the system
// through system.checks, so a rebuild fails if they fail.
//
// Usage: node wispr-flow-test.mjs <wispr-flow-linux-helper>
//
// Pulls the GNOME Shell extension the helper installs out of the helper
// binary and runs its window placement against a fake two-monitor GNOME
// Shell: the primary monitor at the origin, a second one to its right. The
// status pill and the context-menu overlay start out on the second monitor
// and must be moved to the primary (wispr-flow-pill-on-primary.mjs).
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const [helper] = process.argv.slice(2);
if (!helper) {
  console.error('usage: wispr-flow-test.mjs <helper>');
  process.exit(2);
}

// The extension source, as the helper writes it to extension.js: from its
// header comment to the closing brace of the exported class.
const bin = readFileSync(helper).toString('latin1');
const start = bin.indexOf('// Wispr Flow Window Bridge');
assert.notEqual(start, -1, 'extension source not found in the helper');
const classAt = bin.indexOf('export default class WindowBridgeExtension', start);
assert.notEqual(classAt, -1, 'extension class not found in the helper');
const end = bin.indexOf('\n}\n', classAt) + 3;
const source = Buffer.from(bin.slice(start, end), 'latin1').toString('utf8');

// Swap GNOME Shell's imports for fakes and expose what the tests need.
const fakes = `
const Gio = {}, GLib = {idle_add: () => 0, PRIORITY_DEFAULT_IDLE: 0}, Shell = {};
const Meta = {Window: {prototype: {}}, WindowType: {UTILITY: 3}};
class Extension {}
const Main = {layoutManager: {uiGroup: {get_name: () => 'uiGroup', get_children: () => []}}};
`;
const module = fakes +
  source
    .replace(/^import .*;$/gm, '')
    .replace('export default class', 'class') +
  '\nexport {WindowBridgeExtension, WISPR_WM_CLASS};\n';
const dir = mkdtempSync(join(tmpdir(), 'wispr-flow-test-'));
let mod;
try {
  writeFileSync(join(dir, 'extension.mjs'), module);
  mod = await import(pathToFileURL(join(dir, 'extension.mjs')));
} finally {
  rmSync(dir, { recursive: true, force: true });
}
const { WindowBridgeExtension, WISPR_WM_CLASS } = mod;

// Monitor 0 is primary (DP-1 on aggepc) with a 32px top bar; monitor 1 sits
// to its right, lower down (DP-2).
const monitors = [
  { geometry: { x: 0, y: 0, width: 2560, height: 1440 }, workArea: { x: 0, y: 32, width: 2560, height: 1408 } },
  { geometry: { x: 2560, y: 498, width: 1920, height: 1080 }, workArea: { x: 2560, y: 498, width: 1920, height: 1080 } },
];
globalThis.display = {
  get_primary_monitor: () => 0,
  get_monitor_geometry: (i) => ({ ...monitors[i].geometry }),
};

// A Wispr window Mutter has placed on monitor 1; records move_frame calls.
function fakeWindow(title, width, height) {
  const rect = { x: 2600, y: 600, width, height };
  const moves = [];
  const known = {
    get_wm_class: () => WISPR_WM_CLASS,
    get_title: () => title,
    get_frame_rect: () => ({ ...rect }),
    get_monitor: () => 1,
    get_work_area_current_monitor: () => ({ ...monitors[1].workArea }),
    get_work_area_for_monitor: (i) => ({ ...monitors[i].workArea }),
    move_frame: (_user, x, y) => moves.push({ x, y }),
    connect: () => 1,
  };
  // Everything else Mutter offers is a no-op here.
  const win = new Proxy(known, { get: (t, k) => (k in t ? t[k] : () => undefined) });
  return { win, moves };
}

function extension() {
  const ext = Object.create(WindowBridgeExtension.prototype);
  Object.assign(ext, {
    _auxSaved: new Map(),
    _winSignals: new Map(),
    _aboveWatched: new Set(),
    _statusWired: new Set(),
    _idleIds: new Set(),
    _statusWins: new Set(),
    _clickThroughSaved: new WeakMap(),
  });
  return ext;
}

const tests = {
  'status pill is pinned bottom-centre of the primary monitor'() {
    const { win, moves } = fakeWindow('Status', 200, 110);
    extension()._hideIfAuxiliary(win);
    // x: centred in 2560; y: work-area bottom 1440, minus the 2px dock gap,
    // minus the window's height.
    assert.deepEqual(moves.at(-1), { x: 1180, y: 1328 });
  },
  'context menu overlay is pinned to the primary work area'() {
    const { win, moves } = fakeWindow('Context Menu', 1920, 1080);
    extension()._hideIfAuxiliary(win);
    assert.deepEqual(moves.at(-1), { x: 0, y: 32 });
  },
};

let failed = 0;
for (const [name, test] of Object.entries(tests)) {
  try {
    test();
    console.log(`ok - ${name}`);
  } catch (e) {
    failed++;
    console.log(`FAIL - ${name}\n${e.message}`);
  }
}
process.exit(failed ? 1 : 0);
