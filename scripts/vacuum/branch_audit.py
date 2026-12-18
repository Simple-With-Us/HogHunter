"""Inventory local branches independently of worktrees and preserve proven squash tips."""
from __future__ import annotations

import collections
import datetime as dt
import fcntl
import hashlib
import os
from pathlib import Path
import re
import select
import stat
import subprocess
import time

from . import budget
from .commit_audit import OLD, Repository, SHA, _git, local_git_env
from .lost_work import SLUG, _save, private_root, read_private

MAIN = "refs/remotes/origin/main"
HEADS = "refs/heads/"
ARCHIVE = "refs/hoghunter/squash/"
TASK = re.compile(r"[a-z][a-z0-9-]{0,30}/([a-z][a-z0-9]{0,12}-[1-9]\d*)-[a-z0-9][a-z0-9._-]{0,120}", re.I)
ERRORS = (OSError, ValueError, subprocess.SubprocessError, budget.BudgetExceeded)


def inventory(repo):
    """Cover every local branch, including branches left behind by a removed worktree."""
    rows = []
    fmt = "%(refname)%00%(objectname)%00%(tree)%00%(committerdate:unix)%00%(worktreepath)%00%(symref)"
    merged = set(_git(repo.path, "for-each-ref", "--merged=" + repo.main,
                      "--format=%(refname)", HEADS).splitlines())
    output = _git(repo.path, "for-each-ref", "--format=" + fmt, HEADS)
    for line in output.split("\n") if output else ():
        ref, head, tree, stamp, checkout, symref = line.split("\0")
        if not ref.startswith(HEADS) or not SHA.fullmatch(head) or not SHA.fullmatch(tree):
            raise ValueError("unqualified branch")
        if ref == HEADS + "main":
            continue
        row = dict(branch=ref[len(HEADS):], head=head, tree=tree, committed=int(stamp),
                   attached=bool(checkout), symbolic=bool(symref))
        if ref in merged:
            row["relation"] = "on_main"
        elif tree in repo.trees:
            row.update(relation="tree_on_main", matching_main_commit=repo.trees[tree])
        elif head in repo.previous_main():
            previous, match = repo.previous_main()[head]
            row.update(relation="previous_main", previous_main_tip=previous, matching_main_commit=match)
        else:
            row["relation"] = "needs_review"
        rows.append(row)
    if (_git(repo.path, "rev-parse", MAIN) != repo.main
            or output != _git(repo.path, "for-each-ref", "--format=" + fmt, HEADS)):
        raise ValueError("main changed during inventory")
    return rows


def witness(repo, row):
    """A first-parent PR squash of this task, with exactly the same base and full tree."""
    task = TASK.fullmatch(row["branch"])
    if not task or row["attached"] or row["symbolic"] or row["relation"] != "tree_on_main":
        return None
    match = row["matching_main_commit"]
    parent, subject = _git(repo.path, "show", "-s", "--format=%P%n%s", match).split("\n", 1)
    pr = re.search(r" \(#([1-9]\d*)\)$", subject)
    if (not SHA.fullmatch(parent) or not pr
            or not re.search(r"(?<![a-z0-9])" + re.escape(task[1]) + r"(?![a-z0-9])", subject, re.I)):
        return None
    if (_git(repo.path, "merge-base", "--all", row["head"], repo.main) != parent
            or _git(repo.path, "rev-parse", parent + "^{tree}") == row["tree"]
            or _git(repo.path, "rev-list", "--merges", "-1", parent + ".." + row["head"])):
        return None
    return int(pr[1])


