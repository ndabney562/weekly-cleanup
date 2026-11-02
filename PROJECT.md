# Project: weekly-cleanup

A shareable weekly Mac check-up for people who use Claude: backups to GitHub, leaked secrets, disk space. Made for a friend with only the Claude desktop app, a Claude Pro account, GitHub and an AI folder. Based on Noah's Sunday health check (`~/.claude/scheduled-tasks/weekly-setup-health-check`).

- **Repo URL:** https://github.com/ndabney562/weekly-cleanup (private)
- **Branch:** main; changes go on feature branches
- **Test command:** `bash tests/test.sh`
- **Stack:** bash 3.2 (macOS default) using only tools that ship with macOS plus git; Python 3 stdlib to build the page.

## Files
| File | What it is |
|---|---|
| `weekly-cleanup.sh` | The script. Report-only by default; `--clean` asks per item and moves to the Trash. |
| `README.md` | Setup and use, for the person receiving it. |
| `page/template.html` + `page/build.py` | Source of the shareable page. |
| `sunday-mac-checkup.html` | Built page (script embedded), published at https://claude.ai/artifact/7mKDKcSpaJJk7JvRu4TMW6 |
| `tests/test.sh` | Runs the script against a fake home folder. |

## Rules
- After changing the script or template: `python3 page/build.py`, run the tests, then republish the page to the same artifact URL. The tests fail if the page is out of date.
- The script never deletes, never empties the Trash, never pushes, never touches Claude's own data.

## Milestones
From HANDOFF.md (2026-11-01).
- [x] Script (report-only; `--clean` asks per item, moves to the Trash)
- [x] README for the person receiving it
- [x] Shareable page published
- [x] Tests (`tests/test.sh`)
- [ ] Tested for real: moving items to the real Trash through Finder
- [ ] Page checked at phone width
