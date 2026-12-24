# Handoff: weekly-cleanup

- **Goal:** Keep the shareable weekly clean-up kit working and its page in sync with the script.
- **Done:** 2026-11-01 Script, README, shareable page and tests built; page published and sent to Noah's friend; repo created (public).
- **Done:** 2026-12-24 Finds keys inside tracked files and git history (never prints them), parked stashes and non-GitHub remotes; counts each project once; warns about a public repo only when a possible key is found; says "couldn't check" when GitHub doesn't answer; runs in about 1 minute instead of 2.5 on a large folder.
- **Done:** 2026-12-24 Merged as PR 4 and republished the page; checked at 360 and 393 px wide, nothing cut off.
- **In progress:** branch `antigravity/cleanup-followup`: five smaller notes from the last review (symlinked AI folder, "anyone can read it" shown for keys not pushed yet, project named after a sibling worktree, custom SSH host names, non-English file names).
- **Next step (exact):** [Assigned: Claude Code] review and merge the follow-up branch, then republish `sunday-mac-checkup.html` to the same artifact. Later: if the friend reports a problem, reproduce it in `tests/test.sh` first, fix, rebuild the page, republish.
- **Blockers:** none. Not tested for real: moving items to the real Trash through Finder (tests use a fake home, where the plain-move fallback runs).
- **Last test result:** 2026-12-24 `bash tests/test.sh`: 125 passed, 0 failed.
- **Last commit hash:** see `git log -1`
- **Model + timestamp:** Antigravity (code), Claude Code (review), 2026-12-24

<!-- hivemind:auto -->
- **Last commit hash:** b7da669
- **Model + timestamp:** claude / 2026-12-24T13:51:26-0500
<!-- /hivemind:auto -->
