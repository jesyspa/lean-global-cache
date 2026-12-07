"""Benchmark ways of provisioning Lean/mathlib git worktrees (see README.md).

Linux only. Everything a run writes lives in a fresh directory under --scratch.
"""

import argparse
import datetime
import hashlib
import json
import os
import platform
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
MATHLIB_URL = "https://github.com/leanprover-community/mathlib4"
MODULES = 8

METHODS = {
    "standard": {
        "cold": ["git worktree add", "lake exe cache get"],
        "warm": ["git worktree add", "lake exe cache get"],
    },
    "lake-artifact-cache": {
        "cold": ["git worktree add", "lake exe cache get"],
        "warm": ["git worktree add", "lake exe cache get"],
    },
    "reflink": {
        "cold": ["git worktree add", "lake exe cache get"],
        "warm": ["git worktree add", "cp -a --reflink=always <worktree 1>/.lake"],
    },
    "lean-cache": {
        "cold": ["git worktree add", "lean-cache use (installs the version)",
                 "after the first build: lean-cache publish-build"],
        "warm": ["git worktree add", "lean-cache use (seeds .lake/build)"],
    },
}


class StepFailed(Exception):
    pass


def session_memory(sessions):
    """Summed (RSS, PSS) in bytes of every process in the given sessions."""
    rss = pss = 0
    for entry in os.scandir("/proc"):
        if not entry.name.isdigit():
            continue
        try:
            with open(f"/proc/{entry.name}/stat") as f:
                session = int(f.read().rsplit(")", 1)[1].split()[3])
            if session not in sessions:
                continue
            with open(f"/proc/{entry.name}/smaps_rollup") as f:
                for line in f:
                    if line.startswith("Rss:"):
                        rss += int(line.split()[1]) * 1024
                    elif line.startswith("Pss:"):
                        pss += int(line.split()[1]) * 1024
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            # Best effort: a process may exit, or be a setuid helper, mid-sample.
            continue
    return rss, pss


