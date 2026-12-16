"""Read-only publication evidence for old lanes.  Never authorizes retirement."""
from __future__ import annotations

import collections
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import time

from . import budget
from .lost_work import SLUG, _save, private_root, read_private

SHA = re.compile(r"[0-9a-f]{40}")
AGE = 86400
MAX_ROWS = 1000
MAX_AGE = 15 * 60


def server_rows(document, now):
    """Validate the private, path-free fleet-server-lanes v1 inventory separately from Doctor."""
    stamp = dt.datetime.strptime(document["generatedAt"], "%Y-%m-%dT%H:%M:%SZ").replace(
        tzinfo=dt.timezone.utc).timestamp()
    section = document["lanes"]
    rows = section["items"]
    if (document.get("tool") != "fleet-server-lanes" or document.get("host") != "server"
            or type(document.get("schemaVersion")) is not int or document["schemaVersion"] != 1
            or not 0 <= now - stamp <= MAX_AGE or document.get("truncated") is not False
            or section.get("state") != "OK" or not isinstance(rows, list)
            or not 1 <= len(rows) <= MAX_ROWS or type(document.get("totalLanes")) is not int
            or len(rows) != document["totalLanes"]):
        raise ValueError("unqualified server inventory")
    seen = set()
    for row in rows:
        if not isinstance(row, dict):
            raise ValueError("malformed server row")
        key = (row.get("repo"), row.get("lane"))
        if (not all(isinstance(s, str) for s in key) or key in seen
                or row.get("host") != "server" or row.get("path") is not None):
            raise ValueError("ambiguous server lane")
        seen.add(key)
    return stamp, rows


