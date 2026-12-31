# lean-global-cache

`lean-cache` lets many checkouts of Mathlib projects on one machine share a
single read-only copy of Mathlib and its prebuilt oleans. It is meant for
people who run several Lean coding agents, or many git worktrees, side by
side. It is two Bash scripts on top of stock elan, Lake and git, and it
replaces none of them.

## The problem

A Mathlib project keeps Mathlib's sources and prebuilt oleans in
`.lake/packages`, which takes about 7.5 GB per checkout for recent releases.
Each new git worktree normally clones Mathlib again and runs
`lake exe cache get`, so ten agents in ten worktrees pay that cost ten times.
Their first builds of the project then start cold at the same moment and
compete for the same cores.

With `lean-cache`, those worktrees link one shared Mathlib, and every build
still writes only inside its own worktree:

| | Where it lives | Shared? |
|---|---|---|
| Mathlib and its dependencies (sources and oleans) | `<root>/lakes/<version>/packages/`, read-only | yes, by symlink, when the revisions match |
| Packages added with `add-package`, such as cslib | the same directory, read-only | yes, on the same condition |
| Lean toolchains | your elan, or `<root>/elan` on a shared host | yes, as elan already does |
| The project's own build (`.lake/build`) | each worktree | no, but it can start from a stored build of the same commit |
| Packages the cache does not hold, or pins at other revisions | each worktree, cloned by Lake | no |

## Quick start

