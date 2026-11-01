#!/bin/bash
# Tests for weekly-cleanup.sh. Runs it against a fake home folder; never touches the real one.
#   bash tests/test.sh

set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/weekly-cleanup.sh"
FAILS=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; FAILS=$((FAILS+1)); }
has() { grep -qF -- "$2" "$1" && pass "$3" || fail "$3"; }

/bin/bash -n "$SCRIPT" && pass "syntax (macOS bash 3.2)" || fail "syntax (macOS bash 3.2)"

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
H="$T/home"; AI="$H/My AI"
mkdir -p "$H/Downloads" "$H/.Trash" "$H/Library/Caches/pip" "$AI/notes" "$AI/app" "$AI/merged"
commit() { git -C "$1" -c user.name=t -c user.email=t@t.invalid commit -qm "$2"; }

# app: no remote, edited this week, .env committed -> RED twice
git -C "$AI/app" init -q && echo 'KEY=abc' > "$AI/app/.env" && echo hi > "$AI/app/a.txt"
git -C "$AI/app" add . && commit "$AI/app" init

# merged: pushed branch later deleted on the remote -> leftover, not unpushed
git init -q --bare "$T/remote.git"
git -C "$AI/merged" init -q && echo x > "$AI/merged/i.txt" && git -C "$AI/merged" add . && commit "$AI/merged" init
git -C "$AI/merged" remote add origin "$T/remote.git"
git -C "$AI/merged" push -q origin HEAD:refs/heads/main 2>/dev/null
git -C "$AI/merged" checkout -q -b feature && echo y > "$AI/merged/f.txt" && git -C "$AI/merged" add . && commit "$AI/merged" feature
git -C "$AI/merged" push -q -u origin feature 2>/dev/null
git -C "$AI/merged" push -q origin --delete feature 2>/dev/null
git -C "$AI/merged" fetch -q --prune origin

echo note > "$AI/notes/todo.md"                                  # no git, edited this week
mkfile 150m "$H/Library/Caches/pip/blob"                         # dev cache over 100 MB
mkfile 3m "$H/Downloads/Setup.dmg"; touch -t 202001010000 "$H/Downloads/Setup.dmg"   # old installer

OUT="$T/out.txt"
HOME="$H" /bin/bash "$SCRIPT" "$AI" </dev/null >"$OUT" 2>&1
REPORT=$(ls "$AI"/_maintenance/reports/CLEANUP-*.md 2>/dev/null | head -1)
[ -n "$REPORT" ] && pass "report written" || { fail "report written"; cat "$OUT"; exit 1; }

has "$REPORT" "**1 RED, 1 YELLOW.**" "verdict counts one status per project"
has "$REPORT" "app: secret file(s) saved in git: .env." "committed .env is RED"
has "$REPORT" "app: worked on this week but not backed up to GitHub" "active repo with no remote is RED"
has "$REPORT" "notes: edited this week, not backed up anywhere" "folder without git is YELLOW"
has "$REPORT" "| merged |" "repo with a remote listed"
has "$REPORT" "0 (+1 leftover)" "deleted-upstream branch counts as leftover"
has "$REPORT" "~/Library/Caches/pip" "dev cache offered"
has "$REPORT" "~/Downloads/Setup.dmg" "old installer offered"
grep -q "merged.*not on GitHub" "$REPORT" && fail "leftover not flagged as unpushed" || pass "leftover not flagged as unpushed"
[ -f "$H/Downloads/Setup.dmg" ] && pass "report mode moves nothing" || fail "report mode moves nothing"
[ -f "$H/.weekly-cleanup.conf" ] && fail "folder argument not saved as config" || pass "folder argument not saved as config"

# --clean without a terminal must refuse and move nothing
HOME="$H" /bin/bash "$SCRIPT" "$AI" --clean </dev/null >"$OUT" 2>&1
grep -q "needs a Terminal window" "$OUT" && [ -f "$H/Downloads/Setup.dmg" ] && pass "--clean refuses without a terminal" || fail "--clean refuses without a terminal"

# The published page must carry the current script
python3 -I - "$ROOT" <<'EOF' && pass "page is up to date (python3 page/build.py)" || fail "page is up to date (python3 page/build.py)"
import sys, pathlib, importlib.util
root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("build", root / "page" / "build.py")
mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
sys.exit(0 if mod.build() == (root / "sunday-mac-checkup.html").read_text() else 1)
EOF

echo
[ "$FAILS" = 0 ] && echo "All tests passed." || { echo "$FAILS test(s) failed."; exit 1; }