def _git(repo, *args):
    # Do not let a caller's GIT_DIR, replacement objects, a partial clone fetch
    # or an optional index refresh change what this local observation means.
    env = {"PATH": "/usr/bin:/bin", "HOME": str(Path.home()), "LC_ALL": "C",
           "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_REPLACE_OBJECTS": "1",
           "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "", "GIT_TERMINAL_PROMPT": "0"}
    result = budget.run_process(
        ["/usr/bin/git", "-C", str(repo), "-c", "core.fsmonitor=false", *args],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        env=env, timeout=4)
    if result.returncode or len(result.stdout) > 2**20:
        raise ValueError("Git observation unavailable")
    return result.stdout.decode().rstrip("\n")


def github_heads(repo):
    """Use only the managed relay.  A partial page walk is never negative evidence."""
    heads = {}
    for page in range(1, 41):
        args = {"repo": repo, "page": page, "per_page": 50}
        result = budget.run_process(
            [str(Path.home() / ".local/bin/simple-git"), "call", "gr_wf_branches",
             "--args-json", json.dumps(args), "--json"], stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=12)
        if result.returncode or len(result.stdout) > 2**20:
            raise ValueError("branch inventory unavailable")
        payload = json.loads(result.stdout)["structured"]
        rows = payload["branches"]
        if (type(payload["page"]) is not int or payload["page"] != page
                or not isinstance(rows, list) or len(rows) > 50
                or type(payload["has_more"]) is not bool):
            raise ValueError("invalid branch inventory")
        for item in rows:
            name, sha = item["name"], item["sha"]
            if not isinstance(name, str) or not name or name in heads or not SHA.fullmatch(sha):
                raise ValueError("ambiguous branch inventory")
            heads[name] = sha
        if not payload["has_more"]:
            if "main" not in heads:
                raise ValueError("missing default branch")
            return heads
    raise ValueError("incomplete branch inventory")


class Repository:
    def __init__(self, path, live):
        self.path = path
        if (path.resolve(strict=True) != path or (path / ".git").is_symlink()
                or not (path / ".git").is_dir()):
            raise ValueError("invalid integration checkout")
        origin = _git(path, "config", "--get", "remote.origin.url")
        if not re.fullmatch(r"(?:https://github\.com/|git@github\.com:)Simple-With-Us/"
                            + re.escape(path.name) + r"(?:\.git)?", origin, re.I):
            raise ValueError("unexpected origin")
        if _git(path, "rev-parse", "--is-shallow-repository") != "false":
            raise ValueError("shallow history")
        self.main = _git(path, "rev-parse", "--verify", "refs/remotes/origin/main^{commit}")
        if not SHA.fullmatch(self.main):
            raise ValueError("invalid main")
        self.heads = github_heads("Simple-With-Us/" + path.name) if live else None
        if live and self.heads["main"] != self.main:
            raise ValueError("mirror does not match GitHub")
        self.trees = set(_git(path, "log", "-2048", "--format=%T", self.main).splitlines())
        self.worktrees = self.registered()

    def registered(self):
        result = {}
        for record in _git(self.path, "worktree", "list", "--porcelain", "-z").split("\0\0"):
            fields = record.split("\0")
            if len(fields) < 3 or not fields[0].startswith("worktree ") or not fields[1].startswith("HEAD "):
                continue
            path, head = fields[0][9:], fields[1][5:]
            if path in result or not SHA.fullmatch(head):
                raise ValueError("ambiguous registration")
            result[path] = head
        return result

    def compare(self, path, reported):
        head = self.worktrees[str(path)]
        if (not head.startswith(reported) or path.resolve(strict=True) != path
                or (path / ".git").is_symlink() or not (path / ".git").is_file()
                or _git(path, "rev-parse", "--verify", "HEAD") != head
                or Path(_git(path, "rev-parse", "--path-format=absolute", "--git-common-dir"))
                != self.path / ".git"):
            raise ValueError("checkout changed")
        count = int(_git(self.path, "rev-list", "--count", self.main + ".." + head))
        if count == 0:
            relation = "on_main"
        elif _git(self.path, "rev-parse", head + "^{tree}") in self.trees:
            relation = "tree_on_main"
        else:
            # Compare the lane's net changes, including deletions and mode
            # changes.  Unrelated changes on main need not obscure a squash.
            base = _git(self.path, "merge-base", self.main, head)
            def changed(other):
                paths = _git(self.path, "diff-tree", "-r", "--no-renames", "--no-ext-diff",
                             "--no-textconv", "--name-only", "-z", other, head)
                return set(paths.split("\0")) - {""}
            delta = changed(base)
            relation = ("no_net_change" if not delta else
                        "off_main" if delta.intersection(changed(self.main)) else "paths_on_main")
        evidence = {"head": head, "main": self.main, "relation": relation, "ahead_of_main": count}
        if self.heads is not None:
            # A missing tip can also be a deleted branch, a squash or an
            # ancestor of another branch.  Never call it proof of local-only work.
            evidence["live_branch_tip"] = head in self.heads.values()
            if count == 0 or evidence["live_branch_tip"]:
                evidence["outside_live_branches"] = 0
            else:
                # Count only with every remote tip available.  A stale or
                # partial clone may lack objects for other people's branches.
                try:
                    evidence["outside_live_branches"] = int(_git(
                        self.path, "rev-list", "--count", head, "--not", *sorted(set(self.heads.values()))))
                except ValueError:
                    evidence["outside_live_branches"] = None
        if _git(path, "rev-parse", "--verify", "HEAD") != head:
            raise ValueError("checkout changed during observation")
        return evidence


def audit(rows, code_root, lanes_root, *, live=False):
    repos = {}
    records = []
    gaps = []
    skipped = 0
    for row in rows:
        # Keep coverage failures separate from commit evidence.  Never copy
        # raw paths, branch names, exception text or malformed labels.
        labels = {key: row.get(key) for key in ("repo", "lane")}
        valid_labels = all(isinstance(s, str) and re.fullmatch(SLUG, s) for s in labels.values())
        stage = "inventory"
        try:
            if (not valid_labels or row.get("state") != "OK" or row.get("layout") != "seat"
                    or not isinstance(row.get("head"), str) or not re.fullmatch("[0-9a-f]{7,40}", row["head"])
                    or not all(type(row.get(k)) is int and row[k] >= 0
                               for k in ("age_seconds", "last_commit_seconds", "dirty_files"))):
                raise ValueError("incomplete lane observation")
            if min(row["age_seconds"], row["last_commit_seconds"]) < AGE:
                skipped += 1
                continue
            name, lane = row["repo"], row["lane"]
            stage = "repository"
            if name not in repos:
                repos[name] = None
                repos[name] = Repository(code_root / name, live)
            repo = repos[name]
            if repo is None:
                raise ValueError("repository unavailable")
            stage = "worktree"
            evidence = repo.compare(lanes_root / name / lane, row["head"])
            records.append(dict(evidence, repo=name, lane=lane, dirty_files=row["dirty_files"]))
        except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError, budget.BudgetExceeded):
            gaps.append(dict(labels if valid_labels else {}, stage=stage))
    expected = len(rows) - skipped
    counts = collections.Counter(row["relation"] for row in records)
    state = "checked" if len(records) == expected else "partial" if records else "unchecked"
    result = {"state": state, "expected": expected, "qualified": len(records), "recent": skipped,
              "dirty": sum(r["dirty_files"] > 0 for r in records), "relations": dict(counts),
              "source": "github" if live else "mirror", "lanes": records,
              "unverified": gaps, "unverified_by_stage": dict(collections.Counter(g["stage"] for g in gaps))}
    if live:
        result["branch_coverage_unknown"] = sum(r["outside_live_branches"] is None for r in records)
        result["off_main_without_live_branch"] = sum(
            r["relation"] == "off_main" and bool(r["outside_live_branches"]) for r in records)
        if result["branch_coverage_unknown"] and state == "checked":
            result["state"] = "partial"
    return result


def server_tick(report_path, state_dir, *, live=False):
    """Write a private point-in-time report, separate from the durable dirty ledger."""
    private_root(state_dir)
    stamp, rows = server_rows(read_private(report_path), time.time())
    with budget.scope(budget.WorkBudget(180 if live else 50)):
        result = audit(rows, (Path.home() / "Code").resolve(strict=True),
                       (Path.home() / "apps/lanes").resolve(strict=True), live=live)
    result["observed_at"] = stamp
    target = state_dir / ("github-commits.json" if live else "mirror-commits.json")
    # A slow verification may finish after another run.  Never roll a newer
    # snapshot back or lose a valid report to a completely failed read.
    directory = os.open(state_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if not 0 <= time.time() - stamp <= MAX_AGE:
            raise ValueError("inventory expired during audit")
        try:
            previous = read_private(target)
        except FileNotFoundError:
            previous = {}
        if previous.get("observed_at", 0) > stamp:
            raise ValueError("report superseded")
        if result["state"] != "unchecked":
            _save(target, result)
    finally:
        os.close(directory)
    return {k: v for k, v in result.items() if k not in ("lanes", "unverified")}
