# Tests for whatsapp-snapshot.sh, run against fixture databases. Built into
# the system through system.checks (see waydroid.nix), so a rebuild fails if
# the snapshot script breaks. Needs whatsapp-snapshot and sqlite3 on PATH.
set -euo pipefail

tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
src=$tmp/src
dst=$tmp/dst
mkdir -p "$src" "$dst"
export WHATSAPP_SRC_DIR=$src WHATSAPP_SNAPSHOT_DIR=$dst
WHATSAPP_SNAPSHOT_OWNER="$(id -u):$(id -g)"
export WHATSAPP_SNAPSHOT_OWNER

fail() {
  echo "FAIL: $*" >&2
  exit 1
}
q() { sqlite3 -readonly "$1" "$2"; }

# A WAL-mode database whose newest row exists only in the -wal file, the
# way WhatsApp's live database looks between checkpoints.
make_db() {
  sqlite3 "$1" 'PRAGMA journal_mode=WAL;' \
    'CREATE TABLE message(_id INTEGER PRIMARY KEY, text_data TEXT);' \
    "INSERT INTO message(text_data) VALUES ('checkpointed');" >/dev/null
  add_wal_row "$1" 'only in wal'
}
add_wal_row() {
  sqlite3 "$1" '.dbconfig no_ckpt_on_close on' 'PRAGMA wal_autocheckpoint=0;' \
    "INSERT INTO message(text_data) VALUES ('$2');" >/dev/null
}
tree_sum() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }

make_db "$src/msgstore.db"
[[ -s $src/msgstore.db-wal ]] || fail "fixture has no WAL frames, so the WAL path is untested"
# .dbconfig echoes its setting, so keep only the last line.
[[ $(sqlite3 "$src/msgstore.db" '.dbconfig no_ckpt_on_close on' 'SELECT count(*) FROM message;' | tail -n1) == 2 ]] ||
  fail "fixture should hold 2 rows"
src_before=$(tree_sum "$src")

echo "test: first run publishes a complete single-file snapshot"
whatsapp-snapshot
snap=$dst/msgstore.db
[[ $(q "$snap" "SELECT group_concat(text_data, '|') FROM message ORDER BY _id;") == 'checkpointed|only in wal' ]] ||
  fail "snapshot is missing rows that were only in the WAL"
[[ $(q "$snap" 'PRAGMA journal_mode;') == delete ]] || fail "snapshot is still in WAL mode"
[[ $(stat -c %a "$snap") == 600 ]] || fail "snapshot mode is $(stat -c %a "$snap"), want 600"
[[ $(stat -c %u:%g "$snap") == "$WHATSAPP_SNAPSHOT_OWNER" ]] || fail "snapshot has the wrong owner"
[[ -e $dst/last-check ]] || fail "last-check not written"
[[ ! -e $dst/wa.db ]] || fail "wa.db published although there is none"

echo "test: the live database is never written to"
[[ $(tree_sum "$src") == "$src_before" ]] || fail "source dir changed (files added or modified)"

echo "test: the snapshot opens read-only in a directory the reader can't write"
chmod 0555 "$dst"
[[ $(q "$snap" 'SELECT count(*) FROM message;') == 2 ]] || fail "read-only open failed"
chmod 0755 "$dst"

echo "test: an unchanged source is not copied again, but last-check moves"
inode=$(stat -c %i "$snap")
touch -d @946684800 "$dst/last-check"
whatsapp-snapshot
[[ $(stat -c %i "$snap") == "$inode" ]] || fail "unchanged source was copied again"
[[ $(stat -c %Y "$dst/last-check") -gt 946684800 ]] || fail "last-check not refreshed"

echo "test: a new message is picked up"
add_wal_row "$src/msgstore.db" 'newer'
whatsapp-snapshot
[[ $(q "$snap" 'SELECT count(*) FROM message;') == 3 ]] || fail "new row missing from snapshot"

echo "test: wa.db is snapshotted when present"
make_db "$src/wa.db"
whatsapp-snapshot
[[ $(q "$dst/wa.db" 'SELECT count(*) FROM message;') == 2 ]] || fail "wa.db snapshot wrong"

good=$(sha256sum <"$snap")
expect_rejected() {
  if whatsapp-snapshot 2>/dev/null; then fail "$1: reported success"; fi
  [[ $(sha256sum <"$snap") == "$good" ]] || fail "$1: was published"
}
fresh_source() {
  rm -f "$src/msgstore.db" "$src/msgstore.db-wal" "$src/msgstore.db-shm"
  sqlite3 "$src/msgstore.db" '.dbconfig defensive off' \
    'CREATE TABLE message(_id INTEGER PRIMARY KEY, text_data TEXT);' "$@" >/dev/null
}

echo "test: a copy whose b-tree is broken is not published"
fresh_source "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 500)
  INSERT INTO message(text_data) SELECT hex(randomblob(100)) FROM n;"
# Garbage over an interior page: the file still opens and copies, and
# quick_check fails with an error.
dd if=/dev/urandom of="$src/msgstore.db" bs=4096 seek=4 count=1 conv=notrunc status=none
expect_rejected "broken b-tree"

echo "test: a copy quick_check reports problems in is not published"
# quick_check returns these as rows with exit status 0.
fresh_source "INSERT INTO message(text_data) VALUES (NULL);" 'PRAGMA writable_schema=ON;' \
  "UPDATE sqlite_schema SET sql = replace(sql, 'text_data TEXT', 'text_data TEXT NOT NULL')
   WHERE name = 'message';"
expect_rejected "NOT NULL violation"

echo "test: an unreadable source fails and keeps the last good snapshot"
head -c 65536 /dev/urandom >"$src/msgstore.db"
rm -f "$src/msgstore.db-wal" "$src/msgstore.db-shm"
touch -d @946684800 "$dst/last-check"
if whatsapp-snapshot 2>/dev/null; then fail "corrupt source reported success"; fi
[[ $(q "$snap" 'SELECT count(*) FROM message;') == 3 ]] || fail "good snapshot was replaced"
[[ $(stat -c %Y "$dst/last-check") == 946684800 ]] || fail "last-check moved on failure"
leftovers=$(find "$dst" -maxdepth 1 -name ".work.*")
[[ -z $leftovers ]] || fail "scratch dirs left behind: $leftovers"

echo "test: a missing msgstore.db fails"
rm -f "$src/msgstore.db"
if whatsapp-snapshot 2>/dev/null; then fail "missing source reported success"; fi

echo "all whatsapp-snapshot tests passed"