def checkout_guards(path, name, head):
    """Validate all registered worktrees, including detached rebases and bisects."""
    common = path / ".git"
    guards = []
    directories = [common]
    linked = common / "worktrees"
    if linked.is_symlink():
        raise ValueError("unsafe worktree registry")
    if linked.exists():
        directories.extend(linked.iterdir())
    for directory in directories:
        if directory.is_symlink() or not directory.is_dir():
            raise ValueError("invalid worktree metadata")
        if (directory / "HEAD.lock").exists():
            raise ValueError("worktree HEAD changing")
        for marker in ("rebase-merge/head-name", "rebase-apply/head-name", "BISECT_START",
                       "rebase-merge/update-refs"):
            record = directory / marker
            if record.exists() and (record.is_symlink() or record.stat().st_size > 65536
                                    or {name, HEADS + name}.intersection(record.read_text().splitlines())):
                raise ValueError("branch reserved by an operation")
        key = "HEAD" if directory == common else "worktrees/" + directory.name + "/HEAD"
        if not re.fullmatch(r"[a-zA-Z0-9_./-]+", key):
            raise ValueError("unsupported worktree identifier")
        file = directory / "HEAD"
        if file.is_symlink() or not file.is_file():
            raise ValueError("missing worktree HEAD")
        value = file.read_text().rstrip("\n")
        if value.startswith("ref: refs/heads/"):
            target = value[5:]
            if target == HEADS + name or not re.fullmatch(r"[a-zA-Z0-9_./-]+", target):
                raise ValueError("attached or unsupported HEAD")
            guards.append((key, target))
        elif SHA.fullmatch(value) and value != head:
            guards.append((key, value))
        else:
            raise ValueError("detached tip in use or unknown HEAD")
    return sorted(guards)


def receipt_file(directory, repo, name, tip):
    key = "\0".join((repo, name, tip)).encode()
    return directory / (hashlib.sha256(key).hexdigest() + ".json")


def verify_receipt(directory, repo, row):
    """Only seat-verified merged PRs can graduate from a tree match to an archive."""
    private_root(directory)
    name, tip = row["branch"], row["head"]
    record = read_private(receipt_file(directory, repo.path.name, name, tip), 4096)
    if not isinstance(record, dict):
        raise ValueError("invalid merge record")
    head = record.get("head_sha")
    base = record.get("base_sha")
    when = record.get("merged_at")
    if (record.get("branch") != name or record.get("repo") != repo.path.name
            or record.get("local_head") != tip or record.get("base_ref") != "main"
            or type(record.get("pr")) is not int or record["pr"] != row["pr"]
            or not isinstance(when, str) or not when.endswith("Z")
            or not isinstance(head, str) or not SHA.fullmatch(head)
            or not isinstance(base, str) or not SHA.fullmatch(base)
            or _git(repo.path, "rev-parse", row["matching_main_commit"] + "^") != base
            or _git(repo.path, "rev-parse", head + "^{tree}") != row["tree"]
            or _git(repo.path, "merge-base", "--all", head, repo.main) != base):
        raise ValueError("mismatched merge record")
    return dt.datetime.fromisoformat(when[:-1] + "+00:00").timestamp()


def check_history(path, ref, tip, cutoff):
    """Only retire intact, linear reflogs whose entire history the archive will retain."""
    log = path / ".git/logs" / ref
    if log.resolve(strict=True) != log or not stat.S_ISREG(log.lstat().st_mode):
        raise ValueError("unsafe branch reflog")
    if log.stat().st_mtime > cutoff or log.stat().st_size > 1024 * 1024:
        raise ValueError("recent or oversized reflog")
    previous = "0" * 40
    history = set()
    for line in log.read_bytes().splitlines():
        old, new, _ = line.split(b" ", 2)
        previous, expected = new.decode("ascii"), previous
        if old.decode("ascii") != expected or not SHA.fullmatch(previous) or not int(previous, 16):
            raise ValueError("incomplete branch reflog")
        history.add(previous)
    if previous != tip or len(history) > 512:
        raise ValueError("branch history changed")
    if _git(path, "rev-list", "-1", *sorted(history), "--not", tip):
        raise ValueError("branch contains displaced commits")


def check_objects(path, tip, squash):
    """Prove every object introduced by the branch is present without lazy fetching."""
    # Checking only the final tree would miss a file added and removed before
    # squash.  Exclude only the verified common base already retained on main.
    # Git marks a missing object with '?'.  Unknown, oversized or timed-out
    # output is also a hold.  A shallow boundary could hide a missing parent.
    if _git(path, "rev-parse", "--is-shallow-repository") != "false":
        raise ValueError("shallow repository")
    objects = _git(path, "rev-list", "--objects", "--no-object-names", "--missing=print",
                   tip, "^" + squash + "^").splitlines()
    if tip not in objects or not all(SHA.fullmatch(oid) for oid in objects):
        raise ValueError("incomplete branch objects")


