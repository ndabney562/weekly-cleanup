#!/bin/bash
# weekly-cleanup.sh: weekly check-up for a Mac used for AI work with Claude.
#
#   bash weekly-cleanup.sh ~/AI           report only (changes nothing)
#   bash weekly-cleanup.sh ~/AI --clean   report, then offer each item for the Trash, one at a time
#
# It never empties the Trash, never deletes, never pushes, and never touches Claude's own app data.

set -u
export LC_ALL=C

usage() { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; }

MODE=report
AI_DIR=""
SAVE_CONF=0
CONF="$HOME/.weekly-cleanup.conf"
for arg in "$@"; do
  case "$arg" in
    --clean) MODE=clean ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Unknown option: $arg"; usage; exit 1 ;;
    *) AI_DIR="$arg" ;;
  esac
done

# --- Which folder? (argument, then the saved choice, then ask once) ---
if [ -z "$AI_DIR" ] && [ -f "$CONF" ]; then AI_DIR=$(cat "$CONF"); fi
if [ -z "$AI_DIR" ]; then
  if [ -t 0 ]; then
    printf 'Drag your AI work folder onto this window, then press Return: '
    read -r AI_DIR
    # Dragging a folder into Terminal adds quotes, "\ " for spaces, and a trailing space.
    AI_DIR=$(printf '%s' "$AI_DIR" | sed -e "s/^[\"']//" -e "s/[[:space:]]*$//" -e "s/[\"']$//" -e 's/\\ / /g')
    SAVE_CONF=1
  else
    echo "Give the AI folder path, for example: bash weekly-cleanup.sh ~/AI"; exit 1
  fi
fi
case "$AI_DIR" in "~"*) AI_DIR="$HOME${AI_DIR#\~}" ;; esac
AI_DIR=${AI_DIR%/}
[ -d "$AI_DIR" ] || { echo "Not a folder: $AI_DIR"; exit 1; }
AI_DIR=$(cd "$AI_DIR" && pwd)
[ "$SAVE_CONF" = 1 ] && printf '%s\n' "$AI_DIR" > "$CONF"

TODAY=$(date +%Y-%m-%d)
NOW=$(date +%s)
OUT_DIR="${WEEKLY_CLEANUP_REPORTS:-$AI_DIR/_maintenance}"
mkdir -p "$OUT_DIR/reports"
REPORT="$OUT_DIR/reports/CLEANUP-$TODAY.md"
HISTORY="$OUT_DIR/history.tsv"
PRUNE='( -name node_modules -o -name .venv -o -name venv -o -name .build -o -name DerivedData -o -name Pods -o -name worktrees -o -name .worktrees -o -name _maintenance )'

echo "Checking $AI_DIR ... (1-3 minutes)"

# --- Helpers ---
size_kb() { du -sk "$1" 2>/dev/null | awk 'END{print $1+0}'; }
human() { awk -v k="$1" 'BEGIN{ if (k>=1048576) printf "%.1f GB", k/1048576; else if (k>=1024) printf "%.0f MB", k/1024; else printf "%d KB", k }'; }
date_of() { date -r "$1" +%Y-%m-%d; }
edited_within() { # folder days: true if any file (outside .git/node_modules) changed in that many days
  [ -n "$(find "$1" -maxdepth 4 \( -name .git -o -name node_modules \) -prune -o -type f -mtime -"$2" -print 2>/dev/null | head -1)" ]
}

RED=0; YELLOW=0; NEXT_RED=""; NEXT_YELLOW=""
CHECKS=""; PROJECTS=""; FIXES=""; NOTES=""
note_next() { # level fix
  case $1 in
    RED) [ -z "$NEXT_RED" ] && NEXT_RED=$2 ;;
    YELLOW) [ -z "$NEXT_YELLOW" ] && NEXT_YELLOW=$2 ;;
  esac
}
count() { case $1 in RED) RED=$((RED+1)) ;; YELLOW) YELLOW=$((YELLOW+1)) ;; esac; }
check() { # level name evidence [fix]
  count "$1"
  CHECKS="$CHECKS| $2 | $1 | $3 |
"
  if [ -n "${4:-}" ]; then
    note_next "$1" "$4"
    FIXES="$FIXES- **$1** $2: $4
"
  fi
}

