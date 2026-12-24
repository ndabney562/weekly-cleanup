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
BIN="$T/bin"
mkdir -p "$BIN"
CURL_LOG="$T/curl.log"
CURL_ARGS_LOG="$T/curl-args.log"
cat > "$BIN/curl" <<'CURLEOF'
#!/bin/bash
url=""
for a in "$@"; do
  case "$a" in https://*|http://*) url="$a" ;; esac
done
printf '%s\n' "$url" >> "${FAKE_CURL_LOG:-/dev/null}"
printf '%s\n' "$*" >> "${FAKE_CURL_ARGS_LOG:-/dev/null}"
case "$url" in
  */repos/acme/pub-*) printf '200' ;;
  */repos/acme/rate-limited) printf '403' ;;
  *) printf '404' ;;
esac
CURLEOF
chmod +x "$BIN/curl"
SSH_LOG="$T/ssh.log"
cat > "$BIN/ssh" <<'SSHEOF'
#!/bin/bash
if [ "${1:-}" != "-G" ] || [ $# -ne 2 ]; then
  echo "fake ssh only accepts -G <host>" >&2
  exit 1
fi
printf '%s\n' "$2" >> "${FAKE_SSH_LOG:-/dev/null}"
case "$2" in
  github-work) printf 'hostname github.com\nuser git\n' ;;
  github-alt443) printf 'hostname ssh.github.com\nport 443\n' ;;
  not-gh-alias) printf 'hostname gitlab.example.com\n' ;;
  *) printf 'hostname %s\n' "$2" ;;
esac
SSHEOF
chmod +x "$BIN/ssh"
export PATH="$BIN:$PATH"
export FAKE_CURL_LOG="$CURL_LOG"
export FAKE_CURL_ARGS_LOG="$CURL_ARGS_LOG"
export FAKE_SSH_LOG="$SSH_LOG"

H="$T/home"; AI="$H/My AI"
mkdir -p "$H/Downloads" "$H/.Trash" "$H/Library/Caches/pip" "$AI/notes" "$AI/app" "$AI/merged"
commit() { git -C "$1" -c user.name=t -c user.email=t@t.invalid commit -qm "$2"; }

# app: no remote, edited this week, .env committed -> RED twice
git -C "$AI/app" init -q && echo 'KEY=abc' > "$AI/app/.env" && echo hi > "$AI/app/a.txt"
git -C "$AI/app" add . && commit "$AI/app" init

# merged: pushed branch later deleted on the remote -> leftover, not unpushed; non-GitHub remote -> YELLOW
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

has "$REPORT" "**1 RED, 2 YELLOW.**" "verdict counts one status per project (merged non-GitHub is YELLOW)"
has "$REPORT" "app: secret file(s) saved in git: .env." "committed .env is RED"
has "$REPORT" "app: worked on this week but not backed up to GitHub" "active repo with no remote is RED"
has "$REPORT" "notes: edited this week, not backed up anywhere" "folder without git is YELLOW"
has "$REPORT" "| merged |" "repo with a remote listed"
has "$REPORT" "merged: backed up somewhere other than GitHub" "non-GitHub remote is YELLOW"
has "$REPORT" "0 (+1 leftover)" "deleted-upstream branch counts as leftover"
has "$REPORT" "~/Library/Caches/pip" "dev cache offered"
has "$REPORT" "~/Downloads/Setup.dmg" "old installer offered"
grep -q "merged.*not on GitHub" "$REPORT" && fail "leftover not flagged as unpushed" || pass "leftover not flagged as unpushed"
grep -qE '^\*\*.*Next:.*app' "$REPORT" && pass "Next names the project (app)" || fail "Next names the project (app)"
[ -f "$H/Downloads/Setup.dmg" ] && pass "report mode moves nothing" || fail "report mode moves nothing"
[ -f "$H/.weekly-cleanup.conf" ] && fail "folder argument not saved as config" || pass "folder argument not saved as config"

# --clean without a terminal must refuse and move nothing
HOME="$H" /bin/bash "$SCRIPT" "$AI" --clean </dev/null >"$OUT" 2>&1
grep -q "needs a Terminal window" "$OUT" && [ -f "$H/Downloads/Setup.dmg" ] && pass "--clean refuses without a terminal" || fail "--clean refuses without a terminal"

# --- Scenario 2: Five approved fixes (keys, stashes, dedup/worktrees/clones, public/403, Next) ---
H2="$T/home2"; AI2="$H2/Work Folder"
mkdir -p "$H2/Downloads" "$H2/.Trash" "$AI2"
: > "$CURL_LOG"

# Build fake keys at run time from pieces so no key-shaped string exists in this repo
FK_OAI="sk-""AbCdEf1234567890""GhIjKlMnOpQrSt"
FK_GH="ghp_""1234567890abcdef""1234567890abcdef1234"
FK_AWS="AKIA""IOSFODNN7EXAM""PLE"
FK_PUB="AIza""SyDaGmWKa4JsXZ""-HjGw7ISLn_3namBGewQe"
FK_UNCOMMITTED="sk-ant-""api03-1234567890""abcdefghij1234567890"

make_gh_repo() { # dir bare slug
  local dir="$1" bare="$2" slug="$3"
  git init -q --bare "$bare"
  mkdir -p "$dir"
  git -C "$dir" init -q
  echo "hello" > "$dir/README.md"
  git -C "$dir" add . && commit "$dir" init
  git -C "$dir" remote add origin "$bare"
  git -C "$dir" push -q -u origin HEAD:refs/heads/main 2>/dev/null
  git -C "$dir" remote set-url origin "https://github.com/$slug.git"
}

# 1a. Key in config.py (committed)
make_gh_repo "$AI2/key-in-file" "$T/bare-kif.git" "acme/key-in-file"
printf 'API_KEY = "%s"\n' "$FK_OAI" > "$AI2/key-in-file/config.py"
git -C "$AI2/key-in-file" add config.py && commit "$AI2/key-in-file" "add config"
git -C "$AI2/key-in-file" push -q "$T/bare-kif.git" HEAD:refs/heads/main 2>/dev/null
git -C "$AI2/key-in-file" update-ref refs/remotes/origin/main "$(git -C "$AI2/key-in-file" rev-parse HEAD)"

# 1b. Uncommitted key in a tracked file
make_gh_repo "$AI2/uncommitted-key" "$T/bare-uk.git" "acme/uncommitted-key"
printf 'TOKEN = ""\n' > "$AI2/uncommitted-key/app.py"
git -C "$AI2/uncommitted-key" add app.py && commit "$AI2/uncommitted-key" "add app"
git -C "$AI2/uncommitted-key" update-ref refs/remotes/origin/main "$(git -C "$AI2/uncommitted-key" rev-parse HEAD)"
printf 'TOKEN = "%s"\n' "$FK_UNCOMMITTED" > "$AI2/uncommitted-key/app.py"

# 1c. .env committed then removed
make_gh_repo "$AI2/env-history" "$T/bare-eh.git" "acme/env-history"
echo "SECRET=1" > "$AI2/env-history/.env"
git -C "$AI2/env-history" add .env && commit "$AI2/env-history" "add env"
git -C "$AI2/env-history" rm -q .env && commit "$AI2/env-history" "remove env"
git -C "$AI2/env-history" update-ref refs/remotes/origin/main "$(git -C "$AI2/env-history" rev-parse HEAD)"

# 1d. Key committed then removed
make_gh_repo "$AI2/key-history" "$T/bare-kh.git" "acme/key-history"
printf 'GH = "%s"\n' "$FK_GH" > "$AI2/key-history/token.txt"
git -C "$AI2/key-history" add token.txt && commit "$AI2/key-history" "add token"
git -C "$AI2/key-history" rm -q token.txt && commit "$AI2/key-history" "remove token"
git -C "$AI2/key-history" update-ref refs/remotes/origin/main "$(git -C "$AI2/key-history" rev-parse HEAD)"

# 1e. Placeholder key + copy of weekly-cleanup.sh itself -> NOT flagged (GREEN)
make_gh_repo "$AI2/placeholder-ok" "$T/bare-ph.git" "acme/placeholder-ok"
cat > "$AI2/placeholder-ok/example.py" <<'PHEOF'
API_KEY = "sk-your-key-here"
OTHER = "sk-replace-with-your-own-key"
PHEOF
cp "$SCRIPT" "$AI2/placeholder-ok/weekly-cleanup.sh"
git -C "$AI2/placeholder-ok" add . && commit "$AI2/placeholder-ok" "add placeholder and script"
git -C "$AI2/placeholder-ok" update-ref refs/remotes/origin/main "$(git -C "$AI2/placeholder-ok" rev-parse HEAD)"

# 2. Stash
make_gh_repo "$AI2/stashed-proj" "$T/bare-st.git" "acme/stashed-proj"
echo "wip" >> "$AI2/stashed-proj/README.md"
git -C "$AI2/stashed-proj" -c user.name=t -c user.email=t@t.invalid stash push -q -m "wip"

# 3a. _backups copy skipped
mkdir -p "$AI2/_backups/old-copy"
git -C "$AI2/_backups/old-copy" init -q && echo hi > "$AI2/_backups/old-copy/a.txt"
git -C "$AI2/_backups/old-copy" add . && commit "$AI2/_backups/old-copy" init

# 3b. Worktree + main repo -> one row, commits counted once, stash counted once, worktree dirty included
make_gh_repo "$AI2/wt-main" "$T/bare-wt.git" "acme/wt-main"
git -C "$AI2/wt-main" worktree add -q -b feat "$AI2/_worktrees/wt-feat"
echo "c1" > "$AI2/_worktrees/wt-feat/f.txt"
git -C "$AI2/_worktrees/wt-feat" add f.txt && commit "$AI2/_worktrees/wt-feat" "unpushed in wt"
echo "stashed" >> "$AI2/wt-main/README.md"
git -C "$AI2/wt-main" -c user.name=t -c user.email=t@t.invalid stash push -q -m "wt-stash"
echo "dirty" > "$AI2/_worktrees/wt-feat/untracked.txt"

# 3b2. Worktree whose main repo is OUTSIDE AI2 -> still reported once
make_gh_repo "$T/outside-main" "$T/bare-ext.git" "acme/outside-main"
git -C "$T/outside-main" worktree add -q -b ext-br "$AI2/_worktrees/ext-wt"

# 3c. Two clones of same GitHub repo where only one has unpushed work
make_gh_repo "$AI2/clone-a" "$T/bare-clones.git" "acme/shared-repo"
git clone -q "$T/bare-clones.git" "$AI2/clone-b"
git -C "$AI2/clone-b" remote set-url origin "https://github.com/acme/shared-repo.git"
echo "extra" > "$AI2/clone-b/extra.txt"
git -C "$AI2/clone-b" add extra.txt && commit "$AI2/clone-b" "only in clone-b"

# 4a. Public repo with nothing suspicious -> GREEN
make_gh_repo "$AI2/pub-clean" "$T/bare-pc.git" "acme/pub-clean"

# 4b. Public repo with a key -> RED, says anyone can read it
make_gh_repo "$AI2/pub-leak" "$T/bare-pl.git" "acme/pub-leak"
printf 'GOOGLE_KEY = "%s"\n' "$FK_PUB" > "$AI2/pub-leak/keys.py"
git -C "$AI2/pub-leak" add keys.py && commit "$AI2/pub-leak" "add key"
git -C "$AI2/pub-leak" update-ref refs/remotes/origin/main "$(git -C "$AI2/pub-leak" rev-parse HEAD)"

# 4c. 403 reply -> "GitHub, couldn't check", stays GREEN (not YELLOW), one note
make_gh_repo "$AI2/rate-limited" "$T/bare-rl.git" "acme/rate-limited"

# --- Round 2 fixtures ---
# R2-2. diff.noprefix=true + empty .env in history -> still caught in single-pass history scan
make_gh_repo "$AI2/noprefix-hist" "$T/bare-np.git" "acme/noprefix-hist"
git -C "$AI2/noprefix-hist" config diff.noprefix true
: > "$AI2/noprefix-hist/.env"
printf 'AWS = "%s"\n' "$FK_AWS" > "$AI2/noprefix-hist/creds.txt"
git -C "$AI2/noprefix-hist" add .env creds.txt && commit "$AI2/noprefix-hist" "add empty env and aws key"
git -C "$AI2/noprefix-hist" rm -q .env creds.txt && commit "$AI2/noprefix-hist" "remove both"
git -C "$AI2/noprefix-hist" update-ref refs/remotes/origin/main "$(git -C "$AI2/noprefix-hist" rev-parse HEAD)"

# R2-3. Worktree dedup: 4 folders share app.py key and .env; only wt-d2 has extra key and extra.pem
make_gh_repo "$AI2/wt-dedup" "$T/bare-wtd.git" "acme/wt-dedup"
echo "SECRET=1" > "$AI2/wt-dedup/.env"
printf 'API_KEY = "%s"\n' "$FK_OAI" > "$AI2/wt-dedup/app.py"
echo "placeholder" > "$AI2/wt-dedup/only_d2.py"
git -C "$AI2/wt-dedup" add . && commit "$AI2/wt-dedup" "add shared key and env"
git -C "$AI2/wt-dedup" update-ref refs/remotes/origin/main "$(git -C "$AI2/wt-dedup" rev-parse HEAD)"
git -C "$AI2/wt-dedup" worktree add -q -b d1 "$AI2/_worktrees/wt-d1"
git -C "$AI2/wt-dedup" worktree add -q -b d2 "$AI2/_worktrees/wt-d2"
git -C "$AI2/wt-dedup" worktree add -q -b d3 "$AI2/_worktrees/wt-d3"
printf 'API_KEY = "%s"\n' "$FK_GH" > "$AI2/_worktrees/wt-d2/only_d2.py"
echo "cert" > "$AI2/_worktrees/wt-d2/extra.pem"
git -C "$AI2/_worktrees/wt-d2" add extra.pem

