// Makes Wispr Flow's status pill (and the context-menu overlay drawn around
// it) sit on the primary monitor instead of whichever monitor Mutter first
// put it on.
//
// On GNOME Wayland the app can't place its own windows; the helper's GNOME
// Shell extension (wispr-flow-window-bridge) pins them, bottom-centre of the
// window's *current* monitor. The helper writes that extension out of a
// string inside its own binary on every start, so editing the installed copy
// in ~/.local/share/gnome-shell/extensions doesn't stick. This edits the
// string inside the binary instead. Every replacement is padded to the length
// of what it replaces, so nothing else in the binary moves.
//
// Usage: node wispr-flow-pill-on-primary.mjs <wispr-flow-linux-helper>
// Exits non-zero, without writing, if the helper doesn't contain exactly the
// expected code (a new release changed it); see wispr-flow-test.mjs.
import { readFileSync, writeFileSync } from 'node:fs';

const [helper] = process.argv.slice(2);
if (!helper) {
  console.error('usage: wispr-flow-pill-on-primary.mjs <helper>');
  process.exit(2);
}

const replacements = [
  // Module-level comment above bottomDockHeight(); its room holds the two
  // functions the replacements below call.
  {
    from:
      '// Height of the (Ubuntu/dash-to-dock) dock along the bottom edge of monitor\n' +
      '// `monitor` as drawn by GNOME Shell, 0 if no dock is there (none at all, or\n' +
      '// on another side, as Ubuntu\'s default left dock is, or on another monitor).\n',
    to:
      'function wisprPrimary() { return global.display.get_primary_monitor(); }\n' +
      'function wisprPrimaryArea(w) { return w.get_work_area_for_monitor(wisprPrimary()); }\n' +
      '// Height of the bottom dock on `monitor`, 0 if none.\n',
    count: 1,
  },
  // Work area the status pill and the context menu are pinned into.
  {
    from: 'win.get_work_area_current_monitor()',
    to: 'wisprPrimaryArea(win)',
    count: 2,
  },
  // Monitor whose dock the status pill keeps clear of.
  {
    from: 'const monitor = win.get_monitor();',
    to: 'const monitor = wisprPrimary();',
    count: 1,
  },
];

// latin1 maps each byte to one char and back, so the rest of the binary
// round-trips unchanged.
let text = readFileSync(helper).toString('latin1');
for (const { from, to, count } of replacements) {
  const found = text.split(from).length - 1;
  if (found !== count) {
    console.error(
      `wispr-flow-pill-on-primary: expected ${count} of ${JSON.stringify(from)} in ${helper}, found ${found}`,
    );
    process.exit(1);
  }
  if (to.length > from.length) {
    console.error(`wispr-flow-pill-on-primary: replacement longer than ${JSON.stringify(from)}`);
    process.exit(1);
  }
  // Pad before a trailing newline, so a comment or statement just gets
  // trailing spaces.
  const nl = to.endsWith('\n') ? '\n' : '';
  const padded = to.slice(0, to.length - nl.length) + ' '.repeat(from.length - to.length) + nl;
  text = text.split(from).join(padded);
}
writeFileSync(helper, Buffer.from(text, 'latin1'));