def transaction(path, commands, validate=None):
    """Git locks the expected refs at prepare.  EOF before commit aborts the transaction."""
    proc = budget.spawn(["/usr/bin/git", "-C", str(path), "update-ref", "--no-deref", "--stdin"],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                        bufsize=0, env=local_git_env())
    try:
        with proc.stdin, proc.stdout:
            for step in ("start", "prepare", "commit"):
                if step == "prepare":
                    for command in commands:
                        proc.stdin.write((command + "\n").encode())
                proc.stdin.write((step + "\n").encode())
                if (not select.select([proc.stdout], [], [], budget.timeout(4))[0]
                        or proc.stdout.readline() != (step + ": ok\n").encode()):
                    raise ValueError("reference transaction rejected")
                if step == "prepare" and validate:
                    validate()
        if proc.wait(timeout=budget.timeout(4)):
            raise ValueError("reference transaction failed")
    finally:
        if proc.poll() is None:
            try:
                proc.wait(timeout=1)
            except subprocess.TimeoutExpired:
                budget.kill_group(proc)
        budget.unregister(proc)


def archive(path, name, tip, main, squash, cutoff, directory):
    """Rebuild evidence at the point of use.  A report alone never authorizes a ref change."""
    if not TASK.fullmatch(name) or not all(SHA.fullmatch(x) for x in (tip, main, squash)):
        raise ValueError("invalid archive request")
    if path.resolve(strict=True) != path or (path / ".git").is_symlink():
        raise ValueError("unsafe repository path")
    # This is the same lock as Fleet Tools lane new and lane retire.
    lock = path / ".git/fleet-lane-new.flock"
    fd = os.open(lock, os.O_RDONLY | os.O_NONBLOCK | os.O_CREAT | os.O_NOFOLLOW, 0o660)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("unsafe lane lock")
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if not os.path.samestat(info, lock.lstat()):
            raise ValueError("lane lock replaced")
        return _locked_archive(path, name, tip, main, squash, cutoff, directory)
    finally:
        os.close(fd)


def _locked_archive(path, name, tip, main, squash, cutoff, directory):
    repo = Repository(path, False)
    ref = HEADS + name
    saved = ARCHIVE + tip + "/" + name
    config = _git(path, "config", "--name-only", "--list").lower().splitlines()
    if (main != repo.main or _git(path, "rev-parse", HEADS + "main") != main
            or (path / ".git/objects/info/alternates").exists()
            or (path / ".git/objects").is_symlink() or (path / ".git/info/grafts").exists()
            or _git(path, "rev-parse", "--path-format=absolute", "--git-common-dir") != str(path / ".git")
            or _git(path, "rev-parse", "--show-ref-format") != "files"):
        raise ValueError("unverified main or repository")
    rows = inventory(repo)
    row = next((r for r in rows if r["branch"] == name), None)
    if (not row or row["head"] != tip or row["committed"] > cutoff
            or row.get("matching_main_commit") != squash):
        raise ValueError("squash evidence changed")
    row["pr"] = witness(repo, row)
    if not row["pr"]:
        raise ValueError("unverified local squash")
    merged = verify_receipt(directory, repo, row)
    if merged > cutoff or row["committed"] > merged:
        raise ValueError("recent merge or branch reused")
    if squash not in _git(path, "rev-list", "--first-parent", "-2048", main).splitlines():
        raise ValueError("squash outside first-parent history")
    if (_git(path, "for-each-ref", "--format=%(refname)", "refs/remotes/*/" + name)
            or any(key.startswith("branch." + name.lower() + ".") for key in config)
            or ref in _git(path, "for-each-ref", "--format=%(symref)").splitlines()):
        raise ValueError("tracking or referenced branch")
    check_history(path, ref, tip, min(cutoff, merged + 1))
    check_objects(path, tip, squash)
    guards = checkout_guards(path, name, tip)
    # Pin first.  Even a crash between transactions leaves the original commit reachable.
    def direct(key):
        return _git(path, "for-each-ref", "--format=%(refname) %(objectname) %(symref)", key)

    if not direct(saved):
        transaction(path, [f"verify {ref} {tip}", f"create {saved} {tip}"])

    def recheck():
        if direct(saved) != f"{saved} {tip} " or direct(ref) != f"{ref} {tip} ":
            raise ValueError("symbolic or conflicting reference")
        check_history(path, ref, tip, min(cutoff, merged + 1))
        check_objects(path, tip, squash)
        if (guards != checkout_guards(path, name, tip)
                or _git(path, "rev-parse", HEADS + "main") != main
                or _git(path, "for-each-ref", "--format=%(refname)", "refs/remotes/*/" + name)):
            raise ValueError("worktree registry changed")

    transaction(path, [f"verify {saved} {tip}", f"verify {MAIN} {main}",
                       f"delete {ref} {tip}"], recheck)
    try:
        checkout_guards(path, name, tip)
    except ERRORS:
        # A non-cooperating Git client can switch outside the fleet lock.
        # Never overwrite a branch it has since created or moved.
        transaction(path, [f"create {ref} {tip}"])
        raise
    return saved