# R2-4a. Key only in test file (current) -> YELLOW, not RED
make_gh_repo "$AI2/test-key-only" "$T/bare-tko.git" "acme/test-key-only"
mkdir -p "$AI2/test-key-only/tests"
printf 'FAKE = "%s"\n' "$FK_OAI" > "$AI2/test-key-only/tests/test_auth.py"
git -C "$AI2/test-key-only" add . && commit "$AI2/test-key-only" "add test key"
git -C "$AI2/test-key-only" update-ref refs/remotes/origin/main "$(git -C "$AI2/test-key-only" rev-parse HEAD)"

# R2-4b. Key only in test file (history) -> YELLOW, not RED
make_gh_repo "$AI2/test-key-hist" "$T/bare-tkh.git" "acme/test-key-hist"
mkdir -p "$AI2/test-key-hist/spec"
printf 'FAKE = "%s"\n' "$FK_GH" > "$AI2/test-key-hist/spec/token.spec.js"
git -C "$AI2/test-key-hist" add . && commit "$AI2/test-key-hist" "add spec key"
git -C "$AI2/test-key-hist" rm -q spec/token.spec.js && commit "$AI2/test-key-hist" "rm spec key"
git -C "$AI2/test-key-hist" update-ref refs/remotes/origin/main "$(git -C "$AI2/test-key-hist" rev-parse HEAD)"

# R2-4c. Public repo with key only in test file -> YELLOW, not RED
make_gh_repo "$AI2/pub-test-key" "$T/bare-ptk.git" "acme/pub-test-key"
printf 'let k = "%s"\n' "$FK_PUB" > "$AI2/pub-test-key/AuthTests.swift"
git -C "$AI2/pub-test-key" add . && commit "$AI2/pub-test-key" "add swift test key"
git -C "$AI2/pub-test-key" update-ref refs/remotes/origin/main "$(git -C "$AI2/pub-test-key" rev-parse HEAD)"

# R2-4d. Mixed test + non-test key -> RED, and test-file key still reported (never dropped)
make_gh_repo "$AI2/mixed-test-real" "$T/bare-mtr.git" "acme/mixed-test-real"
mkdir -p "$AI2/mixed-test-real/tests" "$AI2/mixed-test-real/src"
printf 'FAKE = "%s"\n' "$FK_OAI" > "$AI2/mixed-test-real/tests/test_a.py"
printf 'REAL = "%s"\n' "$FK_AWS" > "$AI2/mixed-test-real/src/real.py"
git -C "$AI2/mixed-test-real" add . && commit "$AI2/mixed-test-real" "add mixed keys"
git -C "$AI2/mixed-test-real" update-ref refs/remotes/origin/main "$(git -C "$AI2/mixed-test-real" rev-parse HEAD)"

# R2-5. cacert.pem ignored in current files and history -> GREEN
make_gh_repo "$AI2/cacert-ok" "$T/bare-ca.git" "acme/cacert-ok"
mkdir -p "$AI2/cacert-ok/vendor"
echo "bundle" > "$AI2/cacert-ok/cacert.pem"
echo "bundle" > "$AI2/cacert-ok/vendor/cacert.pem"
git -C "$AI2/cacert-ok" add . && commit "$AI2/cacert-ok" "add cacerts"
git -C "$AI2/cacert-ok" rm -q cacert.pem && commit "$AI2/cacert-ok" "rm root cacert"
git -C "$AI2/cacert-ok" update-ref refs/remotes/origin/main "$(git -C "$AI2/cacert-ok" rev-parse HEAD)"

# R2-6a. Broken repo (.git points nowhere) -> YELLOW "couldn't check this project"
mkdir -p "$AI2/broken-repo"
echo "gitdir: /nonexistent/path/to/git" > "$AI2/broken-repo/.git"

# R2-7. Row name: prefer no dot path part, then fewest parts, then alphabetical
make_gh_repo "$AI2/.hidden-tmp/clone-z" "$T/bare-npick.git" "acme/name-pick"
mkdir -p "$AI2/deep/nested" "$AI2/sub"
git clone -q "$T/bare-npick.git" "$AI2/deep/nested/clone-a"
git -C "$AI2/deep/nested/clone-a" remote set-url origin "https://github.com/acme/name-pick.git"
git clone -q "$T/bare-npick.git" "$AI2/sub/clone-b"
git -C "$AI2/sub/clone-b" remote set-url origin "https://github.com/acme/name-pick.git"
git clone -q "$T/bare-npick.git" "$AI2/sub/clone-a"
git -C "$AI2/sub/clone-a" remote set-url origin "https://github.com/acme/name-pick.git"

OUT2="$T/out2.txt"
HOME="$H2" /bin/bash "$SCRIPT" "$AI2" </dev/null >"$OUT2" 2>&1
REPORT2=$(ls "$AI2"/_maintenance/reports/CLEANUP-*.md 2>/dev/null | head -1)
[ -n "$REPORT2" ] && pass "scenario 2 report written" || { fail "scenario 2 report written"; cat "$OUT2"; exit 1; }

# 1. Key checks
grep -qE '^\| key-in-file \|.*\| RED \|$' "$REPORT2" && pass "key in config.py is RED" || fail "key in config.py is RED"
has "$REPORT2" "config.py:1" "key in config.py reports file:line"
grep -qE '^\| uncommitted-key \|.*\| RED \|$' "$REPORT2" && pass "uncommitted key in tracked file is RED" || fail "uncommitted key in tracked file is RED"
has "$REPORT2" "app.py:1" "uncommitted key reports file:line"
grep -qE '^\| env-history \|.*\| RED \|$' "$REPORT2" && pass ".env committed then removed is RED" || fail ".env committed then removed is RED"
grep -qi "rotate\|replace" "$REPORT2" && pass "history fix says to replace/rotate key" || fail "history fix says to replace/rotate key"
grep -qE '^\| key-history \|.*\| RED \|$' "$REPORT2" && pass "key committed then removed is RED" || fail "key committed then removed is RED"
grep -qE '^\| placeholder-ok \|.*\| GREEN \|$' "$REPORT2" && pass "placeholder key and script itself NOT flagged" || fail "placeholder key and script itself NOT flagged"

# Fake key values must NEVER appear in report or output
LEAKED=0
for fk in "$FK_OAI" "$FK_GH" "$FK_AWS" "$FK_PUB" "$FK_UNCOMMITTED"; do
  if grep -qF "$fk" "$REPORT2" "$OUT2" 2>/dev/null; then LEAKED=1; fi
done
[ "$LEAKED" = 0 ] && pass "no fake key value appears in report or output" || fail "no fake key value appears in report or output"

# 2. Stash
grep -qE '^\| stashed-proj \|.*\| YELLOW \|$' "$REPORT2" && pass "stash is YELLOW" || fail "stash is YELLOW"
grep -q "stashed-proj:.*1.*stash" "$REPORT2" && pass "stash reports count" || fail "stash reports count"

# 3. Dedup, _backups, worktree, two clones
grep -q "_backups" "$REPORT2" && fail "_backups copy skipped" || pass "_backups copy skipped"
grep -qE '^\| [^|]*_worktrees' "$REPORT2" && fail "_worktrees not listed as separate project" || pass "_worktrees not listed as separate project"
WT_ROWS=$(grep -cE '^\| wt-main \|' "$REPORT2")
[ "$WT_ROWS" = 1 ] && pass "worktree and main repo make one row" || fail "worktree and main repo make one row (got $WT_ROWS)"
grep -qE '^\| wt-main \|.*\| 1 \| 1 \|.*\| YELLOW \|$' "$REPORT2" && pass "worktree commit counted once and worktree dirty included" || fail "worktree commit counted once and worktree dirty included"
grep -q "wt-main: 1 stashed change(s)" "$REPORT2" && pass "stash shared across worktrees counted once" || fail "stash shared across worktrees counted once"
EXT_ROWS=$(grep -cE '^\| outside-main \(worktree\) \|' "$REPORT2")
[ "$EXT_ROWS" = 1 ] && pass "worktree with main repo outside AI folder reported once" || fail "worktree with main repo outside AI folder reported once (got $EXT_ROWS)"
CLONE_ROWS=$(grep -cE '^\| clone-[ab] \|' "$REPORT2")
[ "$CLONE_ROWS" = 1 ] && pass "two clones of same GitHub repo make one row" || fail "two clones of same GitHub repo make one row (got $CLONE_ROWS)"
grep -q "^- .*clone-b" "$REPORT2" && pass "fix names the clone folder with unpushed work (clone-b)" || fail "fix names the clone folder with unpushed work (clone-b)"

# 4. Public & 403 & unique GitHub query
grep -qE '^\| pub-clean \|.*\| GitHub, PUBLIC \|.*\| GREEN \|$' "$REPORT2" && pass "public repo with nothing suspicious stays GREEN" || fail "public repo with nothing suspicious stays GREEN"
grep -qE '^\| pub-leak \|.*\| GitHub, PUBLIC \|.*\| RED \|$' "$REPORT2" && pass "public repo with key is RED" || fail "public repo with key is RED"
grep -qi "pub-leak.*anyone can read it" "$REPORT2" && pass "public repo with key says anyone can read it" || fail "public repo with key says anyone can read it"
grep -qE "^\| rate-limited \|.*\| GitHub, couldn't check \|.*\| GREEN \|$" "$REPORT2" && pass "403 shows couldn't check and stays GREEN" || fail "403 shows couldn't check and stays GREEN"
has "$REPORT2" "GitHub visibility could not be checked" "403 adds one note in report"
SHARED_QUERIES=$(grep -c "repos/acme/shared-repo$" "$CURL_LOG" || true)
[ "$SHARED_QUERIES" = 1 ] && pass "GitHub asked once per unique repo" || fail "GitHub asked once per unique repo (got $SHARED_QUERIES)"

# 5. Next names the public repo with exposed key (highest priority)
grep -qE '^\*\*.*Next:.*pub-leak' "$REPORT2" && pass "Next picks public repo exposed key (pub-leak)" || fail "Next picks public repo exposed key (pub-leak)"

# --- Round 2 assertions ---
# R2-2. diff.noprefix=true + empty .env in history
grep -qE '^\| noprefix-hist \|.*\| RED \|$' "$REPORT2" && pass "diff.noprefix history key and empty .env are RED" || fail "diff.noprefix history key and empty .env are RED"
has "$REPORT2" "noprefix-hist: secret file(s) in git history: .env" "empty .env in history detected in single pass"
has "$REPORT2" "noprefix-hist: possible key in git history: creds.txt" "diff.noprefix key in history detected"

# R2-3. Worktree dedup
WT_APP_LINES=$(grep -c "wt-dedup.*app\.py:1" "$REPORT2" || true)
[ "$WT_APP_LINES" = 1 ] && pass "identical key across 4 worktrees merged into 1 line" || fail "identical key across 4 worktrees merged into 1 line (got $WT_APP_LINES)"
grep -q "wt-dedup.*and 2 more.*app\.py:1" "$REPORT2" && pass "merged key line names 2 folders and 'and 2 more'" || fail "merged key line names 2 folders and 'and 2 more'"
WT_ENV_LINES=$(grep -c "wt-dedup.*secret file(s) saved in git: \.env" "$REPORT2" || true)
[ "$WT_ENV_LINES" = 1 ] && pass "identical tracked .env across 4 worktrees merged into 1 line" || fail "identical tracked .env across 4 worktrees merged into 1 line (got $WT_ENV_LINES)"
grep -q "wt-dedup.*and 2 more.*secret file(s) saved in git: \.env" "$REPORT2" && pass "merged secret file line names 2 folders and 'and 2 more'" || fail "merged secret file line names 2 folders and 'and 2 more'"
grep -q "wt-dedup.*wt-d2.*only_d2\.py:1" "$REPORT2" && pass "single-worktree key finding kept" || fail "single-worktree key finding kept"
grep -q "wt-dedup.*wt-d2.*extra\.pem" "$REPORT2" && pass "single-worktree secret file finding kept" || fail "single-worktree secret file finding kept"

# R2-4. Fake keys in test files -> YELLOW, never dropped, including history & public
grep -qE '^\| test-key-only \|.*\| YELLOW \|$' "$REPORT2" && pass "key only in test file is YELLOW" || fail "key only in test file is YELLOW"
has "$REPORT2" "test-key-only: possible key in a test file, probably a fake: check it is not real" "test-file key has expected YELLOW message"
grep -qE '^\| test-key-hist \|.*\| YELLOW \|$' "$REPORT2" && pass "key only in test file in history is YELLOW" || fail "key only in test file in history is YELLOW"
has "$REPORT2" "test-key-hist: possible key in a test file, probably a fake: check it is not real" "history test-file key has expected YELLOW message"
grep -qE '^\| pub-test-key \|.*\| GitHub, PUBLIC \|.*\| YELLOW \|$' "$REPORT2" && pass "public repo with key only in test file is YELLOW" || fail "public repo with key only in test file is YELLOW"
grep -qE '^\| mixed-test-real \|.*\| RED \|$' "$REPORT2" && pass "mixed test + real key stays RED" || fail "mixed test + real key stays RED"
has "$REPORT2" "mixed-test-real: possible key in file: src/real.py:1" "mixed repo reports real key as RED"
has "$REPORT2" "mixed-test-real: possible key in a test file, probably a fake: check it is not real" "mixed repo still reports test-file key (never dropped)"

