# This fork

`iamsabr/Aurora-Viewer` is a personal fork of Aurora Viewer, built and used on
its own. It follows the official project's **released versions** only, with
its own features merged on top. Nothing from it is sent upstream: no commits,
pull requests, issues or crash reports.

## What the fork adds

- **Collapsed windows can keep their width** (from Catznip's floater collapse):
  Preferences › Layout › Window title bars, behind the cog of "Collapse, or
  compact view", "Keep full width when collapsed" (off by default). On, a
  collapsed window rolls up to its title bar at its full width, title and
  buttons in full; off, it shrinks to the short bar. Minimizing and restoring
  work the same either way, with no extra Collapse button
  (`ui/widgets.rs`, `minimized_width`).
- **Received items sorted by region and date**: under Preferences › Inventory,
  "Automatically sort new deliveries" can name its folders by sender or by the
  region where the delivery arrived, and add the date
  (`world/received_items.rs`). It is also kept on its own branch,
  `feat/received-filing-by-region`, based on upstream's code alone, as a
  candidate for an upstream pull request.
- **Sort opened in same folder** (from Catznip's "Accept in", the
  `[Object: …]` choice): in the drawer of "Automatically sort new deliveries"
  (the same Preferences group), off by default. Two paths:
  - copying the contents of an object you own files the new folder in the
    folder the object is in (`app/contents_copy.rs`);
  - an offer from an object you own (opening a box sends one) is filed in
    the object's folder, by the object at the offer's place and name
    (`world/received_items.rs`, `placed_folder`): a worn object's folder is
    its item's current one, a rezzed object's the folder the simulator reports
    for it, which can be older than where its item is now.

  A folder that is missing, in the Trash or in the Library keeps the usual
  place. The rest of "Accept in" is not in the fork.

## What a fork build does differently

All of it is in `crates/aurora-viewer/src/fork.rs`, so that an upstream release
merges in with as few conflicts as possible.

- **No updates from upstream.** The updater only works in a build whose version
  the official Release workflow publishes (a stable version or a `beta`
  pre-release). A fork release is tagged `vX.Y.Z-fork.N`, which is neither, so
  a fork build never checks for, offers or installs an official release, and
  is never asked to update before logging in. Nothing to set.
- **Crash reports stay on this PC.** The crash window never files a report on
  the official issue tracker; it keeps "Open folder" and "Copy trace" to share
  a report by hand.

Settings, accounts and caches are shared with any official Aurora install on
the same PC: what Preferences changes in one applies to the other.

## Versions

A fork release is a tag on the fork: **`vX.Y.Z-fork.N`**.

- `X.Y.Z` is the upstream version line the fork is built on.
- `N` counts the fork's releases on that line, from 1.
- A build between two fork tags reads `X.Y.Z-fork.N+<commits>.g<commit>`.

Help › About and the log show this version. `v0.9.14-fork.1` is built on
upstream's 0.9.14 betas (up to 2026-11-24); `v0.9.14-fork.2` on upstream's
stable `v0.9.14`, with the minimized window width.

Since upstream 0.9.14, a file that ports Legacy Viewer or Catznip code opens
with the copyright notice of its sources (AGENTS.md, section 2), checked by a
test: the fork's own ported files follow it too.

## Building the day-to-day viewer

```powershell
./scripts/build-release.ps1
```

It builds the fork's `main` as it is on GitHub (never local or unpushed
changes), with full optimisation, into
`..\RELEASE\Aurora-Viewer\aurora-viewer.exe`. The first run also creates
`..\RELEASE\build-release.bat`: double-click it to rebuild after a fork release.
Push the release tag before building, so the build carries its fork version.

## Pulling in an upstream release

Only upstream's published releases come in (`vX.Y.Z` for stable, or a
`vX.Y.Z-beta.<date>.<n>` when a beta is wanted), never its day-to-day `main`.

1. Fetch the release: `git fetch upstream --tags`, and pick the tag
   (`git tag --list "v*" --sort=-creatordate | Select-Object -First 10`).
2. Start a task from the fork's `main`:
   `./scripts/new-task.ps1 -Name "sync-vX.Y.Z" -Kind chore`.
3. In the task, merge the release tag: `git merge vX.Y.Z`. A merge (not a
   rebase) keeps the fork's history, and each conflict is solved once.
   Conflicts are expected in `NOTICE.md` and in files the fork's features
   change; keep both sides. If upstream changed a file `fork.rs` relies on,
   check that `fork.rs` still does what this page says.
4. `./scripts/check.ps1`, then test the fork's features in the viewer
   (`cargo run -p aurora-viewer -- --title "Test sync-vX.Y.Z"`).
5. Push to the fork and merge the pull request on the fork
   (`gh pr create --repo iamsabr/Aurora-Viewer`).
6. Tag the fork release on the merged `main` and push the tag to the fork:
   `git tag -a vX.Y.Z-fork.1 origin/main -m "Aurora Viewer X.Y.Z, fork 1"`,
   then `git push origin vX.Y.Z-fork.1`.
7. Rebuild: `..\RELEASE\build-release.bat`.

## Keeping it on the fork

- `gh` defaults to the fork (`gh repo set-default iamsabr/Aurora-Viewer`), and
  every `gh` command still names `--repo iamsabr/Aurora-Viewer`.
- The `upstream` remote can fetch but not push: its push URL is set to
  `DISABLED-never-push-to-upstream`.
- The fork's GitHub Actions have never run (a fork's workflows stay off until
  they are enabled in its Actions tab). Leave them off: the Release workflow
  would otherwise start on each fork tag.