def report(root, previous, now, apply=False, directory=None):
    """Take a bounded private inventory.  Persist incomplete coverage as an explicit gap."""
    repos, errors = [], []
    older = {(r["repo"], b["branch"], b["head"], b.get("matching_main_commit"))
             for r in previous.get("repos", []) for b in r["branches"]
             if not b["attached"] and b.get("pr") and not b.get("archive")}
    for path in sorted(root.iterdir()):
        if not (path / ".git").exists():
            continue
        try:
            if not re.fullmatch(SLUG, path.name):
                raise ValueError("invalid repo name")
            repo = Repository(path, False)
            rows = inventory(repo)
            first = {}
            archived = False
            for row in rows:
                other = first.setdefault(row["tree"], row["branch"])
                if other != row["branch"]:
                    row["same_tree_as"] = other
                if row["relation"] != "tree_on_main" or row["attached"]:
                    continue
                try:
                    pr = witness(repo, row)
                    if not pr:
                        continue
                    row["pr"] = pr
                    key = (path.name, row["branch"], row["head"], row["matching_main_commit"])
                    if (apply and not archived and key in older and row["committed"] <= now - OLD
                            and 600 <= now - previous["observed_at"] <= 3600):
                        if directory is None or not receipt_file(directory, path.name, key[1], key[2]).exists():
                            row["awaiting_receipt"] = True
                            continue
                        row["archive"] = archive(path, key[1], key[2], repo.main, key[3], now - OLD, directory)
                        archived = True
                except ERRORS:
                    row["held"] = True
            repos.append(dict(repo=path.name, main=repo.main, branches=rows))
        except ERRORS:
            errors.append(path.name)
    counts = collections.Counter(b["relation"] for r in repos for b in r["branches"])
    return dict(observed_at=now, repos=repos, unavailable=errors, relations=dict(counts),
                state="partial" if errors else "checked" if repos else "unchecked",
                unattached_review=sum(not b["attached"] and b["relation"] == "needs_review"
                                      for r in repos for b in r["branches"]),
                archived=sum("archive" in b for r in repos for b in r["branches"]),
                awaiting_receipt=sum("awaiting_receipt" in b for r in repos for b in r["branches"]),
                held=sum("held" in b for r in repos for b in r["branches"]))


def find_task(state_dir, task):
    """Private, on-demand lookup.  Never treat a missing name as proof of absence."""
    private_root(state_dir)
    if not re.fullmatch(r"[a-zA-Z][a-zA-Z0-9]{0,12}-[1-9]\d*", task):
        raise ValueError("invalid task identifier")
    data = read_private(state_dir / "branches.json")
    if not 0 <= time.time() - data["observed_at"] <= 3600:
        raise ValueError("stale branch inventory")
    pattern = re.compile(r"(?<![a-z0-9])" + re.escape(task) + r"(?![a-z0-9])", re.I)
    return dict(observed_at=data["observed_at"], state=data["state"],
                matches=[dict(repo=r["repo"], **b) for r in data["repos"] for b in r["branches"]
                         if pattern.search(b["branch"])])


def tick(root, state_dir, apply=False):
    private_root(state_dir)
    target = state_dir / "branches.json"
    fd = os.open(state_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            previous = read_private(target)
        except FileNotFoundError:
            previous = {}
        directory = state_dir / "merges"
        directory.mkdir(mode=0o700, exist_ok=True)
        private_root(directory)
        with budget.scope(budget.WorkBudget(90)):
            result = report(root, previous, time.time(), apply, directory)
        if result["repos"]:
            _save(target, result)
        return {k: v for k, v in result.items() if k not in ("repos", "unavailable")}
    finally:
        os.close(fd)