# R2-5. cacert.pem ignored
grep -qE '^\| cacert-ok \|.*\| GREEN \|$' "$REPORT2" && pass "cacert.pem ignored in current files and history" || fail "cacert.pem ignored in current files and history"

# R2-6a. Broken repo reported as YELLOW
grep -qE '^\| broken-repo \|.*\| YELLOW \|$' "$REPORT2" && has "$REPORT2" "broken-repo: couldn't check this project" "broken repo reported as YELLOW couldn't check" || fail "broken repo reported as YELLOW couldn't check"

# R2-7. Row name prefers non-dot, fewest path parts, alphabetical
grep -qE '^\| sub/clone-a \|' "$REPORT2" && pass "row name prefers non-dot, fewest parts, alphabetical (sub/clone-a)" || fail "row name prefers non-dot, fewest parts, alphabetical (sub/clone-a)"
grep -qF ".hidden-tmp" "$REPORT2" && fail "hidden temp clone not used as row name" || pass "hidden temp clone not used as row name"

# R2-8. No error noise in output
grep -q "No such file or directory" "$OUT2" && fail "no 'No such file or directory' noise" || pass "no 'No such file or directory' noise"

# R2-9. No double space in history key formatting
grep -qF ", GitHub token)" "$REPORT2" && pass "history key formatting has single space after comma" || fail "history key formatting has single space after comma"
grep -qF ",  GitHub token)" "$REPORT2" && fail "history key formatting has no double space" || pass "history key formatting has no double space"

# 6. Scan failure must report YELLOW "couldn't finish the key check", never GREEN; dead worker -> YELLOW "couldn't check this project"
H3="$T/home3"; AI3="$H3/AI3"; BIN3="$T/bin3"
mkdir -p "$H3/Downloads" "$H3/.Trash" "$AI3" "$BIN3"
make_gh_repo "$AI3/scan-fail" "$T/bare-sf.git" "acme/scan-fail"
make_gh_repo "$AI3/worker-die" "$T/bare-wd.git" "acme/worker-die"
make_gh_repo "$AI3/revlist-fail" "$T/bare-rlf.git" "acme/revlist-fail"
REAL_GIT=$(command -v git)
cat > "$BIN3/git" <<GITEOF
#!/bin/bash
is_wd=0
is_rlf=0
for a in "\$@"; do
  case "\$a" in *worker-die*) is_wd=1 ;; *revlist-fail*) is_rlf=1 ;; esac
done
for a in "\$@"; do
  if [ "\$a" = "grep" ]; then exit 2; fi
  if [ "\$is_rlf" = 1 ] && [ "\$a" = "rev-list" ]; then exit 128; fi
  if [ "\$is_wd" = 1 ] && [ "\$a" = "rev-parse" ]; then
    # Kill the worker subshell only during the history check (--verify HEAD), not during discovery (--git-common-dir)
    for b in "\$@"; do
      if [ "\$b" = "--verify" ]; then kill -KILL \$PPID; exit 1; fi
    done
  fi
done
exec "$REAL_GIT" "\$@"
GITEOF
chmod +x "$BIN3/git"
OUT3="$T/out3.txt"
PATH="$BIN3:$PATH" HOME="$H3" /bin/bash "$SCRIPT" "$AI3" </dev/null >"$OUT3" 2>&1
REPORT3=$(ls "$AI3"/_maintenance/reports/CLEANUP-*.md 2>/dev/null | head -1)
grep -qE '^\| scan-fail \|.*\| YELLOW \|$' "$REPORT3" && has "$REPORT3" "couldn't finish the key check" "failed key scan is YELLOW and never GREEN" || fail "failed key scan is YELLOW and never GREEN"
grep -qE '^\| worker-die \|.*\| YELLOW \|$' "$REPORT3" && has "$REPORT3" "worker-die: couldn't check this project" "dead project worker reported as YELLOW couldn't check" || fail "dead project worker reported as YELLOW couldn't check"
grep -qE '^\| revlist-fail \|.*\| YELLOW \|$' "$REPORT3" && ! grep -qE '^\| revlist-fail \|[^|]*\|[^|]*\|[^|]*\| 0 \|' "$REPORT3" && has "$REPORT3" "revlist-fail: couldn't check unpushed work" "F11: rev-list failure is YELLOW, never reports 0" || fail "F11: rev-list failure is YELLOW, never reports 0"

# --- Scenario 4: Round 3 & Round 4 review findings ---
H4="$T/home4"; AI4="$H4/AI4"
mkdir -p "$H4/Downloads" "$H4/.Trash" "$AI4"
: > "$CURL_LOG"
: > "$CURL_ARGS_LOG"
: > "$SSH_LOG"

FK_R3_A="sk-""AaBbCc1111111111""DdEeFf22222222"
FK_R3_B="sk-""GgHhIi3333333333""JjKkLl44444444"
FK_R3_L1="sk-""MmNnOo5555555555""PpQqRr66666666"
FK_R3_L2="sk-""SsTtUu7777777777""VvWwXx88888888"
FK_PK_HDR="-----""BEGIN RSA ""PRIVATE KEY""-----"
FK_PK_FTR="-----""END RSA ""PRIVATE KEY""-----"

# F1a. History keys in 8 files -> capped at 5 + "and 3 more"
make_gh_repo "$AI4/many-hist-keys" "$T/bare-mhk.git" "acme/many-hist-keys"
for n in 1 2 3 4 5 6 7 8; do
  printf 'K = "%s%s"\n' "$FK_OAI" "$n" > "$AI4/many-hist-keys/f$n.py"
done
git -C "$AI4/many-hist-keys" add . && commit "$AI4/many-hist-keys" "add 8 key files"
git -C "$AI4/many-hist-keys" rm -q f1.py f2.py f3.py f4.py f5.py f6.py f7.py f8.py && commit "$AI4/many-hist-keys" "rm 8 key files"
git -C "$AI4/many-hist-keys" update-ref refs/remotes/origin/main "$(git -C "$AI4/many-hist-keys" rev-parse HEAD)"

# F1b. Tracked secret files (>3) + history secret files filtered BEFORE cap (>5 remaining)
make_gh_repo "$AI4/hist-sec-filter" "$T/bare-hsf.git" "acme/hist-sec-filter"
for n in 1 2 3 4 5; do
  echo "cert$n" > "$AI4/hist-sec-filter/a$n.pem"
done
for n in 1 2 3 4 5 6; do
  mkdir -p "$AI4/hist-sec-filter/z$n"
  echo "S=$n" > "$AI4/hist-sec-filter/z$n/.env"
done
git -C "$AI4/hist-sec-filter" add . && commit "$AI4/hist-sec-filter" "add pems and envs"
git -C "$AI4/hist-sec-filter" rm -q z1/.env z2/.env z3/.env z4/.env z5/.env z6/.env && commit "$AI4/hist-sec-filter" "rm envs"
git -C "$AI4/hist-sec-filter" update-ref refs/remotes/origin/main "$(git -C "$AI4/hist-sec-filter" rev-parse HEAD)"

# F1c. Current keys in 7 files -> capped at 5 + "and 2 more"
make_gh_repo "$AI4/many-cur-keys" "$T/bare-mck.git" "acme/many-cur-keys"
for n in 1 2 3 4 5 6 7; do
  printf 'K = "%s%s"\n' "$FK_OAI" "$n" > "$AI4/many-cur-keys/k$n.py"
done
git -C "$AI4/many-cur-keys" add . && commit "$AI4/many-cur-keys" "add 7 current keys"
git -C "$AI4/many-cur-keys" update-ref refs/remotes/origin/main "$(git -C "$AI4/many-cur-keys" rev-parse HEAD)"

# F2. Two distinct keys of same kind across 2 commits in config.py + two distinct keys on one line in pair.py
make_gh_repo "$AI4/multi-key-hist" "$T/bare-mkh.git" "acme/multi-key-hist"
printf 'K = "%s"\n' "$FK_R3_A" > "$AI4/multi-key-hist/config.py"
printf 'A = "%s" B = "%s"\n' "$FK_R3_L1" "$FK_R3_L2" > "$AI4/multi-key-hist/pair.py"
git -C "$AI4/multi-key-hist" add . && commit "$AI4/multi-key-hist" "commit key A and pair"
MKH_C1=$(git -C "$AI4/multi-key-hist" rev-parse --short HEAD)
printf 'K = "%s"\n' "$FK_R3_B" > "$AI4/multi-key-hist/config.py"
git -C "$AI4/multi-key-hist" add config.py && commit "$AI4/multi-key-hist" "replace with key B"
MKH_C2=$(git -C "$AI4/multi-key-hist" rev-parse --short HEAD)
git -C "$AI4/multi-key-hist" update-ref refs/remotes/origin/main "$(git -C "$AI4/multi-key-hist" rev-parse HEAD)"

# F3. GitHub URL normalization, user info, merge across URL forms, public check on alias, look-alike host
make_gh_repo "$AI4/gh-ssh-url" "$T/bare-gsu.git" "acme/gh-ssh-url"
git -C "$AI4/gh-ssh-url" remote set-url origin "ssh://git@github.com/acme/gh-ssh-url.git"

make_gh_repo "$AI4/gh-alias-url" "$T/bare-gau.git" "acme/gh-alias-url"
git -C "$AI4/gh-alias-url" remote set-url origin "git@github.com-work:acme/gh-alias-url.git"

make_gh_repo "$AI4/gh-slash-url" "$T/bare-gsl.git" "acme/gh-slash-url"
git -C "$AI4/gh-slash-url" remote set-url origin "https://github.com/acme/gh-slash-url/"

make_gh_repo "$AI4/gh-userinfo" "$T/bare-gui.git" "acme/gh-userinfo"
git -C "$AI4/gh-userinfo" remote set-url origin "https://alice:topsecretpass@github.com/acme/gh-userinfo.git"

make_gh_repo "$AI4/gh-merge-a" "$T/bare-gma.git" "acme/url-merge"
git -C "$AI4/gh-merge-a" remote set-url origin "ssh://git@github.com/acme/url-merge.git"
git clone -q "$T/bare-gma.git" "$AI4/gh-merge-b"
git -C "$AI4/gh-merge-b" remote set-url origin "https://github.com/acme/url-merge/"

make_gh_repo "$AI4/gh-pub-alias" "$T/bare-gpa.git" "acme/pub-alias-leak"
git -C "$AI4/gh-pub-alias" remote set-url origin "git@github.com-work:acme/pub-alias-leak.git"
printf 'G = "%s"\n' "$FK_PUB" > "$AI4/gh-pub-alias/k.py"
git -C "$AI4/gh-pub-alias" add k.py && commit "$AI4/gh-pub-alias" "add key"
git -C "$AI4/gh-pub-alias" update-ref refs/remotes/origin/main "$(git -C "$AI4/gh-pub-alias" rev-parse HEAD)"

make_gh_repo "$AI4/lookalike-gh" "$T/bare-lgh.git" "acme/lookalike"
git -C "$AI4/lookalike-gh" remote set-url origin "https://github.com.example.org/acme/lookalike.git"

# F4. Stale _worktrees/old-wt (90 days old) sorts before myapp (committed today, no remote, old file mtimes)
OLD_DATE=$(date -v-90d +%Y-%m-%dT12:00:00)
TODAY_DATE=$(date +%Y-%m-%d)
mkdir -p "$AI4/myapp"
git -C "$AI4/myapp" init -q
echo "old" > "$AI4/myapp/a.txt"
git -C "$AI4/myapp" add a.txt
GIT_AUTHOR_DATE="$OLD_DATE" GIT_COMMITTER_DATE="$OLD_DATE" commit "$AI4/myapp" "old commit"
git -C "$AI4/myapp" worktree add -q -b old-br "$AI4/_worktrees/old-wt"
echo "new" > "$AI4/myapp/b.txt"
git -C "$AI4/myapp" add b.txt && commit "$AI4/myapp" "today commit"
# Set mtimes to 90 days ago so edited_within is false; activity must come from myapp's HEAD commit
touch -t 202001010000 "$AI4/myapp/a.txt" "$AI4/myapp/b.txt" "$AI4/_worktrees/old-wt/a.txt"

# F4b. Primary path replacement: _worktrees/wt-pri sorts before pri-main, second clone pri-b -> unpushed names pri-main, not _worktrees/wt-pri
make_gh_repo "$AI4/pri-main" "$T/bare-pri.git" "acme/pri-repo"
git -C "$AI4/pri-main" worktree add -q -b pri-wt "$AI4/_worktrees/wt-pri"
git clone -q "$T/bare-pri.git" "$AI4/pri-b"
git -C "$AI4/pri-b" remote set-url origin "https://github.com/acme/pri-repo.git"
echo "unp" > "$AI4/pri-main/unp.txt"
git -C "$AI4/pri-main" add unp.txt && commit "$AI4/pri-main" "unpushed in pri-main"

