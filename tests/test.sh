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
cat > "$BIN/curl" <<'CURLEOF'
#!/bin/bash
url=""
for a in "$@"; do
  case "$a" in https://*|http://*) url="$a" ;; esac
done
printf '%s\n' "$url" >> "${FAKE_CURL_LOG:-/dev/null}"
case "$url" in
  */repos/acme/pub-clean|*/repos/acme/pub-leak|*/repos/acme/pub-test-key) printf '200' ;;
  */repos/acme/rate-limited) printf '403' ;;
  *) printf '404' ;;
esac
CURLEOF
chmod +x "$BIN/curl"
export PATH="$BIN:$PATH"
export FAKE_CURL_LOG="$CURL_LOG"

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

# 5. Next names a project with exposed key (highest priority)
grep -qE '^\*\*.*Next:.*(pub-leak|key-in-file|uncommitted-key|env-history|key-history)' "$REPORT2" && pass "Next picks exposed key and names project" || fail "Next picks exposed key and names project"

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
REAL_GIT=$(command -v git)
cat > "$BIN3/git" <<GITEOF
#!/bin/bash
is_wd=0
for a in "\$@"; do
  case "\$a" in *worker-die*) is_wd=1 ;; esac
done
for a in "\$@"; do
  if [ "\$a" = "grep" ]; then exit 2; fi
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