def run_parallel(commands, env, log, timeout, interval):
    """Run [(argv, cwd)] concurrently; return per-command and whole-group data.

    Each command leads its own session, so its descendants are attributable.
    """
    procs, results, sessions = [], [None] * len(commands), set()
    peak = [0, 0]
    done = threading.Event()

    def sample():
        while not done.is_set():
            rss, pss = session_memory(sessions)
            peak[0], peak[1] = max(peak[0], rss), max(peak[1], pss)
            done.wait(interval)

    def reap(i, proc, start):
        _, status, usage = os.wait4(proc.pid, 0)
        proc.returncode = os.waitstatus_to_exitcode(status)
        results[i] = {
            "seconds": time.monotonic() - start,
            "exit_status": proc.returncode,
            "max_process_rss_bytes": usage.ru_maxrss * 1024,
        }

    sampler = threading.Thread(target=sample)
    waiters = []
    start = time.monotonic()
    try:
        with open(log, "ab") as out:
            for i, (argv, cwd) in enumerate(commands):
                out.write(f"$ {' '.join(map(str, argv))}  # in {cwd}\n".encode())
                out.flush()
                began = time.monotonic()
                proc = subprocess.Popen(
                    argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                    stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
                procs.append(proc)
                sessions.add(proc.pid)
                waiters.append(threading.Thread(target=reap, args=(i, proc, began)))
                waiters[-1].start()
        sampler.start()
        for waiter in waiters:
            waiter.join(max(0, start + timeout - time.monotonic()))
        if any(w.is_alive() for w in waiters):
            raise StepFailed(f"timeout after {timeout}s, log {log.name}")
        wall = time.monotonic() - start
    finally:
        done.set()
        for proc in procs:
            if proc.returncode is None:
                os.killpg(proc.pid, signal.SIGKILL)
        for waiter in waiters:
            waiter.join()
        if sampler.ident is not None:
            sampler.join()
    group = {"wall_seconds": wall, "peak_tree_rss_bytes": peak[0],
             "peak_tree_pss_bytes": peak[1]}
    return results, group


def disk_usage(root):
    """Size of a trial directory; every inode is counted once.

    A hardlinked file is attributed to the first component walked, and `wt`
    (the worktrees) is walked last.
    """
    seen, components = set(), {}
    names = sorted(os.listdir(root), key=lambda n: (n == "wt", n))

    def add(path, total):
        st = os.lstat(path)
        if (st.st_dev, st.st_ino) in seen:
            return
        seen.add((st.st_dev, st.st_ino))
        total["apparent_bytes"] += st.st_size
        total["allocated_bytes"] += st.st_blocks * 512

    def fail(error):
        raise error

    for name in names:
        total = components[name] = {"apparent_bytes": 0, "allocated_bytes": 0}
        top = os.path.join(root, name)
        add(top, total)
        if os.path.isdir(top) and not os.path.islink(top):
            for base, dirs, files in os.walk(top, onerror=fail):
                for child in dirs + files:
                    add(os.path.join(base, child), total)
    return {
        "apparent_bytes": sum(c["apparent_bytes"] for c in components.values()),
        "allocated_bytes": sum(c["allocated_bytes"] for c in components.values()),
        "components": components,
    }


def fs_used(path):
    os.sync()
    st = os.statvfs(path)
    return (st.f_blocks - st.f_bfree) * st.f_frsize


def filesystem_type(path):
    best, kind = "", "unknown"
    with open("/proc/self/mountinfo") as f:
        for line in f:
            left, right = line.split(" - ", 1)
            mount = left.split()[4].replace("\\040", " ")
            if (str(path) + "/").startswith(mount.rstrip("/") + "/") and len(mount) >= len(best):
                best, kind = mount, right.split()[0]
    return kind


def proc_field(path, key):
    with open(path) as f:
        for line in f:
            if line.startswith(key):
                return line.split(":", 1)[1].strip()
    return "unknown"


def host_info(scratch):
    return {
        "cpu_model": proc_field("/proc/cpuinfo", "model name"),
        "logical_cpus": len(os.sched_getaffinity(0)),
        "ram_bytes": int(proc_field("/proc/meminfo", "MemTotal").split()[0]) * 1024,
        "kernel": platform.release(),
        "machine": platform.machine(),
        "scratch_filesystem": filesystem_type(scratch),
    }


class Run:
    def __init__(self, args):
        self.args = args
        self.tag = args.lean
        self.slug = self.tag.replace(".", "-")
        scratch = args.scratch.resolve()
        home = Path.home()
        for shared in (home / ".cache", home / ".elan",
                       home / ".local/share/lean-global-cache"):
            if scratch.is_relative_to(shared.resolve()):
                sys.exit(f"bench: --scratch {scratch} is inside {shared}")
        scratch.mkdir(parents=True, exist_ok=True)
        self.dir = Path(tempfile.mkdtemp(prefix="lean-bench.", dir=scratch))
        self.logs = self.dir / "logs"
        self.tools = self.dir / "tools"
        self.elan = self.dir / "elan"
        self.template = self.dir / "template"
        for d in (self.logs, self.tools, self.elan / "bin"):
            d.mkdir(parents=True)

    def env(self, state, **extra):
        """A from-scratch environment: nothing of the caller's but the proxies."""
        env = {k: v for k, v in os.environ.items()
               if k.lower() in ("http_proxy", "https_proxy", "no_proxy")}
        env.update({
            "PATH": f"{self.elan}/bin:{self.tools}:/usr/local/bin:/usr/bin:/bin",
            "LANG": "C.UTF-8",
            "HOME": str(state / "home"),
            "XDG_CACHE_HOME": str(state / "xdg-cache"),
            "XDG_CONFIG_HOME": str(state / "home/.config"),
            "XDG_DATA_HOME": str(state / "home/.local/share"),
            "MATHLIB_CACHE_DIR": str(state / "xdg-cache/mathlib"),
            "TMPDIR": str(state / "tmp"),
            "ELAN_HOME": str(self.elan),
            "LEAN_CACHE_ELAN_DIR": str(self.elan),
            "LAKE_CACHE_DIR": str(state / "lake-cache"),
            "LEAN_CACHE_CONF": str(state / "no-config"),
            "LEAN_CACHE_ROOT": str(state / "lean-cache-root"),
            "LEAN_CACHE_BUILDS": str(state / "lean-cache-builds"),
            "LEAN_CACHE_BIN": str(self.tools / "lean-cache"),
            "LEAN_CACHE_BUILD_LOCK_DIR": str(state / "tmp"),
            "LEAN_CACHE_BUILD_SLOTS": "0",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_TERMINAL_PROMPT": "0",
        })
        env.update(extra)
        return env

    def make_state(self, name):
        state = self.dir / name
        for d in ("home", "xdg-cache", "tmp", "lean-cache-root", "wt"):
            (state / d).mkdir(parents=True)
        (state / "lean-cache-root/elan").symlink_to(self.elan)
        return state

    def step(self, argv, cwd, env, log):
        results, group = run_parallel(
            [(argv, cwd)], env, self.logs / log, self.args.timeout,
            self.args.sample_interval)
        result = results[0] | {k: v for k, v in group.items() if k != "wall_seconds"}
        if result["exit_status"] != 0:
            raise StepFailed(
                f"{' '.join(Path(str(a)).name for a in argv[:4])} "
                f"exited {result['exit_status']}, log {log}")
        return result

    def output(self, argv, cwd, env):
        return subprocess.run(argv, cwd=cwd, env=env, check=True, text=True,
                              stdout=subprocess.PIPE).stdout.strip()

    def install_toolchain(self, state, env):
        shutil.copy(self.args.elan, self.elan / "bin/elan")
        for proxy in ("lean", "lake"):
            (self.elan / "bin" / proxy).symlink_to("elan")
        self.step(["elan", "toolchain", "install", f"leanprover/lean4:{self.tag}"],
                  state, env, "prepare.log")

    def prepare(self):
        """Install the toolchain and commit the benchmark project; not timed."""
        shutil.copy(REPO / "bin/lean-cache", self.tools / "lean-cache")
        state = self.make_state("prepare")
        env = self.env(state, MATHLIB_NO_CACHE_ON_UPDATE="1")
        self.install_toolchain(state, env)
        write_project(self.template, self.tag)
        self.step(["lake", "update"], self.template, env, "prepare.log")
        pinned = (self.template / "lean-toolchain").read_text().strip()
        if pinned != f"leanprover/lean4:{self.tag}":
            raise StepFailed(f"lake update left lean-toolchain at {pinned}")
        for argv in (["git", "init", "-q"], ["git", "add", "-A"],
                     ["git", "-c", "user.name=bench", "-c", "user.email=bench@invalid",
                      "commit", "-qm", "benchmark project"]):
            self.step(argv, self.template, env, "prepare.log")
        manifest = json.loads((self.template / "lake-manifest.json").read_text())
        self.manifest = {p["name"]: p["rev"] for p in manifest["packages"]}
        versions = {
            "lean": self.output(["lean", "--version"], self.template, env),
            "lake": self.output(["lake", "--version"], self.template, env),
            "elan": self.output(["elan", "--version"], self.template, env),
            "git": self.output(["git", "--version"], self.template, env),
            "lean_cache_commit": self.output(
                ["git", "-C", str(REPO), "describe", "--always", "--dirty"],
                REPO, os.environ),
            "lean_cache_sha256": hashlib.sha256(
                (self.tools / "lean-cache").read_bytes()).hexdigest(),
        }
        shutil.rmtree(self.template / ".lake")
        remove_tree(state)
        return versions

    def unsupported(self, method):
        if method == "reflink":
            src, dst = self.dir / "probe", self.dir / "probe.copy"
            src.write_bytes(b"x" * 65536)
            probe = subprocess.run(["cp", "--reflink=always", src, dst],
                                   capture_output=True, text=True)
            src.unlink()
            dst.unlink(missing_ok=True)
            if probe.returncode != 0:
                return f"cp --reflink=always fails on {filesystem_type(self.dir)}"
        if method == "lake-artifact-cache":
            sources = self.elan / "toolchains" / f"leanprover--lean4---{self.tag}"
            env_lean = sources / "src/lean/lake/Lake/Config/Env.lean"
            if "LAKE_ARTIFACT_CACHE" not in env_lean.read_text():
                return f"Lake {self.tag} does not read LAKE_ARTIFACT_CACHE"
        return None

    def provision(self, method, state, env, index, log):
        wt = state / "wt" / f"{index:02d}"
        commands = [(["git", "worktree", "add", "-q", "--detach", wt, "HEAD"],
                     state / "repo")]
        if method == "lean-cache":
            commands.append((["lean-cache", "use", wt], wt))
        elif method == "reflink" and index > 1:
            commands.append((["cp", "-a", "--reflink=always",
                              state / "wt/01/.lake", wt / ".lake"], state))
        else:
            commands.append((["lake", "exe", "cache", "get"], wt))
        steps = [self.step(argv, cwd, env, log) for argv, cwd in commands]
        total = {"seconds": sum(s["seconds"] for s in steps), "steps": steps}
        for key in ("max_process_rss_bytes", "peak_tree_rss_bytes", "peak_tree_pss_bytes"):
            total[key] = max(s[key] for s in steps)
        return wt, total

    def check_shared_revisions(self, state, wt, env):
        packages = state / "lean-cache-root/lakes" / self.slug / "packages"
        for name, rev in self.manifest.items():
            if not (packages / name).is_dir():
                raise StepFailed(f"package {name} is missing from the cache")
            cached = self.output(["git", "-C", str(packages / name), "rev-parse", "HEAD"],
                                 wt, env)
            if cached != rev:
                raise StepFailed(f"package {name}: manifest {rev}, cache {cached}")
            if not (wt / ".lake/packages" / name).is_symlink():
                raise StepFailed(f"package {name} is not linked from the cache")

    def trial(self, method, repeat, record, save):
        name = f"{method}.{repeat}"
        state = self.make_state(name)
        extra = {}
        if method == "lake-artifact-cache":
            extra["LAKE_ARTIFACT_CACHE"] = "true"
        env = self.env(state, **extra)
        log = f"{name}.log"
        baseline = fs_used(self.dir)
        self.step(["git", "clone", "-q", "--no-hardlinks", self.template, state / "repo"],
                  state, env, log)
        worktrees = []
        for index in range(1, max(self.args.counts) + 1):
            wt, provision = self.provision(method, state, env, index, log)
            worktrees.append(wt)
            entry = {"index": index, "cache": "cold" if index == 1 else "warm",
                     "provision": provision}
            record["worktrees"].append(entry)
            if method == "lean-cache" and index == 1:
                self.check_shared_revisions(state, wt, env)
            entry["first_build"] = self.step(["lake", "build"], wt, env, log)
            entry["ready_seconds"] = provision["seconds"] + entry["first_build"]["seconds"]
            if method == "lean-cache" and index == 1:
                entry["publish_build"] = self.step(
                    ["lean-cache", "publish-build", wt], wt, env, log)
            if index in self.args.counts:
                used = fs_used(self.dir) - baseline
                record["disk"].append({"worktrees": index, "fs_used_delta_bytes": used}
                                      | disk_usage(state))
            save()
        for count in self.args.counts:
            for i, wt in enumerate(worktrees[:count], 1):
                with open(wt / "Bench/Base.lean", "a") as f:
                    f.write(f"\ndef edit_{count}_{i} : Nat := {i}\n")
            builds, group = run_parallel(
                [(["lake", "build"], wt) for wt in worktrees[:count]], env,
                self.logs / log, self.args.timeout, self.args.sample_interval)
            failed = sum(b["exit_status"] != 0 for b in builds)
            if failed:
                raise StepFailed(f"{failed} of {count} concurrent builds failed, log {log}")
            record["concurrent"].append(
                {"worktrees": count, "total_build_seconds": sum(b["seconds"] for b in builds),
                 "builds": builds} | group)
            save()
        if not self.args.keep:
            remove_tree(state)


def remove_tree(path):
    """Remove a run tree, including package trees lean-cache sealed read-only."""
    subprocess.run(["chmod", "-R", "u+w", str(path)], check=True)
    shutil.rmtree(path)


def write_project(root, tag):
    (root / "Bench").mkdir(parents=True)
    (root / "lean-toolchain").write_text(f"leanprover/lean4:{tag}\n")
    (root / ".gitignore").write_text(".lake/\n")
    (root / "lakefile.toml").write_text(
        'name = "bench"\ndefaultTargets = ["Bench"]\n\n'
        f'[[require]]\nname = "mathlib"\ngit = "{MATHLIB_URL}"\nrev = "{tag}"\n\n'
        '[[lean_lib]]\nname = "Bench"\n')
    (root / "Bench/Base.lean").write_text("import Mathlib.Tactic\n\ndef base : Nat := 1\n")
    for i in range(1, MODULES + 1):
        (root / f"Bench/M{i}.lean").write_text(
            "import Bench.Base\n\n"
            f"theorem t{i} (a b : ℤ) : (a + b) ^ {i + 1} = (b + a) ^ {i + 1} := by ring\n")
    (root / "Bench.lean").write_text(
        "".join(f"import Bench.M{i}\n" for i in range(1, MODULES + 1)))


def method_order(methods, repeat):
    shift = (repeat - 1) % len(methods)
    return methods[shift:] + methods[:shift]


def print_plan(args):
    print(f"Lean toolchain leanprover/lean4:{args.lean}, mathlib tag {args.lean}")
    print(f"Worktree counts {args.counts}, {args.repeats} repeat(s)")
    print("\nPreparation (not timed): install the toolchain into the run's own "
          "ELAN_HOME;\n  generate the project, `lake update`, commit it with its manifest.")
    for method in args.methods:
        print(f"\n{method}")
        if method in ("reflink", "lake-artifact-cache"):
            print("  support: probed at run time, else recorded as unsupported")
        if method == "lake-artifact-cache":
            print("  env: LAKE_ARTIFACT_CACHE=true, LAKE_CACHE_DIR=<trial>/lake-cache")
        print(f"  worktree 1 (cold cache): {'; '.join(METHODS[method]['cold'])}")
        if max(args.counts) > 1:
            print(f"  worktrees 2..{max(args.counts)} (warm cache): "
                  f"{'; '.join(METHODS[method]['warm'])}")
        print("  each worktree: `lake build`, timed")
        print(f"  disk usage after worktrees {args.counts}")
        print(f"  then concurrent `lake build` in {args.counts} edited worktrees")
    print("\nOrder:")
    for repeat in range(1, args.repeats + 1):
        print(f"  repeat {repeat}: {', '.join(method_order(args.methods, repeat))}")


def parse_args():
    def counts(text):
        values = sorted({int(v) for v in text.split(",")})
        if values[0] < 1:
            raise argparse.ArgumentTypeError(f"worktree count {values[0]} < 1")
        return values

    def methods(text):
        names = text.split(",")
        unknown = [n for n in names if n not in METHODS]
        if unknown:
            raise argparse.ArgumentTypeError(f"unknown method(s) {unknown}")
        return names

    def lean(text):
        if not re.fullmatch(r"v\d+\.\d+\.\d+(-rc\d+)?", text):
            raise argparse.ArgumentTypeError(f"not a release tag: {text}")
        return text

    p = argparse.ArgumentParser(prog="bench/run.sh", description=__doc__.split("\n")[0])
    p.add_argument("--dry-run", action="store_true", help="print the plan and exit")
    p.add_argument("--allow-network", action="store_true",
                   help="permit downloads; required for a real run")
    p.add_argument("--scratch", type=Path, help="parent of the run directory")
    p.add_argument("--lean", type=lean, default="v4.33.0",
                   help="Lean release and mathlib tag (default %(default)s)")
    p.add_argument("--methods", type=methods, default=list(METHODS))
    p.add_argument("--counts", type=counts, default=[1, 5, 10])
    p.add_argument("--repeats", type=int, default=3)
    p.add_argument("--elan", default=shutil.which("elan"),
                   help="elan binary to copy into the run (default: from PATH)")
    p.add_argument("--timeout", type=int, default=4 * 3600, help="seconds per step")
    p.add_argument("--sample-interval", type=float, default=0.25,
                   help="seconds between memory samples")
    p.add_argument("--keep", action="store_true", help="keep trial directories")
    args = p.parse_args()
    if not args.dry_run:
        if not args.allow_network:
            p.error("--allow-network not given; a real run downloads")
        if args.scratch is None:
            p.error("--scratch not given")
        if args.elan is None:
            p.error("no elan on PATH and no --elan")
    return args


def main():
    args = parse_args()
    if args.dry_run:
        print_plan(args)
        return 0
    run = Run(args)
    results_path = run.dir / "results.json"
    results = {
        "schema": 1,
        "started": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "host": host_info(run.dir),
        "config": {"lean": args.lean, "mathlib_rev": args.lean, "counts": args.counts,
                   "repeats": args.repeats, "sample_interval_seconds": args.sample_interval},
        "trials": [],
    }

    def save():
        results_path.write_text(json.dumps(results, indent=2) + "\n")

    print(f"run directory: {run.dir}", flush=True)
    results["versions"] = run.prepare()
    results["config"]["manifest"] = run.manifest
    results["toolchain_disk"] = disk_usage(run.elan)
    save()
    failures = 0
    for repeat in range(1, args.repeats + 1):
        for method in method_order(args.methods, repeat):
            record = {"method": method, "repeat": repeat, "status": "running",
                      "worktrees": [], "disk": [], "concurrent": []}
            results["trials"].append(record)
            reason = run.unsupported(method)
            if reason:
                record.update(status="unsupported", reason=reason)
            else:
                print(f"repeat {repeat}: {method}", flush=True)
                try:
                    run.trial(method, repeat, record, save)
                    record["status"] = "ok"
                except StepFailed as error:
                    # The other methods are independent; keep measuring them.
                    record.update(status="failed", reason=str(error))
                    failures += 1
                    print(f"repeat {repeat}: {method} failed: {error}", file=sys.stderr)
            save()
    print(f"results: {results_path}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
