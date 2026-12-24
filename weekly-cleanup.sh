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
AI_DIR_PHYS=$(cd "$AI_DIR" && pwd -P)
[ "$SAVE_CONF" = 1 ] && printf '%s\n' "$AI_DIR" > "$CONF"

TMPDIR_RUN=$(mktemp -d)
trap 'rm -rf "$TMPDIR_RUN"' EXIT

TODAY=$(date +%Y-%m-%d)
NOW=$(date +%s)
OUT_DIR="${WEEKLY_CLEANUP_REPORTS:-$AI_DIR/_maintenance}"
mkdir -p "$OUT_DIR/reports"
REPORT="$OUT_DIR/reports/CLEANUP-$TODAY.md"
HISTORY="$OUT_DIR/history.tsv"
SCAN_TIMEOUT="${WEEKLY_CLEANUP_SCAN_TIMEOUT:-20}"

# Key patterns (written so this script's own source never matches them)
KEY_PREFIX_SK='sk-'
KEY_PAT_SK="(^|[^A-Za-z0-9_])(${KEY_PREFIX_SK}(ant|proj|svcacct|admin)-[A-Za-z0-9_-]{20,}|${KEY_PREFIX_SK}[A-Za-z0-9]{20,})"
KEY_PAT_GH='(^|[^A-Za-z0-9_])((ghp|gho|ghs|ghu)_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,})'
KEY_PAT_AWS='(^|[^A-Za-z0-9_])(AKIA|ASIA)[0-9A-Z]{16}([^A-Za-z0-9]|$)'
KEY_PAT_GOOGLE='(^|[^A-Za-z0-9_])AIza[0-9A-Za-z_-]{35}([^A-Za-z0-9_-]|$)'
KEY_PAT_SLACK='(^|[^A-Za-z0-9_])xox[baprs]-[0-9A-Za-z-]{20,}'
KEY_PAT_STRIPE='(^|[^A-Za-z0-9_])(sk|rk)_live_[0-9A-Za-z]{20,}'
KEY_PAT_PRIV='[-]{5}BEGIN [A-Z0-9 ]*PRIVATE KEY[-]{5}'
KEY_ERE="${KEY_PAT_SK}|${KEY_PAT_GH}|${KEY_PAT_AWS}|${KEY_PAT_GOOGLE}|${KEY_PAT_SLACK}|${KEY_PAT_STRIPE}|${KEY_PAT_PRIV}"

SECRET_FILE_RE='(^|/)(\.env(\.[A-Za-z0-9_-]+)?|id_rsa|id_ed25519|[^/]+\.pem|[^/]+\.p12)$'
SECRET_FILE_EX='\.env\.(example|sample|template)$'

echo "Checking $AI_DIR ... (1-3 minutes)"

# --- Helpers ---
size_kb() { du -sk "$1" 2>/dev/null | awk 'END{print $1+0}'; }
human() { awk -v k="$1" 'BEGIN{ if (k>=1048576) printf "%.1f GB", k/1048576; else if (k>=1024) printf "%.0f MB", k/1024; else printf "%d KB", k }'; }
edited_within() { # folder days: true if any file (outside .git/node_modules) changed in that many days
  [ -n "$(find "$1" -maxdepth 4 \( -name .git -o -name node_modules \) -prune -o -type f -mtime -"$2" -print 2>/dev/null | head -1)" ]
}
rel_to_ai() {
  local p="$1"
  case "$p" in
    "$AI_DIR_PHYS"/*) printf '%s' "${p#"$AI_DIR_PHYS"/}" ;;
    "$AI_DIR_PHYS") printf '(the AI folder itself)' ;;
    "$AI_DIR"/*) printf '%s' "${p#"$AI_DIR"/}" ;;
    "$AI_DIR") printf '(the AI folder itself)' ;;
    *) printf '%s' "${p/#$HOME/~}" ;;
  esac
}
is_worktree_dir() {
  case "/$1/" in */_worktrees/*|*/.worktrees/*|*/worktrees/*) return 0 ;; esac
  return 1
}

# Parallel job pool (max N concurrent jobs, macOS bash 3.2 safe)
BG_PIDS=()
wait_slot() {
  local max=$1 alive pid
  while [ "${#BG_PIDS[@]}" -ge "$max" ]; do
    alive=()
    for pid in "${BG_PIDS[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then
        alive+=("$pid")
      else
        wait "$pid" 2>/dev/null || true
      fi
    done
    BG_PIDS=(${alive[@]+"${alive[@]}"})
    [ "${#BG_PIDS[@]}" -ge "$max" ] && sleep 0.1
  done
}
wait_all() {
  local pid
  for pid in ${BG_PIDS[@]+"${BG_PIDS[@]}"}; do
    wait "$pid" 2>/dev/null || true
  done
  BG_PIDS=()
}

# Priority for "Next": lower wins.
# RED: 110 public key, 115 key/secret, 120 no backup, 130 unpushed, 140 disk space, 150 other
# YELLOW: 220 no backup, 230 unpushed, 240 disk space, 250 other
RED=0; YELLOW=0; NEXT_PRIO=999; NEXT_MSG=""
CHECKS=""; PROJECTS=""; FIXES=""; NOTES=""
note_next_prio() { # prio msg
  if [ "$1" -lt "$NEXT_PRIO" ]; then
    NEXT_PRIO=$1
    NEXT_MSG=$2
  fi
}
count() { case $1 in RED) RED=$((RED+1)) ;; YELLOW) YELLOW=$((YELLOW+1)) ;; esac; }
check() { # level name evidence [fix] [prio]
  count "$1"
  CHECKS="$CHECKS| $2 | $1 | $3 |
"
  if [ -n "${4:-}" ]; then
    local p="${5:-250}"
    note_next_prio "$p" "$2: $4"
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
add_candidate_kb() { # path kb why safe
  C_PATH+=("$1"); C_KB+=("$2"); C_WHY+=("$3"); C_SAFE+=("$4")
}

# --- Start slow independent checks in background (at most 4 jobs total) ---
(
  CACHE_TOP=$(du -sk "$HOME/Library/Caches"/* 2>/dev/null | sort -rn | head -5 | while read -r k p; do printf '%s (%s), ' "${p##*/}" "$(human "$k")"; done)
  printf '%s' "${CACHE_TOP%, }" > "$TMPDIR_RUN/cache_top.txt"
) &
BG_PIDS+=($!)