C_PATH=(); C_KB=(); C_WHY=(); C_SAFE=()
candidate() { # path why safe(yes|ask) [min_kb, default 100 MB]
  local kb; kb=$(size_kb "$1")
  [ "$kb" -ge "${4:-102400}" ] || return 0
  C_PATH+=("$1"); C_KB+=("$kb"); C_WHY+=("$2"); C_SAFE+=("$3")
}

# --- 1. Free space ---
DF=$(df -k /System/Volumes/Data 2>/dev/null | awk 'NR==2{print $2" "$4}')
[ -n "$DF" ] || DF=$(df -k "$HOME" | awk 'NR==2{print $2" "$4}')
TOTAL_KB=${DF% *}; FREE_KB=${DF#* }
FREE_GB=$((FREE_KB / 1048576)); TOTAL_GB=$((TOTAL_KB / 1048576))
PREV=""; CHANGE="first run, this is the baseline"
if [ -f "$HISTORY" ]; then
  PREV=$(awk -F'\t' -v t="$TODAY" '$1!=t{d=$1;k=$2} END{if (d!="") print d"\t"k}' "$HISTORY")
fi
if [ -n "$PREV" ]; then
  DIFF=$(( (FREE_KB - ${PREV#*	}) / 1048576 ))
  if [ "$DIFF" -ge 0 ]; then CHANGE="+$DIFF GB since ${PREV%%	*}"; else CHANGE="$DIFF GB since ${PREV%%	*}"; fi
fi
printf '%s\t%s\n' "$TODAY" "$FREE_KB" >> "$HISTORY"
FREE_LINE="$FREE_GB GB free of $TOTAL_GB GB ($CHANGE)"
if [ "$FREE_GB" -lt 15 ]; then
  check RED "Free space" "$FREE_LINE" "Run this script with --clean, then empty the Trash (10 min)"
elif [ "$FREE_GB" -lt 30 ]; then
  check YELLOW "Free space" "$FREE_LINE" "Run this script with --clean, then empty the Trash (10 min)"
else
  check GREEN "Free space" "$FREE_LINE"
fi

# --- 2. Trash ---
if ls "$HOME/.Trash" >/dev/null 2>&1; then
  TRASH_KB=$(size_kb "$HOME/.Trash")
  if [ "$TRASH_KB" -gt 5242880 ]; then
    check YELLOW "Trash" "$(human "$TRASH_KB") waiting" "Empty the Trash: Finder > Empty Trash. Files in the Trash still use disk space (1 min)"
  else
    check GREEN "Trash" "$(human "$TRASH_KB")"
  fi
else
  check INFO "Trash" "macOS privacy blocks reading it. Look in Finder: anything there still uses disk space until you empty it"
fi

# --- 3. Downloads ---
DL="$HOME/Downloads"
if ls "$DL" >/dev/null 2>&1; then
  n_before=${#C_PATH[@]}
  while IFS= read -r -d '' f; do
    candidate "$f" "installer in Downloads, older than 7 days (the app is installed already)" yes 1024
  done < <(find "$DL" -maxdepth 1 \( -iname '*.dmg' -o -iname '*.pkg' \) -mtime +7 -print0 2>/dev/null)
  while IFS= read -r -d '' f; do
    candidate "$f" "file over 500 MB in Downloads, untouched for 30+ days" ask
  done < <(find "$DL" -maxdepth 2 -type f -size +500M -mtime +30 ! -iname '*.dmg' ! -iname '*.pkg' -print0 2>/dev/null)
  check GREEN "Downloads" "$(( ${#C_PATH[@]} - n_before )) old installers or big files found (listed below)"
else
  check INFO "Downloads" "Not readable. Allow Terminal in System Settings > Privacy & Security > Files and Folders"
fi

# --- 4. Developer caches (all rebuild themselves when needed) ---
for c in \
  "$HOME/.npm/_cacache|npm download cache" \
  "$HOME/Library/Caches/pip|Python pip cache" \
  "$HOME/.cache/uv|Python uv cache" \
  "$HOME/Library/Caches/Homebrew|Homebrew download cache" \
  "$HOME/Library/Caches/ms-playwright|Playwright test browsers" \
  "$HOME/.cache/puppeteer|Puppeteer test browser" \
  "$HOME/Library/Developer/Xcode/DerivedData|Xcode build output"; do
  [ -d "${c%%|*}" ] && candidate "${c%%|*}" "${c#*|} (rebuilds itself when needed)" yes
done
DS="$HOME/Library/Developer/Xcode/iOS DeviceSupport"
if [ -d "$DS" ]; then
  # Only the newest iOS version is needed; it comes back next time the iPhone is plugged in.
  ls -t "$DS" 2>/dev/null | tail -n +2 | while IFS= read -r v; do printf '%s\0' "$DS/$v"; done > "$OUT_DIR/.ds.tmp"
  while IFS= read -r -d '' d; do candidate "$d" "old iPhone debug files (only the newest iOS version is needed)" yes; done < "$OUT_DIR/.ds.tmp"
  rm -f "$OUT_DIR/.ds.tmp"
fi
CACHE_TOP=$(du -sk "$HOME/Library/Caches"/* 2>/dev/null | sort -rn | head -5 | while read -r k p; do printf '%s (%s), ' "${p##*/}" "$(human "$k")"; done)
NOTES="$NOTES- Largest app caches (info only, apps manage these): ${CACHE_TOP%, }
"

# --- 5. Projects in the AI folder ---
HAS_GIT=0
if xcode-select -p >/dev/null 2>&1 || [ "$(command -v git)" != /usr/bin/git ]; then HAS_GIT=1; fi
REPOS=()
while IFS= read -r -d '' g; do REPOS+=("$(dirname "$g")"); done \
  < <(find "$AI_DIR" -maxdepth 4 $PRUNE -prune -o -name .git -prune -print0 2>/dev/null)

if [ ${#REPOS[@]} -gt 0 ] && [ "$HAS_GIT" = 0 ]; then
  check YELLOW "Git" "${#REPOS[@]} project(s) use git, but the git tools are not installed" "Run xcode-select --install in Terminal, click Install, then run this again (10 min)"
fi

i=0
while [ "$HAS_GIT" = 1 ] && [ $i -lt ${#REPOS[@]} ]; do
  r=${REPOS[$i]}; i=$((i+1))
  name=${r#"$AI_DIR"}; name=${name#/}; [ -n "$name" ] || name="(the AI folder itself)"
  row_level=GREEN; leftover=0
  issue() { # level text fix
    case "$1:$row_level" in RED:*|YELLOW:GREEN) row_level=$1 ;; esac
    note_next "$1" "$3"
    FIXES="$FIXES- **$1** $name: $2. $3
"
  }

  last_ct=$(git -C "$r" log -1 --format=%ct 2>/dev/null)
  if [ -n "$last_ct" ]; then last="$(date -r "$last_ct" +%Y-%m-%d)"; idle_days=$(( (NOW - last_ct) / 86400 )); else last="no commits"; idle_days=9999; fi
  active=0; edited_within "$r" 7 && active=1
  [ "$idle_days" -le 7 ] && active=1
  dirty=$(git -C "$r" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
  url=$(git -C "$r" remote -v 2>/dev/null | awk '$2 ~ /github\.com/ {print $2; exit}')
  [ -n "$url" ] || url=$(git -C "$r" remote get-url origin 2>/dev/null)
  size=$(human "$(size_kb "$r")")

  # Secret files committed by mistake (.env, private keys)
  secrets=$(git -C "$r" ls-files 2>/dev/null | grep -E '(^|/)(\.env(\.[A-Za-z0-9_-]+)?|id_rsa|id_ed25519|[^/]+\.pem|[^/]+\.p12)$' | grep -vE '\.env\.(example|sample|template)$' | head -3 | tr '\n' ' ' | sed 's/ $//')
  [ -n "$secrets" ] && issue RED "secret file(s) saved in git: $secrets" "Ask Claude in this project: \"Stop tracking $secrets, add it to .gitignore, and tell me if I must change any keys\" (10 min)"

  if [ -z "$url" ]; then
    remote="none"; unpushed="-"
    if [ "$active" = 1 ]; then
      issue RED "worked on this week but not backed up to GitHub" "On github.com click New repository (Private, no README), then ask Claude in this project: \"Connect this to <repo URL> and push it\" (10 min)"
    else
      issue YELLOW "not backed up to GitHub" "Same fix as above when you next use it, or leave it if it is a throwaway (10 min)"
    fi
  else
    # A branch whose GitHub copy is gone was pushed once and deleted after merging:
    # its commits are leftovers, not unsaved work.
    live=(); gone=()
    while read -r br track; do
      if [ "$track" = "[gone]" ]; then gone+=("refs/heads/$br"); else live+=("refs/heads/$br"); fi
    done < <(git -C "$r" for-each-ref --format='%(refname:short) %(upstream:track)' refs/heads 2>/dev/null)
    unpushed=0; leftover=0
    [ ${#live[@]} -gt 0 ] && unpushed=$(git -C "$r" rev-list --count "${live[@]}" --not --remotes 2>/dev/null || echo 0)
    [ ${#gone[@]} -gt 0 ] && leftover=$(git -C "$r" rev-list --count "${gone[@]}" --not --remotes ${live[@]+"${live[@]}"} 2>/dev/null || echo 0)
    if [ "$leftover" -gt 0 ]; then
      NOTES="$NOTES- $name: $leftover commit(s) on branches already deleted from GitHub (usually merged). Ask Claude in this project: \"Check my branches whose GitHub copy is gone. Delete the ones already merged.\"
"
    fi
    remote="GitHub"
    slug=$(printf '%s' "$url" | sed -nE 's#^(https://([^@/]+@)?github\.com/|git@github\.com:)([^/]+/[^/]+)$#\3#p' | sed 's/\.git$//')
    if [ -n "$slug" ]; then
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "https://api.github.com/repos/$slug" 2>/dev/null)
      case $code in
        200) remote="GitHub, PUBLIC"
             [ "$idle_days" -le 7 ] && issue YELLOW "public repo changed this week" "Anyone can read it. Ask Claude: \"Check this repo for keys, passwords or personal info\" (5 min)" ;;
        404) remote="GitHub, private" ;;
      esac
    else
      remote="not GitHub"
    fi
    if [ "$unpushed" -gt 3 ]; then
      issue RED "$unpushed commits not on GitHub yet" "Ask Claude in this project: \"Push my commits to GitHub\" (2 min)"
    elif [ "$unpushed" -gt 0 ]; then
      issue YELLOW "$unpushed commit(s) not on GitHub yet" "Ask Claude in this project: \"Push my commits to GitHub\" (2 min)"
    fi
  fi
  if [ "$dirty" -gt 0 ] && [ "$active" = 0 ]; then
    issue YELLOW "$dirty unsaved change(s) sitting for over a week" "Ask Claude in this project: \"Commit what's worth keeping and push it\" (5 min)"
  fi
  prunable=$(git -C "$r" worktree list --porcelain 2>/dev/null | grep -c '^prunable')
  [ "$prunable" -gt 0 ] && issue YELLOW "$prunable leftover worktree record(s)" "Run this script with --clean; it tidies them with git worktree prune (1 min)"
  for wt in "$r/.claude/worktrees" "$r/.worktrees"; do
    if [ -d "$wt" ]; then
      wkb=$(size_kb "$wt")
      [ "$wkb" -gt 1048576 ] && NOTES="$NOTES- $name: Claude worktrees use $(human "$wkb"). Ask Claude in this project: \"Which worktrees are merged and safe to remove? Remove those.\"
"
    fi
  done

  count "$row_level"
  [ "$idle_days" -gt 60 ] && [ "$active" = 0 ] && last="$last (idle)"
  [ "${leftover:-0}" -gt 0 ] && unpushed="$unpushed (+$leftover leftover)"
  PROJECTS="$PROJECTS| $name | $last | $remote | $dirty | $unpushed | $size | $row_level |
"
done

# Folders with no git at all: nothing is backed up.
for d in "$AI_DIR"/*/; do
  d=${d%/}; [ -d "$d" ] && [ ! -L "$d" ] || continue
  case "${d##*/}" in _maintenance) continue ;; esac
  covered=0
  for r in ${REPOS[@]+"${REPOS[@]}"}; do
    case "$d/" in "$r"/*) covered=1 ;; esac
    case "$r/" in "$d"/*) covered=1 ;; esac
  done
  [ "$covered" = 1 ] && continue
  name=${d##*/}
  if edited_within "$d" 7; then
    count YELLOW
    fix="Ask Claude in this folder: \"Set this up as a git project, then help me make a private GitHub repo and push it\" (15 min)"
    note_next YELLOW "$fix"
    FIXES="$FIXES- **YELLOW** $name: edited this week, not backed up anywhere. $fix
"
    PROJECTS="$PROJECTS| $name | this week | none (no git) | - | - | $(human "$(size_kb "$d")") | YELLOW |
"
  else
    PROJECTS="$PROJECTS| $name | 7+ days ago | none (no git) | - | - | $(human "$(size_kb "$d")") | INFO |
"
  fi
done

# --- 6. Rebuildable folders in projects idle 30+ days, and very big files ---
while IFS= read -r -d '' nm; do
  parent=$(dirname "$nm")
  edited_within "$parent" 30 && continue
  case "${nm##*/}" in
    node_modules) candidate "$nm" "packages for a project idle 30+ days (npm install brings them back)" yes ;;
    *) candidate "$nm" "Python environment for a project idle 30+ days (needs rebuilding before reuse)" ask ;;
  esac
done < <(find "$AI_DIR" -maxdepth 5 \( -name .git -o -name _maintenance \) -prune -o \( -name node_modules -o -name .venv -o -name venv \) -type d -prune -print0 2>/dev/null)
while IFS= read -r -d '' f; do
  candidate "$f" "file over 500 MB in your AI folder" ask
done < <(find "$AI_DIR" \( -name .git -o -name node_modules -o -name .venv -o -name venv \) -prune -o -type f -size +500M -print0 2>/dev/null)

# --- 7. Claude's own data (info only, never touched) ---
for p in "$HOME/.claude" "$HOME/Library/Application Support/Claude"; do
  [ -d "$p" ] && NOTES="$NOTES- ${p/#$HOME/~}: $(human "$(size_kb "$p")") (Claude's own files: chats, settings, its sandbox. Leave alone)
"
done

# --- Write the report ---
ORDER=$(i=0; while [ $i -lt ${#C_PATH[@]} ]; do echo "${C_KB[$i]} $i"; i=$((i+1)); done | sort -rn | awk '{print $2}')
TOTAL_C=0; SAFE_C=0; CANDS=""; n=0
for i in $ORDER; do
  n=$((n+1)); TOTAL_C=$((TOTAL_C + C_KB[i]))
  [ "${C_SAFE[$i]}" = yes ] && SAFE_C=$((SAFE_C + C_KB[i]))
  CANDS="$CANDS| $n | ${C_PATH[$i]/#$HOME/~} | $(human "${C_KB[$i]}") | ${C_SAFE[$i]} | ${C_WHY[$i]} |
"
done

if [ "$RED" -gt 0 ]; then VERDICT="$RED RED, $YELLOW YELLOW"; NEXT=$NEXT_RED
elif [ "$YELLOW" -gt 0 ]; then VERDICT="$YELLOW YELLOW"; NEXT=$NEXT_YELLOW
elif [ "$SAFE_C" -gt 1048576 ]; then VERDICT="ALL GREEN"; NEXT="Optional: run with --clean to free about $(human "$SAFE_C") (5 min)"
else VERDICT="ALL GREEN"; NEXT="Nothing to do. See you next week."
fi

{
  echo "# Weekly clean-up, $TODAY"
  echo
  echo "**$VERDICT.** Next: $NEXT"
  echo
  echo "Free space: $FREE_LINE. Folder checked: ${AI_DIR/#$HOME/~}"
  echo
  echo "## Checks"
  echo "| Check | Status | Evidence |"
  echo "|---|---|---|"
  printf '%s' "$CHECKS"
  echo
  echo "## Projects"
  if [ -n "$PROJECTS" ]; then
    echo "| Project | Last commit | Backup | Unsaved | Not pushed | Size | Status |"
    echo "|---|---|---|---|---|---|---|"
    printf '%s' "$PROJECTS"
  else
    echo "No projects found."
  fi
  echo
  echo "## Can go to the Trash"
  if [ -n "$CANDS" ]; then
    echo "\"yes\" = rebuilds itself or is an old installer. \"ask\" = look first."
    echo
    echo "| # | Item | Size | Safe? | Why |"
    echo "|---|---|---|---|---|"
    printf '%s' "$CANDS"
    echo
    echo "Total: $(human "$TOTAL_C") ($(human "$SAFE_C") marked yes). To move them: run this script with --clean, then empty the Trash."
  else
    echo "Nothing worth moving."
  fi
  echo
  echo "## Fixes"
  if [ -n "$FIXES" ]; then printf '%s' "$FIXES"; else echo "None needed."; fi
  echo
  echo "## Notes"
  printf '%s' "$NOTES"
  echo "- Never touched: Claude's own files, photos, documents, anything outside the list above."
} > "$REPORT"

echo
cat "$REPORT"
echo
echo "Report saved: $REPORT"

# --- Clean mode: one item at a time, default No ---
[ "$MODE" = clean ] || exit 0
if [ ! -t 0 ]; then echo "--clean needs a Terminal window so it can ask you before each item."; exit 1; fi

to_trash() { # Finder's Trash keeps "Put Back"; fall back to a plain move
  osascript -e 'on run argv' -e 'set f to POSIX file (item 1 of argv)' -e 'tell application "Finder" to delete f' -e 'end run' "$1" >/dev/null 2>&1 \
    || mv "$1" "$HOME/.Trash/${1##*/}.$(date +%s)"
}

echo
echo "Clean-up: answer y to move an item to the Trash. Anything else skips it."
MOVED=0; LOG=""
for i in $ORDER; do
  p=${C_PATH[$i]}
  [ -e "$p" ] || continue
  echo
  echo "${p/#$HOME/~}  ($(human "${C_KB[$i]}"))"
  echo "  ${C_WHY[$i]}"
  [ "${C_SAFE[$i]}" = ask ] && echo "  Marked ASK: only say y if you know you don't need it."
  printf '  Move to Trash? [y/N] '
  read -r a < /dev/tty
  case $a in
    y|Y) if to_trash "$p"; then MOVED=$((MOVED + C_KB[i])); LOG="$LOG- Moved to Trash: ${p/#$HOME/~} ($(human "${C_KB[$i]}"))
"; echo "  Moved."; else echo "  Could not move it. Skipped."; fi ;;
    *) echo "  Skipped." ;;
  esac
done
for r in ${REPOS[@]+"${REPOS[@]}"}; do
  if [ "$HAS_GIT" = 1 ] && git -C "$r" worktree list --porcelain 2>/dev/null | grep -q '^prunable'; then
    printf '\nTidy leftover worktree records in %s? (only removes records of folders already gone) [y/N] ' "${r##*/}"
    read -r a < /dev/tty
    case $a in y|Y) git -C "$r" worktree prune && LOG="$LOG- git worktree prune in ${r/#$HOME/~}
" && echo "  Done." ;; esac
  fi
done

{ echo; echo "## Clean-up log"; if [ -n "$LOG" ]; then printf '%s' "$LOG"; else echo "Nothing moved."; fi; } >> "$REPORT"
echo
echo "Moved $(human "$MOVED") to the Trash."
echo "That space comes back only after you empty it: Finder > Empty Trash (check it first)."
