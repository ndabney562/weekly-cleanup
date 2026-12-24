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
SCAN_TIMEOUT="${WEEKLY_CLEANUP_SCAN_TIMEOUT:-60}"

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
is_linked_worktree_path() { # path common_dir -> 0 if linked worktree, 1 otherwise
  local p="$1" cdir="$2" gd gd_phys
  gd=$(git -C "$p" rev-parse --git-dir 2>/dev/null) || return 1
  gd_phys=$(cd "$p" 2>/dev/null && cd "$gd" 2>/dev/null && pwd -P) || return 1
  [ -n "$gd_phys" ] && [ "$gd_phys" != "$cdir" ]
}
join_lines_comma() { awk 'NR>1{printf ", "} {printf "%s", $0}'; }
md_cell() { printf '%s' "${1//|/\\|}"; }
has_dot_part() {
  case "/$1" in */.*) return 0 ;; esac
  return 1
}
path_depth() {
  local p="$1" n=1
  while [ "$p" != "${p#*/}" ]; do p="${p#*/}"; n=$((n+1)); done
  printf '%d' "$n"
}
is_better_name() { # cand cur -> 0 if cand is preferred over cur
  local cand="$1" cur="$2" cd=0 ud=0 cn un
  has_dot_part "$cand" && cd=1
  has_dot_part "$cur" && ud=1
  if [ "$cd" -ne "$ud" ]; then
    [ "$cd" -lt "$ud" ]
    return
  fi
  cn=$(path_depth "$cand")
  un=$(path_depth "$cur")
  if [ "$cn" -ne "$un" ]; then
    [ "$cn" -lt "$un" ]
    return
  fi
  [[ "$cand" < "$cur" ]]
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
  CHECKS="$CHECKS| $(md_cell "$2") | $1 | $(md_cell "$3") |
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
  done < <(find "$AI_DIR_PHYS" -maxdepth 5 \( -name .git -o -name _maintenance -o -name _backups \) -prune -o \( -name node_modules -o -name .venv -o -name venv \) -type d -prune -print0 2>/dev/null)
  while IFS= read -r -d '' f; do
    kb=$(size_kb "$f")
    [ "$kb" -ge 102400 ] || continue
    printf '%s\0%s\0%s\0%s\0' "$f" "$kb" "file over 500 MB in your AI folder" "ask" >> "$TMPDIR_RUN/ai_cands.nul"
  done < <(find "$AI_DIR_PHYS" \( -name .git -o -name _maintenance -o -name _backups -o -name node_modules -o -name .venv -o -name venv \) -prune -o -type f -size +500M -print0 2>/dev/null)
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
# Linked worktrees and standalone clones inside _worktrees are both included.
DISCOVERED_RAW=()
while IFS= read -r -d '' g; do
  dir=$(dirname "$g")
  DISCOVERED_RAW+=("$dir")
done < <(find "$AI_DIR_PHYS" -maxdepth 4 \( -name node_modules -o -name .venv -o -name venv -o -name .build -o -name DerivedData -o -name Pods -o -name _maintenance -o -name _backups \) -prune -o -name .git -prune -print0 2>/dev/null)

if [ ${#DISCOVERED_RAW[@]} -gt 0 ] && [ "$HAS_GIT" = 0 ]; then
  check YELLOW "Git" "${#DISCOVERED_RAW[@]} project(s) use git, but the git tools are not installed" "Run xcode-select --install in Terminal, click Install, then run this again (10 min)" 250
fi

# Sort discovered paths for deterministic report order, and resolve physical paths once
REPOS=()
REPOS_PHYS=()
if [ ${#DISCOVERED_RAW[@]} -gt 0 ]; then
  printf '%s\0' "${DISCOVERED_RAW[@]}" | sort -z > "$TMPDIR_RUN/repos.nul"
  while IFS= read -r -d '' r; do
    REPOS+=("$r")
    if r_phys=$(cd "$r" 2>/dev/null && pwd -P); then
      REPOS_PHYS+=("$r_phys")
    fi
  done < "$TMPDIR_RUN/repos.nul"
fi

# Group repos by unique project:
# - Worktrees of one repo share git-common-dir -> one row
# - Separate clones with the same GitHub slug -> one row
G_KEY=()
G_NAME=()
G_REL=()
G_HAS_REMOTE=()
G_IS_GH=()
G_SLUGS=()     # newline-separated distinct GitHub slugs across all clones in the group
G_CLONES=()    # newline-separated "common_dir<TAB>primary_folder"
G_FOLDERS=()   # newline-separated "common_dir<TAB>physical_folder"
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
  elif printf '%s\n' "$cur" 2>/dev/null | grep -qxF -- "$nl"; then
    printf '%s' "$cur"
  else
    printf '%s\n%s' "$cur" "$nl"
  fi
}

add_slugs_unique() { # current_multiline comma_slugs -> stdout
  local cur="$1" csv="$2" s slc old_ifs="$IFS"
  [ -n "$csv" ] || { printf '%s' "$cur"; return; }
  IFS=','
  for s in $csv; do
    IFS="$old_ifs"
    [ -n "$s" ] || continue
    slc=$(printf '%s' "$s" | tr '[:upper:]' '[:lower:]')
    if [ -z "$cur" ]; then
      cur="$s"
    elif ! printf '%s\n' "$cur" 2>/dev/null | tr '[:upper:]' '[:lower:]' | grep -qxF -- "$slc"; then
      cur="$cur
$s"
    fi
  done
  IFS="$old_ifs"
  printf '%s' "$cur"
}

upsert_clone() { # current_multiline common_dir new_path is_linked_wt -> stdout
  local cur="$1" cdir="$2" npath="$3" is_lwt="$4"
  local out="" line found=0 c_d c_p
  if [ -n "$cur" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      c_d="${line%%	*}"
      c_p="${line#*	}"
      if [ "$c_d" = "$cdir" ]; then
        found=1
        if [ "$is_lwt" = 0 ] && is_linked_worktree_path "$c_p" "$cdir"; then
          line="${cdir}	${npath}"
        fi
      fi
      if [ -z "$out" ]; then out="$line"; else out="$out
$line"; fi
    done <<EOF
$cur
EOF
  fi
  if [ "$found" = 0 ]; then
    if [ -z "$out" ]; then out="${cdir}	${npath}"; else out="$out
${cdir}	${npath}"; fi
  fi
  printf '%s' "$out"
}

SSH_HOST_CACHE="$TMPDIR_RUN/ssh_host_cache.tsv"
: > "$SSH_HOST_CACHE"

if [ "$HAS_GIT" = 1 ]; then
  for r_phys in ${REPOS_PHYS[@]+"${REPOS_PHYS[@]}"}; do
    cd_raw=$(git -C "$r_phys" rev-parse --git-common-dir 2>/dev/null) || cd_raw=""
    common_dir=""
    if [ -n "$cd_raw" ]; then
      common_dir=$(cd "$r_phys" 2>/dev/null && cd "$cd_raw" 2>/dev/null && pwd -P) || common_dir=""
    fi
    if [ -z "$common_dir" ]; then
      rel=$(rel_to_ai "$r_phys")
      count YELLOW
      fix="Its .git folder or worktree link looks broken; inspect it in Terminal (5 min)"
      note_next_prio 250 "$rel: couldn't check this project. $fix"
      FIXES="$FIXES- **YELLOW** $rel: couldn't check this project. $fix
"
      PROJECTS="$PROJECTS| $(md_cell "$rel") | - | - | - | - | $(human "$(size_kb "$r_phys")") | YELLOW |
"
      continue
    fi

    gd_raw=$(git -C "$r_phys" rev-parse --git-dir 2>/dev/null) || gd_raw=""
    git_dir_phys=""
    if [ -n "$gd_raw" ]; then
      git_dir_phys=$(cd "$r_phys" 2>/dev/null && cd "$gd_raw" 2>/dev/null && pwd -P) || git_dir_phys=""
    fi
    is_linked_wt=0
    [ -n "$git_dir_phys" ] && [ "$git_dir_phys" != "$common_dir" ] && is_linked_wt=1

    # Inspect remotes: normalise GitHub URL forms (https, ssh://, ssh.github.com, host aliases, trailing slash, user info)
    # without ever keeping or printing user info; look-alike hosts like github.com.example.org are not GitHub.
    # Unknown ssh-style hosts are resolved once per run via `ssh -G <host>` (no network connection) with a short timeout.
    # origin's GitHub slug wins for project identity when origin is GitHub; otherwise the first other GitHub remote.
    # All distinct GitHub slugs are returned so visibility is checked for every one of them.
    remote_info=$(git -C "$r_phys" remote -v 2>/dev/null | SSH_CACHE="$SSH_HOST_CACHE" /usr/bin/perl -ne '
      BEGIN {
        our %ssh_cache;
        our $cache_path = $ENV{SSH_CACHE} // "";
        if ($cache_path ne "" && open(my $cfh, "<", $cache_path)) {
          while (<$cfh>) {
            chomp;
            my ($h, $res) = split(/\t/, $_, 2);
            $ssh_cache{$h} = $res if defined $res;
          }
          close($cfh);
        }
        sub resolve_ssh_host {
          my ($host) = @_;
          return "" unless defined $host && $host =~ /^[A-Za-z0-9._][A-Za-z0-9._-]*$/;
          my $hlc = lc($host);
          return $ssh_cache{$hlc} if exists $ssh_cache{$hlc};
          my $resolved = "";
          my $pid = open(my $fh, "-|");
          if (defined $pid) {
            if ($pid == 0) {
              open(STDERR, ">", "/dev/null");
              exec("ssh", "-G", $host);
              exit 127;
            }
            eval {
              local $SIG{ALRM} = sub { die "timeout\n"; };
              alarm 2;
              while (<$fh>) {
                if (/^hostname\s+(\S+)/i) {
                  $resolved = lc($1);
                  last;
                }
              }
              alarm 0;
            };
            kill("KILL", $pid) if $@;
            close($fh);
            waitpid($pid, 0);
          }
          $ssh_cache{$hlc} = $resolved;
          if ($cache_path ne "" && open(my $cfh, ">>", $cache_path)) {
            print $cfh "$hlc\t$resolved\n";
            close($cfh);
          }
          return $resolved;
        }
      }
      chomp;
      my ($rname, $rest) = split(/\t/, $_, 2);
      next unless defined $rest && $rest ne "";
      $rest =~ s/ \((?:fetch|push)\)$//;
      my $u = $rest;
      next if $u eq "";
      $any_remote = 1;
      my ($is_gh, $slug) = (0, "");
      if ($u =~ m{^(?:https?|git)://(?:[^/\@]+\@)?github\.com(?::\d+)?/(.*)$}i) {
        $is_gh = 1;
        my $p = $1;
        $p =~ s{/+$}{};
        $p =~ s{\.git$}{}i;
        $p =~ s{/+$}{};
        $slug = $1 if $p =~ m{^([^/\s]+/[^/\s]+)$};
      } elsif ($u =~ m{^ssh://(?:[^/\@]+\@)?(?:ssh\.)?github\.com(?:[-_][A-Za-z0-9_-]+)?(?::\d+)?/(.*)$}i) {
        $is_gh = 1;
        my $p = $1;
        $p =~ s{/+$}{};
        $p =~ s{\.git$}{}i;
        $p =~ s{/+$}{};
        $slug = $1 if $p =~ m{^([^/\s]+/[^/\s]+)$};
      } elsif ($u =~ m{^(?:[^/\@:\s]+\@)?(?:ssh\.)?github\.com(?:[-_][A-Za-z0-9_-]+)?:(.*)$}i) {
        $is_gh = 1;
        my $p = $1;
        $p =~ s{^/+}{};
        $p =~ s{/+$}{};
        $p =~ s{\.git$}{}i;
        $p =~ s{/+$}{};
        $slug = $1 if $p =~ m{^([^/\s]+/[^/\s]+)$};
      } elsif ($u =~ m{^ssh://(?:[^/\@]+\@)?([^/:\s]+)(?::\d+)?/(.*)$}i) {
        my ($host, $p) = ($1, $2);
        my $res = resolve_ssh_host($host);
        if ($res eq "github.com" || $res eq "ssh.github.com") {
          $is_gh = 1;
          $p =~ s{/+$}{};
          $p =~ s{\.git$}{}i;
          $p =~ s{/+$}{};
          $slug = $1 if $p =~ m{^([^/\s]+/[^/\s]+)$};
        }
      } elsif ($u !~ m{^[A-Za-z][A-Za-z0-9+.-]*://} && $u !~ m{^[/.]} && $u =~ m{^(?:[^/\@:\s]+\@)?([^/\@:\s]+):(.*)$}) {
        my ($host, $p) = ($1, $2);
        my $res = resolve_ssh_host($host);
        if ($res eq "github.com" || $res eq "ssh.github.com") {
          $is_gh = 1;
          $p =~ s{^/+}{};
          $p =~ s{/+$}{};
          $p =~ s{\.git$}{}i;
          $p =~ s{/+$}{};
          $slug = $1 if $p =~ m{^([^/\s]+/[^/\s]+)$};
        }
      }
      if ($is_gh) {
        $any_gh = 1;
        if ($slug ne "") {
          my $lc = lc($slug);
          push @slugs, $slug unless $seen_slug{$lc}++;
          if ($rname eq "origin" && !defined $origin_slug) { $origin_slug = $slug; }
          elsif ($rname ne "origin" && !defined $other_slug) { $other_slug = $slug; }
        }
      }
      END {
        if ($any_gh) {
          my $primary = defined($origin_slug) ? $origin_slug : (defined($other_slug) ? $other_slug : "");
          print "1\t1\t$primary\t", join(",", @slugs), "\n";
        } elsif ($any_remote) {
          print "1\t0\t\t\n";
        }
      }
    ')
    has_remote=0; is_gh=0; slug=""; all_slugs=""
    if [ -n "$remote_info" ]; then
      IFS=$'\t' read -r has_remote is_gh slug all_slugs <<EOF
$remote_info
EOF
    fi
    slug_lc=$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')

    if [ -n "$slug_lc" ]; then
      gkey="gh:$slug_lc"
    else
      gkey="cd:$common_dir"
    fi

    rel=$(rel_to_ai "$r_phys")
    if [ "$is_linked_wt" = 1 ]; then
      # If main repo is outside AI_DIR, name after main repo (.git/.bare -> parent; else own name without .git)
      cd_base=$(basename "$common_dir")
      if [ "$cd_base" = ".git" ] || [ "$cd_base" = ".bare" ]; then
        main_dir=$(dirname "$common_dir")
        ext_name=$(basename "$main_dir")
      else
        main_dir="$common_dir"
        ext_name="${cd_base%.git}"
      fi
      case "$main_dir" in
        "$AI_DIR_PHYS"|"$AI_DIR_PHYS"/*) disp_name="$rel" ;;
        *) disp_name="$ext_name (worktree)" ;;
      esac
    else
      disp_name="$rel"
    fi

    find_group "$gkey"
    if [ "$FOUND_IDX" -lt 0 ]; then
      G_KEY+=("$gkey")
      G_NAME+=("$disp_name")
      G_REL+=("$rel")
      G_HAS_REMOTE+=("$has_remote")
      G_IS_GH+=("$is_gh")
      G_SLUGS+=("$(add_slugs_unique "" "$all_slugs")")
      G_CLONES+=("${common_dir}	${r_phys}")
      G_FOLDERS+=("${common_dir}	${r_phys}")
      if [ "$is_linked_wt" = 0 ]; then G_IS_MAIN+=(1); else G_IS_MAIN+=(0); fi
      gidx=$(( ${#G_KEY[@]} - 1 ))
    else
      gidx=$FOUND_IDX
      [ "$has_remote" = 1 ] && G_HAS_REMOTE[$gidx]=1
      [ "$is_gh" = 1 ] && G_IS_GH[$gidx]=1
      G_SLUGS[$gidx]=$(add_slugs_unique "${G_SLUGS[$gidx]}" "$all_slugs")
      # Prefer a main checkout (non-linked-worktree) name; among peers, prefer no dot part, fewest parts, alphabetical
      if [ "$is_linked_wt" = 0 ]; then
        if [ "${G_IS_MAIN[$gidx]}" = 0 ]; then
          G_NAME[$gidx]="$disp_name"
          G_REL[$gidx]="$rel"
          G_IS_MAIN[$gidx]=1
        elif is_better_name "$disp_name" "${G_NAME[$gidx]}"; then
          G_NAME[$gidx]="$disp_name"
          G_REL[$gidx]="$rel"
        fi
      elif [ "${G_IS_MAIN[$gidx]}" = 0 ] && is_better_name "$disp_name" "${G_NAME[$gidx]}"; then
        G_NAME[$gidx]="$disp_name"
        G_REL[$gidx]="$rel"
      fi
      # Record clone if new, or replace a linked worktree primary path with a main checkout
      G_CLONES[$gidx]=$(upsert_clone "${G_CLONES[$gidx]}" "$common_dir" "$r_phys" "$is_linked_wt")
      G_FOLDERS[$gidx]=$(add_line_unique "${G_FOLDERS[$gidx]}" "${common_dir}	${r_phys}")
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
              G_FOLDERS[$gidx]=$(add_line_unique "${G_FOLDERS[$gidx]}" "${common_dir}	${wt_phys}")
              ;;
          esac
          ;;
      esac
    done < <(git -C "$r_phys" worktree list --porcelain 2>/dev/null)
  done

  # Two different projects must never show the same name; fall back to path relative to AI folder.
  if [ "${#G_NAME[@]}" -gt 1 ]; then
    gidx=0
    while [ "$gidx" -lt "${#G_NAME[@]}" ]; do
      dup=0
      oidx=0
      while [ "$oidx" -lt "${#G_NAME[@]}" ]; do
        if [ "$oidx" -ne "$gidx" ] && [ "${G_NAME[$oidx]}" = "${G_NAME[$gidx]}" ]; then
          dup=1
          break
        fi
        oidx=$((oidx + 1))
      done
      if [ "$dup" = 1 ]; then
        dup_name="${G_NAME[$gidx]}"
        oidx=0
        while [ "$oidx" -lt "${#G_NAME[@]}" ]; do
          if [ "${G_NAME[$oidx]}" = "$dup_name" ]; then
            G_NAME[$oidx]="${G_REL[$oidx]}"
          fi
          oidx=$((oidx + 1))
        done
      fi
      gidx=$((gidx + 1))
    done
  fi
fi

# Worker function for a single project group (runs in subshell, writes to $TMPDIR_RUN/proj_$idx)
process_project_group() {
  local idx="$1"
  local pdir="$TMPDIR_RUN/proj_$idx"
  mkdir -p "$pdir"

  local name="${G_NAME[$idx]}"
  local has_remote="${G_HAS_REMOTE[$idx]}"
  local is_gh="${G_IS_GH[$idx]}"
  local slugs_str="${G_SLUGS[$idx]}"
  local clones_str="${G_CLONES[$idx]}"
  local folders_str="${G_FOLDERS[$idx]}"

  local row_level=GREEN
  local fixes_out="" notes_out=""
  local best_prio=999 best_msg=""
  local gh_check_failed=0

  local CLONE_DIRS=() CLONE_PATHS=() FOLDER_CDIRS=() FOLDERS=()
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    CLONE_DIRS+=("${line%%	*}")
    CLONE_PATHS+=("${line#*	}")
  done <<EOF
$clones_str
EOF
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    FOLDER_CDIRS+=("${line%%	*}")
    FOLDERS+=("${line#*	}")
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

  # 1. Check GitHub visibility once per distinct GitHub slug of this project
  local remote="none" is_public=0 pub_slugs_lc=""
  if [ "$has_remote" = 1 ]; then
    if [ "$is_gh" = 1 ]; then
      if [ -n "$slugs_str" ]; then
        local any_pub=0 any_fail=0 s code slc
        while IFS= read -r s; do
          [ -n "$s" ] || continue
          code=$(curl -s -L --max-redirs 5 --proto-redir =https -o /dev/null -w '%{http_code}' --max-time 5 "https://api.github.com/repos/$s" 2>/dev/null || echo "000")
          case "$code" in
            200)
              any_pub=1
              slc=$(printf '%s' "$s" | tr '[:upper:]' '[:lower:]')
              pub_slugs_lc=$(add_line_unique "$pub_slugs_lc" "$slc")
              ;;
            404) ;;
            *)   any_fail=1 ;;
          esac
        done <<EOF
$slugs_str
EOF
        if [ "$any_pub" = 1 ]; then
          remote="GitHub, PUBLIC"
          is_public=1
        elif [ "$any_fail" = 1 ]; then
          remote="GitHub, couldn't check"
          gh_check_failed=1
        else
          remote="GitHub, private or not found"
        fi
      else
        remote="GitHub, couldn't check"
        gh_check_failed=1
      fi
    else
      remote="not GitHub"
    fi
  fi

  # For public repos, compute per-clone remote-tracking refs & reachable commits of public GitHub remotes
  if [ "$is_public" = 1 ]; then
    local pci=0
    while [ "$pci" -lt "${#CLONE_PATHS[@]}" ]; do
      local cf="${CLONE_PATHS[$pci]}"
      local rrefs_file="$pdir/pub_rrefs_$pci.txt"
      local commits_file="$pdir/pub_commits_$pci.txt"
      local state_file="$pdir/pub_state_$pci.txt"
      : > "$rrefs_file"
      : > "$commits_file"
      local pub_rnames
      pub_rnames=$(git -C "$cf" remote -v 2>/dev/null | PUB_SLUGS="$pub_slugs_lc" SSH_CACHE="$SSH_HOST_CACHE" /usr/bin/perl -ne '
        BEGIN {
          our (%pub, %ssh_cache, %seen_r);
          for my $s (split(/\n/, $ENV{PUB_SLUGS} // "")) { $pub{lc($s)} = 1 if $s ne ""; }
          my $cp = $ENV{SSH_CACHE} // "";
          if ($cp ne "" && open(my $cfh, "<", $cp)) {
            while (<$cfh>) {
              chomp;
              my ($h, $res) = split(/\t/, $_, 2);
              $ssh_cache{$h} = $res if defined $res;
            }
            close($cfh);
          }
        }
        chomp;
        my ($rname, $rest) = split(/\t/, $_, 2);
        next unless defined $rest && $rest ne "";
        $rest =~ s/ \((?:fetch|push)\)$//;
        my $u = $rest;
        my $slug = "";
        if ($u =~ m{^(?:https?|git)://(?:[^/\@]+\@)?github\.com(?::\d+)?/(.*)$}i) {
          my $p = $1; $p =~ s{/+$}{}; $p =~ s{\.git$}{}i; $p =~ s{/+$}{};
          $slug = $1 if $p =~ m{^([^/\s]+/[^/\s]+)$};
        } elsif ($u =~ m{^ssh://(?:[^/\@]+\@)?(?:ssh\.)?github\.com(?:[-_][A-Za-z0-9_-]+)?(?::\d+)?/(.*)$}i) {
          my $p = $1; $p =~ s{/+$}{}; $p =~ s{\.git$}{}i; $p =~ s{/+$}{};
          $slug = $1 if $p =~ m{^([^/\s]+/[^/\s]+)$};
        } elsif ($u =~ m{^(?:[^/\@:\s]+\@)?(?:ssh\.)?github\.com(?:[-_][A-Za-z0-9_-]+)?:(.*)$}i) {
          my $p = $1; $p =~ s{^/+}{}; $p =~ s{/+$}{}; $p =~ s{\.git$}{}i; $p =~ s{/+$}{};
          $slug = $1 if $p =~ m{^([^/\s]+/[^/\s]+)$};
        } elsif ($u =~ m{^ssh://(?:[^/\@]+\@)?([^/:\s]+)(?::\d+)?/(.*)$}i) {
          my ($host, $p) = ($1, $2);
          my $res = $ssh_cache{lc($host)} // "";
          if ($res eq "github.com" || $res eq "ssh.github.com") {
            $p =~ s{/+$}{}; $p =~ s{\.git$}{}i; $p =~ s{/+$}{};
            $slug = $1 if $p =~ m{^([^/\s]+/[^/\s]+)$};
          }
        } elsif ($u !~ m{^[A-Za-z][A-Za-z0-9+.-]*://} && $u !~ m{^[/.]} && $u =~ m{^(?:[^/\@:\s]+\@)?([^/\@:\s]+):(.*)$}) {
          my ($host, $p) = ($1, $2);
          my $res = $ssh_cache{lc($host)} // "";
          if ($res eq "github.com" || $res eq "ssh.github.com") {
            $p =~ s{^/+}{}; $p =~ s{/+$}{}; $p =~ s{\.git$}{}i; $p =~ s{/+$}{};
            $slug = $1 if $p =~ m{^([^/\s]+/[^/\s]+)$};
          }
        }
        if ($slug ne "" && $pub{lc($slug)} && !$seen_r{$rname}++) {
          print "$rname\n";
        }
      ')
      local prn
      while IFS= read -r prn; do
        [ -n "$prn" ] || continue
        git -C "$cf" for-each-ref --format='%(refname)' "refs/remotes/$prn" 2>/dev/null >> "$rrefs_file"
      done <<EOF
$pub_rnames
EOF
      if [ -s "$rrefs_file" ]; then
        if /usr/bin/perl -e 'alarm shift; exec @ARGV' "$SCAN_TIMEOUT" \
            git -C "$cf" rev-list --stdin < "$rrefs_file" 2>/dev/null > "$commits_file"; then
          printf 'known\n' > "$state_file"
        else
          printf 'maybe\n' > "$state_file"
        fi
      else
        printf 'maybe\n' > "$state_file"
      fi
      pci=$((pci + 1))
    done
  fi

  clone_idx_for_cdir() { # cdir -> sets FOUND_CI
    local target="$1" i=0
    FOUND_CI=0
    while [ "$i" -lt "${#CLONE_DIRS[@]}" ]; do
      if [ "${CLONE_DIRS[$i]}" = "$target" ]; then FOUND_CI=$i; return 0; fi
      i=$((i + 1))
    done
  }
  exp_note() { # exp -> stdout
    case "$1" in
      pub)   printf ' (public repo — anyone can read it)' ;;
      maybe) printf ' (public repo — may already have been pushed, treat it as exposed)' ;;
      local) printf ' (public repo, not pushed yet — do not push it until it is removed)' ;;
      *)     ;;
    esac
  }
  exp_prio() { # exp -> stdout (for RED findings)
    case "$1" in
      pub|maybe) printf '110' ;;
      *)         printf '115' ;;
    esac
  }

  # 2. Last commit & activity across all folders (including worktrees and main checkouts)
  local max_ct="" ct f
  for f in "${FOLDERS[@]}"; do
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

  # 3. Scan git history on all branches and all stashes first (one pass per distinct clone / common_dir)
  # Records per-key sha256 and secret-file exposure in $pdir (deleted at exit) so current-file findings reuse it.
  local key_scan_incomplete=0
  local has_secret_or_key=0
  local hist_raw="$pdir/hist_raw.tsv"
  local hist_key_exp="$pdir/hist_key_exp.tsv"
  local hist_sec_exp="$pdir/hist_sec_exp.tsv"
  : > "$hist_raw"
  : > "$hist_key_exp"
  : > "$hist_sec_exp"

  local hci=0
  while [ "$hci" -lt "${#CLONE_PATHS[@]}" ]; do
    f="${CLONE_PATHS[$hci]}"
    local h_pub_state="none" h_pub_commits="" h_stash_only="$pdir/stash_only_$hci.txt"
    : > "$h_stash_only"
    if [ "$is_public" = 1 ]; then
      h_pub_state=$(cat "$pdir/pub_state_$hci.txt" 2>/dev/null || echo "maybe")
      h_pub_commits="$pdir/pub_commits_$hci.txt"
    fi

    local stash_hashes=() sh
    while IFS= read -r sh; do
      [ -n "$sh" ] && stash_hashes+=("$sh")
    done < <(git -C "$f" stash list --format='%H' 2>/dev/null)

    # Skip history scan if repo has no commits at all
    if ! git -C "$f" rev-parse --verify HEAD >/dev/null 2>&1 \
       && [ -z "$(git -C "$f" for-each-ref --format=1 refs/heads 2>/dev/null)" ] \
       && [ ${#stash_hashes[@]} -eq 0 ]; then
      hci=$((hci + 1))
      continue
    fi

    # Stash-only commits (all parents of a stash entry not reached by any branch, tag or remote ref)
    if [ "$is_public" = 1 ] && [ "$h_pub_state" = "known" ] && [ ${#stash_hashes[@]} -gt 0 ]; then
      if ! /usr/bin/perl -e 'alarm shift; exec @ARGV' "$SCAN_TIMEOUT" \
          git -C "$f" rev-list "${stash_hashes[@]}" --not --branches --tags --remotes 2>/dev/null > "$h_stash_only"; then
        : > "$h_stash_only"
        h_pub_state="maybe"
        printf 'maybe\n' > "$pdir/pub_state_$hci.txt"
      fi
    fi

    local hist_clone="$pdir/hist_clone_$hci.tsv"
    : > "$hist_clone"

    /usr/bin/perl -e 'alarm shift; exec @ARGV' "$SCAN_TIMEOUT" \
      git -C "$f" -c core.quotepath=false log --all ${stash_hashes[@]+"${stash_hashes[@]}"} \
        --format='===COMMIT:%H %h===' -c -p -U0 \
        --no-color --no-ext-diff --no-textconv --no-renames \
        --src-prefix=a/ --dst-prefix=b/ 2>/dev/null \
      | IS_PUB="$is_public" PUB_STATE="$h_pub_state" PUB_COMMITS="$h_pub_commits" STASH_ONLY="$h_stash_only" /usr/bin/perl -ne '
          BEGIN {
            require Digest::SHA;
            @pats = (
              ["OpenAI/Anthropic key", qr/(?<![A-Za-z0-9_])(sk-(?:(?:ant|proj|svcacct|admin)-[A-Za-z0-9_-]{20,}|[A-Za-z0-9]{20,}))/],
              ["GitHub token",         qr/(?<![A-Za-z0-9_])((?:ghp|gho|ghs|ghu)_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,})/],
              ["AWS key",              qr/(?<![A-Za-z0-9_])((?:AKIA|ASIA)[0-9A-Z]{16})(?![A-Za-z0-9])/],
              ["Google API key",       qr/(?<![A-Za-z0-9_])(AIza[0-9A-Za-z_-]{35})(?![A-Za-z0-9_-])/],
              ["Slack token",          qr/(?<![A-Za-z0-9_])(xox[baprs]-[0-9A-Za-z-]{20,})/],
              ["Stripe live key",      qr/(?<![A-Za-z0-9_])((?:sk|rk)_live_[0-9A-Za-z]{20,})/],
              ["private key",          qr/(-{5}BEGIN [A-Z0-9 ]*PRIVATE KEY-{5})/],
            );
            $ncol = 1;
            our $is_pub = ($ENV{IS_PUB} // "0") eq "1";
            our $pub_state = $ENV{PUB_STATE} // "none";
            our (%pub_commits, %stash_only);
            if ($is_pub && $pub_state eq "known" && defined $ENV{PUB_COMMITS} && open(my $cfh, "<", $ENV{PUB_COMMITS})) {
              while (<$cfh>) { chomp; $pub_commits{$_} = 1 if $_ ne ""; }
              close($cfh);
            }
            if ($is_pub && $pub_state eq "known" && defined $ENV{STASH_ONLY} && open(my $sfh, "<", $ENV{STASH_ONLY})) {
              while (<$sfh>) { chomp; $stash_only{$_} = 1 if $_ ne ""; }
              close($sfh);
            }
            $c_exp = "none";
          }
          if (/^===COMMIT:([0-9a-f]+) ([0-9a-f]+)===$/) {
            my $c_full = $1; $c = $2;
            if (!$is_pub) { $c_exp = "none"; }
            elsif ($pub_state ne "known") { $c_exp = "maybe"; }
            elsif ($pub_commits{$c_full}) { $c_exp = "pub"; }
            elsif ($stash_only{$c_full}) { $c_exp = "local"; }
            else { $c_exp = "maybe"; }
            $diff_file = ""; $in_hdr = 0; $file = ""; $ncol = 1; next;
          }
          if (/^diff --git a\/(.+) b\/\1$/) { $diff_file = $1; $in_hdr = 1; $file = ""; $ncol = 1; next; }
          if (/^diff --git "a\/(.+)" "b\/\1"$/) { $diff_file = $1; $in_hdr = 1; $file = ""; $ncol = 1; next; }
          if (/^diff --combined "(.+)"$/) { $diff_file = $1; $in_hdr = 1; $file = ""; $ncol = 2; next; }
          if (/^diff --combined (.+)$/) { $diff_file = $1; $in_hdr = 1; $file = ""; $ncol = 2; next; }
          if ($in_hdr) {
            if (/^new file mode /) {
              if (defined $c && $diff_file ne ""
                  && $diff_file =~ m{(?:^|/)(?:\.env(?:\.[A-Za-z0-9_-]+)?|id_rsa|id_ed25519|[^/]+\.pem|[^/]+\.p12)$}
                  && $diff_file !~ m{\.env\.(?:example|sample|template)$}
                  && $diff_file !~ m{(?:^|/)cacert\.pem$}) {
                print "SEC\t$diff_file\tcommit $c\t$c_exp\n" unless $seen_sec{"$diff_file\0$c_exp"}++;
              }
              next;
            }
            if (/^\+\+\+ b\/(.*)/) { $file = $1; $file =~ s/\t$//; $in_hdr = 0; next; }
            if (/^\+\+\+ "b\/(.*)"\t?$/) { $file = $1; $file =~ s/\t$//; $in_hdr = 0; next; }
            if (/^(\@{2,}) /) { $ncol = length($1) - 1; $in_hdr = 0; next; }
            if (/^\+\+\+ \/dev\/null/ || /^Binary files /) { $in_hdr = 0; next; }
            next;
          }
          if (/^(\@{2,}) /) { $ncol = length($1) - 1; next; }
          next unless defined $c && $file ne "";
          next unless length($_) > $ncol && substr($_, 0, $ncol) eq ("+" x $ncol);
          next if $ncol == 1 && /^\+\+\+ /;
          next if $file =~ m{(?:^|/)cacert\.pem$};
          next unless /sk-|ghp_|gho_|ghs_|ghu_|github_pat_|AKIA|ASIA|AIza|xox|sk_live_|rk_live_|PRIVATE/;
          my $text = substr($_, $ncol);
          for my $p (@pats) {
            my ($kind, $re) = @$p;
            while ($text =~ /$re/g) {
              # The header line is the same in every private key, so those are told apart by path too
              my $h = Digest::SHA::sha256_hex($kind eq "private key" ? "$file\0$1" : $1);
              my $k = ($kind eq "private key") ? "$file\0$c\0$kind\0$h\0$c_exp" : "$file\0$kind\0$h\0$c_exp";
              next if $seen_key{$k}++;
              print "KEY\t$file\t$c\t$kind\t$h\t$c_exp\n";
            }
          }
        ' > "$hist_clone"
    local hrc=${PIPESTATUS[0]}
    if [ "$hrc" -ne 0 ]; then
      key_scan_incomplete=1
      if [ "$is_public" = 1 ]; then
        printf 'maybe\n' > "$pdir/pub_state_$hci.txt"
        /usr/bin/perl -pe 's/\tlocal$/\tmaybe/' "$hist_clone" >> "$hist_raw"
      else
        cat "$hist_clone" >> "$hist_raw"
      fi
    else
      cat "$hist_clone" >> "$hist_raw"
    fi
    hci=$((hci + 1))
  done

  # Aggregate per-key-hash and per-secret-path max exposure across all clones of this project
  if [ -s "$hist_raw" ] && [ "$is_public" = 1 ]; then
    INCOMPLETE="$key_scan_incomplete" KEY_OUT="$hist_key_exp" SEC_OUT="$hist_sec_exp" /usr/bin/perl -e '
      my %rank = (none => 0, local => 1, maybe => 2, pub => 3);
      my $inc = ($ENV{INCOMPLETE} // "0") eq "1";
      my (%kexp, %sexp, %is_pk);
      while (<STDIN>) {
        chomp;
        my @f = split(/\t/, $_);
        if ($f[0] eq "SEC" && @f >= 4) {
          my ($sf, $exp) = ($f[1], $f[3]);
          $exp = "maybe" if $inc && $exp eq "local";
          $exp = "maybe" unless exists $rank{$exp};
          $sexp{$sf} = $exp if !exists($sexp{$sf}) || $rank{$exp} > $rank{$sexp{$sf}};
        } elsif ($f[0] eq "KEY" && @f >= 6) {
          my ($h, $exp) = ($f[4], $f[5]);
          $is_pk{$h} = 1 if $f[3] eq "private key";
          $exp = "maybe" if $inc && $exp eq "local";
          $exp = "maybe" unless exists $rank{$exp};
          $kexp{$h} = $exp if !exists($kexp{$h}) || $rank{$exp} > $rank{$kexp{$h}};
        }
      }
      # A private key at a new path could be a moved copy of a committed one: never call it unpushed
      if (grep { $kexp{$_} ne "local" } keys %is_pk) {
        for my $h (keys %is_pk) { $kexp{$h} = "maybe" if $kexp{$h} eq "local"; }
        $kexp{PK} = "maybe";
      }
      if (open(my $kfh, ">", $ENV{KEY_OUT})) {
        for my $h (keys %kexp) { print $kfh "$h\t$kexp{$h}\n"; }
        close($kfh);
      }
      if (open(my $sfh, ">", $ENV{SEC_OUT})) {
        for my $sf (keys %sexp) { print $sfh "$sf\t$sexp{$sf}\n"; }
        close($sfh);
      }
    ' < "$hist_raw"
  fi

  # 4. Scan for secret files and keys in current tracked files (including uncommitted edits)
  local cur_secret_files_all=""
  local cur_sec_all="$pdir/cur_sec_all.tsv"
  local cur_keys_all="$pdir/cur_keys_all.tsv"
  : > "$cur_sec_all"
  : > "$cur_keys_all"

  local fi_idx=0
  while [ "$fi_idx" -lt "${#FOLDERS[@]}" ]; do
    f="${FOLDERS[$fi_idx]}"
    local fcdir="${FOLDER_CDIRS[$fi_idx]}"
    fi_idx=$((fi_idx + 1))

    # Skip folders with no work tree (e.g. .git file pointing to .bare); worktrees are checked separately
    if [ "$(git -C "$f" rev-parse --is-inside-work-tree 2>/dev/null || true)" != "true" ]; then
      continue
    fi
    local frel
    frel=$(rel_to_ai "$f")

    local f_can_local=0
    if [ "$is_public" = 1 ] && [ "$key_scan_incomplete" = 0 ]; then
      clone_idx_for_cdir "$fcdir"
      if [ "$(cat "$pdir/pub_state_$FOUND_CI.txt" 2>/dev/null || true)" = "known" ]; then
        f_can_local=1
      fi
    fi

    # Tracked secret files (exposure comes from history scan; no per-ref or per-file git calls)
    local sf
    while IFS=$'\t' read -r sf sf_exp; do
      [ -n "$sf" ] || continue
      printf '%s\t%s\t%s\n' "$sf" "$frel" "$sf_exp" >> "$cur_sec_all"
      cur_secret_files_all="$cur_secret_files_all
$sf"
    done < <(git -C "$f" -c core.quotepath=false ls-files 2>/dev/null \
      | IS_PUB="$is_public" CAN_LOCAL="$f_can_local" HIST_SEC="$hist_sec_exp" /usr/bin/perl -ne '
          BEGIN {
            our $is_pub = ($ENV{IS_PUB} // "0") eq "1";
            our $can_local = ($ENV{CAN_LOCAL} // "0") eq "1";
            our %hsec;
            if ($is_pub && defined $ENV{HIST_SEC} && open(my $fh, "<", $ENV{HIST_SEC})) {
              while (<$fh>) { chomp; my ($p, $e) = split(/\t/, $_, 2); $hsec{$p} = $e if defined $e; }
              close($fh);
            }
          }
          chomp;
          next unless m{(?:^|/)(?:\.env(?:\.[A-Za-z0-9_-]+)?|id_rsa|id_ed25519|[^/]+\.pem|[^/]+\.p12)$};
          next if m{\.env\.(?:example|sample|template)$};
          next if m{(?:^|/)cacert\.pem$};
          my $exp = "none";
          if ($is_pub) {
            my $he = $hsec{$_};
            if (defined $he && ($he eq "pub" || $he eq "maybe")) { $exp = $he; }
            elsif ($can_local) { $exp = "local"; }
            else { $exp = "maybe"; }
          }
          print "$_\t$exp\n";
        ')

    # Tracked file contents (including uncommitted edits): fixed-string prefilter + exact perl patterns
    /usr/bin/perl -e 'alarm shift; exec @ARGV' "$SCAN_TIMEOUT" \
      git -C "$f" -c core.quotepath=false grep --no-color -znIF \
        -e 'sk-' -e 'ghp_' -e 'gho_' -e 'ghs_' -e 'ghu_' -e 'github_pat_' \
        -e 'AKIA' -e 'ASIA' -e 'AIza' -e 'xox' -e 'sk_live_' -e 'rk_live_' -e 'PRIVATE' \
        2>/dev/null \
      | FREL="$frel" IS_PUB="$is_public" CAN_LOCAL="$f_can_local" HIST_KEY="$hist_key_exp" /usr/bin/perl -ne '
          BEGIN {
            require Digest::SHA;
            @pats = (
              ["OpenAI/Anthropic key", qr/(?<![A-Za-z0-9_])(sk-(?:(?:ant|proj|svcacct|admin)-[A-Za-z0-9_-]{20,}|[A-Za-z0-9]{20,}))/],
              ["GitHub token",         qr/(?<![A-Za-z0-9_])((?:ghp|gho|ghs|ghu)_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,})/],
              ["AWS key",              qr/(?<![A-Za-z0-9_])((?:AKIA|ASIA)[0-9A-Z]{16})(?![A-Za-z0-9])/],
              ["Google API key",       qr/(?<![A-Za-z0-9_])(AIza[0-9A-Za-z_-]{35})(?![A-Za-z0-9_-])/],
              ["Slack token",          qr/(?<![A-Za-z0-9_])(xox[baprs]-[0-9A-Za-z-]{20,})/],
              ["Stripe live key",      qr/(?<![A-Za-z0-9_])((?:sk|rk)_live_[0-9A-Za-z]{20,})/],
              ["private key",          qr/(-{5}BEGIN [A-Z0-9 ]*PRIVATE KEY-{5})/],
            );
            our $is_pub = ($ENV{IS_PUB} // "0") eq "1";
            our $can_local = ($ENV{CAN_LOCAL} // "0") eq "1";
            our %hkey;
            if ($is_pub && defined $ENV{HIST_KEY} && open(my $fh, "<", $ENV{HIST_KEY})) {
              while (<$fh>) { chomp; my ($h, $e) = split(/\t/, $_, 2); $hkey{$h} = $e if defined $e; }
              close($fh);
            }
          }
          my ($file, $rest) = split(/\0/, $_, 2);
          next unless defined $rest;
          next if $file =~ m{(?:^|/)cacert\.pem$};
          my ($lno, $text) = split(/\0/, $rest, 2);
          if (!defined $text) { ($lno, $text) = split(/:/, $rest, 2); }
          next unless defined $text && defined $lno;
          for my $p (@pats) {
            my ($kind, $re) = @$p;
            while ($text =~ /$re/g) {
              my $exp = "none";
              if ($is_pub) {
                my $pk = $kind eq "private key";
                my $he = $hkey{Digest::SHA::sha256_hex($pk ? "$file\0$1" : $1)};
                $he = $hkey{PK} if $pk && (!defined $he || $he eq "local");
                if (defined $he && ($he eq "pub" || $he eq "maybe")) { $exp = $he; }
                elsif ($can_local) { $exp = "local"; }
                else { $exp = "maybe"; }
              }
              print "$file\t$lno\t$kind\t$ENV{FREL}\t$exp\n";
            }
          }
        ' >> "$cur_keys_all"
    local grc=${PIPESTATUS[0]}
    [ "$grc" -gt 1 ] && key_scan_incomplete=1
  done

  # Merge identical tracked secret files across folders of this project
  if [ -s "$cur_sec_all" ]; then
    has_secret_or_key=1
    local fexp sfiles flab
    while IFS=$'\t' read -r fexp sfiles flab; do
      [ -n "$sfiles" ] || continue
      p_issue RED "secret file(s) saved in git: $sfiles$(exp_note "$fexp")" \
        "Ask Claude in this project: \"Stop tracking $sfiles, add it to .gitignore, and tell me if I must replace (rotate) any keys\" (10 min)" \
        "$(exp_prio "$fexp")" "$flab"
    done < <(ROW_NAME="$name" MULTI="$multi_folder" /usr/bin/perl -e '
      my %rank = (none => 0, local => 1, maybe => 2, pub => 3);
      my (%f2d, %f2e, @forder);
      while (<STDIN>) {
        chomp;
        my ($file, $dir, $exp) = split(/\t/, $_, 3);
        next unless defined $dir && $file ne "";
        $exp = "none" unless defined $exp && exists $rank{$exp};
        push @forder, $file unless exists $f2d{$file};
        $f2d{$file}{$dir} = 1;
        $f2e{$file} = $exp if !exists($f2e{$file}) || $rank{$exp} > $rank{$f2e{$file}};
      }
      my $rn = $ENV{ROW_NAME};
      my $multi = $ENV{MULTI};
      my (%grp, @gorder);
      for my $file (@forder) {
        my @dirs = sort keys %{$f2d{$file}};
        if (grep { $_ eq $rn } @dirs) {
          @dirs = ($rn, grep { $_ ne $rn } @dirs);
        }
        my $flab = "";
        if (@dirs > 2) {
          my $more = @dirs - 2;
          $flab = "in $dirs[0], $dirs[1], and $more more";
        } elsif (@dirs == 2) {
          $flab = "in $dirs[0], $dirs[1]";
        } elsif ($multi && $dirs[0] ne $rn) {
          $flab = "in $dirs[0]";
        }
        my $gk = "$f2e{$file}\t$flab";
        push @gorder, $gk unless exists $grp{$gk};
        push @{$grp{$gk}}, $file;
      }
      for my $gk (@gorder) {
        my ($exp, $flab) = split(/\t/, $gk, 2);
        my @items = @{$grp{$gk}};
        my $out;
        if (@items > 3) {
          my $more = @items - 3;
          $out = join(" ", @items[0..2]) . " and $more more";
        } else {
          $out = join(" ", @items);
        }
        print "$exp\t$out\t$flab\n";
      }
    ' < "$cur_sec_all")
  fi

  # Merge identical current-file keys across folders, separating real paths (RED) from test paths (YELLOW)
  if [ -s "$cur_keys_all" ]; then
    has_secret_or_key=1
    local is_test fexp ksummary flab
    while IFS=$'\t' read -r is_test fexp ksummary flab; do
      [ -n "$ksummary" ] || continue
      if [ "$is_test" = 1 ]; then
        p_issue YELLOW "possible key in a test file, probably a fake: check it is not real — $ksummary$(exp_note "$fexp")" \
          "If it is a real key, remove it and replace (rotate) it (5 min)" \
          215 "$flab"
      else
        p_issue RED "possible key in file: $ksummary$(exp_note "$fexp")" \
          "Remove the key from the file and replace (rotate) it if it was ever committed or shared (10 min)" \
          "$(exp_prio "$fexp")" "$flab"
      fi
    done < <(ROW_NAME="$name" MULTI="$multi_folder" /usr/bin/perl -e '
      sub is_test_path {
        my ($p) = @_;
        return 1 if $p =~ m{(?:^|/)(?:test|tests|Tests|__tests__|spec|fixtures)/};
        my ($base) = $p =~ m{([^/]+)$};
        return 0 unless defined $base;
        return 1 if $base =~ /^test_/;
        return 1 if $base =~ /_test\.[^\/]+$/;
        return 1 if $base =~ /\.test\.[^\/]+$/;
        return 1 if $base =~ /\.spec\.[^\/]+$/;
        return 1 if $base =~ /Tests\.swift$/;
        return 0;
      }
      my %rank = (none => 0, local => 1, maybe => 2, pub => 3);
      my (%k2d, %k2e, @korder);
      while (<STDIN>) {
        chomp;
        my ($file, $lno, $kind, $dir, $exp) = split(/\t/, $_, 5);
        next unless defined $dir && $file ne "";
        $exp = "none" unless defined $exp && exists $rank{$exp};
        my $k = "$file\t$lno\t$kind";
        push @korder, $k unless exists $k2d{$k};
        $k2d{$k}{$dir} = 1;
        $k2e{$k} = $exp if !exists($k2e{$k}) || $rank{$exp} > $rank{$k2e{$k}};
      }
      my $rn = $ENV{ROW_NAME};
      my $multi = $ENV{MULTI};
      my (%grp, @gorder);
      for my $k (@korder) {
        my ($file, $lno, $kind) = split(/\t/, $k, 3);
        my $ist = is_test_path($file);
        my @dirs = sort keys %{$k2d{$k}};
        if (grep { $_ eq $rn } @dirs) {
          @dirs = ($rn, grep { $_ ne $rn } @dirs);
        }
        my $flab = "";
        if (@dirs > 2) {
          my $more = @dirs - 2;
          $flab = "in $dirs[0], $dirs[1], and $more more";
        } elsif (@dirs == 2) {
          $flab = "in $dirs[0], $dirs[1]";
        } elsif ($multi && $dirs[0] ne $rn) {
          $flab = "in $dirs[0]";
        }
        my $gk = "$ist\t$k2e{$k}\t$flab";
        push @gorder, $gk unless exists $grp{$gk};
        push @{$grp{$gk}}, "$file:$lno ($kind)";
      }
      for my $gk (@gorder) {
        my ($ist, $exp, $flab) = split(/\t/, $gk, 3);
        my @items = @{$grp{$gk}};
        if (@items > 5) {
          my $more = @items - 5;
          @items = (@items[0..4], "and $more more");
        }
        print "$ist\t$exp\t", join(", ", @items), "\t$flab\n";
      }
    ' < "$cur_keys_all")
  fi

  # Report git history findings (deduped by key sha256 with most exposed state; hashes never printed)
  if [ -s "$hist_raw" ]; then
    # Filter history secret files to exclude ones already reported as currently tracked, group by exposure, cap at 5
    local fexp hist_sec_summary
    while IFS=$'\t' read -r fexp hist_sec_summary; do
      [ -n "$hist_sec_summary" ] || continue
      has_secret_or_key=1
      p_issue RED "secret file(s) in git history: $hist_sec_summary$(exp_note "$fexp")" \
        "Replace (rotate) any keys from those files — deleting a file does not remove it from git history (15 min)" \
        "$(exp_prio "$fexp")"
    done < <(CUR_SEC="$cur_secret_files_all" INCOMPLETE="$key_scan_incomplete" /usr/bin/perl -e '
      my %rank = (none => 0, local => 1, maybe => 2, pub => 3);
      my $inc = ($ENV{INCOMPLETE} // "0") eq "1";
      my %cur;
      for my $f (split(/\n/, $ENV{CUR_SEC} // "")) { $cur{$f} = 1 if $f ne ""; }
      my (%best_exp, %best_sc);
      while (<STDIN>) {
        chomp;
        my ($tag, $sf, $sc, $exp) = split(/\t/, $_, 4);
        next unless defined $sc && $tag eq "SEC" && $sf ne "";
        next if $cur{$sf};
        $exp = "maybe" if $inc && $exp eq "local";
        $exp = "none" unless defined $exp && exists $rank{$exp};
        if (!exists($best_exp{$sf}) || $rank{$exp} > $rank{$best_exp{$sf}}) {
          $best_exp{$sf} = $exp;
          $best_sc{$sf} = $sc;
        }
      }
      my %by_exp;
      for my $sf (sort keys %best_exp) {
        push @{$by_exp{$best_exp{$sf}}}, "$sf ($best_sc{$sf})";
      }
      for my $exp (qw(pub maybe local none)) {
        next unless $by_exp{$exp} && @{$by_exp{$exp}};
        my @items = @{$by_exp{$exp}};
        if (@items > 5) {
          my $more = @items - 5;
          @items = (@items[0..4], "and $more more");
        }
        print "$exp\t", join(", ", @items), "\n";
      }
    ' < "$hist_raw")

    # History keys: split non-test (RED) vs test-only (YELLOW), one state per key sha256, grouped by exposure
    local is_test fexp hsummary
    while IFS=$'\t' read -r is_test fexp hsummary; do
      [ -n "$hsummary" ] || continue
      has_secret_or_key=1
      if [ "$is_test" = 1 ]; then
        p_issue YELLOW "possible key in a test file, probably a fake: check it is not real (git history: $hsummary)$(exp_note "$fexp")" \
          "If it is a real key, replace (rotate) it — deleting a file does not remove it from git history (10 min)" \
          215
      else
        p_issue RED "possible key in git history: $hsummary$(exp_note "$fexp")" \
          "Replace (rotate) the key — deleting the file does not remove it from git history (15 min)" \
          "$(exp_prio "$fexp")"
      fi
    done < <(IS_PUB="$is_public" HIST_KEY="$hist_key_exp" /usr/bin/perl -e '
      sub is_test_path {
        my ($p) = @_;
        return 1 if $p =~ m{(?:^|/)(?:test|tests|Tests|__tests__|spec|fixtures)/};
        my ($base) = $p =~ m{([^/]+)$};
        return 0 unless defined $base;
        return 1 if $base =~ /^test_/;
        return 1 if $base =~ /_test\.[^\/]+$/;
        return 1 if $base =~ /\.test\.[^\/]+$/;
        return 1 if $base =~ /\.spec\.[^\/]+$/;
        return 1 if $base =~ /Tests\.swift$/;
        return 0;
      }
      my %rank = (none => 0, local => 1, maybe => 2, pub => 3);
      my $is_pub = ($ENV{IS_PUB} // "0") eq "1";
      my %hkey;
      if ($is_pub && defined $ENV{HIST_KEY} && open(my $fh, "<", $ENV{HIST_KEY})) {
        while (<$fh>) { chomp; my ($h, $e) = split(/\t/, $_, 2); $hkey{$h} = $e if defined $e; }
        close($fh);
      }
      my (%best_c, %best_cexp, %item_exp, @order);
      while (<STDIN>) {
        chomp;
        my ($tag, $file, $c, $kind, $h, $c_exp) = split(/\t/, $_, 6);
        next unless defined $h && $tag eq "KEY";
        $c_exp = "none" unless defined $c_exp && exists $rank{$c_exp};
        my $eff = $is_pub ? ($hkey{$h} // "maybe") : "none";
        my $k = ($kind eq "private key") ? "$file\0$c\0$kind\0$h" : "$file\0$kind\0$h";
        if (!exists $best_c{$k}) {
          push @order, $k;
          $best_c{$k} = $c;
          $best_cexp{$k} = $c_exp;
          $item_exp{$k} = $eff;
        } elsif ($rank{$c_exp} > $rank{$best_cexp{$k}}) {
          $best_c{$k} = $c;
          $best_cexp{$k} = $c_exp;
        }
      }
      my (%real, %test);
      for my $k (@order) {
        my @parts = split(/\0/, $k);
        my ($file, $kind) = ($parts[0], $parts[-2]);
        my $c = $best_c{$k};
        my $exp = $item_exp{$k};
        my $item = "$file ($c, $kind)";
        if (is_test_path($file)) { push @{$test{$exp}}, $item; }
        else { push @{$real{$exp}}, $item; }
      }
      for my $exp (qw(pub maybe local none)) {
        if ($real{$exp} && @{$real{$exp}}) {
          my @items = @{$real{$exp}};
          if (@items > 5) { my $more = @items - 5; @items = (@items[0..4], "and $more more"); }
          print "0\t$exp\t", join(", ", @items), "\n";
        }
        if ($test{$exp} && @{$test{$exp}}) {
          my @items = @{$test{$exp}};
          if (@items > 5) { my $more = @items - 5; @items = (@items[0..4], "and $more more"); }
          print "1\t$exp\t", join(", ", @items), "\n";
        }
      }
    ' < "$hist_raw")
  fi

  if [ "$key_scan_incomplete" = 1 ]; then
    p_issue YELLOW "couldn't finish the key check" \
      "Key scan failed or hit the time limit; check this repo manually for keys (5 min)" \
      250
  fi

  # 5. Remote backup, unpushed commits (deduped by commit SHA across clones), leftovers
  local unpushed="-" leftover=0
  if [ "$has_remote" = 0 ]; then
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
    local unpushed_check_failed=0

    local ci=0
    while [ "$ci" -lt "${#CLONE_PATHS[@]}" ]; do
      local cdir="${CLONE_DIRS[$ci]}"
      f="${CLONE_PATHS[$ci]}"
      local rrefs=() rref
      while IFS= read -r rref; do
        [ -n "$rref" ] && rrefs+=("$rref")
      done < <(git -C "$f" for-each-ref --format='%(refname)' refs/remotes 2>/dev/null)

      local live=() gone=() br track
      while read -r br track; do
        [ -n "$br" ] || continue
        if [ "$track" = "[gone]" ]; then
          local shared=0
          for rref in ${rrefs[@]+"${rrefs[@]}"}; do
            if git -C "$f" merge-base "$br" "$rref" >/dev/null 2>&1; then
              shared=1
              break
            fi
          done
          if [ "$shared" = 1 ]; then gone+=("$br"); else live+=("$br"); fi
        else
          live+=("$br")
        fi
      done < <(git -C "$f" for-each-ref --format='%(refname) %(upstream:track)' refs/heads 2>/dev/null)

      # Include detached HEAD commits from folders belonging to this clone (unless reachable from a [gone] leftover branch)
      local fi=0
      while [ "$fi" -lt "${#FOLDERS[@]}" ]; do
        if [ "${FOLDER_CDIRS[$fi]}" = "$cdir" ]; then
          local fld="${FOLDERS[$fi]}"
          if [ "$(git -C "$fld" rev-parse --is-inside-work-tree 2>/dev/null || true)" = "true" ] \
             && ! git -C "$fld" symbolic-ref -q HEAD >/dev/null 2>&1; then
            local dsha
            dsha=$(git -C "$fld" rev-parse --verify -q HEAD 2>/dev/null || true)
            if [ -n "$dsha" ]; then
              local in_gone=0 gbr
              for gbr in ${gone[@]+"${gone[@]}"}; do
                if git -C "$f" merge-base --is-ancestor "$dsha" "$gbr" 2>/dev/null; then
                  in_gone=1
                  break
                fi
              done
              [ "$in_gone" = 0 ] && live+=("$dsha")
            fi
          fi
        fi
        fi=$((fi + 1))
      done

      local c_unpushed=0
      if [ ${#live[@]} -gt 0 ]; then
        local shas rev_rc=0
        shas=$(git -C "$f" rev-list "${live[@]}" --not --remotes 2>/dev/null) || rev_rc=$?
        if [ "$rev_rc" -ne 0 ]; then
          unpushed_check_failed=1
        elif [ -n "$shas" ]; then
          printf '%s\n' "$shas" >> "$unpushed_shas"
          c_unpushed=$(printf '%s\n' "$shas" | wc -l | tr -d ' ')
        fi
      fi
      if [ "$c_unpushed" -gt 0 ]; then
        unpushed_folders=$(add_line_unique "$unpushed_folders" "$(rel_to_ai "$f")")
      fi
      if [ ${#gone[@]} -gt 0 ]; then
        local g_rc=0
        git -C "$f" rev-list "${gone[@]}" --not --remotes ${live[@]+"${live[@]}"} 2>/dev/null >> "$leftover_shas" || g_rc=$?
        [ "$g_rc" -ne 0 ] && unpushed_check_failed=1
      fi
      ci=$((ci + 1))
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
        flist=$(printf '%s\n' "$unpushed_folders" | join_lines_comma)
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

    if [ "$unpushed_check_failed" = 1 ]; then
      p_issue YELLOW "couldn't check unpushed work" \
        "Run git status and git log in this project to check for unpushed commits (5 min)" \
        250
      [ "$unpushed" = 0 ] && unpushed="?"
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
      sflist=$(printf '%s\n' "$stash_folders" | join_lines_comma)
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
    if [ "$(git -C "$f" rev-parse --is-inside-work-tree 2>/dev/null || true)" != "true" ]; then
      continue
    fi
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
    "$(md_cell "$name")" "$last" "$remote" "$dirty" "$unpushed" "$size" "$row_level" > "$pdir/row.txt"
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
  else
    pname="${G_NAME[$gidx]}"
    count YELLOW
    fix="The check for this project stopped unexpectedly; inspect it manually (5 min)"
    note_next_prio 250 "$pname: couldn't check this project. $fix"
    FIXES="$FIXES- **YELLOW** $pname: couldn't check this project. $fix
"
    PROJECTS="$PROJECTS| $(md_cell "$pname") | - | - | - | - | - | YELLOW |
"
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
  d_phys=$(cd "$d" 2>/dev/null && pwd -P) || continue
  covered=0
  for r_phys in ${REPOS_PHYS[@]+"${REPOS_PHYS[@]}"}; do
    case "$d_phys/" in "$r_phys"/*) covered=1; break ;; esac
    case "$r_phys/" in "$d_phys"/*) covered=1; break ;; esac
  done
  [ "$covered" = 1 ] && continue
  name=${d##*/}
  if edited_within "$d" 7; then
    count YELLOW
    fix="Ask Claude in this folder: \"Set this up as a git project, then help me make a private GitHub repo and push it\" (15 min)"
    note_next_prio 220 "$name: $fix"
    FIXES="$FIXES- **YELLOW** $name: edited this week, not backed up anywhere. $fix
"
    PROJECTS="$PROJECTS| $(md_cell "$name") | this week | none (no git) | - | - | $(human "$(size_kb "$d")") | YELLOW |
"
  else
    PROJECTS="$PROJECTS| $(md_cell "$name") | 7+ days ago | none (no git) | - | - | $(human "$(size_kb "$d")") | INFO |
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
  CANDS="$CANDS| $n | $(md_cell "${C_PATH[$i]/#$HOME/~}") | $(human "${C_KB[$i]}") | ${C_SAFE[$i]} | ${C_WHY[$i]} |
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
    r=${cline#*	}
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
