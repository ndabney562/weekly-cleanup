# Handoff: weekly-cleanup

- **Goal:** Keep the shareable weekly clean-up kit working and its page in sync with the script.
- **Done:** 2026-11-01 Script, README, shareable page and tests built; page published and sent to Noah's friend; repo created (public).
- **Done:** 2026-12-24 Finds keys inside tracked files and git history (never prints them), parked stashes and non-GitHub remotes; counts each project once; warns about a public repo only when a possible key is found; says "couldn't check" when GitHub doesn't answer; runs in about 1 minute instead of 2.5 on a large folder.
- **In progress:** review and merge of the 2026-12-24 changes, then republish the page.
- **Next step (exact):** [Assigned: Claude Code] after the merge, republish `sunday-mac-checkup.html` to the same artifact and check it at phone width. Later: if the friend reports a problem, reproduce it in `tests/test.sh` first, fix, rebuild the page, republish.
- **Blockers:** none. Not tested for real: moving items to the real Trash through Finder (tests use a fake home, where the plain-move fallback runs); the page at phone width.
- **Last test result:** 2026-12-24 `bash tests/test.sh`: all passed, 0 failed.
- **Last commit hash:** see `git log -1`
- **Model + timestamp:** Antigravity (code), Claude Code (review), 2026-12-24

<!-- hivemind:auto -->
- **Last commit hash:** b7da669
- **Model + timestamp:** claude / 2026-12-24T13:51:26-0500
<!-- /hivemind:auto -->