# F5. color.ui=always on git grep must still catch uncommitted key
make_gh_repo "$AI4/color-always" "$T/bare-ca2.git" "acme/color-always"
git -C "$AI4/color-always" config color.ui always
printf 'T = ""\n' > "$AI4/color-always/secret.py"
git -C "$AI4/color-always" add secret.py && commit "$AI4/color-always" "init secret"
git -C "$AI4/color-always" update-ref refs/remotes/origin/main "$(git -C "$AI4/color-always" rev-parse HEAD)"
printf 'T = "%s"\n' "$FK_UNCOMMITTED" > "$AI4/color-always/secret.py"

# F6. Filename with space in git history
make_gh_repo "$AI4/space-hist" "$T/bare-sh.git" "acme/space-hist"
printf 'GH = "%s"\n' "$FK_GH" > "$AI4/space-hist/my config.py"
git -C "$AI4/space-hist" add "my config.py" && commit "$AI4/space-hist" "add spaced file"
SH_C=$(git -C "$AI4/space-hist" rev-parse --short HEAD)
git -C "$AI4/space-hist" rm -q "my config.py" && commit "$AI4/space-hist" "rm spaced file"
git -C "$AI4/space-hist" update-ref refs/remotes/origin/main "$(git -C "$AI4/space-hist" rev-parse HEAD)"

# F7. Clone an empty bare repo, commit without pushing -> "not on GitHub yet" (not leftover)
git init -q --bare "$T/bare-empty.git"
git clone -q "$T/bare-empty.git" "$AI4/empty-clone" 2>/dev/null
git -C "$AI4/empty-clone" remote set-url origin "https://github.com/acme/empty-clone.git"
echo "first" > "$AI4/empty-clone/a.txt"
git -C "$AI4/empty-clone" add a.txt && commit "$AI4/empty-clone" "first commit"

# F8. Two different private keys added to the same file in two commits -> both commits listed
make_gh_repo "$AI4/multi-privkey" "$T/bare-mpk.git" "acme/multi-privkey"
printf '%s\nfake-body-one\n%s\n' "$FK_PK_HDR" "$FK_PK_FTR" > "$AI4/multi-privkey/keys.txt"
git -C "$AI4/multi-privkey" add keys.txt && commit "$AI4/multi-privkey" "add private key 1"
MPK_C1=$(git -C "$AI4/multi-privkey" rev-parse --short HEAD)
printf '%s\nfake-body-two\n%s\n' "$FK_PK_HDR" "$FK_PK_FTR" >> "$AI4/multi-privkey/keys.txt"
git -C "$AI4/multi-privkey" add keys.txt && commit "$AI4/multi-privkey" "add private key 2"
MPK_C2=$(git -C "$AI4/multi-privkey" rev-parse --short HEAD)
git -C "$AI4/multi-privkey" update-ref refs/remotes/origin/main "$(git -C "$AI4/multi-privkey" rev-parse HEAD)"

# F9 (Finding 1). Project identity prefers origin; visibility checked for all distinct GitHub slugs
make_gh_repo "$AI4/id-proj-a" "$T/bare-ipa.git" "acme/id-proj-a"
git -C "$AI4/id-proj-a" remote add backup "https://github.com/acme/shared-extra.git"
make_gh_repo "$AI4/id-proj-b" "$T/bare-ipb.git" "acme/id-proj-b"
git -C "$AI4/id-proj-b" remote add backup "https://github.com/acme/shared-extra.git"

make_gh_repo "$AI4/pub-origin-priv-backup" "$T/bare-popb.git" "acme/pub-origin"
git -C "$AI4/pub-origin-priv-backup" remote add backup "https://github.com/acme/priv-backup.git"

make_gh_repo "$AI4/priv-origin-pub-mirror" "$T/bare-popm.git" "acme/priv-origin"
git -C "$AI4/priv-origin-pub-mirror" remote add z-mirror "https://github.com/acme/pub-mirror.git"

make_gh_repo "$AI4/union-clone-a" "$T/bare-uca.git" "acme/union-clones"
git clone -q "$T/bare-uca.git" "$AI4/union-clone-b"
git -C "$AI4/union-clone-b" remote set-url origin "https://github.com/acme/union-clones.git"
git -C "$AI4/union-clone-b" remote add z-mirror "https://github.com/acme/pub-clone-extra.git"

# F10 (Finding 2). History scan: merge conflict key, merge .env, older stash unstaged key, stash -u untracked key, normal merge not doubled
FK_M1="sk-""MergeKey1111111111""AaBbCcDdEeFf11"
FK_ST_OLD="ghp_""OlderStashKey123456""7890abcdef1234567"
FK_ST_U="AKIA""STASHUNTRACK12""34"
FK_NM="sk-""NormMerge111111111""XxYyZz22222222"

# F10a. Key added in merge conflict resolution, then deleted
make_gh_repo "$AI4/merge-conflict-key" "$T/bare-mck2.git" "acme/merge-conflict-key"
echo "line1" > "$AI4/merge-conflict-key/conf.py"
git -C "$AI4/merge-conflict-key" add conf.py && commit "$AI4/merge-conflict-key" "base"
git -C "$AI4/merge-conflict-key" checkout -q -b side
echo "side-val" > "$AI4/merge-conflict-key/conf.py"
git -C "$AI4/merge-conflict-key" add conf.py && commit "$AI4/merge-conflict-key" "side edit"
git -C "$AI4/merge-conflict-key" checkout -q -
echo "main-val" > "$AI4/merge-conflict-key/conf.py"
git -C "$AI4/merge-conflict-key" add conf.py && commit "$AI4/merge-conflict-key" "main edit"
git -C "$AI4/merge-conflict-key" merge --no-commit side >/dev/null 2>&1 || true
printf 'SECRET = "%s"\n' "$FK_M1" > "$AI4/merge-conflict-key/conf.py"
git -C "$AI4/merge-conflict-key" add conf.py && commit "$AI4/merge-conflict-key" "resolve conflict with key"
MCK_MERGE=$(git -C "$AI4/merge-conflict-key" rev-parse --short HEAD)
echo "clean" > "$AI4/merge-conflict-key/conf.py"
git -C "$AI4/merge-conflict-key" add conf.py && commit "$AI4/merge-conflict-key" "remove key"
git -C "$AI4/merge-conflict-key" update-ref refs/remotes/origin/main "$(git -C "$AI4/merge-conflict-key" rev-parse HEAD)"

# F10b. .env added in a merge commit, then deleted
make_gh_repo "$AI4/merge-env-hist" "$T/bare-meh.git" "acme/merge-env-hist"
git -C "$AI4/merge-env-hist" checkout -q -b b1
echo "b1" > "$AI4/merge-env-hist/b1.txt"
git -C "$AI4/merge-env-hist" add b1.txt && commit "$AI4/merge-env-hist" "b1"
git -C "$AI4/merge-env-hist" checkout -q -
echo "m1" > "$AI4/merge-env-hist/m1.txt"
git -C "$AI4/merge-env-hist" add m1.txt && commit "$AI4/merge-env-hist" "m1"
git -C "$AI4/merge-env-hist" merge --no-commit --no-ff b1 >/dev/null 2>&1 || true
echo "DB_PASS=secret" > "$AI4/merge-env-hist/.env"
git -C "$AI4/merge-env-hist" add .env && commit "$AI4/merge-env-hist" "merge adding env"
git -C "$AI4/merge-env-hist" rm -q .env && commit "$AI4/merge-env-hist" "rm env"
git -C "$AI4/merge-env-hist" update-ref refs/remotes/origin/main "$(git -C "$AI4/merge-env-hist" rev-parse HEAD)"

# F10c. Key in unstaged edit in an OLDER stash (two stashes present)
make_gh_repo "$AI4/older-stash-key" "$T/bare-osk.git" "acme/older-stash-key"
echo "clean" > "$AI4/older-stash-key/app.py"
git -C "$AI4/older-stash-key" add app.py && commit "$AI4/older-stash-key" "add app"
git -C "$AI4/older-stash-key" update-ref refs/remotes/origin/main "$(git -C "$AI4/older-stash-key" rev-parse HEAD)"
printf 'GH = "%s"\n' "$FK_ST_OLD" >> "$AI4/older-stash-key/app.py"
git -C "$AI4/older-stash-key" -c user.name=t -c user.email=t@t.invalid stash push -q -m "older-unstaged"
echo "harmless" >> "$AI4/older-stash-key/README.md"
git -C "$AI4/older-stash-key" -c user.name=t -c user.email=t@t.invalid stash push -q -m "newer-harmless"

# F10d. Key in an untracked file saved with git stash -u
make_gh_repo "$AI4/stash-u-key" "$T/bare-suk.git" "acme/stash-u-key"
printf 'AWS = "%s"\n' "$FK_ST_U" > "$AI4/stash-u-key/untracked_secret.py"
git -C "$AI4/stash-u-key" -c user.name=t -c user.email=t@t.invalid stash push -q -u -m "untracked-stash"

# F10e. Normal merge (clean auto-merge of two edits to same file) must NOT list key twice
make_gh_repo "$AI4/normal-merge-once" "$T/bare-nmo.git" "acme/normal-merge-once"
printf 'top\nmid1\nmid2\nmid3\nmid4\nbottom\n' > "$AI4/normal-merge-once/shared.py"
git -C "$AI4/normal-merge-once" add shared.py && commit "$AI4/normal-merge-once" "base shared"
git -C "$AI4/normal-merge-once" checkout -q -b feat-key
printf 'K = "%s"\nmid1\nmid2\nmid3\nmid4\nbottom\n' "$FK_NM" > "$AI4/normal-merge-once/shared.py"
git -C "$AI4/normal-merge-once" add shared.py && commit "$AI4/normal-merge-once" "add key on branch"
NMO_KEY_C=$(git -C "$AI4/normal-merge-once" rev-parse --short HEAD)
git -C "$AI4/normal-merge-once" checkout -q -
printf 'top\nmid1\nmid2\nmid3\nmid4\nbottom-edited\n' > "$AI4/normal-merge-once/shared.py"
git -C "$AI4/normal-merge-once" add shared.py && commit "$AI4/normal-merge-once" "edit bottom on main"
git -C "$AI4/normal-merge-once" -c user.name=t -c user.email=t@t.invalid merge -q --no-ff -m "normal merge" feat-key >/dev/null 2>&1
git -C "$AI4/normal-merge-once" update-ref refs/remotes/origin/main "$(git -C "$AI4/normal-merge-once" rev-parse HEAD)"

# F11a (Finding 3). Branch and tag both named 'release'
make_gh_repo "$AI4/tag-branch-clash" "$T/bare-tbc.git" "acme/tag-branch-clash"
git -C "$AI4/tag-branch-clash" checkout -q -b release
echo "rel" > "$AI4/tag-branch-clash/rel.txt"
git -C "$AI4/tag-branch-clash" add rel.txt && commit "$AI4/tag-branch-clash" "unpushed release"
git -C "$AI4/tag-branch-clash" tag release

# F12 (Finding 4). Detached HEAD worktrees: unpushed (1), pushed (0), and [gone] leftover (0 +1 leftover)
make_gh_repo "$AI4/detach-unpushed" "$T/bare-du.git" "acme/detach-unpushed"
git -C "$AI4/detach-unpushed" worktree add -q --detach "$AI4/_worktrees/det-unp" HEAD
echo "det" > "$AI4/_worktrees/det-unp/d.txt"
git -C "$AI4/_worktrees/det-unp" add d.txt && commit "$AI4/_worktrees/det-unp" "detached local commit"

make_gh_repo "$AI4/detach-pushed" "$T/bare-dp.git" "acme/detach-pushed"
git -C "$AI4/detach-pushed" worktree add -q --detach "$AI4/_worktrees/det-ok" HEAD

git init -q --bare "$T/bare-dg.git"
mkdir -p "$AI4/detach-gone"
git -C "$AI4/detach-gone" init -q && echo x > "$AI4/detach-gone/a.txt"
git -C "$AI4/detach-gone" add a.txt && commit "$AI4/detach-gone" init
git -C "$AI4/detach-gone" remote add origin "$T/bare-dg.git"
git -C "$AI4/detach-gone" push -q -u origin HEAD:refs/heads/main 2>/dev/null
git -C "$AI4/detach-gone" checkout -q -b gone-br && echo g > "$AI4/detach-gone/g.txt"
git -C "$AI4/detach-gone" add g.txt && commit "$AI4/detach-gone" "gone commit"
git -C "$AI4/detach-gone" push -q -u origin gone-br 2>/dev/null
git -C "$AI4/detach-gone" push -q origin --delete gone-br 2>/dev/null
git -C "$AI4/detach-gone" fetch -q --prune origin
git -C "$AI4/detach-gone" checkout -q -
git -C "$AI4/detach-gone" worktree add -q --detach "$AI4/_worktrees/det-gone" gone-br
git -C "$AI4/detach-gone" remote set-url origin "https://github.com/acme/detach-gone.git"

# F14 (Finding 6). Non-GitHub remote named 'gitlab' only, fully pushed, active
git init -q --bare "$T/bare-gl.git"
mkdir -p "$AI4/gitlab-only"
git -C "$AI4/gitlab-only" init -q && echo hi > "$AI4/gitlab-only/a.txt"
git -C "$AI4/gitlab-only" add a.txt && commit "$AI4/gitlab-only" init
git -C "$AI4/gitlab-only" remote add gitlab "$T/bare-gl.git"
git -C "$AI4/gitlab-only" push -q -u gitlab HEAD:refs/heads/main 2>/dev/null

