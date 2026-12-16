# Snapshot WhatsApp's message and contact databases out of Waydroid.
#
# WhatsApp keeps msgstore.db (messages) and wa.db (contacts) in WAL mode,
# owned by its Android uid, under ~/.local/share/waydroid/data. This copies
# them into $WHATSAPP_SNAPSHOT_DIR as plain single-file databases that the
# gustav-whatsapp MCP opens read-only.
#
# It never opens the live files: sqlite run as root on them could leave
# root-owned -shm/-wal files behind that WhatsApp then can't open. Instead
# each database and its -wal are copied to a scratch dir, sqlite replays the
# WAL there, and the published copy is only replaced once the new one passes
# quick_check. A copy that raced a write is retried. Encryption keys
# (axolotl.db and friends) are never copied.
#
# Runs as root from whatsapp-snapshot.service (see waydroid.nix);
# whatsapp-snapshot-test.sh runs it unprivileged against fixtures.

src_dir=${WHATSAPP_SRC_DIR:?}
dst_dir=${WHATSAPP_SNAPSHOT_DIR:?}
owner=${WHATSAPP_SNAPSHOT_OWNER:?}

work_dirs=()
trap 'if ((${#work_dirs[@]})); then rm -rf "${work_dirs[@]}"; fi' EXIT

# Size and mtime of a database and its WAL. If these are the same before
# and after copying, the copy didn't race a write.
fingerprint() {
  local f
  for f in "$1" "$1-wal"; do
    if [[ -e $f ]]; then stat -c '%s %y' "$f"; else echo absent; fi
  done
}

# Copy $1 into the scratch dir $2 and leave a verified $2/out.db.
copy_verified() {
  local name=$1 work=$2 before=$3
  local src=$src_dir/$name result

  cp "$src" "$work/$name" || return 1
  if [[ -e $src-wal ]]; then
    cp "$src-wal" "$work/$name-wal" || return 1
  fi
  if [[ $(fingerprint "$src") != "$before" ]]; then
    echo "$name changed while copying" >&2
    return 1
  fi
  sqlite3 "$work/$name" ".backup '$work/out.db'" || return 1
  result=$(sqlite3 "$work/out.db" 'PRAGMA journal_mode=DELETE;' 'PRAGMA quick_check;') ||
    return 1
  if [[ $result != $'delete\nok' ]]; then
    echo "$name copy failed quick_check: $result" >&2
    return 1
  fi
}

snapshot() {
  local name=$1
  local src=$src_dir/$name dst=$dst_dir/$name
  local stamp=$dst_dir/.$name.fingerprint
  local before work attempt

  before=$(fingerprint "$src")
  if [[ -f $dst && -f $stamp && $(<"$stamp") == "$before" ]]; then
    return 0
  fi

  for attempt in 1 2 3; do
    work=$(mktemp -d "$dst_dir/.work.XXXXXX")
    work_dirs+=("$work")
    if copy_verified "$name" "$work" "$before"; then
      chmod 0600 "$work/out.db"
      chown "$owner" "$work/out.db"
      mv -f "$work/out.db" "$dst"
      printf '%s\n' "$before" >"$stamp"
      rm -rf "$work"
      return 0
    fi
    rm -rf "$work"
    if ((attempt < 3)); then
      sleep 2
      before=$(fingerprint "$src")
    fi
  done
  echo "giving up on $name; keeping the previous snapshot" >&2
  return 1
}

if [[ ! -f $src_dir/msgstore.db ]]; then
  echo "no msgstore.db in $src_dir" >&2
  exit 1
fi

status=0
snapshot msgstore.db || status=1
# wa.db only holds contact names, so a missing one isn't an error.
if [[ -f $src_dir/wa.db ]]; then
  snapshot wa.db || status=1
fi

# The MCP reads this file's mtime to say how current its data is.
if ((status == 0)); then
  touch "$dst_dir/last-check"
fi
exit "$status"