(
  : > "$TMPDIR_RUN/claude_notes.txt"
  for p in "$HOME/.claude" "$HOME/Library/Application Support/Claude"; do
    if [ -d "$p" ]; then
      printf -- '- %s: %s (Claude'\''s own files: chats, settings, its sandbox. Leave alone)\n' \
        "${p/#$HOME/~}" "$(human "$(size_kb "$p")")" >> "$TMPDIR_RUN/claude_notes.txt"
    fi
  done
) &
BG_PIDS+=($!)

(
  : > "$TMPDIR_RUN/ai_cands.nul"
  while IFS= read -r -d '' nm; do
    parent=$(dirname "$nm")
    edited_within "$parent" 30 && continue
    kb=$(size_kb "$nm")
    [ "$kb" -ge 102400 ] || continue
    case "${nm##*/}" in
      node_modules)
        printf '%s\0%s\0%s\0%s\0' "$nm" "$kb" "packages for a project idle 30+ days (npm install brings them back)" "yes" >> "$TMPDIR_RUN/ai_cands.nul" ;;
      *)
        printf '%s\0%s\0%s\0%s\0' "$nm" "$kb" "Python environment for a project idle 30+ days (needs rebuilding before reuse)" "ask" >> "$TMPDIR_RUN/ai_cands.nul" ;;
    esac
  done < <(find "$AI_DIR" -maxdepth 5 \( -name .git -o -name _maintenance -o -name _backups \) -prune -o \( -name node_modules -o -name .venv -o -name venv \) -type d -prune -print0 2>/dev/null)
  while IFS= read -r -d '' f; do
    kb=$(size_kb "$f")
    [ "$kb" -ge 102400 ] || continue
    printf '%s\0%s\0%s\0%s\0' "$f" "$kb" "file over 500 MB in your AI folder" "ask" >> "$TMPDIR_RUN/ai_cands.nul"
  done < <(find "$AI_DIR" \( -name .git -o -name _maintenance -o -name _backups -o -name node_modules -o -name .venv -o -name venv \) -prune -o -type f -size +500M -print0 2>/dev/null)
) &
BG_PIDS+=($!)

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
  check RED "Free space" "$FREE_LINE" "Run this script with --clean, then empty the Trash (10 min)" 140
elif [ "$FREE_GB" -lt 30 ]; then
  check YELLOW "Free space" "$FREE_LINE" "Run this script with --clean, then empty the Trash (10 min)" 240
else
  check GREEN "Free space" "$FREE_LINE"
fi

# --- 2. Trash ---
if ls "$HOME/.Trash" >/dev/null 2>&1; then
  TRASH_KB=$(size_kb "$HOME/.Trash")
  if [ "$TRASH_KB" -gt 5242880 ]; then
    check YELLOW "Trash" "$(human "$TRASH_KB") waiting" "Empty the Trash: Finder > Empty Trash. Files in the Trash still use disk space (1 min)" 245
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
  ls -t "$DS" 2>/dev/null | tail -n +2 | while IFS= read -r v; do printf '%s\0' "$DS/$v"; done > "$TMPDIR_RUN/ds.tmp"
  while IFS= read -r -d '' d; do candidate "$d" "old iPhone debug files (only the newest iOS version is needed)" yes; done < "$TMPDIR_RUN/ds.tmp"
fi

# --- 5. Projects in the AI folder ---
HAS_GIT=0
if xcode-select -p >/dev/null 2>&1 || [ "$(command -v git)" != /usr/bin/git ]; then HAS_GIT=1; fi

# Discover .git entries, skipping _backups, _maintenance, and dependency dirs.
# Linked worktrees inside _worktrees are kept only so worktrees whose main repo is outside AI_DIR still appear once.
DISCOVERED_RAW=()
while IFS= read -r -d '' g; do
  dir=$(dirname "$g")
  rel=$(rel_to_ai "$dir")
  if is_worktree_dir "$rel"; then
    # Only include linked git worktrees (.git is a file), not standalone copies inside _worktrees
    [ -f "$g" ] || continue
  fi
  DISCOVERED_RAW+=("$dir")
done < <(find "$AI_DIR" -maxdepth 4 \( -name node_modules -o -name .venv -o -name venv -o -name .build -o -name DerivedData -o -name Pods -o -name _maintenance -o -name _backups \) -prune -o -name .git -prune -print0 2>/dev/null)