# F15 (Finding 7). Standalone clone directly inside _worktrees with unpushed commit
make_gh_repo "$AI4/_worktrees/standalone-wt" "$T/bare-swt.git" "acme/standalone-wt"
echo "local" > "$AI4/_worktrees/standalone-wt/local.txt"
git -C "$AI4/_worktrees/standalone-wt" add local.txt && commit "$AI4/_worktrees/standalone-wt" "unpushed standalone"

# F16 (Finding 8). Bare-repo-with-worktrees layout (.git file -> .bare, worktrees beside it)
make_gh_repo "$T/src-bare-clean" "$T/bare-bwc-rem.git" "acme/bare-wt-clean"
mkdir -p "$AI4/bare-wt-clean"
git clone -q --bare "$T/bare-bwc-rem.git" "$AI4/bare-wt-clean/.bare"
echo "gitdir: ./.bare" > "$AI4/bare-wt-clean/.git"
git -C "$AI4/bare-wt-clean" config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*"
git -C "$AI4/bare-wt-clean" fetch -q origin
git -C "$AI4/bare-wt-clean" remote set-url origin "https://github.com/acme/bare-wt-clean.git"
git -C "$AI4/bare-wt-clean" worktree add -q "$AI4/bare-wt-clean/main" main

make_gh_repo "$T/src-bare-leak" "$T/bare-bwl-rem.git" "acme/bare-wt-leak"
echo "S=1" > "$T/src-bare-leak/.env"
git -C "$T/src-bare-leak" add .env && commit "$T/src-bare-leak" "add env"
git -C "$T/src-bare-leak" rm -q .env && commit "$T/src-bare-leak" "rm env"
git -C "$T/src-bare-leak" push -q "$T/bare-bwl-rem.git" HEAD:refs/heads/main 2>/dev/null
mkdir -p "$AI4/bare-wt-leak"
git clone -q --bare "$T/bare-bwl-rem.git" "$AI4/bare-wt-leak/.bare"
echo "gitdir: ./.bare" > "$AI4/bare-wt-leak/.git"
git -C "$AI4/bare-wt-leak" config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*"
git -C "$AI4/bare-wt-leak" fetch -q origin
git -C "$AI4/bare-wt-leak" remote set-url origin "https://github.com/acme/bare-wt-leak.git"
git -C "$AI4/bare-wt-leak" worktree add -q "$AI4/bare-wt-leak/main" main
printf 'K = "%s"\n' "$FK_OAI" > "$AI4/bare-wt-leak/main/README.md"

# F18 (Finding 10). ssh.github.com accepted; look-alike hosts rejected
make_gh_repo "$AI4/gh-ssh443" "$T/bare-gs443.git" "acme/gh-ssh443"
git -C "$AI4/gh-ssh443" remote set-url origin "ssh://git@ssh.github.com:443/acme/gh-ssh443.git"

make_gh_repo "$AI4/gh-ssh-scp" "$T/bare-gsscp.git" "acme/gh-ssh-scp"
git -C "$AI4/gh-ssh-scp" remote set-url origin "git@ssh.github.com:acme/gh-ssh-scp.git"

make_gh_repo "$AI4/lookalike-ssh1" "$T/bare-ls1.git" "acme/la1"
git -C "$AI4/lookalike-ssh1" remote set-url origin "ssh://git@ssh.github.com.example.org:443/acme/la1.git"

make_gh_repo "$AI4/lookalike-ssh2" "$T/bare-ls2.git" "acme/la2"
git -C "$AI4/lookalike-ssh2" remote set-url origin "git@notssh.github.com:acme/la2.git"

# N4 (Review note 4). SSH host aliases resolved via ssh -G (cached, validated)
make_gh_repo "$AI4/ssh-alias-work" "$T/bare-saw1.git" "acme/ssh-alias-work"
git -C "$AI4/ssh-alias-work" remote set-url origin "git@github-work:acme/ssh-alias-work.git"

make_gh_repo "$AI4/ssh-alias-work2" "$T/bare-saw2.git" "acme/ssh-alias-work2"
git -C "$AI4/ssh-alias-work2" remote set-url origin "git@github-work:acme/ssh-alias-work2.git"

make_gh_repo "$AI4/ssh-alias-443" "$T/bare-sa443.git" "acme/ssh-alias-443"
git -C "$AI4/ssh-alias-443" remote set-url origin "ssh://git@github-alt443/acme/ssh-alias-443.git"

make_gh_repo "$AI4/ssh-alias-nongh" "$T/bare-sangh.git" "acme/ssh-alias-nongh"
git -C "$AI4/ssh-alias-nongh" remote set-url origin "git@not-gh-alias:acme/ssh-alias-nongh.git"

make_gh_repo "$AI4/ssh-bad-host" "$T/bare-sbh.git" "acme/ssh-bad-host"
git -C "$AI4/ssh-bad-host" remote set-url origin "git@-evil:acme/ssh-bad-host.git"

# N5 (Review note 5). Non-ASCII path (café/.env) staged and committed
make_gh_repo "$AI4/cafe-committed" "$T/bare-cc.git" "acme/cafe-committed"
mkdir -p "$AI4/cafe-committed/café"
echo "SECRET=1" > "$AI4/cafe-committed/café/.env"
git -C "$AI4/cafe-committed" add "café/.env" && commit "$AI4/cafe-committed" "add cafe env"
git -C "$AI4/cafe-committed" update-ref refs/remotes/origin/main "$(git -C "$AI4/cafe-committed" rev-parse HEAD)"

make_gh_repo "$AI4/cafe-staged" "$T/bare-cs.git" "acme/cafe-staged"
mkdir -p "$AI4/cafe-staged/café"
echo "SECRET=2" > "$AI4/cafe-staged/café/.env"
git -C "$AI4/cafe-staged" add "café/.env"

OUT4="$T/out4.txt"
HOME="$H4" /bin/bash "$SCRIPT" "$AI4" </dev/null >"$OUT4" 2>&1
REPORT4=$(ls "$AI4"/_maintenance/reports/CLEANUP-*.md 2>/dev/null | head -1)
[ -n "$REPORT4" ] && pass "scenario 4 report written" || { fail "scenario 4 report written"; cat "$OUT4"; exit 1; }

# F1 assertions
grep -q "many-hist-keys: possible key in git history:.*and 3 more" "$REPORT4" && pass "F1: history keys capped at 5 with 'and 3 more'" || fail "F1: history keys capped at 5 with 'and 3 more'"
grep -q "hist-sec-filter: secret file(s) saved in git:.*and 2 more" "$REPORT4" && pass "F1: tracked secret files capped at 3 with 'and 2 more'" || fail "F1: tracked secret files capped at 3 with 'and 2 more'"
grep -q "hist-sec-filter: secret file(s) in git history:.*z1/\.env.*and 1 more" "$REPORT4" && pass "F1: history secret files filtered before cap and show 'and 1 more'" || fail "F1: history secret files filtered before cap and show 'and 1 more'"
grep -q "many-cur-keys: possible key in file:.*and 2 more" "$REPORT4" && pass "F1: current keys capped at 5 with 'and 2 more'" || fail "F1: current keys capped at 5 with 'and 2 more'"

# F2 assertions
grep -q "multi-key-hist: possible key in git history:.*config\.py ($MKH_C1, OpenAI/Anthropic key)" "$REPORT4" && pass "F2: older distinct key in same file (commit 1) listed" || fail "F2: older distinct key in same file (commit 1) listed"
grep -q "multi-key-hist: possible key in git history:.*config\.py ($MKH_C2, OpenAI/Anthropic key)" "$REPORT4" && pass "F2: newer distinct key in same file (commit 2) listed" || fail "F2: newer distinct key in same file (commit 2) listed"
PAIR_CNT=$(grep "multi-key-hist: possible key in git history:" "$REPORT4" | grep -o "pair\.py ($MKH_C1, OpenAI/Anthropic key)" | wc -l | tr -d ' ')
[ "$PAIR_CNT" = 2 ] && pass "F2: two distinct keys on one line both counted" || fail "F2: two distinct keys on one line both counted (got $PAIR_CNT)"
LEAKED4=0
for fk in "$FK_R3_A" "$FK_R3_B" "$FK_R3_L1" "$FK_R3_L2" "$FK_OAI" "$FK_GH" "$FK_PUB" "$FK_UNCOMMITTED"; do
  if grep -qF "$fk" "$REPORT4" "$OUT4" 2>/dev/null; then LEAKED4=1; fi
done
[ "$LEAKED4" = 0 ] && pass "F2: no key value appears in scenario 4 report or output" || fail "F2: no key value appears in scenario 4 report or output"

# F3 assertions
grep -qE '^\| gh-ssh-url \|.*\| GitHub, private or not found \|.*\| GREEN \|$' "$REPORT4" && pass "F3: ssh://git@github.com URL recognized as GitHub" || fail "F3: ssh://git@github.com URL recognized as GitHub"
grep -qE '^\| gh-alias-url \|.*\| GitHub, private or not found \|.*\| GREEN \|$' "$REPORT4" && pass "F3: git@github.com-work alias recognized as GitHub" || fail "F3: git@github.com-work alias recognized as GitHub"
grep -qE '^\| gh-slash-url \|.*\| GitHub, private or not found \|.*\| GREEN \|$' "$REPORT4" && pass "F3: trailing-slash GitHub URL recognized as GitHub" || fail "F3: trailing-slash GitHub URL recognized as GitHub"
grep -qE '^\| gh-userinfo \|.*\| GitHub, private or not found \|.*\| GREEN \|$' "$REPORT4" && pass "F3: GitHub URL with user info recognized as GitHub" || fail "F3: GitHub URL with user info recognized as GitHub"
grep -qF "topsecretpass" "$REPORT4" "$OUT4" 2>/dev/null && fail "F3: user info never printed" || pass "F3: user info never printed"
MERGE_ROWS=$(grep -cE '^\| gh-merge-[ab] \|' "$REPORT4" || true)
[ "$MERGE_ROWS" = 1 ] && pass "F3: clones with different GitHub URL forms merge into one row" || fail "F3: clones with different GitHub URL forms merge into one row (got $MERGE_ROWS)"
grep -qE '^\| gh-pub-alias \|.*\| GitHub, PUBLIC \|.*\| RED \|$' "$REPORT4" && grep -qi "gh-pub-alias.*anyone can read it" "$REPORT4" && pass "F3: public repo via host alias gets public warning" || fail "F3: public repo via host alias gets public warning"
grep -qE '^\| lookalike-gh \|.*\| not GitHub \|.*\| YELLOW \|$' "$REPORT4" && pass "F3: look-alike host github.com.example.org is not GitHub" || fail "F3: look-alike host github.com.example.org is not GitHub"
grep -q "repos/acme/lookalike" "$CURL_LOG" && fail "F3: look-alike host not queried against GitHub API" || pass "F3: look-alike host not queried against GitHub API"

# F4 assertions
grep -qE "^\| myapp \| $TODAY_DATE \|.*\| RED \|$" "$REPORT4" && pass "F4: newest commit across FOLDERS used (not stale _worktrees) and active stays RED" || fail "F4: newest commit across FOLDERS used (not stale _worktrees) and active stays RED"
grep -q "^- .*pri-b (in pri-main):" "$REPORT4" && ! grep -qF "wt-pri" "$REPORT4" && pass "F4: non-worktree folder replaces worktree as clone primary path" || fail "F4: non-worktree folder replaces worktree as clone primary path"

# F5 assertions
grep -qE '^\| color-always \|.*\| RED \|$' "$REPORT4" && has "$REPORT4" "color-always: possible key in file: secret.py:1" "F5: color.ui=always still catches uncommitted key" || fail "F5: color.ui=always still catches uncommitted key"

# F6 assertions
has "$REPORT4" "my config.py ($SH_C, GitHub token)" "F6: spaced filename in history formatted without stray tab"
grep -qF "my config.py (, " "$REPORT4" && fail "F6: no shifted tab fields for spaced filename" || pass "F6: no shifted tab fields for spaced filename"

# F7 assertions
grep -qE '^\| empty-clone \|.*\| 1 \|.*\| YELLOW \|$' "$REPORT4" && has "$REPORT4" "empty-clone: 1 commit(s) not on GitHub yet" "F7: empty bare clone with unpushed commit reports 'not on GitHub yet'" || fail "F7: empty bare clone with unpushed commit reports 'not on GitHub yet'"
grep -q "empty-clone:.*already deleted from GitHub" "$REPORT4" && fail "F7: empty bare clone not reported as already deleted/leftover" || pass "F7: empty bare clone not reported as already deleted/leftover"

# F8 assertions
grep -q "multi-privkey: possible key in git history:.*keys\.txt ($MPK_C1, private key)" "$REPORT4" && pass "F8: older private key commit (commit 1) listed" || fail "F8: older private key commit (commit 1) listed"
grep -q "multi-privkey: possible key in git history:.*keys\.txt ($MPK_C2, private key)" "$REPORT4" && pass "F8: newer private key commit (commit 2) listed" || fail "F8: newer private key commit (commit 2) listed"

