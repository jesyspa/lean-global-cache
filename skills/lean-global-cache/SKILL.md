---
name: lean-global-cache
description: Share one read-only Mathlib checkout and its prebuilt oleans across git worktrees and parallel Lean builds with the `lean-cache` CLI. Use when creating or switching git worktrees of a Lean/Lake project, provisioning Mathlib for a new checkout, when Lake cannot find Mathlib or tries to re-clone a dependency, when running several `lake build`s at once, or when `.lake/packages` holds symlinks into a shared cache.
license: Apache-2.0
compatibility: Linux or macOS with bash, git and elan. Needs the lean-cache script from https://github.com/jesyspa/lean-global-cache; network access only to install a Mathlib version.
---

# Shared Lean environments with lean-cache

`lean-cache` keeps one copy of Mathlib and its dependency closure per Lean
release in a cache, and links it into each project's `.lake/packages`. Each
worktree keeps its own `.lake/build`. This skill covers only that environment;
follow your other Lean skills for proofs, style and Mathlib conventions.

## Check whether it is set up

```bash
command -v lean-cache          # installed?
lean-cache status              # in the project: what is shared, and why not
lean-cache config              # cache root, owner, toolchain store
```

The project uses the cache when `.lake/packages/mathlib` is a symlink into
`<cache root>/lakes/<version>/packages/`. `.lake/packages` itself is a real
directory with one symlink per shared package. That is the intended state.

If `lean-cache` is missing, use stock Lake (`lake exe cache get`, then
`lake build`) and tell the user the tool exists. Install it only when the user
asks. Install for the user only, never system-wide:

```bash
./deploy.sh   # in a checkout of the repo: installs ~/.local/bin/lean-cache
```

Do not run the scripts in `admin/`, `sudo`, or anything that edits `/etc`. On a
shared host an administrator sets those up, and `lean-cache` itself switches to
the cache owner with sudo. If that fails with `a password is required`, ask the
user to run the same `lean-cache` command in their own terminal, and do not
propose adding a sudo rule.

## Normal use

- **Set up a checkout:** run `lean-cache use` in the project root (or a
  directory holding several Lake projects). It installs the pinned Mathlib
  version on first use, which takes minutes, so run it in the background if
  your tool calls time out. It links every package whose revision in
  `lake-manifest.json` matches the cache, then installs git hooks.
- **New worktree:** `git worktree add ../wt-name <branch>`. The hooks link the
  packages in the new worktree. If they did not (check with `lean-cache status`),
  run `lean-cache use` there.
- **Branch change:** the hooks refresh the links only if they are installed and
  the branch's Lean release is already in the cache. If a hook or the release is
  missing, check `lean-cache status` after the change and run `lean-cache use`.
- **Build:** plain `lake build`, `lake env lean`, and the language server work
  as usual. `lake exe cache get` is not needed for shared packages; running it
  does no harm.
- **Reuse a warm build in sibling worktrees:** after a commit that compiles,
  run `lean-cache publish-build`. A worktree checked out at that exact commit
  is seeded from it by `lean-cache use` or by the checkout hook. A cold
  `lean-cache build` of a worktree without uncommitted changes stores its result
  too.
- **Many builds at once:** `lean-cache build` (or `lake build` when the
  lean-cache `lake` shim is installed) starts warm builds at once and queues
  cold full builds on a few host-wide slots, or runs every build through the
  `runner` that `lean-cache config` prints. A cold build waits while another
  worktree builds the same commit, then starts from its result. Exit code 75
  means "this build will not start or fit in a foreground call": re-run the last
  printed command in the background or with a long timeout.
- **Share a package besides Mathlib's dependencies** (such as cslib): it needs a
  tag named like the Lean release. Ask the user to run
  `lean-cache add-package <version> <git-url>`, with the URL as the project's
  `lake-manifest.json` spells it, because it runs that package's Lake code as
  the cache owner.
- **Change the Mathlib or toolchain version:** edit `lakefile` and
  `lean-toolchain`, then run `lean-cache unuse`, `lake update`,
  `lean-cache use` and `lean-cache status`. `lake update` needs writable
  packages. `use` keeps the copies Lake downloaded. To share a package that
  `status` marks as `project-local copy`, remove its directory only if it is
  disposable, then run `use` again.
  `lean-cache use --clean` deletes the whole `.lake/packages` directory,
  including unshared packages and any edits in them, before linking. Run it only
  if every local package there is disposable. `--clean` applies when the
  directory itself is the target, not to subprojects found by a directory sweep.

## Rules

- Never write inside a shared package, `chmod` it, or `rm -rf` a path that
  ends in a slash under `.lake/packages/`. The cache is read-only on purpose;
  permission errors there mean something tried to modify it.
- Do not replace `.lake/packages` with a single symlink, and do not create
  package links by hand. `lean-cache use` decides what may be shared.
- Run `lake update` only after `lean-cache unuse`.
- Do not set `LAKE_ARTIFACT_CACHE=true` in a project whose shared packages
  belong to another user: Lake then fails to cache the shared artifacts.
- Do not start concurrent `lake build`s in the same worktree. Use separate
  worktrees.

## Troubleshooting

| Symptom | Meaning | Action |
|---|---|---|
| `not shared ...: the project pins X, the cache ... holds Y` | The project's Mathlib (or a dependency) differs from the cached release. | Expected: Lake fetches its own copy. To share, pin Mathlib to the release tag that matches `lean-toolchain`. |
| `no lake-manifest.json` | Revisions cannot be checked, so nothing is shared. | Run `lake update` once, or commit the manifest, then `lean-cache use`. |
| `Permission denied` under `.../lakes/...` | A command tried to modify the shared cache (`lake update`, `cache get!`, or a rebuild of a dependency). | Do not chmod. Run `lean-cache status`; for dependency changes, `lean-cache unuse` first. |
| `waiting for lock` or `lock busy` | Another lean-cache operation holds the lock. | Wait or retry. |
| Exit code 75 | A cold build would outlast a foreground call. | Re-run the printed command in the background. |
| `detected dubious ownership` from git | The cache belongs to another user. | Run `lean-cache use`; it adds the cache to git's `safe.directory`. |
| `the project fetches it from '<url>', the cache ... from '<url>'` | The manifest names another git URL (a fork or mirror) for the package. | Expected: Lake fetches its own copy. To share, require the package from the URL `lean-cache status` shows for the cache. |
| Lake reports `URL has changed` or re-clones a dependency | A package link predates the current manifest, for example after a checkout with the hooks missing. | Run `lean-cache use`, then `lean-cache status`. |

## Fallback

`lean-cache unuse` removes the package links and lean-cache's git hooks from
the repository and leaves `.lake/build` alone. The hooks are shared by all
worktrees of the repository, so sibling worktrees also stop refreshing on
checkout; their links stay. The project then behaves like a
stock Lake project: Lake clones its dependencies and `lake exe cache get`
fetches Mathlib's oleans. When in doubt, fall back rather than repair the
shared cache.