if [ ${#DISCOVERED_RAW[@]} -gt 0 ] && [ "$HAS_GIT" = 0 ]; then
  check YELLOW "Git" "${#DISCOVERED_RAW[@]} project(s) use git, but the git tools are not installed" "Run xcode-select --install in Terminal, click Install, then run this again (10 min)" 250
fi

# Sort discovered paths for deterministic report order
REPOS=()
if [ ${#DISCOVERED_RAW[@]} -gt 0 ]; then
  printf '%s\0' "${DISCOVERED_RAW[@]}" | sort -z > "$TMPDIR_RUN/repos.nul"
  while IFS= read -r -d '' r; do REPOS+=("$r"); done < "$TMPDIR_RUN/repos.nul"
fi

# Group repos by unique project:
# - Worktrees of one repo share git-common-dir -> one row
# - Separate clones with the same GitHub slug -> one row
G_KEY=()
G_NAME=()
G_URL=()
G_SLUG=()
G_CLONES=()    # newline-separated "common_dir|primary_folder"
G_FOLDERS=()   # newline-separated physical working-tree paths
G_IS_MAIN=()   # 1 if G_NAME came from a non-worktree folder inside AI_DIR

find_group() { # key -> sets FOUND_IDX (-1 if not found)
  local k="$1" idx=0
  FOUND_IDX=-1
  while [ $idx -lt ${#G_KEY[@]} ]; do
    if [ "${G_KEY[$idx]}" = "$k" ]; then FOUND_IDX=$idx; return 0; fi
    idx=$((idx+1))
  done
}

add_line_unique() { # current_multiline new_line -> stdout
  local cur="$1" nl="$2"
  if [ -z "$cur" ]; then
    printf '%s' "$nl"
  elif printf '%s\n' "$cur" | grep -qxF -- "$nl"; then
    printf '%s' "$cur"
  else
    printf '%s\n%s' "$cur" "$nl"
  fi
}

if [ "$HAS_GIT" = 1 ]; then
  for r in ${REPOS[@]+"${REPOS[@]}"}; do
    r_phys=$(cd "$r" && pwd -P)
    cd_raw=$(git -C "$r_phys" rev-parse --git-common-dir 2>/dev/null) || continue
    common_dir=$(cd "$r_phys" && cd "$cd_raw" && pwd -P 2>/dev/null) || continue

    url=$(git -C "$r_phys" remote -v 2>/dev/null | awk '$2 ~ /github\.com/ {print $2; exit}')
    [ -n "$url" ] || url=$(git -C "$r_phys" remote get-url origin 2>/dev/null || true)
    slug=$(printf '%s' "$url" | sed -nE 's#^(https://([^@/]+@)?github\.com/|git@github\.com:)([^/]+/[^/]+)$#\3#p' | sed 's/\.git$//')
    slug_lc=$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')

    if [ -n "$slug_lc" ]; then
      gkey="gh:$slug_lc"
    else
      gkey="cd:$common_dir"
    fi

    rel=$(rel_to_ai "$r_phys")
    in_wt=0; is_worktree_dir "$rel" && in_wt=1
    if [ "$in_wt" = 1 ]; then
      # If main repo is outside AI_DIR, use the main repo's basename (not _worktrees/...)
      main_base=$(basename "$(dirname "$common_dir")")
      disp_name="$main_base (worktree)"
    else
      disp_name="$rel"
    fi

    find_group "$gkey"
    if [ "$FOUND_IDX" -lt 0 ]; then
      G_KEY+=("$gkey")
      G_NAME+=("$disp_name")
      G_URL+=("$url")
      G_SLUG+=("$slug")
      G_CLONES+=("${common_dir}|${r_phys}")
      G_FOLDERS+=("$r_phys")
      if [ "$in_wt" = 0 ]; then G_IS_MAIN+=(1); else G_IS_MAIN+=(0); fi
      gidx=$(( ${#G_KEY[@]} - 1 ))
    else
      gidx=$FOUND_IDX
      # Prefer a non-worktree folder name as the row's display name
      if [ "${G_IS_MAIN[$gidx]}" = 0 ] && [ "$in_wt" = 0 ]; then
        G_NAME[$gidx]="$disp_name"
        G_IS_MAIN[$gidx]=1
      fi
      # Record clone if this common_dir is new for this group
      if ! printf '%s\n' "${G_CLONES[$gidx]}" | grep -qF -- "${common_dir}|"; then
        G_CLONES[$gidx]=$(add_line_unique "${G_CLONES[$gidx]}" "${common_dir}|${r_phys}")
      fi
      G_FOLDERS[$gidx]=$(add_line_unique "${G_FOLDERS[$gidx]}" "$r_phys")
    fi

    # Also list worktrees through git worktree list --porcelain of this repo and include any inside AI_DIR
    while IFS= read -r wt_line; do
      case "$wt_line" in
        "worktree "*)
          wt_path=${wt_line#worktree }
          [ -d "$wt_path" ] || continue
          wt_phys=$(cd "$wt_path" && pwd -P 2>/dev/null) || continue
          case "$wt_phys" in
            "$AI_DIR_PHYS"|"$AI_DIR_PHYS"/*)
              G_FOLDERS[$gidx]=$(add_line_unique "${G_FOLDERS[$gidx]}" "$wt_phys")
              ;;
          esac
          ;;
      esac
    done < <(git -C "$r_phys" worktree list --porcelain 2>/dev/null)
  done
fi

# Worker function for a single project group (runs in subshell, writes to $TMPDIR_RUN/proj_$idx)
process_project_group() {
  local idx="$1"
  local pdir="$TMPDIR_RUN/proj_$idx"
  mkdir -p "$pdir"

  local name="${G_NAME[$idx]}"
  local url="${G_URL[$idx]}"
  local slug="${G_SLUG[$idx]}"
  local clones_str="${G_CLONES[$idx]}"
  local folders_str="${G_FOLDERS[$idx]}"

  local row_level=GREEN
  local fixes_out="" notes_out=""
  local best_prio=999 best_msg=""
  local gh_check_failed=0

  local CLONE_DIRS=() CLONE_PATHS=() FOLDERS=()
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    CLONE_DIRS+=("${line%%|*}")
    CLONE_PATHS+=("${line#*|}")
  done <<EOF
$clones_str
EOF
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    FOLDERS+=("$line")
  done <<EOF
$folders_str
EOF

  local multi_clone=0; [ "${#CLONE_PATHS[@]}" -gt 1 ] && multi_clone=1
  local multi_folder=0; [ "${#FOLDERS[@]}" -gt 1 ] && multi_folder=1

  p_issue() { # level text fix prio [folder_label]
    local lvl="$1" txt="$2" fix="$3" prio="$4" flab="${5:-}"
    case "$lvl:$row_level" in RED:*|YELLOW:GREEN) row_level=$lvl ;; esac
    local prefix="$name"
    [ -n "$flab" ] && prefix="$name ($flab)"
    fixes_out="$fixes_out- **$lvl** $prefix: $txt. $fix
"
    if [ "$prio" -lt "$best_prio" ]; then
      best_prio=$prio
      best_msg="$prefix: $fix"
    fi
  }

  # 1. Check GitHub visibility once per unique repo
  local remote="none" is_public=0
  if [ -n "$url" ]; then
    if [ -n "$slug" ]; then
      local code
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "https://api.github.com/repos/$slug" 2>/dev/null || echo "000")
      case "$code" in
        200) remote="GitHub, PUBLIC"; is_public=1 ;;
        404) remote="GitHub, private or not found" ;;
        *)   remote="GitHub, couldn't check"; gh_check_failed=1 ;;
      esac
    else
      remote="not GitHub"
    fi
  fi

  # 2. Last commit & activity across clones/folders
  local max_ct="" ct f
  for f in "${CLONE_PATHS[@]}"; do
    ct=$(git -C "$f" log -1 --format=%ct 2>/dev/null || true)
    if [ -n "$ct" ]; then
      if [ -z "$max_ct" ] || [ "$ct" -gt "$max_ct" ]; then max_ct=$ct; fi
    fi
  done
  local last idle_days
  if [ -n "$max_ct" ]; then
    last=$(date -r "$max_ct" +%Y-%m-%d)
    idle_days=$(( (NOW - max_ct) / 86400 ))
  else
    last="no commits"
    idle_days=9999
  fi

  local active=0
  [ "$idle_days" -le 7 ] && active=1
  for f in "${FOLDERS[@]}"; do
    edited_within "$f" 7 && active=1
  done

  # 3. Scan for secret files and keys in current tracked files (including uncommitted edits)
  local key_scan_incomplete=0
  local has_secret_or_key=0
  local cur_secret_files_all=""
  local key_prio=115
  [ "$is_public" = 1 ] && key_prio=110
  local pub_note=""
  [ "$is_public" = 1 ] && pub_note=" (public repo — anyone can read it)"

  for f in "${FOLDERS[@]}"; do
    local flab=""
    if [ "$multi_folder" = 1 ] && [ "$(rel_to_ai "$f")" != "$name" ]; then
      flab="in $(rel_to_ai "$f")"
    fi

    # Tracked secret files
    local secrets
    secrets=$(git -C "$f" ls-files 2>/dev/null | grep -E "$SECRET_FILE_RE" | grep -vE "$SECRET_FILE_EX" | head -3 | tr '\n' ' ' | sed 's/ $//')
    if [ -n "$secrets" ]; then
      has_secret_or_key=1
      cur_secret_files_all="$cur_secret_files_all
$(git -C "$f" ls-files 2>/dev/null | grep -E "$SECRET_FILE_RE" | grep -vE "$SECRET_FILE_EX")"
      p_issue RED "secret file(s) saved in git: $secrets${pub_note}" \
        "Ask Claude in this project: \"Stop tracking $secrets, add it to .gitignore, and tell me if I must replace (rotate) any keys\" (10 min)" \
        "$key_prio" "$flab"
    fi

    # Tracked file contents (including uncommitted edits) via git grep -nIE
    local grep_out="$pdir/grep_cur.txt"
    /usr/bin/perl -e 'alarm shift; exec @ARGV' "$SCAN_TIMEOUT" \
      git -C "$f" grep -znIE -e "$KEY_ERE" 2>/dev/null \
      | /usr/bin/perl -ne '
          my ($file, $rest) = split(/\0/, $_, 2);
          next unless defined $rest;
          my ($lno, $text) = split(/\0/, $rest, 2);
          if (!defined $text) { ($lno, $text) = split(/:/, $rest, 2); }
          next unless defined $text && defined $lno;
          my $kind = "";
          if ($text =~ /(?:^|[^A-Za-z0-9_])sk-(?:(?:ant|proj|svcacct|admin)-[A-Za-z0-9_-]{20,}|[A-Za-z0-9]{20,})/) { $kind = "OpenAI/Anthropic key"; }
          elsif ($text =~ /(?:^|[^A-Za-z0-9_])(?:(?:ghp|gho|ghs|ghu)_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,})/) { $kind = "GitHub token"; }
          elsif ($text =~ /(?:^|[^A-Za-z0-9_])(?:AKIA|ASIA)[0-9A-Z]{16}(?:[^A-Za-z0-9]|$)/) { $kind = "AWS key"; }
          elsif ($text =~ /(?:^|[^A-Za-z0-9_])AIza[0-9A-Za-z_-]{35}(?:[^A-Za-z0-9_-]|$)/) { $kind = "Google API key"; }
          elsif ($text =~ /(?:^|[^A-Za-z0-9_])xox[baprs]-[0-9A-Za-z-]{20,}/) { $kind = "Slack token"; }
          elsif ($text =~ /(?:^|[^A-Za-z0-9_])(?:sk|rk)_live_[0-9A-Za-z]{20,}/) { $kind = "Stripe live key"; }
          elsif ($text =~ /-{5}BEGIN [A-Z0-9 ]*PRIVATE KEY-{5}/) { $kind = "private key"; }
          print "$file:$lno|$kind\n" if $kind;
        ' > "$grep_out"
    local grc=${PIPESTATUS[0]}
    if [ "$grc" -gt 1 ]; then
      key_scan_incomplete=1
    elif [ -s "$grep_out" ]; then
      has_secret_or_key=1
      local cur_summary
      cur_summary=$(head -5 "$grep_out" | awk -F'|' '{printf "%s (%s), ", $1, $2}' | sed 's/, $//')
      p_issue RED "possible key in file: $cur_summary${pub_note}" \
        "Remove the key from the file and replace (rotate) it if it was ever committed or shared (10 min)" \
        "$key_prio" "$flab"
    fi
  done

  # 4. Scan git history on all branches (once per distinct clone / common_dir)
  local hist_sec_out="$pdir/hist_sec.txt"
  local hist_key_out="$pdir/hist_key.txt"
  : > "$hist_sec_out"
  : > "$hist_key_out"

  for f in "${CLONE_PATHS[@]}"; do
    # Skip history scan if repo has no commits at all
    git -C "$f" rev-parse --verify HEAD >/dev/null 2>&1 || [ -n "$(git -C "$f" for-each-ref --format=1 refs/heads 2>/dev/null)" ] || continue

    # 4a. Secret files in history (all branches)
    /usr/bin/perl -e 'alarm shift; exec @ARGV' "$SCAN_TIMEOUT" \
      git -C "$f" log --all --diff-filter=A --name-only --format='===COMMIT:%h===' 2>/dev/null \
      | /usr/bin/perl -ne '
          chomp;
          if (/^===COMMIT:([0-9a-f]+)===$/) { $c = $1; next; }
          next unless $_ ne "" && defined $c;
          if (m{(^|/)(\.env(\.[A-Za-z0-9_-]+)?|id_rsa|id_ed25519|[^/]+\.pem|[^/]+\.p12)$} && !m{\.env\.(example|sample|template)$}) {
            print "$_|commit $c\n" unless $seen{$_}++;
          }
        ' >> "$hist_sec_out"
    local hrc1=${PIPESTATUS[0]}
    [ "$hrc1" -ne 0 ] && key_scan_incomplete=1

    # 4b. Keys in history (all branches)
    /usr/bin/perl -e 'alarm shift; exec @ARGV' "$SCAN_TIMEOUT" \
      git -C "$f" log --all -G "$KEY_ERE" --format='===COMMIT:%h===' -p -U0 --no-color 2>/dev/null \
      | /usr/bin/perl -ne '
          if (/^===COMMIT:([0-9a-f]+)===$/) { $c = $1; $file = ""; next; }
          if (/^\+\+\+ b\/(.*)/) { $file = $1; next; }
          next unless defined $c && $file ne "" && /^\+(?!\+\+ )/;
          my $text = substr($_, 1);
          my $kind = "";
          if ($text =~ /(?:^|[^A-Za-z0-9_])sk-(?:(?:ant|proj|svcacct|admin)-[A-Za-z0-9_-]{20,}|[A-Za-z0-9]{20,})/) { $kind = "OpenAI/Anthropic key"; }
          elsif ($text =~ /(?:^|[^A-Za-z0-9_])(?:(?:ghp|gho|ghs|ghu)_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,})/) { $kind = "GitHub token"; }
          elsif ($text =~ /(?:^|[^A-Za-z0-9_])(?:AKIA|ASIA)[0-9A-Z]{16}(?:[^A-Za-z0-9]|$)/) { $kind = "AWS key"; }
          elsif ($text =~ /(?:^|[^A-Za-z0-9_])AIza[0-9A-Za-z_-]{35}(?:[^A-Za-z0-9_-]|$)/) { $kind = "Google API key"; }
          elsif ($text =~ /(?:^|[^A-Za-z0-9_])xox[baprs]-[0-9A-Za-z-]{20,}/) { $kind = "Slack token"; }
          elsif ($text =~ /(?:^|[^A-Za-z0-9_])(?:sk|rk)_live_[0-9A-Za-z]{20,}/) { $kind = "Stripe live key"; }
          elsif ($text =~ /-{5}BEGIN [A-Z0-9 ]*PRIVATE KEY-{5}/) { $kind = "private key"; }
          if ($kind) {
            my $k = "$file|$kind";
            print "$file ($c, $kind)\n" unless $seen{$k}++;
          }
        ' >> "$hist_key_out"
    local hrc2=${PIPESTATUS[0]}
    [ "$hrc2" -ne 0 ] && key_scan_incomplete=1
  done

  # Filter history secret files to exclude ones already reported as currently tracked
  if [ -s "$hist_sec_out" ]; then
    local hist_sec_filtered=""
    while IFS='|' read -r sf sc; do
      [ -n "$sf" ] || continue
      if [ -n "$cur_secret_files_all" ] && printf '%s\n' "$cur_secret_files_all" | grep -qxF -- "$sf"; then
        continue
      fi
      hist_sec_filtered="${hist_sec_filtered}${sf} (${sc}), "
    done < <(sort -u "$hist_sec_out" | head -5)
    hist_sec_filtered=${hist_sec_filtered%, }
    if [ -n "$hist_sec_filtered" ]; then
      has_secret_or_key=1
      p_issue RED "secret file(s) in git history: $hist_sec_filtered${pub_note}" \
        "Replace (rotate) any keys from those files — deleting a file does not remove it from git history (15 min)" \
        "$key_prio"
    fi
  fi

  if [ -s "$hist_key_out" ]; then
    has_secret_or_key=1
    local hist_key_summary
    hist_key_summary=$(sort -u "$hist_key_out" | head -5 | tr '\n' ',' | sed 's/,$//; s/,/, /g')
    p_issue RED "possible key in git history: $hist_key_summary${pub_note}" \
      "Replace (rotate) the key — deleting the file does not remove it from git history (15 min)" \
      "$key_prio"
  fi

  if [ "$key_scan_incomplete" = 1 ]; then
    p_issue YELLOW "couldn't finish the key check" \
      "Key scan failed or hit the time limit; check this repo manually for keys (5 min)" \
      250
  fi

  # 5. Remote backup, unpushed commits (deduped by commit SHA across clones), leftovers
  local unpushed="-" leftover=0
  if [ -z "$url" ]; then
    if [ "$active" = 1 ]; then
      p_issue RED "worked on this week but not backed up to GitHub" \
        "On github.com click New repository (Private, no README), then ask Claude in this project: \"Connect this to <repo URL> and push it\" (10 min)" \
        120
    else
      p_issue YELLOW "not backed up to GitHub" \
        "Same fix as above when you next use it, or leave it if it is a throwaway (10 min)" \
        220
    fi
  else
    if [ "$remote" = "not GitHub" ]; then
      p_issue YELLOW "backed up somewhere other than GitHub" \
        "If you want it backed up to GitHub, add a GitHub remote and push it (5 min)" \
        250
    fi

    local unpushed_shas="$pdir/unpushed.shas"
    local leftover_shas="$pdir/leftover.shas"
    : > "$unpushed_shas"
    : > "$leftover_shas"
    local unpushed_folders=""

    for f in "${CLONE_PATHS[@]}"; do
      local live=() gone=() br track
      while read -r br track; do
        [ -n "$br" ] || continue
        if [ "$track" = "[gone]" ]; then gone+=("refs/heads/$br"); else live+=("refs/heads/$br"); fi
      done < <(git -C "$f" for-each-ref --format='%(refname:short) %(upstream:track)' refs/heads 2>/dev/null)

      local c_unpushed=0
      if [ ${#live[@]} -gt 0 ]; then
        local shas
        shas=$(git -C "$f" rev-list "${live[@]}" --not --remotes 2>/dev/null || true)
        if [ -n "$shas" ]; then
          printf '%s\n' "$shas" >> "$unpushed_shas"
          c_unpushed=$(printf '%s\n' "$shas" | wc -l | tr -d ' ')
        fi
      fi
      if [ "$c_unpushed" -gt 0 ]; then
        unpushed_folders=$(add_line_unique "$unpushed_folders" "$(rel_to_ai "$f")")
      fi
      if [ ${#gone[@]} -gt 0 ]; then
        git -C "$f" rev-list "${gone[@]}" --not --remotes ${live[@]+"${live[@]}"} 2>/dev/null >> "$leftover_shas" || true
      fi
    done

    unpushed=$(sort -u "$unpushed_shas" | grep -c '.' || true)
    leftover=$(sort -u "$leftover_shas" | grep -c '.' || true)

    if [ "$leftover" -gt 0 ]; then
      notes_out="$notes_out- $name: $leftover commit(s) on branches already deleted from GitHub (usually merged). Ask Claude in this project: \"Check my branches whose GitHub copy is gone. Delete the ones already merged.\"
"
    fi

    if [ "$unpushed" -gt 0 ]; then
      local flab=""
      local push_where="in this project"
      if [ "$multi_clone" = 1 ] && [ -n "$unpushed_folders" ]; then
        local flist
        flist=$(printf '%s' "$unpushed_folders" | tr '\n' ',' | sed 's/,$//; s/,/, /g')
        flab="in $flist"
        push_where="in $flist"
      fi
      if [ "$unpushed" -gt 3 ]; then
        p_issue RED "$unpushed commits not on GitHub yet" \
          "Ask Claude $push_where: \"Push my commits to GitHub\" (2 min)" \
          130 "$flab"
      else
        p_issue YELLOW "$unpushed commit(s) not on GitHub yet" \
          "Ask Claude $push_where: \"Push my commits to GitHub\" (2 min)" \
          230 "$flab"
      fi
    fi
  fi

  # 6. Stashes (checked once per distinct clone / common_dir so worktrees are not double-counted)
  local total_stashes=0 stash_folders=""
  for f in "${CLONE_PATHS[@]}"; do
    local st
    st=$(git -C "$f" stash list 2>/dev/null | wc -l | tr -d ' ')
    if [ "$st" -gt 0 ]; then
      total_stashes=$((total_stashes + st))
      stash_folders=$(add_line_unique "$stash_folders" "$(rel_to_ai "$f")")
    fi
  done
  if [ "$total_stashes" -gt 0 ]; then
    local sflab="" swhere="in this project"
    if [ "$multi_clone" = 1 ] && [ -n "$stash_folders" ]; then
      local sflist
      sflist=$(printf '%s' "$stash_folders" | tr '\n' ',' | sed 's/,$//; s/,/, /g')
      sflab="in $sflist"
      swhere="in $sflist"
    fi
    p_issue YELLOW "$total_stashes stashed change(s) parked in git stash" \
      "Ask Claude $swhere: \"Check git stash list, keep what I need, and drop old stashes\" (5 min)" \
      250 "$sflab"
  fi

  # 7. Unsaved changes (summed for table, judged per folder for idle > 7 days)
  local dirty=0
  for f in "${FOLDERS[@]}"; do
    local fd f_ct f_idle=9999 f_active=0
    fd=$(git -C "$f" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
    dirty=$((dirty + fd))
    if [ "$fd" -gt 0 ]; then
      edited_within "$f" 7 && f_active=1
      f_ct=$(git -C "$f" log -1 --format=%ct 2>/dev/null || true)
      if [ -n "$f_ct" ]; then f_idle=$(( (NOW - f_ct) / 86400 )); fi
      [ "$f_idle" -le 7 ] && f_active=1
      if [ "$f_active" = 0 ]; then
        local dflab="" dwhere="in this project"
        if [ "$multi_folder" = 1 ]; then
          dflab="in $(rel_to_ai "$f")"
          dwhere="in $(rel_to_ai "$f")"
        fi
        p_issue YELLOW "$fd unsaved change(s) sitting for over a week" \
          "Ask Claude $dwhere: \"Commit what's worth keeping and push it\" (5 min)" \
          250 "$dflab"
      fi
    fi
  done

  # 8. Prunable worktrees & large worktree dirs (once per clone)
  local prunable=0
  for f in "${CLONE_PATHS[@]}"; do
    local pr
    pr=$(git -C "$f" worktree list --porcelain 2>/dev/null | grep -c '^prunable' || true)
    prunable=$((prunable + pr))
    for wt in "$f/.claude/worktrees" "$f/.worktrees"; do
      if [ -d "$wt" ]; then
        local wkb
        wkb=$(size_kb "$wt")
        [ "$wkb" -gt 1048576 ] && notes_out="$notes_out- $name: Claude worktrees use $(human "$wkb"). Ask Claude in this project: \"Which worktrees are merged and safe to remove? Remove those.\"
"
      fi
    done
  done
  if [ "$prunable" -gt 0 ]; then
    p_issue YELLOW "$prunable leftover worktree record(s)" \
      "Run this script with --clean; it tidies them with git worktree prune (1 min)" \
      250
  fi

  # 9. Size (sum distinct top-level folders in this group, skipping nested ones to avoid double-counting)
  local total_kb=0 other nested
  for f in "${FOLDERS[@]}"; do
    nested=0
    for other in "${FOLDERS[@]}"; do
      [ "$f" = "$other" ] && continue
      case "$f" in "$other"/*) nested=1; break ;; esac
    done
    [ "$nested" = 1 ] && continue
    total_kb=$((total_kb + $(size_kb "$f")))
  done
  local size
  size=$(human "$total_kb")

  [ "$idle_days" -gt 60 ] && [ "$active" = 0 ] && last="$last (idle)"
  [ "${leftover:-0}" -gt 0 ] && unpushed="$unpushed (+$leftover leftover)"

  printf '%s\n' "$row_level" > "$pdir/level.txt"
  printf '| %s | %s | %s | %s | %s | %s | %s |\n' \
    "$name" "$last" "$remote" "$dirty" "$unpushed" "$size" "$row_level" > "$pdir/row.txt"
  printf '%s' "$fixes_out" > "$pdir/fixes.txt"
  printf '%s' "$notes_out" > "$pdir/notes.txt"
  printf '%s\n%s\n' "$best_prio" "$best_msg" > "$pdir/next.txt"
  printf '%s\n' "$gh_check_failed" > "$pdir/gh_fail.txt"
}

# Launch project group workers with at most 4 concurrent jobs
gidx=0
while [ $gidx -lt ${#G_KEY[@]} ]; do
  wait_slot 4
  process_project_group "$gidx" &
  BG_PIDS+=($!)
  gidx=$((gidx+1))
done

# Wait for all background jobs (system scans + project workers)
wait_all

# Collect system background results in deterministic order
if [ -f "$TMPDIR_RUN/cache_top.txt" ]; then
  CACHE_TOP=$(cat "$TMPDIR_RUN/cache_top.txt")
  NOTES="$NOTES- Largest app caches (info only, apps manage these): $CACHE_TOP
"
fi

# Collect project group results in deterministic order
GH_ANY_FAILED=0
gidx=0
while [ $gidx -lt ${#G_KEY[@]} ]; do
  pdir="$TMPDIR_RUN/proj_$gidx"
  if [ -f "$pdir/level.txt" ]; then
    lvl=$(cat "$pdir/level.txt")
    count "$lvl"
    PROJECTS="$PROJECTS$(cat "$pdir/row.txt")
"
    [ -s "$pdir/fixes.txt" ] && FIXES="$FIXES$(cat "$pdir/fixes.txt")
"
    [ -s "$pdir/notes.txt" ] && NOTES="$NOTES$(cat "$pdir/notes.txt")
"
    if [ -s "$pdir/next.txt" ]; then
      p_prio=$(sed -n '1p' "$pdir/next.txt")
      p_msg=$(sed -n '2p' "$pdir/next.txt")
      [ -n "$p_msg" ] && note_next_prio "$p_prio" "$p_msg"
    fi
    [ "$(cat "$pdir/gh_fail.txt" 2>/dev/null)" = 1 ] && GH_ANY_FAILED=1
  fi
  gidx=$((gidx+1))
done

if [ "$GH_ANY_FAILED" = 1 ]; then
  NOTES="$NOTES- GitHub visibility could not be checked for one or more repos (rate limit or offline); those are marked \"GitHub, couldn't check\".
"
fi

# Folders with no git at all: nothing is backed up.
for d in "$AI_DIR"/*/; do
  d=${d%/}; [ -d "$d" ] && [ ! -L "$d" ] || continue
  case "${d##*/}" in _maintenance|_backups|_worktrees) continue ;; esac
  d_phys=$(cd "$d" && pwd -P)
  covered=0
  for r in ${REPOS[@]+"${REPOS[@]}"}; do
    r_phys=$(cd "$r" && pwd -P)
    case "$d_phys/" in "$r_phys"/*) covered=1 ;; esac
    case "$r_phys/" in "$d_phys"/*) covered=1 ;; esac
  done
  [ "$covered" = 1 ] && continue
  name=${d##*/}
  if edited_within "$d" 7; then
    count YELLOW
    fix="Ask Claude in this folder: \"Set this up as a git project, then help me make a private GitHub repo and push it\" (15 min)"
    note_next_prio 220 "$name: $fix"
    FIXES="$FIXES- **YELLOW** $name: edited this week, not backed up anywhere. $fix
"
    PROJECTS="$PROJECTS| $name | this week | none (no git) | - | - | $(human "$(size_kb "$d")") | YELLOW |
"
  else
    PROJECTS="$PROJECTS| $name | 7+ days ago | none (no git) | - | - | $(human "$(size_kb "$d")") | INFO |
"
  fi
done

# Collect AI folder candidates (idle node_modules/venv + big files)
if [ -s "$TMPDIR_RUN/ai_cands.nul" ]; then
  while IFS= read -r -d '' cp && IFS= read -r -d '' ckb && IFS= read -r -d '' cwhy && IFS= read -r -d '' csafe; do
    add_candidate_kb "$cp" "$ckb" "$cwhy" "$csafe"
  done < "$TMPDIR_RUN/ai_cands.nul"
fi

# Collect Claude's own data notes
if [ -s "$TMPDIR_RUN/claude_notes.txt" ]; then
  NOTES="$NOTES$(cat "$TMPDIR_RUN/claude_notes.txt")
"
fi

# --- Write the report ---
ORDER=$(i=0; while [ $i -lt ${#C_PATH[@]} ]; do echo "${C_KB[$i]} $i"; i=$((i+1)); done | sort -rn | awk '{print $2}')
TOTAL_C=0; SAFE_C=0; CANDS=""; n=0
for i in $ORDER; do
  n=$((n+1)); TOTAL_C=$((TOTAL_C + C_KB[i]))
  [ "${C_SAFE[$i]}" = yes ] && SAFE_C=$((SAFE_C + C_KB[i]))
  CANDS="$CANDS| $n | ${C_PATH[$i]/#$HOME/~} | $(human "${C_KB[$i]}") | ${C_SAFE[$i]} | ${C_WHY[$i]} |
"
done

if [ "$RED" -gt 0 ]; then VERDICT="$RED RED, $YELLOW YELLOW"; NEXT=$NEXT_MSG
elif [ "$YELLOW" -gt 0 ]; then VERDICT="$YELLOW YELLOW"; NEXT=$NEXT_MSG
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
gidx=0
while [ "$HAS_GIT" = 1 ] && [ $gidx -lt ${#G_CLONES[@]} ]; do
  while IFS= read -r cline; do
    [ -n "$cline" ] || continue
    r=${cline#*|}
    if git -C "$r" worktree list --porcelain 2>/dev/null | grep -q '^prunable'; then
      printf '\nTidy leftover worktree records in %s? (only removes records of folders already gone) [y/N] ' "${r##*/}"
      read -r a < /dev/tty
      case $a in y|Y) git -C "$r" worktree prune && LOG="$LOG- git worktree prune in ${r/#$HOME/~}
" && echo "  Done." ;; esac
    fi
  done <<EOF
${G_CLONES[$gidx]}
EOF
  gidx=$((gidx+1))
done

{ echo; echo "## Clean-up log"; if [ -n "$LOG" ]; then printf '%s' "$LOG"; else echo "Nothing moved."; fi; } >> "$REPORT"
echo
echo "Moved $(human "$MOVED") to the Trash."
echo "That space comes back only after you empty it: Finder > Empty Trash (check it first)."