# F9 (Finding 1) assertions
grep -qE '^\| id-proj-a \|' "$REPORT4" && grep -qE '^\| id-proj-b \|' "$REPORT4" && pass "F9: two projects with different origins and same extra GitHub remote stay two rows" || fail "F9: two projects with different origins and same extra GitHub remote stay two rows"
grep -qE '^\| pub-origin-priv-backup \|.*\| GitHub, PUBLIC \|' "$REPORT4" && pass "F9: private backup + public origin treated as PUBLIC" || fail "F9: private backup + public origin treated as PUBLIC"
grep -qE '^\| priv-origin-pub-mirror \|.*\| GitHub, PUBLIC \|' "$REPORT4" && pass "F9: private origin + public extra remote treated as PUBLIC" || fail "F9: private origin + public extra remote treated as PUBLIC"
grep -qE '^\| union-clone-[ab] \|.*\| GitHub, PUBLIC \|' "$REPORT4" && pass "F9: grouped clones keep union of GitHub slugs for visibility" || fail "F9: grouped clones keep union of GitHub slugs for visibility"

# F10 (Finding 2) assertions
grep -qE '^\| merge-conflict-key \|.*\| RED \|$' "$REPORT4" && grep -q "merge-conflict-key: possible key in git history:.*conf\.py ($MCK_MERGE, OpenAI/Anthropic key)" "$REPORT4" && pass "F10: key added in merge conflict resolution then deleted is caught" || fail "F10: key added in merge conflict resolution then deleted is caught"
grep -qE '^\| merge-env-hist \|.*\| RED \|$' "$REPORT4" && has "$REPORT4" "merge-env-hist: secret file(s) in git history: .env" "F10: .env added in merge commit then deleted is caught" || fail "F10: .env added in merge commit then deleted is caught"
grep -qE '^\| older-stash-key \|.*\| RED \|$' "$REPORT4" && grep -q "older-stash-key: possible key in git history:.*app\.py.*GitHub token" "$REPORT4" && pass "F10: key in unstaged edit in older stash is caught" || fail "F10: key in unstaged edit in older stash is caught"
grep -qE '^\| stash-u-key \|.*\| RED \|$' "$REPORT4" && grep -q "stash-u-key: possible key in git history:.*untracked_secret\.py.*AWS key" "$REPORT4" && pass "F10: key in untracked file saved with stash -u is caught" || fail "F10: key in untracked file saved with stash -u is caught"
NMO_CNT=$(grep "normal-merge-once: possible key in git history:" "$REPORT4" | grep -o "shared\.py (" | wc -l | tr -d ' ')
[ "$NMO_CNT" = 1 ] && grep -q "normal-merge-once: possible key in git history:.*shared\.py ($NMO_KEY_C, OpenAI/Anthropic key)" "$REPORT4" && pass "F10: normal merge lists key only once" || fail "F10: normal merge lists key only once (got $NMO_CNT)"
LEAKED_F10=0
for fk in "$FK_M1" "$FK_ST_OLD" "$FK_ST_U" "$FK_NM"; do
  if grep -qF "$fk" "$REPORT4" "$OUT4" 2>/dev/null; then LEAKED_F10=1; fi
done
[ "$LEAKED_F10" = 0 ] && pass "F10: no F10 key value appears in report or output" || fail "F10: no F10 key value appears in report or output"

# F11a (Finding 3) assertions
grep -qE '^\| tag-branch-clash \|.*\| 1 \|.*\| YELLOW \|$' "$REPORT4" && has "$REPORT4" "tag-branch-clash: 1 commit(s) not on GitHub yet" "F11: branch and tag both named release counts 1 unpushed" || fail "F11: branch and tag both named release counts 1 unpushed"

# F12 (Finding 4) assertions
grep -qE '^\| detach-unpushed \|.*\| 1 \|.*\| YELLOW \|$' "$REPORT4" && pass "F12: detached worktree with 1 local commit counts 1" || fail "F12: detached worktree with 1 local commit counts 1"
grep -qE '^\| detach-pushed \|.*\| 0 \|.*\| GREEN \|$' "$REPORT4" && pass "F12: detached worktree on pushed commit counts 0" || fail "F12: detached worktree on pushed commit counts 0"
grep -qE '^\| detach-gone \|.*\| 0 \(\+1 leftover\) \|.*\| GREEN \|$' "$REPORT4" && pass "F12: detached worktree on [gone] leftover stays leftover, not unpushed" || fail "F12: detached worktree on [gone] leftover stays leftover, not unpushed"

# F14 (Finding 6) assertions
grep -qE '^\| gitlab-only \|.*\| not GitHub \|.*\| 0 \|.*\| YELLOW \|$' "$REPORT4" && pass "F14: non-GitHub remote named gitlab shows not GitHub and YELLOW" || fail "F14: non-GitHub remote named gitlab shows not GitHub and YELLOW"
grep -q "gitlab-only: worked on this week but not backed up" "$REPORT4" && fail "F14: gitlab-only never shows RED not backed up" || pass "F14: gitlab-only never shows RED not backed up"

# F15 (Finding 7) assertions
grep -qE '^\| _worktrees/standalone-wt \|.*\| 1 \|.*\| YELLOW \|$' "$REPORT4" && pass "F15: standalone clone directly inside _worktrees appears with 1 unpushed" || fail "F15: standalone clone directly inside _worktrees appears with 1 unpushed"

# F16 (Finding 8) assertions
grep -qE '^\| bare-wt-clean \|.*\| GREEN \|$' "$REPORT4" && ! grep -q "bare-wt-clean: couldn't finish the key check" "$REPORT4" && pass "F16: bare-with-worktrees layout stays GREEN without false key-check error" || fail "F16: bare-with-worktrees layout stays GREEN without false key-check error"
grep -qE '^\| bare-wt-leak \|.*\| RED \|$' "$REPORT4" && has "$REPORT4" "bare-wt-leak: secret file(s) in git history: .env" "F16: bare-with-worktrees still scans history" && grep -q "bare-wt-leak.*README\.md:1" "$REPORT4" && ! grep -q "bare-wt-leak: couldn't finish the key check" "$REPORT4" && pass "F16: bare-with-worktrees checks worktrees without false key-check error" || fail "F16: bare-with-worktrees checks worktrees without false key-check error"

# F17 (Finding 9) assertions
grep -q -- '-L' "$CURL_ARGS_LOG" && grep -q -- '--max-redirs' "$CURL_ARGS_LOG" && grep -q -- '--proto-redir =https' "$CURL_ARGS_LOG" && pass "F17: GitHub visibility curl uses -L, --max-redirs, and --proto-redir =https" || fail "F17: GitHub visibility curl uses -L, --max-redirs, and --proto-redir =https"

# F18 (Finding 10) assertions
grep -qE '^\| gh-ssh443 \|.*\| GitHub, private or not found \|.*\| GREEN \|$' "$REPORT4" && pass "F18: ssh://git@ssh.github.com:443 accepted as GitHub" || fail "F18: ssh://git@ssh.github.com:443 accepted as GitHub"
grep -qE '^\| gh-ssh-scp \|.*\| GitHub, private or not found \|.*\| GREEN \|$' "$REPORT4" && pass "F18: git@ssh.github.com: scp style accepted as GitHub" || fail "F18: git@ssh.github.com: scp style accepted as GitHub"
grep -qE '^\| lookalike-ssh1 \|.*\| not GitHub \|.*\| YELLOW \|$' "$REPORT4" && ! grep -q "repos/acme/la1" "$CURL_LOG" && pass "F18: ssh.github.com.example.org rejected as not GitHub" || fail "F18: ssh.github.com.example.org rejected as not GitHub"
grep -qE '^\| lookalike-ssh2 \|.*\| not GitHub \|.*\| YELLOW \|$' "$REPORT4" && ! grep -q "repos/acme/la2" "$CURL_LOG" && pass "F18: notssh.github.com rejected as not GitHub" || fail "F18: notssh.github.com rejected as not GitHub"

# N4 (Review note 4) assertions
grep -qE '^\| ssh-alias-work \|.*\| GitHub, private or not found \|.*\| GREEN \|$' "$REPORT4" && pass "N4: ssh host alias github-work resolved to github.com" || fail "N4: ssh host alias github-work resolved to github.com"
grep -qE '^\| ssh-alias-work2 \|.*\| GitHub, private or not found \|.*\| GREEN \|$' "$REPORT4" && pass "N4: second repo using github-work also recognized as GitHub" || fail "N4: second repo using github-work also recognized as GitHub"
GW_SSH_CALLS=$(grep -cxF "github-work" "$SSH_LOG" || true)
[ "$GW_SSH_CALLS" = 1 ] && pass "N4: ssh -G called once per unique host" || fail "N4: ssh -G called once per unique host (got $GW_SSH_CALLS)"
grep -qE '^\| ssh-alias-443 \|.*\| GitHub, private or not found \|.*\| GREEN \|$' "$REPORT4" && pass "N4: ssh:// alias resolving to ssh.github.com recognized as GitHub" || fail "N4: ssh:// alias resolving to ssh.github.com recognized as GitHub"
grep -qE '^\| ssh-alias-nongh \|.*\| not GitHub \|.*\| YELLOW \|$' "$REPORT4" && pass "N4: ssh alias resolving to non-GitHub stays not GitHub" || fail "N4: ssh alias resolving to non-GitHub stays not GitHub"
grep -qE '^\| ssh-bad-host \|.*\| not GitHub \|.*\| YELLOW \|$' "$REPORT4" && ! grep -qF -- "-evil" "$SSH_LOG" && pass "N4: host starting with dash never passed to ssh" || fail "N4: host starting with dash never passed to ssh"

# N5 (Review note 5) assertions
grep -qE '^\| cafe-committed \|.*\| RED \|$' "$REPORT4" && has "$REPORT4" "cafe-committed: secret file(s) saved in git: café/.env" "N5: committed café/.env reported as tracked secret file" || fail "N5: committed café/.env reported as tracked secret file"
grep -qE '^\| cafe-staged \|.*\| RED \|$' "$REPORT4" && has "$REPORT4" "cafe-staged: secret file(s) saved in git: café/.env" "N5: staged café/.env reported as tracked secret file" || fail "N5: staged café/.env reported as tracked secret file"

# --- Scenario 5 (Finding 5): AI folder whose own name contains " | ", plus pipe in project name ---
H5="$T/home5"; AI5="$H5/AI | Stuff"
mkdir -p "$H5/Downloads" "$H5/.Trash" "$AI5"
make_gh_repo "$AI5/a-pipe" "$T/bare-pa.git" "acme/pipe-shared"
git clone -q "$T/bare-pa.git" "$AI5/pipe | b"
git -C "$AI5/pipe | b" remote set-url origin "https://github.com/acme/pipe-shared.git"
make_gh_repo "$AI5/only | pipe" "$T/bare-op.git" "acme/only-pipe"
OUT5="$T/out5.txt"
HOME="$H5" /bin/bash "$SCRIPT" "$AI5" </dev/null >"$OUT5" 2>&1
REPORT5=$(ls "$AI5"/_maintenance/reports/CLEANUP-*.md 2>/dev/null | head -1)
[ -n "$REPORT5" ] && grep -qE '^\| a-pipe \|.*\| GREEN \|$' "$REPORT5" && pass "F13: AI folder with ' | ' in name handles clone records cleanly" || fail "F13: AI folder with ' | ' in name handles clone records cleanly"
grep -qF '| only \| pipe |' "$REPORT5" && grep -qE '^\| only \\\| pipe \|.*\| GREEN \|$' "$REPORT5" && pass "F13: pipe in project name is escaped in report table row" || fail "F13: pipe in project name is escaped in report table row"

# --- Scenario 6 (Review notes 1, 2, 3): Symlinked AI folder, public-repo push state & Next priority, sibling linked worktree ---
H6="$T/home6"; AI6_REAL="$T/ai6-real"; AI6="$H6/AI-Link"
mkdir -p "$H6/Downloads" "$H6/.Trash" "$AI6_REAL"
ln -s "$AI6_REAL" "$AI6"

FK_N2_U="sk-""UnpushedPub1111111""AaBbCcDdEeFf11"
FK_N2_S="ghp_""StashedPubKey123456""7890abcdef1234567"
FK_N2_P="AIza""SyPushedPubKey""-HjGw7ISLn_3namBGewQe"

# N1 + N3: main repo myapp with sibling linked worktree feature-x inside symlinked AI folder
make_gh_repo "$AI6_REAL/myapp" "$T/bare-n3.git" "acme/n3-myapp"
git -C "$AI6_REAL/myapp" worktree add -q -b feat-x "$AI6_REAL/feature-x"

# N2a: public repo with a key ONLY in an uncommitted edit (named a-pub-uncommitted to sort before z-pub-pushed)
make_gh_repo "$AI6_REAL/a-pub-uncommitted" "$T/bare-n2u.git" "acme/pub-uncommitted"
printf 'TOKEN = ""\n' > "$AI6_REAL/a-pub-uncommitted/app.py"
git -C "$AI6_REAL/a-pub-uncommitted" add app.py && commit "$AI6_REAL/a-pub-uncommitted" "init clean"
git -C "$AI6_REAL/a-pub-uncommitted" update-ref refs/remotes/origin/main "$(git -C "$AI6_REAL/a-pub-uncommitted" rev-parse HEAD)"
printf 'TOKEN = "%s"\n' "$FK_N2_U" > "$AI6_REAL/a-pub-uncommitted/app.py"

