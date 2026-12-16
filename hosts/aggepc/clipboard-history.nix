{ lib, pkgs, ... }:

# Clipboard history: the Clipboard Indicator GNOME extension. Super+Shift+V
# (or the clipboard icon in the top bar) lists recent copies; pick one to put it
# back on the clipboard.
#
# The history survives reboots: it's saved in
# ~/.cache/clipboard-indicator@tudmotu.com/registry.txt (plain text, so turn on
# private mode in the menu before copying passwords). Unpinned entries are
# deleted 30 days after they were last copied; pinned ones are kept until
# unpinned. The extension can only clear everything on a timer, so
# clipboard-history/expiry.patch adds the per-entry expiry, and
# clipboard-history/test.mjs tests it against the patched extension on every
# build.
#
# enabled-extensions is user dconf, so enable it once after install (then log
# out and back in): gnome-extensions enable clipboard-indicator@tudmotu.com
let
  extension = pkgs.gnomeExtensions.clipboard-indicator.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./clipboard-history/expiry.patch ];
  });
  extensionDir = "${extension}/share/gnome-shell/extensions/${extension.extensionUuid}";

  schema = "org.gnome.shell.extensions.clipboard-indicator";
  settings = {
    history-size = lib.gvariant.mkInt32 200;
    # Past this size the extension throws away every unpinned entry on load
    # (in MB; the default 5 is reachable with a few large text copies)
    cache-size = lib.gvariant.mkInt32 50;
    toggle-menu = [ "<Super><Shift>v" ];
  };

  check =
    pkgs.runCommand "clipboard-history-check"
      {
        nativeBuildInputs = [
          pkgs.glib
          pkgs.jq
          pkgs.nodejs
        ];
      }
      ''
        dir=${extensionDir}

        # The extension must declare support for the GNOME Shell in use, or the
        # Shell refuses to load it
        shell=${lib.versions.major pkgs.gnome-shell.version}
        jq -e --arg v "$shell" '."shell-version" | index($v)' "$dir/metadata.json" >/dev/null || {
          echo "clipboard-indicator doesn't list GNOME Shell $shell in its metadata.json" >&2
          exit 1
        }

        # Every setting above must exist in the extension's schema with that type
        export GSETTINGS_BACKEND=memory
        ${lib.concatStrings (
          lib.mapAttrsToList (key: value: ''
            gsettings --schemadir "$dir/schemas" set ${schema} ${key} ${lib.escapeShellArg "${lib.gvariant.mkValue value}"}
          '') settings
        )}

        # The tests call the expiry check directly; make sure the extension
        # also starts it once the history has loaded
        grep -q 'this._setupExpiry();' "$dir/extension.js" || {
          echo "the patched extension.js never calls _setupExpiry()" >&2
          exit 1
        }

        HOME=$TMPDIR node ${./clipboard-history}/test.mjs "$dir"
        touch $out
      '';
in
{
  environment.systemPackages = [ extension ];

  programs.dconf.profiles.user.databases = [
    { settings."org/gnome/shell/extensions/clipboard-indicator" = settings; }
  ];

  system.checks = [ check ];
}
