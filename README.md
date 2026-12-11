# Weekly Mac Clean-up for AI Work

A 10-minute Sunday check-up for a Mac you use with Claude: backups to GitHub, leaked secrets, and disk space (`ndabney562/weekly-cleanup`).

![Shell](https://img.shields.io/badge/shell-bash_3.2-0284C7?style=flat-square&labelColor=0F172A)
![Build](https://img.shields.io/badge/page-Python_3_stdlib-0284C7?style=flat-square&labelColor=0F172A)
![Safety](https://img.shields.io/badge/safety-report_only_default-0284C7?style=flat-square&labelColor=0F172A)
![Tests](https://img.shields.io/badge/tests-tests%2Ftest.sh-0284C7?style=flat-square&labelColor=0F172A)

## Overview

`weekly-cleanup.sh` answers three questions:

1. Is my work backed up to GitHub?
2. Did I commit a password or API key by mistake?
3. What's filling my disk, and what can safely go?

On its own it only reads and writes a report. With `--clean` it asks about each item, one at a time, before moving anything to the Trash. It never empties the Trash, never deletes, never pushes to GitHub, and never touches Claude's own files.

## One-time setup (5 min)

1. In your AI folder, make a folder called `_maintenance` and put `weekly-cleanup.sh` in it.
2. Open the Claude desktop app, go to the **Code** tab, and pick your AI folder.
3. Paste this:

   > Run `bash _maintenance/weekly-cleanup.sh .` and give me the verdict and the one next action. Don't delete, move or push anything without asking me first.

4. If macOS asks whether Terminal or Claude can see Downloads, click **Allow**.

The first run sets your baseline. Each run after that shows how much free space you gained or lost since the last one.

## Every Sunday (5 to 10 min)

**Easiest:** paste the step 3 prompt into the Code tab again.

**Hands-off:** ask Claude in the Code tab:

> Make a scheduled task for every Sunday at 10am that runs `bash _maintenance/weekly-cleanup.sh .` in this folder and tells me the verdict and the one next action. It must not delete, move or push anything.

Your Mac has to be awake with the Claude app open at that time. On your iPhone, set a weekly Reminder ("Sunday: read the clean-up report") so you actually look at it.

**To free space:** open Terminal and run the script with `--clean`. It asks before each item. Then empty the Trash in Finder. Files in the Trash still take up space until you empty it.

```bash
bash ~/path/to/your/AI/_maintenance/weekly-cleanup.sh --clean
```

(Type `bash `, drag the script into the Terminal window, type ` --clean`, press Return. The first time you run it in Terminal, it asks you to drag in your AI folder too, and remembers it after that.)

## Reading the report

Reports are saved in `_maintenance/reports/`. The first line is the verdict and the one thing to do next.

| Status | Means | Typical fix |
|---|---|---|
| RED | Work you could lose, or a secret in git | Do it today. The report says exactly what to ask Claude. |
| YELLOW | Worth fixing this week | Unpushed commits, a folder with no backup, a public repo to double-check |
| GREEN | Fine | Nothing |
| INFO | Just so you know | Nothing |

Most fixes are a sentence you paste into Claude, run from inside that project, like *"Push my commits to GitHub."*

**A project with no GitHub backup:** on github.com click **New repository**, set it to **Private**, and leave "Add a README" unticked. Then ask Claude in that project: *"Connect this to <the repo URL> and push it."*

**If the report says git isn't installed:** run `xcode-select --install` in Terminal, click Install, and wait about 10 minutes.

## What "safe" means in the Trash list

- **yes**: rebuilds itself when needed (developer caches, packages for projects you haven't touched in 30+ days) or is an old installer in Downloads.
- **ask**: look before saying yes (big files, Python environments).

Never offered for removal: Claude's own data (`~/.claude`, `~/Library/Application Support/Claude`), photos, documents, anything outside the list.

## For whoever maintains this

- Tests: `bash tests/test.sh` (uses a fake home folder; touches nothing real).
- The shareable page (`sunday-mac-checkup.html`, published at `https://claude.ai/artifact/7mKDKcSpaJJk7JvRu4TMW6`) is built from `page/template.html` with the script embedded: run `python3 page/build.py` after any change, then run `bash tests/test.sh` (tests fail if the page is out of date).