# N2b: public repo with a key ONLY in a stash
make_gh_repo "$AI6_REAL/pub-stash" "$T/bare-n2s.git" "acme/pub-stash"
printf 'GH = ""\n' > "$AI6_REAL/pub-stash/secret.py"
git -C "$AI6_REAL/pub-stash" add secret.py && commit "$AI6_REAL/pub-stash" "init clean"
git -C "$AI6_REAL/pub-stash" update-ref refs/remotes/origin/main "$(git -C "$AI6_REAL/pub-stash" rev-parse HEAD)"
printf 'GH = "%s"\n' "$FK_N2_S" > "$AI6_REAL/pub-stash/secret.py"
git -C "$AI6_REAL/pub-stash" -c user.name=t -c user.email=t@t.invalid stash push -q -m "key-in-stash"

# N2c: public repo with a pushed key
make_gh_repo "$AI6_REAL/z-pub-pushed" "$T/bare-n2p.git" "acme/pub-pushed"
printf 'G = "%s"\n' "$FK_N2_P" > "$AI6_REAL/z-pub-pushed/keys.py"
git -C "$AI6_REAL/z-pub-pushed" add keys.py && commit "$AI6_REAL/z-pub-pushed" "push key"
git -C "$AI6_REAL/z-pub-pushed" update-ref refs/remotes/origin/main "$(git -C "$AI6_REAL/z-pub-pushed" rev-parse HEAD)"

# E1: key pushed on a branch whose remote ref is later pruned -> maybe, not local
FK_E_PRUNED="sk-""PrunedBranch111111""AaBbCcDdEeFf11"
FK_E_TAG="ghp_""TagOnlyKey12345678""90abcdef12345678"
FK_E_MOVED="AIza""SyMovedPubKey1""-HjGw7ISLn_3namBGewQe"
FK_E_EDITED="sk-""EditedLineKey11111""XxYyZz22222222"
FK_E_STASHU="AKIA""PUBSTASHUNTRK1""23"
FK_E_NORREF="sk-""NoRemoteRefs111111""QqWwEeRrTtYy11"
FK_E_STDEL="sk-""StashDelBr11111111""AaBbCcDdEeFf11"
FK_E_RESET="ghp_""ResetRewriteKey1234""567890abcdef12345"

make_gh_repo "$AI6_REAL/pub-pruned-key" "$T/bare-epk.git" "acme/pub-pruned-key"
git -C "$AI6_REAL/pub-pruned-key" checkout -q -b old-feat
printf 'K = "%s"\n' "$FK_E_PRUNED" > "$AI6_REAL/pub-pruned-key/leaked.py"
git -C "$AI6_REAL/pub-pruned-key" add leaked.py && commit "$AI6_REAL/pub-pruned-key" "key on pruned branch"
git -C "$AI6_REAL/pub-pruned-key" push -q "$T/bare-epk.git" HEAD:refs/heads/old-feat 2>/dev/null
git -C "$AI6_REAL/pub-pruned-key" push -q "$T/bare-epk.git" --delete old-feat 2>/dev/null
git -C "$AI6_REAL/pub-pruned-key" checkout -q -

# E2: commit reachable only from a tag -> maybe
make_gh_repo "$AI6_REAL/pub-tag-only" "$T/bare-eto.git" "acme/pub-tag-only"
git -C "$AI6_REAL/pub-tag-only" checkout -q -b tmp-tag
printf 'GH = "%s"\n' "$FK_E_TAG" > "$AI6_REAL/pub-tag-only/tag_secret.py"
git -C "$AI6_REAL/pub-tag-only" add tag_secret.py && commit "$AI6_REAL/pub-tag-only" "tag secret"
git -C "$AI6_REAL/pub-tag-only" tag v0.1-leak
git -C "$AI6_REAL/pub-tag-only" checkout -q -
git -C "$AI6_REAL/pub-tag-only" branch -q -D tmp-tag

# E3: renamed variable and moved file around an already pushed key -> pub
make_gh_repo "$AI6_REAL/pub-moved-key" "$T/bare-emk.git" "acme/pub-moved-key"
printf 'OLD_VAR = "%s"\n' "$FK_E_MOVED" > "$AI6_REAL/pub-moved-key/old.py"
git -C "$AI6_REAL/pub-moved-key" add old.py && commit "$AI6_REAL/pub-moved-key" "push old"
git -C "$AI6_REAL/pub-moved-key" update-ref refs/remotes/origin/main "$(git -C "$AI6_REAL/pub-moved-key" rev-parse HEAD)"
git -C "$AI6_REAL/pub-moved-key" rm -q old.py
printf 'NEW_VAR = "%s"\n' "$FK_E_MOVED" > "$AI6_REAL/pub-moved-key/new.py"
git -C "$AI6_REAL/pub-moved-key" add new.py

# E4: pushed key whose line is edited in an unpushed commit -> listed once, pub
make_gh_repo "$AI6_REAL/pub-edited-line" "$T/bare-eel.git" "acme/pub-edited-line"
printf 'KEY = "%s" # v1\n' "$FK_E_EDITED" > "$AI6_REAL/pub-edited-line/app.py"
git -C "$AI6_REAL/pub-edited-line" add app.py && commit "$AI6_REAL/pub-edited-line" "push key v1"
git -C "$AI6_REAL/pub-edited-line" update-ref refs/remotes/origin/main "$(git -C "$AI6_REAL/pub-edited-line" rev-parse HEAD)"
printf 'KEY = "%s" # v2\n' "$FK_E_EDITED" > "$AI6_REAL/pub-edited-line/app.py"
git -C "$AI6_REAL/pub-edited-line" add app.py && commit "$AI6_REAL/pub-edited-line" "edit line v2"

# E5: key only in a stash -u (untracked parent) -> maybe
make_gh_repo "$AI6_REAL/pub-stash-u" "$T/bare-esu.git" "acme/pub-stash-u"
printf 'AWS = "%s"\n' "$FK_E_STASHU" > "$AI6_REAL/pub-stash-u/untracked.py"
git -C "$AI6_REAL/pub-stash-u" -c user.name=t -c user.email=t@t.invalid stash push -q -u -m "untracked-pub-stash"

# E6: pushed .env -> pub
make_gh_repo "$AI6_REAL/pub-env-pushed" "$T/bare-eep.git" "acme/pub-env-pushed"
echo "SECRET=1" > "$AI6_REAL/pub-env-pushed/.env"
git -C "$AI6_REAL/pub-env-pushed" add .env && commit "$AI6_REAL/pub-env-pushed" "push env"
git -C "$AI6_REAL/pub-env-pushed" update-ref refs/remotes/origin/main "$(git -C "$AI6_REAL/pub-env-pushed" rev-parse HEAD)"

# E7: staged-only .env -> maybe
make_gh_repo "$AI6_REAL/pub-env-staged" "$T/bare-ees.git" "acme/pub-env-staged"
echo "SECRET=2" > "$AI6_REAL/pub-env-staged/.env"
git -C "$AI6_REAL/pub-env-staged" add .env

# E8: .env pushed then removed then tracked again -> pub
make_gh_repo "$AI6_REAL/pub-env-readded" "$T/bare-eer.git" "acme/pub-env-readded"
echo "SECRET=3" > "$AI6_REAL/pub-env-readded/.env"
git -C "$AI6_REAL/pub-env-readded" add .env && commit "$AI6_REAL/pub-env-readded" "push env"
git -C "$AI6_REAL/pub-env-readded" rm -q .env && commit "$AI6_REAL/pub-env-readded" "rm env"
git -C "$AI6_REAL/pub-env-readded" update-ref refs/remotes/origin/main "$(git -C "$AI6_REAL/pub-env-readded" rev-parse HEAD)"
echo "SECRET=4" > "$AI6_REAL/pub-env-readded/.env"
git -C "$AI6_REAL/pub-env-readded" add .env

# E9: public repo with no remote-tracking refs -> maybe
mkdir -p "$AI6_REAL/pub-no-rrefs"
git -C "$AI6_REAL/pub-no-rrefs" init -q
echo "hi" > "$AI6_REAL/pub-no-rrefs/README.md"
git -C "$AI6_REAL/pub-no-rrefs" add README.md && commit "$AI6_REAL/pub-no-rrefs" "init"
git -C "$AI6_REAL/pub-no-rrefs" remote add origin "https://github.com/acme/pub-no-rrefs.git"
printf 'K = "%s"\n' "$FK_E_NORREF" > "$AI6_REAL/pub-no-rrefs/README.md"

# E10: two bare-repo worktrees outside AI folder with different names, plus two with colliding names
mkdir -p "$T/ext-bare" "$T/dup1" "$T/dup2"
make_gh_repo "$T/src-alpha" "$T/ext-bare/alpha.git" "acme/alpha-bare"
git -C "$T/ext-bare/alpha.git" worktree add -q -b wt-a "$AI6_REAL/_worktrees/wt-alpha" main
make_gh_repo "$T/src-beta" "$T/ext-bare/beta.git" "acme/beta-bare"
git -C "$T/ext-bare/beta.git" worktree add -q -b wt-b "$AI6_REAL/_worktrees/wt-beta" main

make_gh_repo "$T/src-same1" "$T/dup1/same.git" "acme/same-bare-1"
git -C "$T/dup1/same.git" worktree add -q -b wt-s1 "$AI6_REAL/_worktrees/dup-a" main
make_gh_repo "$T/src-same2" "$T/dup2/same.git" "acme/same-bare-2"
git -C "$T/dup2/same.git" worktree add -q -b wt-s2 "$AI6_REAL/_worktrees/dup-b" main

# E13: one private key pushed, a different one only in an uncommitted edit; and a repo whose only private key is uncommitted
for r in pub-pk-two pub-pk-new; do
  make_gh_repo "$AI6_REAL/$r" "$T/bare-e13-$r.git" "acme/$r"
  printf 'notes\n' > "$AI6_REAL/$r/new.txt"
  git -C "$AI6_REAL/$r" add new.txt
  [ "$r" = pub-pk-two ] && printf '%s\nold\n%s\n' "$FK_PK_HDR" "$FK_PK_FTR" > "$AI6_REAL/$r/old.txt" && git -C "$AI6_REAL/$r" add old.txt
  commit "$AI6_REAL/$r" "init"
  git -C "$AI6_REAL/$r" update-ref refs/remotes/origin/main "$(git -C "$AI6_REAL/$r" rev-parse HEAD)"
  printf '%s\nnew\n%s\n' "$FK_PK_HDR" "$FK_PK_FTR" > "$AI6_REAL/$r/new.txt"
done

# E14: unborn HEAD + public remote + refs/remotes/origin/main holding pushed .env + staged .env -> pub
make_gh_repo "$T/src-unborn" "$T/bare-unborn.git" "acme/pub-unborn-env"
echo "SECRET=unborn" > "$T/src-unborn/.env"
git -C "$T/src-unborn" add .env && commit "$T/src-unborn" "push env"
git -C "$T/src-unborn" push -q "$T/bare-unborn.git" HEAD:refs/heads/main 2>/dev/null
mkdir -p "$AI6_REAL/pub-unborn-env"
git -C "$AI6_REAL/pub-unborn-env" init -q
git -C "$AI6_REAL/pub-unborn-env" remote add origin "$T/bare-unborn.git"
git -C "$AI6_REAL/pub-unborn-env" fetch -q origin
git -C "$AI6_REAL/pub-unborn-env" remote set-url origin "https://github.com/acme/pub-unborn-env.git"
echo "SECRET=unborn" > "$AI6_REAL/pub-unborn-env/.env"
git -C "$AI6_REAL/pub-unborn-env" add .env

# E15: key pushed on a branch, stash on top, then branch and its remote ref deleted -> maybe
make_gh_repo "$AI6_REAL/pub-stash-delbr" "$T/bare-esdb.git" "acme/pub-stash-delbr"
git -C "$AI6_REAL/pub-stash-delbr" checkout -q -b feat-stash
printf 'K = "%s"\n' "$FK_E_STDEL" > "$AI6_REAL/pub-stash-delbr/s.py"
git -C "$AI6_REAL/pub-stash-delbr" add s.py && commit "$AI6_REAL/pub-stash-delbr" "push key on branch"
git -C "$AI6_REAL/pub-stash-delbr" push -q "$T/bare-esdb.git" HEAD:refs/heads/feat-stash 2>/dev/null
git -C "$AI6_REAL/pub-stash-delbr" update-ref refs/remotes/origin/feat-stash "$(git -C "$AI6_REAL/pub-stash-delbr" rev-parse HEAD)"
echo "wip" >> "$AI6_REAL/pub-stash-delbr/README.md"
git -C "$AI6_REAL/pub-stash-delbr" -c user.name=t -c user.email=t@t.invalid stash push -q -m "on top of pushed key"
git -C "$AI6_REAL/pub-stash-delbr" checkout -q -
git -C "$AI6_REAL/pub-stash-delbr" branch -q -D feat-stash
git -C "$AI6_REAL/pub-stash-delbr" update-ref -d refs/remotes/origin/feat-stash

# E16: key pushed, then git reset --soft and remote ref rewritten so key is only in working file -> maybe
make_gh_repo "$AI6_REAL/pub-reset-rewritten" "$T/bare-errw.git" "acme/pub-reset-rewritten"
ERRW_BASE=$(git -C "$AI6_REAL/pub-reset-rewritten" rev-parse HEAD)
printf 'TOKEN = "%s"\n' "$FK_E_RESET" > "$AI6_REAL/pub-reset-rewritten/app.py"
git -C "$AI6_REAL/pub-reset-rewritten" add app.py && commit "$AI6_REAL/pub-reset-rewritten" "push key"
git -C "$AI6_REAL/pub-reset-rewritten" update-ref refs/remotes/origin/main "$(git -C "$AI6_REAL/pub-reset-rewritten" rev-parse HEAD)"
git -C "$AI6_REAL/pub-reset-rewritten" reset --soft "$ERRW_BASE"
git -C "$AI6_REAL/pub-reset-rewritten" update-ref refs/remotes/origin/main "$ERRW_BASE"