You need bash, git and [elan](https://github.com/leanprover/elan). The project
must commit its `lake-manifest.json` and pin Mathlib to the release tag that
matches its `lean-toolchain`, for example `rev = "v4.30.0"` with
`leanprover/lean4:v4.30.0`.

```bash
./deploy.sh             # in a checkout of this repo: installs ~/.local/bin/lean-cache
cd ~/src/my-mathlib-project
lean-cache use          # the first run installs that Mathlib release, which takes minutes
lake build
git worktree add ../my-mathlib-project-2 && cd ../my-mathlib-project-2
lake build              # the checkout hook has already linked Mathlib here
lean-cache status       # what is shared, and why anything is not
```

`~/.local/bin` must be on your `PATH`. This sets up a personal cache in
`~/.local/share/lean-global-cache`. A personal cache uses your existing elan,
needs no config file and never runs sudo. To update, pull this repository and
run `./deploy.sh` again. `lean-cache check-env` shows how your toolchain
resolves.

## What it guarantees

**Only compatible packages are shared.** `use` links a cached package only
when the project's `lake-manifest.json` pins the exact revision the cache
holds, from the same git URL, and when every cached package it depends on is
linked too. Lake handles every other package as it would without lean-cache,
by cloning its own copy into the worktree, and `use` and `status` say why each
one was left out. A project without a manifest shares nothing. The git hooks
repeat this check whenever a checkout changes the toolchain or the manifest.

The check matters because Lake does not leave a mismatched dependency alone.
It runs `git fetch` and `git checkout` inside the package directory, which for
a link is the shared tree, and when the URL differs it deletes the package's
files through the link.

**The shared tree is read-only.** Installed package trees are read-only for
everyone, their owner included. A consumer's `lake update`,
`lake exe cache get!` or `rm -rf .lake/packages/mathlib/` fails with a
permission error instead of changing what other worktrees see.

This protects against accidents, not against a hostile process. Any process
running as the cache owner can `chmod` the tree back, and root ignores file
modes. On a shared host the cache belongs to a dedicated user, so agents
running as other users cannot modify it. Agents that run as the same Unix
user can still modify each other's worktrees and that user's build store.

**Lake still checks reused builds.** `publish-build`, and a cold
`lean-cache build` of a clean worktree, store its `.lake/build` under its
repository, project path, commit and toolchain.
`seed-build`, which `use` and the checkout hook call, restores a stored build
only on an exact match. It hardlinks the `.olean` files and copies Lake's
trace files, so Lake's own hash checks rebuild any module whose sources or
dependencies differ.

**Parallel agents wait for each other only where they must.** A `use` that
needs a version another `use` is installing waits for that install and then
reuses it. Many worktrees can restore stored builds at once; publishing and
pruning lock the store briefly. An interrupted install leaves only scratch
directories, which the next install of that release removes.

## Sharing more than Mathlib

`lean-cache add-package <version> <git-url>` adds one more package to an
installed release, for example:

```bash
lean-cache add-package 4.37.0 https://github.com/leanprover/cslib
```

It builds the package's tag of the same version (`v4.37.0`) against the cached
Mathlib, which is neither downloaded nor rebuilt. It refuses a package whose
`lake-manifest.json` pins a dependency that the release does not hold at that
revision and URL. The package's Lake code runs as the cache owner, so add only
repositories you trust with the cache.

The URL is recorded in `<root>/lakes/extra-packages`. `install` then includes
the package in every new release for which it has a tag, and `install --force`
keeps it. If a new release's copy does not build, `install` says so and leaves
it out. To stop including a package, delete its line as the cache owner.

A project links the package when its manifest gives the URL exactly as you
passed it; a trailing `.git` makes it a different URL. A project that already
has its own copy keeps it until you remove `.lake/packages/<name>` and run
`lean-cache use`.

## When to use it

Use it when several checkouts on one machine pin the same Mathlib release:
agent fleets, many worktrees of one repository, or a course with many student
projects. It does not help a project that follows Mathlib `master`, pins a
Mathlib commit that is not a release tag, or has a single checkout. It is the
wrong tool when you need to edit Mathlib in place, or need isolation between
untrusted processes that run as the same user.

## How it compares

| Tool | What it shares | Compatibility check |
|---|---|---|
| Lake's artifact cache (`LAKE_ARTIFACT_CACHE`, `enableArtifactCache`) | Build outputs, content-addressed, per toolchain, across all workspaces. Each workspace still clones its dependencies' sources. Experimental and off by default. | Lake's input hashes. |
| Mathlib's `lake exe cache get` | Downloaded olean archives in `~/.cache/mathlib`. Each checkout still unpacks a full copy. | Mathlib's file hashes. |
| [turbo-lean](https://github.com/Th0rgal/turbo-lean) | Hardlinks or copies `.lake/packages` and verified modules of `.lake/build` from the main checkout into a worktree. | Byte-identical manifest, toolchain and Lake config. |
| [RepoProver](https://github.com/facebookresearch/repoprover) | Symlinks `.lake/packages` of every agent worktree to one base project. | None in code; the docs require identical manifests. |
| [Autoform #275](https://github.com/facebookresearch/autoform-bot/issues/275) | Copy-on-write copies of `.lake/packages` from a donor project. Rejects symlinked package directories by design. | Revisions must match the manifest. |
| [texra lean-build-cache](https://github.com/texra-ai/texra-lean-skills) | APFS clones of a warm primary worktree's `.lake`. | Byte-identical manifest, toolchain and lakefile. |

Lake's artifact cache shares build outputs, which can include the project's
own modules, while lean-cache shares the dependencies' sources and oleans. The
two do not combine yet. With Lake 4.33, `LAKE_ARTIFACT_CACHE=true` in a
project whose shared packages belong to another user fails with
`failed to cache artifact: operation not permitted`, because Lake tries to
move the shared packages' artifacts into its own cache. The combination with
a personal cache is untested.

Tools that refuse symlinked package directories also refuse a project set up
by `lean-cache use`. `lake exe cache get` succeeds in such a project without
writing to the shared tree, so setup instructions that run it still work.

## Shared host

When several Unix users share one machine, a dedicated owner account holds
the cache, and members of a group read it. Commands that change the cache, such
as `install`, switch to the owner with sudo, which asks for your password on a
terminal if the host requires one. Without a terminal they fail instead of
asking.
[admin/README.md](admin/README.md) lists the one-time root steps.
[`admin/setup-standalone.sh`](admin/setup-standalone.sh) sets up a fresh host
in one run for every local user, and also installs an hourly self-update
timer, so read it before you run it.
[Security boundary on shared hosts](DESIGN.md#security-boundary-on-shared-hosts)
lists what the commands that run as the owner trust. Shared hosts need git 2.46
or later, because `use` adds a wildcard `safe.directory` entry.

## What `use` changes outside the project

- **Git hooks.** `post-checkout` and `reference-transaction` run
  `lean-cache refresh`, which repeats the compatibility check when a checkout
  changes the toolchain or the manifest, and restores a stored build for the
  new commit. `post-commit` prints a reminder that `publish-build` can store
  the build; `LEAN_CACHE_NO_COMMIT_HINT=1` turns it off. The hooks live in
  the repository's hooks directory, which all its worktrees share. Each hook
  carries a marker, and `use` never overwrites a hook without one. When
  `core.hooksPath` is set, `use` installs no hooks, and you can call
  `lean-cache refresh` from your own hook instead.
- **`~/.gitconfig`.** On a shared host, `use` adds one `safe.directory`
  entry for the cache, so that git accepts repositories another user owns,
  and says so when it does.
- **`~/.elan`.** On a shared host, the cache keeps its own elan under
  `ROOT`, and `use` links `~/.elan` to it when `~/.elan` does not exist, is a
  dangling symlink, or links to another lean-cache root. Any other `~/.elan`
  stays as it is.
- **Build store.** `~/.cache/lean-global-cache/builds`, which `publish-build`
  and cold builds through `lean-cache build` write. Per project
  and toolchain it keeps the newest build, the newest that compiled, and the 6
  most recently used of the last 7 days. Storing a build prunes its project,
  `use` prunes the whole store once a day, and `prune-builds` does so on demand.
- **Event log.** `$LOG_DIR/events.<user>.log`, with one line for each
  install, `use`, stored or restored build, `verify` run, build-slot wait and
  cold build sent to the background. `stats` summarizes it.

## Uninstall

1. In each repository, run `lean-cache unuse`. It removes the package links
   and lean-cache's hooks, and Lake clones the dependencies itself on the next
   build.
2. Remove `~/.local/bin/lean-cache`, and `~/.local/bin/lake` if it is the
   shim (`grep -l LEAN_CACHE_LAKE_SHIM ~/.local/bin/lake` prints its name if
   so).
3. Remove the data. The package trees are read-only, so make them writable
   first:
   `chmod -R u+w ~/.local/share/lean-global-cache && rm -rf ~/.local/share/lean-global-cache ~/.cache/lean-global-cache`.
   Toolchains in your own elan stay; `elan toolchain uninstall` removes them.
4. On a shared host, also remove `~/.elan` if it is a symlink into the
   cache, and remove the git entry with
   `git config --global --fixed-value --unset safe.directory '<ROOT>/lakes/*'`.
   The administrator removes `/etc/lean-cache/lean-cache.conf`, and
   `/etc/sudoers.d/lean-cache` if it exists.

## Commands

| Command | What it does |
|---|---|
| `use [version] [path]` | link the compatible packages, install the hooks, restore a stored build |
| `unuse [path]` | remove the links and hooks |
| `status [path]` | show what is shared, why the rest is not, and the hook and build state |
| `publish-build [path]` | build, then store this worktree's `.lake/build` for its commit |
| `build [--wait] [path]` | run `lake build` under the build-slot queue |
| `clean [path]` | remove `.lake/build` |
| `install <version>` / `uninstall <version>` | add or remove a Mathlib release |
| `add-package <version> <git-url>` | add another package to an installed release and to later installs |
| `list` | show installed versions and their sizes |
| `check-env` | check how your toolchain and git are set up for the cache |
| `verify` | check that the cache is complete, read-only and owned by `OWNER`; exits 1 on a failure |
| `stats [--since DAYS]` | summarize the event log |

`lean-cache --help` lists the rest. A version can be written `4.30`, `4.30.0`,
`v4.30.0`, `leanprover/lean4:v4.30.0`, or as a release candidate such as
`4.30.0-rc2`; `4.30` means `4.30.0`. When the path is a directory that is not
itself a Lake project, `use`, `unuse`, `refresh`, `seed-build`,
`publish-build` and `clean` act on every Lake project beneath it.

### Parallel builds

A cold build of a project can occupy many cores for a long time. Through
`lean-cache build`, warm and incremental builds start at once, while a cold
full build first waits for one of `LEAN_CACHE_BUILD_SLOTS` slots shared by the
whole machine (default 2). `lean-cache slots` shows who holds them, and
`LEAN_CACHE_BUILD_SLOTS=0` turns the queue off. When a cold build would block
a foreground Claude Code tool call, it exits with code 75 and prints the
command to run in the background instead; `--wait` or
`LEAN_CACHE_FORCE_WAIT=1` builds anyway.

Worktrees at the same commit do not repeat each other's cold build. The first
one with no uncommitted changes builds and stores its result; one that starts
meanwhile waits, then starts from that result.

To hand builds to a job scheduler of your own, set `BUILD_RUNNER` to a command
prefix, for example `BUILD_RUNNER="nice -n 10"`. Every `lake build` that
lean-cache starts, warm or cold, then runs through it, and lean-cache takes no
slots. The runner decides when a build starts. It must run the command it is
given in the current directory and pass on its exit code. When it does not run
the command, it must exit with 75 (try again in the background) or 125 to 127.
For a build that may wait without a limit, it gets
`CLAUDE_BASH_MODE=background`.

The optional `lake` shim sends bare `lake build` through the same queue.
`INSTALL_LAKE_SHIM=1 ./deploy.sh` installs it as `~/.local/bin/lake`, and
refuses when a `lake` that it did not install is already there. Keep
`~/.local/bin` ahead of elan's directory on `PATH`. A later `./deploy.sh`
without the setting removes the shim, so put `INSTALL_LAKE_SHIM=1` in
`~/.config/lean-cache/lean-cache.conf` to keep it.

## Configuration

A personal cache needs no configuration. Environment variables override the
config file, which overrides the defaults.

| Setting | Env var | Default |
|---|---|---|
| OWNER | `LEAN_CACHE_OWNER` | current user |
| GROUP | `LEAN_CACHE_GROUP` | current group |
| ROOT | `LEAN_CACHE_ROOT` | `~/.local/share/lean-global-cache` |
| ELAN_DIR | `LEAN_CACHE_ELAN_DIR` | `$ROOT/elan` when ROOT is configured, else your `ELAN_HOME` or `~/.elan` |
| BIN | `LEAN_CACHE_BIN` | the running `lean-cache` |
| BUILDS | `LEAN_CACHE_BUILDS` | `~/.cache/lean-global-cache/builds` |
| BUILD_KEEP_COUNT | `LEAN_CACHE_BUILD_KEEP_COUNT` | `6` recently used builds per project and toolchain |
| BUILD_KEEP_DAYS | `LEAN_CACHE_BUILD_KEEP_DAYS` | `7` days that an unused build stays |
| INSTALL_LAKE_SHIM | `LEAN_CACHE_INSTALL_LAKE_SHIM` | `0` |
| BUILD_RUNNER | `LEAN_CACHE_BUILD_RUNNER` | empty: no runner. Set the variable to an empty value to turn a configured runner off |
| LOG_DIR | `LEAN_CACHE_LOG_DIR` | `$ROOT/log` |
| | `LEAN_CACHE_LOCK_WAIT` | seconds to wait for a busy lock: 3600 for installs, 300 for the build store |
| | `LEAN_CACHE_AUTO_INSTALL` | `1`; `0` makes `use` fail when the version is missing |

The config file is shell, sourced from `LEAN_CACHE_CONF` if that is set, and
otherwise from the first of `~/.config/lean-cache/lean-cache.conf`,
`/etc/lean-cache/lean-cache.conf` and `/etc/lean-cache.conf` that exists.
`lean-cache config` prints the resolved settings. A package of lean-cache can
ship defaults for the CLI in `lib/lean_global_cache/defaults.conf`, next to its
`bin/`; the config file overrides them.

## Platforms and limitations

- Linux is the supported platform, and CI runs the test suite there. On
  macOS the scripts run under the stock Bash 3.2, but the suite only
  emulates macOS. macOS has no `flock(1)`, so cold builds neither queue nor
  wait for each other, and every other lock is a lock directory. A killed
  process can leave one behind as `<lock>.d`; remove it only after
  confirming that its holder has exited. Windows is not supported.
- The filesystem that holds your projects must support symlinks. Keep the
  build store on the same filesystem as your worktrees, because restoring a
  build hardlinks `.olean` files and copies them across filesystems.
- The cache holds one Mathlib per Lean release, at that release's tag. Each
  takes about 7.5 GB, and only `uninstall` removes one.
- `lake update` needs writable dependencies, so run `lean-cache unuse` first
  and `lean-cache use` afterwards. `use` keeps the copies Lake downloaded.
  `lean-cache use --clean` deletes the whole `.lake/packages` directory,
  including unshared packages and any edits in them, before linking. Run it
  only if every local package there is disposable.
- Concurrent builds in one worktree, or a checkout while a build runs there,
  can race with restoring a stored build. Give each agent its own worktree.

## More

- [DESIGN.md](DESIGN.md): internals and the shared-host security boundary.
- [skills/lean-global-cache](skills/lean-global-cache/SKILL.md): an Agent
  Skill that teaches coding agents to use the cache. Install it with
  `npx skills add jesyspa/lean-global-cache --skill lean-global-cache`.
- [bench/](bench/README.md): an optional benchmark harness. No measurements
  are published yet.
- [docs/testing.md](docs/testing.md): how the test suites are organized.

## License

Apache License 2.0; see [LICENSE](LICENSE).
