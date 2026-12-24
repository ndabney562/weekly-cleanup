# Handoff: weekly-cleanup

- **Goal:** Keep the shareable weekly clean-up kit working and its page in sync with the script.
- **Done:** 2026-11-01 Script, README, shareable page and tests built; page published and sent to Noah's friend; repo created (public).
- **Done:** 2026-12-24 Finds keys inside tracked files and git history (never prints them), parked stashes and non-GitHub remotes; counts each project once; warns about a public repo only when a possible key is found; says "couldn't check" when GitHub doesn't answer; runs in about 1 minute instead of 2.5 on a large folder.
- **Done:** 2026-12-24 Merged as PR 4 and republished the page; checked at 360 and 393 px wide, nothing cut off.
- **Done:** 2026-12-24 Merged as PR 5 and republished the page (script on the page equals `main`, 360 and 393 px checked): works through a symlinked AI folder, custom SSH host names and non-English file names; worktrees and bare repos get the right project name; for public projects a key is "anyone can read it" or "treat it as exposed", never "not pushed yet".
- **In progress:** nothing.
- **Next step (exact):** [Assigned: Claude Code] if the friend reports a problem, reproduce it in `tests/test.sh` first, fix, rebuild the page, republish.
- **Blockers:** none. Two minor review notes left open, both of which can only overstate exposure: a remote with a public fetch URL and a private push URL counts as public; a new private key at the path of an already pushed one counts as pushed. Not tested for real: moving items to the real Trash through Finder (tests use a fake home, where the plain-move fallback runs).
- **Last test result:** 2026-12-24 `bash tests/test.sh`: 162 passed, 0 failed.
- **Last commit hash:** see `git log -1`
- **Model + timestamp:** Antigravity (code), Claude Code (review), 2026-12-24