# E11: 1,500 remote-tracking refs + several test-file keys
make_gh_repo "$AI6_REAL/pub-many-refs" "$T/bare-emr.git" "acme/pub-many-refs"
mkdir -p "$AI6_REAL/pub-many-refs/tests"
for n in 1 2 3 4 5; do
  printf 'FAKE = "%s%s"\n' "$FK_OAI" "$n" > "$AI6_REAL/pub-many-refs/tests/test_$n.py"
done
git -C "$AI6_REAL/pub-many-refs" add . && commit "$AI6_REAL/pub-many-refs" "add test keys"
MR_HEAD=$(git -C "$AI6_REAL/pub-many-refs" rev-parse HEAD)
{
  printf 'update refs/remotes/origin/main %s\n' "$MR_HEAD"
  i=1
  while [ "$i" -le 1500 ]; do
    printf 'create refs/remotes/origin/br-%04d %s\n' "$i" "$MR_HEAD"
    i=$((i + 1))
  done
} | git -C "$AI6_REAL/pub-many-refs" update-ref --stdin

OUT6="$T/out6.txt"
S6_START=$(date +%s)
HOME="$H6" /bin/bash "$SCRIPT" "$AI6" </dev/null >"$OUT6" 2>&1
S6_ELAPSED=$(( $(date +%s) - S6_START ))
REPORT6=$(ls "$AI6"/_maintenance/reports/CLEANUP-*.md 2>/dev/null | head -1)
[ -n "$REPORT6" ] && pass "scenario 6 report written" || { fail "scenario 6 report written"; cat "$OUT6"; exit 1; }

# N1 assertions: symlinked AI folder discovers projects and keeps relative display paths
grep -qE '^\| myapp \|.*\| GREEN \|$' "$REPORT6" && pass "N1: symlinked AI folder discovers git project with relative path" || fail "N1: symlinked AI folder discovers git project with relative path"

# N3 assertions: sibling linked worktree merges into one row named myapp
N3_ROWS=$(grep -cE '^\| (myapp|feature-x) \|' "$REPORT6" || true)
[ "$N3_ROWS" = 1 ] && grep -qE '^\| myapp \|' "$REPORT6" && ! grep -qE '^\| feature-x \|' "$REPORT6" && pass "N3: main repo myapp with sibling linked worktree feature-x makes one row named myapp" || fail "N3: main repo myapp with sibling linked worktree feature-x makes one row named myapp (rows=$N3_ROWS)"

# N2 assertions: two-state public wording (pub=110, maybe=112); never "not pushed yet"; Next picks pub over maybe
MAYBE_MSG=" (public repo — may already have been pushed: treat it as exposed, and do not push it)"
grep -qF "not pushed yet" "$REPORT6" && fail "N2: 'not pushed yet' appears nowhere in report" || pass "N2: 'not pushed yet' appears nowhere in report"
grep -qE '^\| a-pub-uncommitted \|.*\| GitHub, PUBLIC \|.*\| RED \|$' "$REPORT6" && grep -qF "$MAYBE_MSG" <(grep "a-pub-uncommitted:" "$REPORT6") && ! grep -qi "a-pub-uncommitted:.*anyone can read it" "$REPORT6" && pass "N2: public repo uncommitted key is maybe (not anyone can read it)" || fail "N2: public repo uncommitted key is maybe (not anyone can read it)"
grep -qF "Remove the key from the file and replace (rotate) it (10 min)" <(grep "a-pub-uncommitted:" "$REPORT6") && ! grep -qF "if it was ever committed or shared" <(grep "a-pub-uncommitted:" "$REPORT6") && pass "N2: public current-file key says to rotate unconditionally" || fail "N2: public current-file key says to rotate unconditionally"
grep -qF "Remove the key from the file and replace (rotate) it if it was ever committed or shared (10 min)" <(grep "uncommitted-key:" "$REPORT2") && pass "N2: private current-file key keeps conditional rotate wording" || fail "N2: private current-file key keeps conditional rotate wording"
grep -qE '^\| pub-stash \|.*\| GitHub, PUBLIC \|.*\| RED \|$' "$REPORT6" && grep -qF "$MAYBE_MSG" <(grep "pub-stash:" "$REPORT6") && ! grep -qi "pub-stash:.*anyone can read it" "$REPORT6" && pass "N2: public repo stashed key is maybe (not anyone can read it)" || fail "N2: public repo stashed key is maybe (not anyone can read it)"
grep -qE '^\| z-pub-pushed \|.*\| GitHub, PUBLIC \|.*\| RED \|$' "$REPORT6" && grep -qi "z-pub-pushed:.*anyone can read it" "$REPORT6" && pass "N2: public repo pushed key says anyone can read it" || fail "N2: public repo pushed key says anyone can read it"
grep -qE '^\*\*.*Next:.*(z-pub-pushed|pub-moved-key|pub-edited-line|pub-env-pushed|pub-env-readded|pub-pk-two|pub-unborn-env)' "$REPORT6" && ! grep -qE '^\*\*.*Next:.*a-pub-uncommitted' "$REPORT6" && pass "N2: Next picks priority-110 pub exposure over priority-112 maybe (a-pub-uncommitted)" || fail "N2: Next picks priority-110 pub exposure over priority-112 maybe (a-pub-uncommitted)"

# E assertions: two-state public exposure, dedup, tracked+history secret file, bare worktree names, 1500 refs, no sha256
has "$REPORT6" "pub-pruned-key: possible key in git history: leaked.py" "E1: pruned-branch key reported"
grep -qF "pub-pruned-key:" "$REPORT6" && grep -qF "$MAYBE_MSG" <(grep "pub-pruned-key:" "$REPORT6") && ! grep -qF "not pushed yet" "$REPORT6" && pass "E1: key on pruned remote branch is maybe" || fail "E1: key on pruned remote branch is maybe"

grep -qF "pub-tag-only:" "$REPORT6" && grep -qF "$MAYBE_MSG" <(grep "pub-tag-only:" "$REPORT6") && ! grep -qF "not pushed yet" "$REPORT6" && pass "E2: key reachable only from tag is maybe" || fail "E2: key reachable only from tag is maybe"

grep -q "pub-moved-key: possible key in file: new\.py:1.* (public repo — anyone can read it)" "$REPORT6" && ! grep -qF "not pushed yet" "$REPORT6" && ! grep -qF "may already have been pushed" <(grep "pub-moved-key:" "$REPORT6") && pass "E3: renamed variable and moved file around pushed key is pub" || fail "E3: renamed variable and moved file around pushed key is pub"

PEL_HIST=$(grep -c "pub-edited-line: possible key in git history:" "$REPORT6" || true)
PEL_ITEMS=$(grep "pub-edited-line: possible key in git history:" "$REPORT6" | grep -o "app\.py (" | wc -l | tr -d ' ')
[ "$PEL_HIST" = 1 ] && [ "$PEL_ITEMS" = 1 ] && grep -qF " (public repo — anyone can read it)" <(grep "pub-edited-line: possible key in git history:" "$REPORT6") && ! grep -qF "not pushed yet" "$REPORT6" && ! grep -qF "may already have been pushed" <(grep "pub-edited-line:" "$REPORT6") && pass "E4: pushed key edited in unpushed commit listed once as pub" || fail "E4: pushed key edited in unpushed commit listed once as pub (lines=$PEL_HIST items=$PEL_ITEMS)"

grep -qF "$MAYBE_MSG" <(grep "pub-stash-u:" "$REPORT6") && ! grep -qF "not pushed yet" "$REPORT6" && pass "E5: key only in stash -u (untracked parent) is maybe" || fail "E5: key only in stash -u (untracked parent) is maybe"

grep -qF "pub-env-pushed: secret file(s) saved in git: .env (public repo — anyone can read it)" "$REPORT6" && pass "E6: pushed .env is pub" || fail "E6: pushed .env is pub"

grep -qF "pub-env-staged: secret file(s) saved in git: .env$MAYBE_MSG" "$REPORT6" && ! grep -qF "not pushed yet" "$REPORT6" && pass "E7: staged-only .env is maybe" || fail "E7: staged-only .env is maybe"

grep -qF "pub-env-readded: secret file(s) saved in git: .env (public repo — anyone can read it)" "$REPORT6" && ! grep -qF "not pushed yet" "$REPORT6" && ! grep -qF "secret file(s) in git history" <(grep "pub-env-readded:" "$REPORT6") && pass "E8: .env pushed then removed then tracked again is pub" || fail "E8: .env pushed then removed then tracked again is pub"

grep -qF "$MAYBE_MSG" <(grep "pub-no-rrefs:" "$REPORT6") && ! grep -qF "not pushed yet" "$REPORT6" && pass "E9: public repo with no remote-tracking refs is maybe" || fail "E9: public repo with no remote-tracking refs is maybe"

grep -qE '^\| alpha \(worktree\) \|' "$REPORT6" && grep -qE '^\| beta \(worktree\) \|' "$REPORT6" && ! grep -qF "ext-bare (worktree)" "$REPORT6" && pass "E10a: two bare-repo worktrees use their own names without .git" || fail "E10a: two bare-repo worktrees use their own names without .git"
grep -qE '^\| _worktrees/dup-a \|' "$REPORT6" && grep -qE '^\| _worktrees/dup-b \|' "$REPORT6" && ! grep -qF "same (worktree)" "$REPORT6" && pass "E10b: colliding project names fall back to path relative to AI folder" || fail "E10b: colliding project names fall back to path relative to AI folder"

grep "pub-pk-two:.*new.txt:1 (private key)" "$REPORT6" | grep -qF "$MAYBE_MSG" && grep "pub-pk-two:.*old.txt:1 (private key)" "$REPORT6" | grep -q "anyone can read it" && pass "E13: a new private key is not called public because another one was pushed" || fail "E13: a new private key is not called public because another one was pushed"
grep "pub-pk-new:.*new.txt:1 (private key)" "$REPORT6" | grep -qF "$MAYBE_MSG" && ! grep -qF "not pushed yet" "$REPORT6" && pass "E13: the only private key, uncommitted, is maybe" || fail "E13: the only private key, uncommitted, is maybe"
grep -qF "pub-unborn-env: secret file(s) saved in git: .env (public repo — anyone can read it)" "$REPORT6" && pass "E14: unborn HEAD with remote-tracking ref holding pushed .env says anyone can read it" || fail "E14: unborn HEAD with remote-tracking ref holding pushed .env says anyone can read it"
grep -q "pub-stash-delbr: possible key in git history:.*s\.py" "$REPORT6" && grep -qF "$MAYBE_MSG" <(grep "pub-stash-delbr:" "$REPORT6") && ! grep -qF "not pushed yet" "$REPORT6" && pass "E15: pushed branch + stash on top + branch and remote ref deleted is maybe" || fail "E15: pushed branch + stash on top + branch and remote ref deleted is maybe"
grep -q "pub-reset-rewritten: possible key in file: app\.py:1" "$REPORT6" && grep -qF "$MAYBE_MSG" <(grep "pub-reset-rewritten:" "$REPORT6") && grep -qF "Remove the key from the file and replace (rotate) it (10 min)" <(grep "pub-reset-rewritten:" "$REPORT6") && ! grep -qF "not pushed yet" "$REPORT6" && pass "E16: pushed key reset --soft and remote ref rewritten is maybe" || fail "E16: pushed key reset --soft and remote ref rewritten is maybe"
grep -qE '^\| pub-many-refs \|.*\| GitHub, PUBLIC \|.*\| YELLOW \|$' "$REPORT6" && grep -qF " (public repo — anyone can read it)" <(grep "pub-many-refs:" "$REPORT6") && [ "$S6_ELAPSED" -lt 30 ] && pass "E11: 1,500 remote-tracking refs + test keys finished quickly (${S6_ELAPSED}s)" || fail "E11: 1,500 remote-tracking refs + test keys finished quickly (${S6_ELAPSED}s)"

LEAKED6=0
for fk in "$FK_N2_U" "$FK_N2_S" "$FK_N2_P" "$FK_E_PRUNED" "$FK_E_TAG" "$FK_E_MOVED" "$FK_E_EDITED" "$FK_E_STASHU" "$FK_E_NORREF" "$FK_E_STDEL" "$FK_E_RESET"; do
  if grep -qF "$fk" "$REPORT6" "$OUT6" 2>/dev/null; then LEAKED6=1; fi
  fkh=$(printf '%s' "$fk" | shasum -a 256 | awk '{print $1}')
  if grep -qF "$fkh" "$REPORT6" "$OUT6" 2>/dev/null; then LEAKED6=1; fi
done
if grep -qE '[0-9a-f]{64}' "$REPORT6" "$OUT6" 2>/dev/null; then LEAKED6=1; fi
[ "$LEAKED6" = 0 ] && pass "N2/E12: no key value or sha256 hash appears in scenario 6 report or output" || fail "N2/E12: no key value or sha256 hash appears in scenario 6 report or output"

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
