#!/usr/bin/env python3
"""Regression tests for the Hog Hunter reclaim engine.

Deliberately narrow: these cover the pure functions that can fail SILENTLY.
A reclaim engine that no-ops and reports success is worse than one that is
down, because the operator believes disk was handled.

Run:  python3 scripts/test-hoghunter-clean.py
"""
from __future__ import annotations

import ast
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import types
from pathlib import Path
from unittest import mock

ENGINE = Path(__file__).resolve().parent / "hoghunter-clean"


def load_engine():
    loader = importlib.machinery.SourceFileLoader("hoghunter_clean", str(ENGINE))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    # @dataclass resolves annotations via sys.modules[cls.__module__], so the
    # module must be registered BEFORE exec.  Skipping this raises
    # AttributeError: 'NoneType' object has no attribute '__dict__'.
    sys.modules[spec.name] = mod
    loader.exec_module(mod)          # __main__ guard keeps this from running
    return mod


def test_snapshot_timestamp(hh):
    """tmutil wants a bare stamp, not the full snapshot name.

    Regression: passing the full name made tmutil exit 22 with "is not a valid
    disk", so the whole snapshot/SHRINK tier no-opped.  Found 2026-09-30 at
    17G free with two prunable snapshots present.
    """
    cases = {
        "com.apple.TimeMachine.2026-09-30-045412.local": "2026-09-30-045412",
        "com.apple.TimeMachine.2026-09-30-200105.local": "2026-09-30-200105",
        "com.apple.backup.2026-09-30-123456.local":     "2026-09-30-123456",
        # Already-bare input must pass through unchanged (idempotent).
        "2026-09-30-145514":                            "2026-09-30-145514",
    }
    for given, want in cases.items():
        got = hh.snapshot_timestamp(given)
        assert got == want, f"{given!r} -> {got!r}, want {want!r}"
        # A derived stamp must never still carry the prefix or suffix --
        # that is the exact condition that produced exit 22.
        assert not got.startswith("com.apple."), got
        assert not got.endswith(".local"), got


def test_snapshot_derivation_is_lossless(hh):
    """Every real snapshot name must reduce to a non-empty stamp.

    An empty or whitespace stamp would be handed to tmutil as an argument and
    either delete nothing or, worse, target the wrong thing.
    """
    for name in ("com.apple.TimeMachine.2026-01-02-030405.local",
                 "com.apple.backup.2026-12-31-235959.local"):
        stamp = hh.snapshot_timestamp(name)
        assert stamp.strip() == stamp and stamp, f"bad stamp {stamp!r} from {name!r}"
        assert len(stamp) == len("2026-01-02-030405"), stamp


def test_find_output_keeps_a_newline_inside_a_path(hh):
    """find -print0 must not split a path that contains a newline.

    A newline-split path would truncate or delete the wrong file.
    """
    raw = b"/tmp/plain.log\0/tmp/has\nnewline.log\0"
    assert hh.split_find_output(raw) == ["/tmp/plain.log", "/tmp/has\nnewline.log"]
    assert hh.split_find_output(b"") == []
    assert hh.split_find_output(b"\0\0") == []


def test_report_path_stays_on_one_line(hh):
    shown = hh.report_path("/tmp/has\nnewline.log")
    assert shown == "/tmp/has\\nnewline.log"
    assert "\n" not in shown
    assert "\x1b" not in hh.report_path("/tmp/\x1b[2Jcleared")
    assert "\n" not in hh.report_path("oops\npath")
    # Printable non-ASCII must not crash the report or get mangled.
    assert hh.report_path("/tmp/caf\u00e9.log") == "/tmp/caf\u00e9.log"
    assert hh.report_path("/tmp/\u65e5\u672c\u8a9e.log") == "/tmp/\u65e5\u672c\u8a9e.log"
    # Lone surrogates from os.fsdecode become visible \udcXX text, not a crash.
    assert "\\udc80" in hh.report_path("/tmp/\udc80odd.log")


def test_log_scan_skips_repo_trees(hh):
    """~/Code and ~/apps hold source checkouts, not rotatable daemon logs."""
    roots = {p.resolve() for p in hh.log_scan_roots()}
    assert (hh.HOME / "Code").resolve() not in roots
    assert (hh.HOME / "apps").resolve() not in roots
    assert (hh.HOME / "Library/Logs").resolve() in roots


def test_disk_bands(hh):
    """Band thresholds are what decide whether the semi-safe and expensive tiers
    open at all, so they are pinned here instead of left to drift with a
    refactor.  Asserted relative to the module constants so a deliberate
    retune does not need a test edit, but a boundary that is off by one still
    fails."""
    c, a, h = hh.DISK_CRITICAL_GB, hh.DISK_ACUTE_GB, hh.DISK_HEALTHY_GB
    assert c < a < h, f"bands out of order: critical={c} acute={a} healthy={h}"
    cases = [
        (h + 10, "healthy"), (h - 0.1, "ok"),
        (a - 0.1, "acute"),  (c - 0.1, "critical"),
        (c / 2, "critical"), (0, "critical"),
    ]
    for free, want in cases:
        b = hh.Band(disk_free_gb=free, disk_used_pct=0, swap_used_pct=0,
                    load1=0, cheap_only=False)
        assert b.disk_band == want, f"{free}G -> {b.disk_band}, want {want}"


# --------------------------------------------------------------------------
# Pacing, budget, and fail-closed probes (Oct 9 2026, issue #111)
#
# A full read-only scan of this Mac takes about 22 s.  The 900 s timeout was
# the apply loop: 1,710 tiny Codex marker files, chunks of 1 to 3, and a 5 to
# 20 s sleep plus a host re-read after every chunk.  These tests pin the cure.
# --------------------------------------------------------------------------

class FakeClock:
    """A clock that only moves when the code under test sleeps or does work."""

    def __init__(self):
        self.now = 1000.0
        self.sleeps = []

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.now += seconds


@contextlib.contextmanager
def fake_time(hh, clock):
    """Swap the engine's `time` name for the fake clock, never the real module."""
    real = hh.time
    hh.time = types.SimpleNamespace(
        monotonic=clock.monotonic, sleep=clock.sleep, time=real.time, strftime=real.strftime,
    )
    try:
        yield
    finally:
        hh.time = real
        hh.set_budget(0)


def test_dir_bytes_uses_du_once_without_counting_its_descendants(hh):
    root = Path(tempfile.mkdtemp(prefix="hhclean-dir-bytes-"))
    try:
        deep = root / "child" / "grandchild"
        deep.mkdir(parents=True)
        (deep / "payload").write_bytes(b"x" * 8192)
        seen = []

        def fake_run(cmd, timeout):
            seen.append((cmd, timeout))
            return "8\t"

        with mock.patch.object(hh, "_run", side_effect=fake_run):
            size = hh.dir_bytes(str(root), max_depth=0)
        assert size == 8192, f"deep subtree should be counted once, got {size}"
        assert len(seen) == 1, seen
        assert seen[0][0][-1] == str(root / "child"), seen
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_dir_bytes_cuts_du_timeout_to_remaining_scan_budget(hh):
    root = Path(tempfile.mkdtemp(prefix="hhclean-dir-budget-"))
    try:
        (root / "child").mkdir()
        clock = FakeClock()
        seen = []

        def fake_run(cmd, timeout):
            seen.append(timeout)
            clock.now += timeout
            return "4\t"

        with fake_time(hh, clock):
            hh.set_budget(2.0)
            with mock.patch.object(hh, "_run", side_effect=fake_run):
                size = hh.dir_bytes(str(root), max_depth=0)
            assert size == 4096
            # The du timeout is cut to the SCAN's share of the budget, not the whole run: the
            # deletes need the rest.
            assert len(seen) == 1 and 0 < seen[0] <= 2.0, seen
            assert seen[0] < 2.0, (
                f"the du timeout must be cut to the scan share "
                f"({2.0 * hh.SCAN_BUDGET_FRACTION:.1f}s), not the whole run budget")
            assert hh._SCAN_BUDGET_EXHAUSTED is True
            # And the run budget still has time in it, which is the whole point of the split.
            assert hh.budget_left() > 0, hh.budget_left()
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_the_scan_cannot_spend_the_budget_the_deletes_need(hh):
    """A slow scan used to eat the whole budget: the apply phase then started with nothing, deleted
    nothing, and the next run rescanned the same tree and ate the budget again -- a livelock, not
    progress.  Measured 2026-10-19: a 900 s budget, 1 of 23 applied, zero bytes freed.  The scan now
    gets a fixed share, so the deletes always get the rest."""
    clock = FakeClock()
    called = []

    def slow_rule():
        called.append("slow")
        clock.now += 8.0      # past the scan's 6 s share, short of the 10 s run budget
        return []

    def later_rule():
        called.append("later")
        return []

    original_rules = hh.RULES
    hh.RULES = {"slow": (slow_rule, ""), "later": (later_rule, "")}
    try:
        out, err = io.StringIO(), io.StringIO()
        with fake_time(hh, clock), \
                mock.patch.object(hh, "read_band", return_value=calm_band(hh)), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = hh.main(["--scan", "--json", "--budget-sec=10"])
        report = json.loads(out.getvalue())
        assert code == 0
        assert called == ["slow"], called
        assert report["scan_truncated"] is True
        assert report["budget_exhausted"] is True
        # The scan stopped at its share and the run budget still has time for the deletes.
        assert hh.budget_left() > 0, hh.budget_left()
    finally:
        hh.RULES = original_rules


def test_the_scan_probes_are_bounded_by_the_scan_share(hh):
    """Every probe a scan rule starts has to be bounded by the scan's share of
    the budget.  The lsof pass and the find walk run once per candidate, and
    a host that is too loaded to answer answers none of them, so a fixed
    timeout lets repeated hangs eat the share the deletes need."""
    hh.set_budget(600)
    try:
        # A scan with a generous share gets its usual limits.
        assert hh.scan_op_timeout(180.0) == 180.0
        assert hh.scan_op_timeout(25.0) == 25.0
        # A scan with almost nothing left must not start a long command.
        hh._SCAN_DEADLINE = time.monotonic() + 0.5
        assert hh.scan_op_timeout(180.0) <= 1.0
        # A scan that has spent its share answers in the minimum.
        hh._SCAN_DEADLINE = time.monotonic() - 1.0
        assert hh.scan_op_timeout(180.0) == 1.0
    finally:
        hh.set_budget(0)


def test_the_lsof_snapshot_is_bounded_by_the_scan_share(hh):
    """The system-wide lsof pass used a fixed 180s timeout.  It runs once per
    candidate while the snapshot is young, so repeated hangs could spend the
    whole scan share."""
    _reset_open_snapshot(hh)
    hh.set_budget(600)
    hh._SCAN_PHASE = True          # a probe takes the clock of its phase
    try:
        hh._SCAN_DEADLINE = time.monotonic() - 1.0
        with mock.patch.object(hh.subprocess, "run",
                               side_effect=subprocess.TimeoutExpired("lsof", 1)) as run:
            assert hh.open_handles("/Users/jay/work") == 1, "a failed look is not an empty room"
        assert run.call_args.kwargs["timeout"] == 1.0, "the timeout must follow the scan share"
    finally:
        hh.set_budget(0)
        hh._SCAN_PHASE = False
        _reset_open_snapshot(hh)


def test_the_find_probe_is_bounded_by_the_scan_share(hh):
    """The find walk in touched_since used a fixed 120s timeout and runs once
    per candidate, so it could spend the whole scan share."""
    hh.set_budget(600)
    hh._SCAN_PHASE = True          # a probe takes the clock of its phase
    try:
        hh._SCAN_DEADLINE = time.monotonic() - 1.0
        with mock.patch.object(hh.subprocess, "run",
                               side_effect=subprocess.TimeoutExpired("find", 1)) as run:
            assert hh.touched_since("/Users/jay/work", 0.0625) is True, "a failed look reads as touched"
        assert run.call_args.kwargs["timeout"] == 1.0
    finally:
        hh.set_budget(0)
        hh._SCAN_PHASE = False


def test_the_candidate_loops_stop_when_the_scan_share_is_spent(hh):
    """The rules walk whole trees per candidate.  Without a deadline check the
    loop can spend the scan share and leave the deletes with nothing -- the
    livelock the budget split exists to stop."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        cache = home / "Library" / "Caches" / "SomeApp"
        cache.mkdir(parents=True)
        (cache / "blob.bin").write_bytes(b"x" * 1024)
        hh.set_budget(600)
        try:
            hh._SCAN_DEADLINE = time.monotonic() - 1.0
            with mock.patch.object(hh, "HOME", home), \
                 mock.patch.object(hh, "open_handles", return_value=0), \
                 mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
                 mock.patch.object(hh, "touched_since", return_value=False), \
                 mock.patch.object(hh, "dir_bytes", return_value=64 * 1024 * 1024):
                assert hh.rule_app_caches() == [], "the scan is over, so no candidate is chosen"
                assert hh.rule_agent_state() == []
            assert hh._SCAN_BUDGET_EXHAUSTED is True, "the run has to say the scan hit its share"
        finally:
            hh.set_budget(0)
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_the_probe_timeout_follows_the_phase_it_runs_in(hh):
    """Round 5: the rules that predate the budget split started their own
    subprocesses with a FIXED timeout (90 s, 60 s, 15 s).  `scan()` only
    checks the deadline BETWEEN rules, so a rule that started with its share
    nearly spent could still run a 90 s walk and eat the reserve the deletes
    need -- the exact livelock the budget split exists to break.

    Every probe now takes its timeout from the clock of the phase it runs in:
    the scan share during the scan, the whole budget after it.
    """
    hh.set_budget(600)
    try:
        # The scan share is nearly spent.
        hh._SCAN_DEADLINE = time.monotonic() + 0.5
        hh._SCAN_PHASE = True
        try:
            assert hh.probe_timeout(90.0) <= 1.0, hh.probe_timeout(90.0)
            assert hh.probe_timeout(60.0) <= 1.0, hh.probe_timeout(60.0)
            assert hh.probe_timeout(15.0) <= 1.0, hh.probe_timeout(15.0)
            # A generous share still gets the usual limits.
            hh._SCAN_DEADLINE = time.monotonic() + 300
            assert hh.probe_timeout(90.0) == 90.0, hh.probe_timeout(90.0)
        finally:
            hh._SCAN_PHASE = False
        # Outside the scan the WHOLE budget applies, not the scan share.
        assert hh.probe_timeout(90.0) == 90.0, hh.probe_timeout(90.0)
        # With the whole budget nearly spent the probe is cut to what is left.
        hh._DEADLINE = time.monotonic() + 0.5
        assert hh.probe_timeout(90.0) <= 5.0, hh.probe_timeout(90.0)
    finally:
        hh.set_budget(0)
        hh._SCAN_PHASE = False


def test_the_rule_deadline_follows_the_phase_it_runs_in(hh):
    """A rule's own wall clock must not outlive the phase it runs in.  A rule
    that starts with the scan share nearly spent cannot then walk for another
    90 s and eat the reserve the deletes need -- that is the round-5 bug in
    its loop form."""
    hh.set_budget(600)
    try:
        hh._SCAN_DEADLINE = time.monotonic() + 20
        hh._SCAN_PHASE = True
        try:
            # 20 s of scan share left, so the rule's deadline is 20 s away --
            # not its own 90 s.
            left = hh.rule_deadline() - time.time()
            assert left <= 20.0, left
            assert left < hh.RULE_BUDGET_SEC, left
        finally:
            hh._SCAN_PHASE = False
        # Outside the scan the whole budget applies, so the rule may use its
        # own budget.
        assert hh.rule_deadline() - time.time() > 20.0
    finally:
        hh.set_budget(0)
        hh._SCAN_PHASE = False


def test_the_scan_phase_flag_is_set_while_the_rules_run_and_cleared_after(hh):
    """The phase flag must be a MODULE global.  A flag assigned inside a
    function without `global` is a local: the report never learns the truth.
    (Lesson: contrib/MM/2026-10-20/fbab9520.)

    Assert it from OUTSIDE the function, where a local assignment would be
    invisible, and assert it is cleared even when a rule raises.
    """
    seen = {}

    def probe_rule():
        seen["phase"] = hh._SCAN_PHASE
        return []

    def boom_rule():
        raise RuntimeError("boom")

    original = hh.RULES
    try:
        hh.RULES = {"probe": (probe_rule, "a test rule")}
        hh.scan(["probe"])
        assert seen["phase"] is True, "the rules run in the scan phase"
        assert hh._SCAN_PHASE is False, "the flag is cleared after the scan"
        hh.RULES = {"probe": (boom_rule, "a test rule")}
        hh.scan(["probe"])
        assert hh._SCAN_PHASE is False, "a broken rule must not leave the scan flag set"
    finally:
        hh.RULES = original
        hh._SCAN_PHASE = False


def test_no_scan_rule_probe_outlives_the_scan_share(hh):
    """Round 5, end to end: run the REAL scan with the scan share nearly
    spent and check every subprocess it starts.  A rule that keeps a fixed
    90 s or 60 s timeout shows up here as a timeout far above the share --
    and that rule would have eaten the reserve the deletes need.
    """
    recorded = []

    def fake_run(cmd, **kwargs):
        recorded.append(kwargs.get("timeout"))
        return subprocess.CompletedProcess(cmd, 1, "", "")

    original_rules = hh.RULES
    try:
        hh.set_budget(600)
        try:
            hh._SCAN_DEADLINE = time.monotonic() + 0.5
            with mock.patch.object(hh.subprocess, "run", side_effect=fake_run):
                hh.scan(None)
        finally:
            hh.set_budget(0)
        assert recorded, "the scan started no probe at all, so this guard proves nothing"
        unbounded = [t for t in recorded if t is None]
        assert not unbounded, f"a subprocess ran with no timeout at all: {unbounded}"
        too_long = [t for t in recorded if t > 1.0]
        assert not too_long, f"probes outlived the scan share: {too_long}"
    finally:
        hh.RULES = original_rules


def test_no_subprocess_timeout_bypasses_the_budget_clocks(hh):
    """Round 5, structural half: a subprocess timeout must come from one of
    the budget clocks, or be a bare literal no longer than
    MIN_HEAVY_START_SEC.  A fixed 90 s or 60 s timeout is longer than the
    scan share on its own, so one rule could spend the whole budget.

    This walks the source, so the next fixed timeout fails here instead of
    waiting for the next review round to find it.
    """
    tree = ast.parse(ENGINE.read_text())
    helpers = {"probe_timeout", "op_timeout", "scan_op_timeout",
               "apply_probe_timeout", "budget_left", "scan_budget_left"}

    def mentions_budget(node):
        for n in ast.walk(node):
            if isinstance(n, ast.Call) and isinstance(n.func, ast.Name) \
                    and n.func.id in helpers:
                return True
        return False

    # Functions that take the timeout as a parameter: the CALLER owns the
    # clock, so those call sites are checked separately.
    param_owners = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.FunctionDef):
            for a in list(node.args.args) + list(node.args.kwonlyargs):
                if a.arg == "timeout":
                    param_owners.add(node.name)

    def timeout_arg(call):
        for kw in call.keywords:
            if kw.arg == "timeout":
                return kw.value
        return None

    problems = []

    class V(ast.NodeVisitor):
        def __init__(self):
            self.timeout_param = None
            self.derived = set()

        def visit_FunctionDef(self, node):
            prev_param, prev_derived = self.timeout_param, self.derived
            self.timeout_param = None
            self.derived = set()
            for a in list(node.args.args) + list(node.args.kwonlyargs):
                if a.arg == "timeout":
                    self.timeout_param = a.arg
            for sub in ast.walk(node):
                if isinstance(sub, ast.Assign) and mentions_budget(sub.value):
                    for t in sub.targets:
                        if isinstance(t, ast.Name):
                            self.derived.add(t.id)
            self.generic_visit(node)
            self.timeout_param, self.derived = prev_param, prev_derived

        def visit_Call(self, node):
            fname = None
            if isinstance(node.func, ast.Attribute) and node.func.attr == "run" \
                    and isinstance(node.func.value, ast.Name) \
                    and node.func.value.id == "subprocess":
                fname = "subprocess.run"
            elif isinstance(node.func, ast.Name) and node.func.id == "_run":
                fname = "_run"
            if fname:
                arg = timeout_arg(node)
                if fname == "_run" and arg is None and node.args:
                    arg = node.args[-1]
                if arg is None:
                    problems.append((fname, node.lineno, "no timeout"))
                elif isinstance(arg, ast.Name) and self.timeout_param \
                        and arg.id == self.timeout_param:
                    # The enclosing function owns it; its call sites are checked.
                    pass
                elif mentions_budget(arg):
                    pass
                elif isinstance(arg, ast.Constant) and isinstance(arg.value, (int, float)):
                    if arg.value > hh.MIN_HEAVY_START_SEC:
                        problems.append((fname, node.lineno, ast.unparse(arg)))
                elif isinstance(arg, ast.Name) and arg.id in self.derived:
                    pass
                else:
                    problems.append((fname, node.lineno, ast.unparse(arg)))
            # A call to a function that takes a timeout parameter must pass a
            # budget clock, or that function is unbounded by construction.
            if isinstance(node.func, ast.Name) and node.func.id in param_owners:
                arg = timeout_arg(node)
                if arg is None and node.args:
                    arg = node.args[-1]
                if arg is None:
                    problems.append((node.func.id, node.lineno, "no timeout argument"))
                elif not mentions_budget(arg):
                    problems.append((node.func.id, node.lineno, ast.unparse(arg)))
            self.generic_visit(node)

    V().visit(tree)
    assert not problems, problems

    # Every use of RULE_BUDGET_SEC must be a default handed to a timeout helper
    # (which clamps it to the phase clock), or live in one of the two places
    # that build a deadline the phase clock caps on top of.  A rule that builds
    # its own deadline from the raw constant can walk for 90 s even with 20 s
    # of the scan share left -- the round-5 bug in its loop form.
    allowed_rule_budget = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) \
                and node.func.id in {"probe_timeout", "op_timeout", "scan_op_timeout"}:
            for a in list(node.args) + [k.value for k in node.keywords]:
                for n in ast.walk(a):
                    if isinstance(n, ast.Name) and n.id == "RULE_BUDGET_SEC":
                        allowed_rule_budget.add(id(n))
    for node in ast.walk(tree):
        if isinstance(node, ast.FunctionDef) and node.name in ("rule_deadline", "dir_bytes"):
            for n in ast.walk(node):
                if isinstance(n, ast.Name) and n.id == "RULE_BUDGET_SEC":
                    allowed_rule_budget.add(id(n))
    loose = [n.lineno for n in ast.walk(tree)
             if isinstance(n, ast.Name) and n.id == "RULE_BUDGET_SEC"
             and isinstance(n.ctx, ast.Load)
             and id(n) not in allowed_rule_budget]
    assert not loose, f"RULE_BUDGET_SEC used outside a clamped deadline: lines {loose}"


def test_the_report_carries_the_measured_free_space_not_just_the_estimate(hh):
    """`applied_bytes` is the size the scan ESTIMATED before each delete; it is not proof that the
    bytes came back.  A delete can free nothing (the file is open elsewhere) and the host can spend
    what was freed in the same minute, so the report carries df's measured change next to the
    estimate.  (Measured 2026-10-19: 6.48 GB estimated, 0.05 GB of actual change.)"""
    clock = FakeClock()
    cands = [marker(hh, i) for i in range(2)]
    out, err = io.StringIO(), io.StringIO()
    with fake_time(hh, clock), \
            mock.patch.object(hh, "scan", return_value=cands), \
            mock.patch.object(hh, "read_band", side_effect=[
                hh.Band(disk_free_gb=10.0, disk_used_pct=90, swap_used_pct=0, load1=0, cheap_only=False),
                hh.Band(disk_free_gb=11.5, disk_used_pct=88, swap_used_pct=0, load1=0, cheap_only=False),
            ]), \
            mock.patch.object(hh, "apply_candidate", side_effect=lambda c: setattr(c, "applied", True)), \
            contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = hh.main(["--clean", "--json", "--budget-sec=60"])
    report = json.loads(out.getvalue())
    assert code == 0
    assert report["disk_free_gb_before"] == 10.0
    assert report["disk_free_gb_after"] == 11.5
    assert report["disk_free_delta_gb"] == 1.5
    # The estimate is still there, and it is still the estimate.
    assert report["applied_bytes"] == 2 * 2048


def test_the_measured_free_space_is_absent_when_the_run_could_not_measure(hh):
    """A run that spends its budget cannot take the final reading.  That is not "freed nothing", so
    the field is absent rather than zero."""
    clock = FakeClock()
    cands = [heavy(hh, i) for i in range(3)]
    band = calm_band(hh, chunk_size=1, pause=0.0)
    # The second heavy item overshoots the deadline, so the run ends with no time left to measure.
    code, report, _err = run_main(hh, ["--clean", "--json", "--budget-sec=100"], cands, band, clock, apply_cost=60.0)
    assert code == 0
    assert report["budget_exhausted"] is True
    assert report["disk_free_delta_gb"] is None
    assert report["disk_free_gb_after"] is None


def test_dir_bytes_keeps_du_timeout_at_30_seconds_without_run_budget(hh):
    root = Path(tempfile.mkdtemp(prefix="hhclean-dir-no-budget-"))
    try:
        (root / "child").mkdir()
        seen = []
        with mock.patch.object(hh, "_run", side_effect=lambda cmd, timeout: seen.append(timeout) or "4\t"):
            assert hh.dir_bytes(str(root), max_depth=0) == 4096
        assert seen == [30.0], seen
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_dir_bytes_counts_a_sparse_file_by_its_allocated_bytes(hh):
    """Swift's compilation cache preallocates sparse files (measured 2026-12-11: a 24 GiB data.v1 holding about 1 MiB on disk), so a logical-size sum reported a 93 MiB tree as 39.7 GB."""
    root = Path(tempfile.mkdtemp(prefix="hhclean-dir-sparse-"))
    try:
        sparse = root / "data.v1"
        with sparse.open("wb") as fh:
            fh.write(b"x" * 4096)
            fh.truncate(64 * 1024 * 1024)
        allocated = sparse.stat().st_blocks * 512
        assert 0 < allocated < sparse.stat().st_size, "the fixture is really sparse"
        assert hh.dir_bytes(str(sparse)) == allocated
        assert hh.dir_bytes(str(root)) == allocated
        plain = root / "plain"
        plain.write_bytes(b"y" * 8192)
        assert hh.dir_bytes(str(plain)) == 8192, "a plain file still counts its logical size"
        fresh = root / "fresh"
        with fresh.open("wb") as fh:
            fh.truncate(32 * 1024 * 1024)
        if fresh.stat().st_blocks == 0:
            assert hh.dir_bytes(str(fresh)) == 32 * 1024 * 1024, \
                "no allocated reading is no evidence, so the logical size stands"
    finally:
        shutil.rmtree(root, ignore_errors=True)


def marker(hh, i, size=2048):
    return hh.Candidate(category="temp-scratch", path=f"/t/.com.openai.codex.{i:04d}", bytes=size,
                        reason="Codex per-run marker file (auto-rotated by Codex)")


def heavy(hh, i, size=64 * 1024 * 1024):
    return hh.Candidate(category="dev-caches", path=f"/c/cache{i}", bytes=size, reason="cache")


def test_plan_chunks_follows_weight_not_file_count(hh):
    """1,710 tiny markers were 570 chunks of 3 with a sleep after each.  A chunk is a slot of work, so they
    are 3 chunks.  Heavy items still take a slot each, three to a chunk."""
    light = [marker(hh, i) for i in range(1710)]
    chunks = hh.plan_chunks(light, 3)
    assert [len(c) for c in chunks] == [600, 600, 510], [len(c) for c in chunks]
    assert hh.plan_chunks(light, 1)[0].__len__() == hh.LIGHT_PER_SLOT
    assert len(hh.plan_chunks(light, 1)) == 9
    big = [heavy(hh, i) for i in range(7)]
    assert [len(c) for c in hh.plan_chunks(big, 3)] == [3, 3, 1]
    snap = hh.Candidate(category="snapshots", path="apfs-snapshot:x", bytes=0, reason="s",
                        tier="semi-safe", op="snapshot-delete")
    assert not hh.is_light(snap), "a snapshot delete is never light"
    assert hh.plan_chunks([], 3) == []


def test_plan_chunks_keeps_every_candidate_once_in_order(hh):
    mixed = []
    for i in range(10):
        mixed.append(heavy(hh, i))
        mixed.extend(marker(hh, 100 * i + j) for j in range(70))
    chunks = hh.plan_chunks(mixed, 2)
    flat = [c for chunk in chunks for c in chunk]
    assert [c.path for c in flat] == [c.path for c in mixed]
    for chunk in chunks:
        weight = sum(1 if hh.is_light(c) else hh.LIGHT_PER_SLOT for c in chunk)
        assert weight <= 2 * hh.LIGHT_PER_SLOT or len(chunk) == 1, weight


def test_apply_order_puts_snapshots_then_the_biggest_first(hh):
    snap = hh.Candidate(category="snapshots", path="apfs-snapshot:x", bytes=0, reason="s",
                        tier="semi-safe", op="snapshot-delete")
    items = [marker(hh, 1), heavy(hh, 1, 10 * 1024 * 1024), snap, heavy(hh, 2, 900 * 1024 * 1024)]
    ordered = sorted(items, key=hh.apply_order)
    assert ordered[0] is snap
    assert [c.bytes for c in ordered[1:]] == sorted((c.bytes for c in items[:2] + items[3:]), reverse=True)


def test_budget_is_unlimited_without_the_flag_and_counts_down_with_it(hh):
    clock = FakeClock()
    with fake_time(hh, clock):
        hh.set_budget(0)
        assert hh.budget_left() == float("inf")
        hh.set_budget(100)
        assert hh.budget_left() == 100
        clock.now += 40
        assert hh.budget_left() == 60
        clock.now += 500
        assert hh.budget_left() == 0, "the budget never goes negative"
    assert hh.budget_left() == float("inf"), "fake_time leaves no budget behind"


def run_main(hh, argv, cands, band, clock, apply_cost=0.0):
    """Run main() against a canned scan.  apply_candidate marks the candidate applied; a heavy one costs apply_cost
    seconds of fake time and a light one nothing.  Returns (exit code, parsed JSON, stderr text)."""
    def fake_apply(c):
        if not hh.is_light(c):
            clock.now += apply_cost
        c.applied = True

    out, err = io.StringIO(), io.StringIO()
    with fake_time(hh, clock), \
            mock.patch.object(hh, "scan", return_value=cands), \
            mock.patch.object(hh, "read_band", return_value=band), \
            mock.patch.object(hh, "apply_candidate", side_effect=fake_apply), \
            contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = hh.main(argv)
    return code, json.loads(out.getvalue()), err.getvalue()


def test_scan_stops_starting_rules_at_budget_and_reports_exhaustion(hh):
    clock = FakeClock()
    called = []

    def slow_empty_rule():
        called.append("first")
        clock.now += 6
        return []

    def later_rule():
        called.append("later")
        return []

    original_rules = hh.RULES
    hh.RULES = {"first": (slow_empty_rule, ""), "later": (later_rule, "")}
    try:
        out, err = io.StringIO(), io.StringIO()
        with fake_time(hh, clock), \
                mock.patch.object(hh, "read_band", return_value=calm_band(hh)), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = hh.main(["--scan", "--json", "--budget-sec=5"])
        report = json.loads(out.getvalue())
        assert code == 0
        assert called == ["first"], called
        assert report["candidates"] == []
        assert report["budget_exhausted"] is True
    finally:
        hh.RULES = original_rules


def test_main_resets_prior_scan_budget_state_when_scan_is_mocked(hh):
    clock = FakeClock()
    hh._SCAN_BUDGET_EXHAUSTED = True
    code, report, _err = run_main(hh, ["--scan", "--json"], [], calm_band(hh), clock)
    assert code == 0
    assert report["budget_exhausted"] is False


def test_snapshot_prune_report_tracks_increased_free_space(hh):
    clock = FakeClock()
    output = []
    for before_free, after_free in ((10.0, 11.0), (11.0, 10.0)):
        out, err = io.StringIO(), io.StringIO()
        with fake_time(hh, clock), \
                mock.patch.object(hh, "scan", return_value=[]), \
                mock.patch.object(hh, "read_band", side_effect=[
                    hh.Band(disk_free_gb=before_free, disk_used_pct=90, swap_used_pct=0,
                            load1=0, cheap_only=False),
                    hh.Band(disk_free_gb=after_free, disk_used_pct=90, swap_used_pct=0,
                            load1=0, cheap_only=False),
                ]), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            hh.main(["--clean", "--json", "--budget-sec=60"])
        output.append(err.getvalue())
    assert "disk free increased by 1024M" in output[0], output[0]
    assert "disk free increased" not in output[1], output[1]


def calm_band(hh, chunk_size=3, pause=5.0):
    return hh.Band(disk_free_gb=12.0, disk_used_pct=98, swap_used_pct=10, load1=20, cheap_only=False,
                   cpu_idle_pct=40.0, chunk_size=chunk_size, chunk_pause_sec=pause)


def test_the_marker_sweep_finishes_in_a_handful_of_pauses(hh):
    """The regression itself: 1,710 markers on a thrashing host (chunk 1, pause 20 s) used to need 1,709
    sleeps, 9.5 hours.  Now it is 9 chunks and 8 pauses, 160 s, well inside one budget."""
    clock = FakeClock()
    cands = [marker(hh, i) for i in range(1710)]
    band = calm_band(hh, chunk_size=1, pause=20.0)
    code, report, _err = run_main(hh, ["--clean", "--json", "--budget-sec=600"], cands, band, clock)
    assert code == 0
    assert len(clock.sleeps) == 8, clock.sleeps
    assert sum(clock.sleeps) == 160, sum(clock.sleeps)
    assert report["applied_count"] == 1710 and report["actionable_count"] == 1710
    assert report["budget_exhausted"] is False and report["remaining_count"] == 0
    assert report["applied_bytes"] == 1710 * 2048
    assert report["failed_count"] == 0


def test_a_spent_budget_stops_new_work_and_says_what_is_left(hh):
    """Budget 100 s, each heavy item costs 30 s: three fit, the fourth never starts.  The run exits 0, says it
    stopped, and counts the rest, so the caller reports a partial run instead of killing the process."""
    clock = FakeClock()
    cands = [heavy(hh, i) for i in range(10)]
    band = calm_band(hh, chunk_size=1, pause=5.0)
    code, report, err = run_main(hh, ["--clean", "--json", "--budget-sec=100"], cands, band, clock, apply_cost=30.0)
    assert code == 0
    assert report["budget_exhausted"] is True
    assert 1 <= report["applied_count"] < 10
    assert report["remaining_count"] == 10 - report["applied_count"], report
    assert "left for the next run" in err
    assert clock.now - 1000.0 <= 100.0 + 30.0, "overshoots by at most one item, never by a whole queue"
    assert all(s <= 5.0 for s in clock.sleeps)


def test_a_pause_never_sleeps_past_the_budget(hh):
    clock = FakeClock()
    cands = [heavy(hh, i) for i in range(3)]
    band = calm_band(hh, chunk_size=1, pause=50.0)
    _code, report, _err = run_main(hh, ["--clean", "--json", "--budget-sec=20"], cands, band, clock, apply_cost=15.0)
    assert all(s <= 20 for s in clock.sleeps), clock.sleeps
    assert report["budget_exhausted"] is True


def test_no_budget_flag_applies_everything_as_before(hh):
    clock = FakeClock()
    cands = [heavy(hh, i) for i in range(4)]
    band = calm_band(hh, chunk_size=3, pause=5.0)
    code, report, _err = run_main(hh, ["--clean", "--json"], cands, band, clock, apply_cost=500.0)
    assert code == 0
    assert report["applied_count"] == 4 and report["budget_exhausted"] is False
    assert report["applied_mib"] == 256.0


def test_a_scan_reports_the_new_keys_without_applying_anything(hh):
    clock = FakeClock()
    cands = [heavy(hh, 1)]
    code, report, _err = run_main(hh, ["--scan", "--json", "--budget-sec=50"], cands, calm_band(hh), clock)
    assert code == 0
    assert report["applied_count"] == 0 and report["remaining_count"] == 0
    assert report["mode"] == "scan"
    assert {"applied_bytes", "failed_count", "actionable_count", "budget_exhausted", "elapsed_sec"} <= set(report)


def test_the_old_json_keys_are_still_there(hh):
    """The Robotic Vacuum of an older checkout, and scripts/hoghunter-mcp.py, read these."""
    clock = FakeClock()
    _code, report, _err = run_main(hh, ["--clean", "--json"], [heavy(hh, 1)], calm_band(hh), clock)
    assert {"version", "band", "mode", "tiers_applied", "candidates", "reclaimable_mib", "applied_mib"} <= set(report)


def test_apply_delete_cannot_outlive_the_budget(hh):
    """find -depth -delete had a fixed 600 s timeout, so one big tree could run ten minutes past the budget.
    The marker probe that guards the tree is bounded the same way."""
    clock = FakeClock()
    work = Path(tempfile.mkdtemp(prefix="hhclean-test-"))
    try:
        victim = work / "tree"
        (victim / "a").mkdir(parents=True)
        (victim / "a" / "f").write_text("x")
        seen = []

        def fake_run(cmd, **kw):
            seen.append((cmd, kw.get("timeout")))
            return subprocess.CompletedProcess(cmd, 0, b"", b"")

        with fake_time(hh, clock), mock.patch.object(hh.subprocess, "run", side_effect=fake_run):
            hh.set_budget(0)
            hh.apply_delete(str(victim))
            hh.set_budget(30)
            clock.now += 10
            hh.apply_delete(str(victim))
            clock.now += 19.5
            hh.apply_delete(str(victim))
        # The marker probe comes first and the delete second, and both are
        # cut to what is left of the budget.
        deletes = [t for cmd, t in seen if "-delete" in cmd]
        probes = [t for cmd, t in seen if ".janitor-keep" in cmd]
        assert deletes == [600.0, 20.0, 5.0], seen
        # The probe walks the SAME tree the delete walks, so it is a second
        # full walk of it.  It gets at most a tenth of what is left of the
        # budget, never the whole thing: 30 s of guard per candidate could
        # eat the delete reserve and free nothing.
        assert probes == [30.0, 2.0, 1.0], seen
        assert deletes[-1] == 5.0, "a floor, so a nearly spent budget still gives find a moment"
        assert probes[-1] >= 1.0, "the probe gets a floor, so it can still answer"
    finally:
        shutil.rmtree(work, ignore_errors=True)


def test_apply_delete_trusts_the_size_the_scan_measured(hh):
    work = Path(tempfile.mkdtemp(prefix="hhclean-test-"))
    try:
        f = work / "f.bin"
        f.write_bytes(b"x" * 10)
        with mock.patch.object(hh, "dir_bytes", side_effect=AssertionError("walked the tree twice")):
            freed, err = hh.apply_delete(str(f), known_bytes=4096)
        assert (freed, err) == (4096, ""), (freed, err)
        assert not f.exists()
    finally:
        shutil.rmtree(work, ignore_errors=True)


def test_every_apply_time_command_is_cut_to_the_budget(hh):
    """find had the cut; brew cleanup (600 s) and the tmutil calls (120 s + 60 s) did not, so a candidate that
    started with seconds left could outlive the engine's hard stop and turn a partial run into a kill."""
    clock = FakeClock()
    seen = []

    def fake_run(cmd, timeout=20):
        seen.append((cmd[0].rsplit("/", 1)[-1], timeout))
        return ""

    brew = hh.Candidate(category="brew", path="/opt/homebrew", bytes=0, reason="b", op="brew-cleanup")
    snap = hh.Candidate(category="snapshots", op="snapshot-delete", tier="semi-safe", bytes=0, reason="s",
                        path="apfs-snapshot:com.apple.TimeMachine.2026-10-09-010101.local")
    with fake_time(hh, clock), mock.patch.object(hh, "_run", side_effect=fake_run):
        hh.set_budget(0)
        hh.apply_candidate(brew)
        hh.apply_candidate(snap)
        assert seen == [("brew", 600), ("tmutil", 120), ("tmutil", 60)], seen
        seen.clear()
        hh.set_budget(40)
        clock.now += 10
        hh.apply_candidate(brew)
        hh.apply_candidate(snap)
        assert [t for _n, t in seen] == [30.0, 30.0, 30.0], seen
        seen.clear()
        clock.now += 29
        hh.apply_candidate(brew)
        assert seen == [("brew", 5.0)], "never under the 5 s floor"


def test_the_open_handles_probes_are_cut_to_the_budget(hh):
    """The system-wide lsof (180 s) and the uncapped find (120 s) were the
    last two probes whose timeouts ignored the budget, so a candidate could
    block for three minutes while the run's hard stop closed on it.

    The bound is the SCAN share, not the whole budget.  One candidate's
    three probes add up to more than the scan share, so a probe that may
    use the whole budget lets the scan eat the time the deletes need."""
    clock = FakeClock()
    seen = []

    def fake_run(cmd, **kw):
        seen.append((cmd[0].rsplit("/", 1)[-1], kw.get("timeout")))
        # -F pfn field output: the system-wide pass lists a name, the
        # per-path pass lists pids.
        return completed(0, "p1\nn/x/blob.bin\n") if cmd[0].endswith("lsof") else completed(0, "")

    with fake_time(hh, clock), \
            mock.patch.object(hh.subprocess, "run", side_effect=fake_run):
        hh.set_budget(0)
        hh._SCAN_PHASE = True       # a probe takes the clock of its phase
        try:
            hh.open_handles("/x")
            hh.touched_since("/x", 7)
            assert seen == [("lsof", 180.0), ("find", 120.0)], seen
            seen.clear()
            hh.set_budget(40)
            clock.now += 10
            _reset_open_snapshot(hh)   # the first pass memoized its answer
            hh.open_handles("/x")
            hh.touched_since("/x", 7)
            # 40 s of budget is a 24 s scan share; 10 s of it is already gone,
            # so 14 s is left for the scan and a probe gets no more than that.
            assert [t for _n, t in seen] == [14.0, 14.0], seen
            for _name, timeout in seen:
                assert timeout <= hh.scan_budget_left(), "a probe may not outlive the scan share"
        finally:
            hh._SCAN_PHASE = False


def test_a_heavy_item_is_not_started_with_too_little_time_but_a_light_one_is(hh):
    """Two heavy items and three markers, budget 100, the first heavy costs 80 s.  The second heavy needs 30 s
    to start and has 20, so it waits for the next run; the markers are quick and still go."""
    clock = FakeClock()
    cands = [heavy(hh, 1, 900 * 1024 * 1024), heavy(hh, 2, 800 * 1024 * 1024)] + [marker(hh, i) for i in range(3)]
    _code, report, _err = run_main(hh, ["--clean", "--json", "--budget-sec=100"], cands, calm_band(hh, chunk_size=3),
                                   clock, apply_cost=80.0)
    applied = {c["path"] for c in report["candidates"] if c["applied"]}
    assert "/c/cache1" in applied and "/c/cache2" not in applied, applied
    assert sum(1 for p in applied if "codex" in p) == 3
    assert report["applied_count"] == 4 and report["remaining_count"] == 1
    assert report["budget_exhausted"] is True


def test_truncate_keep_size_is_read_once_from_the_detail(hh):
    """apply_candidate parsed `keep last 16M` with two searches; one compiled pattern does it, and a detail with
    no size falls back to 16."""
    seen = []
    with mock.patch.object(hh, "apply_truncate", side_effect=lambda path, keep_mib: seen.append(keep_mib) or (0, "")):
        for detail in ("keep last 32M", "", "no size here"):
            hh.apply_candidate(hh.Candidate(category="logs", path="/x/a.log", bytes=1, reason="r",
                                            op="truncate", detail=detail))
    assert seen == [32, 16, 16], seen


def completed(code, out=""):
    return subprocess.CompletedProcess([], code, out, "")


def test_the_pgrep_probe_is_bounded_by_the_scan_share(hh):
    """`proc_count` passed a fixed 15s timeout, and it runs several times per
    rule (builds, dev caches, brew) from the scan, so a loaded host that makes
    pgrep hang could spend the share the deletes need -- the livelock the budget
    split exists to stop."""
    hh.set_budget(600)
    hh._SCAN_PHASE = True          # a probe takes the clock of its phase
    try:
        hh._SCAN_DEADLINE = time.monotonic() - 1.0
        with mock.patch.object(hh.subprocess, "run",
                               return_value=completed(1)) as run:
            assert hh.proc_count("xcodebuild") == 0
        assert run.call_args.kwargs["timeout"] == 1.0, "the timeout must follow the scan share"
        # A scan with its share intact still gets the usual limit.
        hh._SCAN_DEADLINE = time.monotonic() + 300.0
        with mock.patch.object(hh.subprocess, "run",
                               return_value=completed(1)) as run:
            hh.proc_count("xcodebuild")
        assert run.call_args.kwargs["timeout"] == 15.0
    finally:
        hh.set_budget(0)
        hh._SCAN_PHASE = False


def test_proc_count_fails_closed(hh):
    """pgrep that times out is not 'nothing is building'.  Every caller reads a non-zero count as busy."""
    with mock.patch.object(hh.subprocess, "run", side_effect=subprocess.TimeoutExpired("pgrep", 15)):
        assert hh.proc_count("xcodebuild") == hh.PROBE_FAILED
    with mock.patch.object(hh.subprocess, "run", side_effect=OSError("no pgrep")):
        assert hh.proc_count("xcodebuild") == hh.PROBE_FAILED
    with mock.patch.object(hh.subprocess, "run", return_value=completed(2)):
        assert hh.proc_count("(") == hh.PROBE_FAILED, "a pgrep usage error is a failed look"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(1)):
        assert hh.proc_count("xcodebuild") == 0, "exit 1 is pgrep's honest 'no match'"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(0, "101\n202\n")):
        assert hh.proc_count("xcodebuild") == 2
    assert hh.PROBE_FAILED > 20, "also over the 'node and tsc are building' threshold"


def test_proc_count_exact_checks_the_executable_name_and_fails_closed(hh):
    with mock.patch.object(hh.subprocess, "run", return_value=completed(1)) as run:
        assert hh.proc_count_exact("xcodebuild") == 0
    assert run.call_args.args[0] == ["/usr/bin/pgrep", "-x", "xcodebuild"]
    with mock.patch.object(hh.subprocess, "run", side_effect=subprocess.TimeoutExpired("pgrep", 15)):
        assert hh.proc_count_exact("xcodebuild") == hh.PROBE_FAILED
    with mock.patch.object(hh.subprocess, "run", return_value=completed(2)):
        assert hh.proc_count_exact("xcodebuild") == hh.PROBE_FAILED


def test_dev_cache_gate_ignores_unrelated_argv_text_but_blocks_real_builder(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        cache = home / "Library/Caches/node-gyp"
        cache.mkdir(parents=True)
        big = cache / "headers.tar"
        big.write_bytes(b"x" * (9 * 1024 * 1024))
        old = hh.time.time() - 5 * 3600
        os.utime(big, (old, old))
        os.utime(cache, (old, old))

        def fake_run(argv, **kwargs):
            # An idle xcodebuildmcp launcher has xcodebuild in argv, but is not
            # the xcodebuild executable.  Exact-name probes remain clear.
            if argv[1] == "-x":
                return completed(1)
            return completed(0 if argv[-1] == "xcodebuild" else 1, "123\n")

        with mock.patch.object(hh, "HOME", home), mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "dir_bytes", return_value=9 * 1024 * 1024):
            with mock.patch.object(hh.subprocess, "run", side_effect=fake_run):
                assert hh.proc_count("xcodebuild") == 1  # the launcher argv contains the name
                assert [c.path for c in hh.rule_dev_caches()] == [str(cache)]

            def real_builder(argv, **kwargs):
                return completed(0, "123\n") if argv[1] == "-x" and argv[2] == "xcodebuild" else completed(1)

            with mock.patch.object(hh.subprocess, "run", side_effect=real_builder):
                assert hh.rule_dev_caches() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_failed_pgrep_stops_the_dev_cache_rule(hh):
    """The visible effect: with pgrep unavailable the dev-cache rule offers nothing, instead of offering a cache
    that a build may be using.  The control case proves the fixture would be offered when pgrep says all clear."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        cache = home / "Library/Caches/node-gyp"
        cache.mkdir(parents=True)
        big = cache / "headers.tar"
        with big.open("wb") as fh:
            fh.truncate(9 * 1024 * 1024)
        old = hh.time.time() - 5 * 3600
        os.utime(big, (old, old))
        os.utime(cache, (old, old))
        with mock.patch.object(hh, "HOME", home), mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            with mock.patch.object(hh.subprocess, "run", return_value=completed(1)):
                offered = hh.rule_dev_caches()
            assert [c.path for c in offered] == [str(cache)], offered
            with mock.patch.object(hh.subprocess, "run", side_effect=subprocess.TimeoutExpired("pgrep", 15)):
                assert hh.rule_dev_caches() == []
                assert hh.rule_xcode_artifacts() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_open_handles_fails_closed(hh):
    _reset_open_snapshot(hh)
    with mock.patch.object(hh.subprocess, "run", side_effect=subprocess.TimeoutExpired("lsof", 25)):
        assert hh.open_handles("/x") == 1
    with mock.patch.object(hh.subprocess, "run", side_effect=OSError("no lsof")):
        assert hh.open_handles("/x") == 1
    with mock.patch.object(hh.subprocess, "run", return_value=completed(1, "")):
        assert hh.open_handles("/x") == 0, "lsof exits 1 for 'nobody has it open'"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(1, "p123\n")):
        assert hh.open_handles("/x") == 1, "lsof exits 1 after a partial listing too, and the pid still counts"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(0, "p1\np1\np2\n")):
        assert hh.open_handles("/x") == 2
    with mock.patch.object(hh.subprocess, "run", return_value=completed(2, "")):
        assert hh.open_handles("/x") == 1, "an lsof that errored did not look"


def test_cleanmymac_missing_cli_skips(hh):
    """Without the flag the CLI is never touched; with it and no CLI the run
    records a skip and still exits clean.  The CLI is closed-source MacPaw
    software: invoke-only, never vendored, never required."""
    report = {"requested": True, "installed": True, "ran": False, "commands": [], "skipped": None}
    with mock.patch.object(shutil, "which", return_value=None):
        hh.run_cleanmymac_cli(report)
    assert report["installed"] is False
    assert report["ran"] is False
    assert report["commands"] == []
    assert report["skipped"] == "cleanmymac CLI not installed"


def test_cleanmymac_runs_only_its_two_sweeps(hh):
    """The opt-in runs exactly `clean junk --force` and `optimize purgeable`:
    the non-interactive pair.  Interactive-only commands (purge, analyze)
    must never appear here."""
    seen = []

    def fake_run(argv, **kwargs):
        seen.append(list(argv))
        return subprocess.CompletedProcess(argv, 0, stdout="done\n", stderr="")

    report = {"requested": True, "installed": False, "ran": False, "commands": [], "skipped": None}
    with mock.patch.object(shutil, "which", return_value="/opt/homebrew/bin/cleanmymac"), \
         mock.patch.object(hh.subprocess, "run", side_effect=fake_run):
        hh.run_cleanmymac_cli(report)
    assert report["installed"] is True
    assert report["ran"] is True
    assert report["skipped"] is None
    assert seen[0] == ["cleanmymac", "--version"]
    assert seen[1:] == [
        ["cleanmymac", "clean", "junk", "--force"],
        ["cleanmymac", "optimize", "purgeable"],
    ]
    for argv in seen[1:]:
        assert argv[1] in ("clean", "optimize"), argv
    assert [c["exit"] for c in report["commands"]] == [0, 0]


def test_cleanmymac_failure_never_raises(hh):
    """A non-zero exit or a timeout is recorded, not raised: the CLI is an
    extra, and its failure must not fail the reclaim run."""

    def fake_fail(argv, **kwargs):
        return subprocess.CompletedProcess(argv, 2, stdout="", stderr="boom\n")

    report = {"requested": True, "installed": False, "ran": False, "commands": [], "skipped": None}
    with mock.patch.object(shutil, "which", return_value="/opt/homebrew/bin/cleanmymac"), \
         mock.patch.object(hh.subprocess, "run", side_effect=fake_fail):
        hh.run_cleanmymac_cli(report)  # must not raise
    assert report["ran"] is True
    assert report["commands"][0]["exit"] == 2
    assert report["commands"][0]["tail"] == ["boom"]


def test_cleanmymac_spent_budget_skips(hh):
    """With a budget and no time left, the sweeps wait for the next run
    instead of starting work that would be killed half done."""
    report = {"requested": True, "installed": False, "ran": False, "commands": [], "skipped": None}
    with mock.patch.object(shutil, "which", return_value="/opt/homebrew/bin/cleanmymac"), \
         mock.patch.object(hh, "budget_left", return_value=0.0), \
         mock.patch.object(hh.subprocess, "run") as run:
        hh.run_cleanmymac_cli(report, budget_sec=600)
    assert report["ran"] is False
    assert report["skipped"] == "budget spent"
    run.assert_not_called()


def test_botfleet_rollback_lists_only_stale_versioned_copies(hh):
    """A rollback is safe-tier 24h after its newest file, never before, and the
    glob can never match the live tree (it needs the versioned infix plus a suffix)."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        apps = home / "apps"
        apps.mkdir()
        old = apps / ".botfleet-server.node_modules.rollback-old"
        new = apps / ".botfleet-server.node_modules.rollback-new"
        live = apps / ".botfleet-server"
        for d in (old, new, live):
            d.mkdir()
            (d / "package.json").write_text("{}\n", encoding="utf-8")
        ancient = hh.time.time() - 25 * 3600
        for p in (old / "package.json",):
            os.utime(p, (ancient, ancient))
        # The fresh copy reads newer than the mocked clock below, so only the
        # old copy passes both the file-age and the ctime grace gates.
        ahead = hh.time.time() + 2 * 3600
        os.utime(new / "package.json", (ahead, ahead))
        with mock.patch.object(hh, "HOME", home), mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            # The fixture directories were just created (ctime is now), so run
            # the rule a day later: only then is the grace period over.
            with mock.patch.object(hh.time, "time", return_value=hh.time.time() + 25 * 3600):
                offered = hh.rule_botfleet_rollback()
        assert [c.path for c in offered] == [str(old)], offered
        assert offered[0].tier == "safe", "cheap band must pick this up with no flag"
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_ask_first_reports_idle_build_output_only(hh):
    """Main checkouts are never lanes, so .build/.next trees idle 7 days with
    no open files are inventoried report-only.  Fresh trees, non-repos, and
    symlinks stay out."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        repo = home / "Code" / "FakeRepo"
        (repo / ".git").mkdir(parents=True)
        idle = repo / ".build"
        busy = repo / ".next"
        for d in (idle, busy):
            d.mkdir(parents=True)
            (d / "out.o").write_text("x\n", encoding="utf-8")
        plain = home / "Code" / "NotARepo"
        plainbuild = plain / ".build"
        plainbuild.mkdir(parents=True)
        (plainbuild / "out.o").write_text("x\n", encoding="utf-8")
        old = hh.time.time() - 8 * 24 * 3600
        for p in (idle / "out.o", plainbuild / "out.o"):
            os.utime(p, (old, old))
        with mock.patch.object(hh, "HOME", home), mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            found = {c.path: c for c in hh.rule_ask_first_inventory() if "regenerable build output" in c.reason}
        assert list(found) == [str(idle)], found
        assert found[str(idle)].tier == "ask-first"
        assert found[str(idle)].op == "report", "build output is inventoried, never applied"
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_botfleet_rollback_holds_a_moved_in_old_tree(hh):
    """A moved-in old tree keeps its file mtimes: only the directory's own
    ctime (refreshed by the move) proves it just arrived, so it still gets
    its grace day."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        apps = home / "apps"
        apps.mkdir()
        moved = apps / ".botfleet-server.node_modules.rollback-moved"
        moved.mkdir()
        old_file = moved / "package.json"
        old_file.write_text("{}\n", encoding="utf-8")
        ancient = hh.time.time() - 30 * 24 * 3600
        os.utime(old_file, (ancient, ancient))
        with mock.patch.object(hh, "HOME", home), mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            assert hh.rule_botfleet_rollback() == [], "a just-moved tree is not listed on day zero"
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_ask_first_reports_dated_drive_copies_only(hh):
    """The orphan glob matches 'GoogleDrive-<account> (<date> <time>)' with any
    separator (the real one is a narrow no-break space), never the live folder,
    and always as report-only."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        cloud = home / "Library/CloudStorage"
        cloud.mkdir(parents=True)
        live = cloud / "GoogleDrive-user@gmail.com"
        orphan = cloud / "GoogleDrive-user@gmail.com (10-14-26 12:59 AM)"
        other = cloud / "Dropbox"
        for d in (live, orphan, other):
            d.mkdir()
        with mock.patch.object(hh, "HOME", home):
            found = {c.path: c for c in hh.rule_ask_first_inventory() if "orphaned Drive copy" in c.reason}
        assert list(found) == [str(orphan)], found
        assert found[str(orphan)].tier == "ask-first"
        assert found[str(orphan)].op == "report", "an orphan is inventoried, never applied"
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_app_staging_offers_idle_shipit_in_the_safe_tier(hh):
    """Updater leftovers ride the cheap band: an idle ShipIt staging dir with no
    owner process is a safe-tier candidate, so band=cheap already covers the
    2.5 GB class the audit found."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        shipit = home / "Library/Caches/com.anthropic.claudefordesktop.ShipIt"
        shipit.mkdir(parents=True)
        pkg = shipit / "staging.pkg"
        pkg.write_text("x\n", encoding="utf-8")
        old = hh.time.time() - 2 * 3600
        os.utime(pkg, (old, old))
        with mock.patch.object(hh, "HOME", home), mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            with mock.patch.object(hh.subprocess, "run", return_value=completed(1)):
                offered = hh.rule_app_staging()
        assert [c.path for c in offered] == [str(shipit)], offered
        assert offered[0].tier == "safe"
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_newest_file_age_min_respects_wall_clock_bound(hh):
    """A huge tree must not wedge the tick: with max_seconds=0 the walk
    stops at once and reports only what it saw (nothing = safely idle)."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        tree = home / "tree"
        tree.mkdir()
        (tree / "fresh.o").write_text("x\n", encoding="utf-8")
        assert hh.newest_file_age_min(str(tree), max_seconds=60) < 5
        # A timed-out walk fails closed as busy, never as safely idle.
        assert hh.newest_file_age_min(str(tree), max_seconds=0) == 0.0
        assert hh.newest_file_age_min(str(home / "missing")) == 1e9
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_touched_since_catches_a_recent_file_past_the_walk_cap(hh):
    """newest_file_age_min stops at 4000 entries, so a recent file past the cap
    reads as idle.  The find probe has no cap: it answers on the first recent
    file, and a failed look reads as touched."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        old_dir = home / "old-build"
        old_dir.mkdir()
        old_file = old_dir / "out.o"
        old_file.write_text("x\n", encoding="utf-8")
        old = hh.time.time() - 8 * 24 * 3600
        os.utime(old_file, (old, old))
        assert hh.touched_since(str(old_dir), 7) is False
        fresh_dir = home / "fresh-build"
        fresh_dir.mkdir()
        (fresh_dir / "out.o").write_text("x\n", encoding="utf-8")
        assert hh.touched_since(str(fresh_dir), 7) is True
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_touched_since_asks_find_for_a_parseable_cutoff(hh):
    """The idle gate runs `find -newermt`, and find rejects a fractional unit.

    IDLE_MIN_OK is 90 minutes, which reaches this call as 0.0625 days.  Both
    GNU and BSD find refuse "-0.0625 days", exit non-zero, and this fails
    closed to "touched" -- so every app cache reads as busy and the rule frees
    nothing while looking perfectly healthy.  Every other app-caches test mocks
    touched_since out, so nothing else here would notice.  Assert the argv.
    """
    with mock.patch.object(hh.subprocess, "run", return_value=completed(0, "")) as run:
        hh.touched_since("/tmp", 90 / (24 * 60))
    stamp = run.call_args[0][0][5]
    assert stamp == "-90 minutes", f"find cannot parse {stamp!r}; it fails closed to 'touched'"
    # The whole-day call site has to keep working the same way.
    with mock.patch.object(hh.subprocess, "run", return_value=completed(0, "")) as run:
        hh.touched_since("/tmp", 7)
    assert run.call_args[0][0][5] == "-10080 minutes"


def test_idle_build_output_survives_a_blind_capped_walk(hh):
    """Even when the capped walk swears a tree is idle, the uncapped find probe
    still refuses a tree holding a recent file."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        repo = home / "Code" / "FakeRepo"
        build = repo / ".build"
        build.mkdir(parents=True)
        (repo / ".git").mkdir()
        (build / "out.o").write_text("x\n", encoding="utf-8")
        with mock.patch.object(hh, "HOME", home), mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            with mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9):
                found = [c for c in hh.rule_ask_first_inventory() if "regenerable build output" in c.reason]
        assert found == [], "the probe overrules a blind capped walk"
    finally:
        shutil.rmtree(home, ignore_errors=True)


def _reset_open_snapshot(hh):
    hh._OPEN_CWDS = set()
    hh._REPORT_DEPENDENCY_TREES = True
    """The engine memoizes one snapshot for a while; a test has to start over."""
    hh._OPEN_SNAPSHOT = None
    hh._OPEN_SNAPSHOT_AT = 0.0
    hh._OPEN_INDEX = None
    # A test never inherits another test's stuck lsof.
    hh._reset_lsof_state()


def test_one_lsof_snapshot_answers_every_candidate(hh):
    """The old shape asked lsof about each path separately, and lsof times out
    under load.  With hundreds of candidates that is hours of blocked scanning,
    and a scan that never reaches a decision deletes nothing: the safe tier
    found 41.9 MB across 915 items and freed nothing else.

    One snapshot turns the per-path cost into a single bounded one.
    """
    _reset_open_snapshot(hh)
    listing = "p1\nfcwd\nn/tmp\nf3\nn/Users/jay/Library/Caches/Foo/blob.bin\n"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(0, listing)) as run:
        assert hh.open_handles("/Users/jay/Library/Caches/Foo") == 1
        assert hh.open_handles("/Users/jay/Library/Caches/Bar") == 0
        assert hh.open_handles("/Users/jay/Library/Caches") == 1
    assert run.call_count == 1, "the snapshot must be taken once, not once per path"


def test_the_open_handle_lookup_does_not_walk_every_path(hh):
    """The answer came from scanning the whole open-path set for every
    candidate, which is O(candidates x paths).  On a busy Mac that is millions
    of string comparisons, and the scan that costs that much never reaches a
    delete.  The index answers from a count per ancestor directory."""
    _reset_open_snapshot(hh)
    listing = "p1\nf3\nn/Users/jay/Library/Caches/Foo/blob.bin\n"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(0, listing)):
        assert hh.open_handles("/Users/jay/Library/Caches/Foo") == 1
        assert hh.open_handles("/Users/jay/Library/Caches") == 1
        assert hh.open_handles("/Users/jay/Library") == 1
        assert hh.open_handles("/Users/jay/Library/Caches/Bar") == 0
    assert hh._OPEN_INDEX is not None, "the index must be built with the snapshot"
    # Every ancestor of the open path is in the index.
    assert hh._OPEN_INDEX["/Users/jay/Library/Caches/Foo"] == 1
    assert hh._OPEN_INDEX["/Users/jay/Library/Caches"] == 1
    assert hh._OPEN_INDEX["/Users/jay/Library"] == 1
    assert "/Users/jay/Library/Caches/Bar" not in hh._OPEN_INDEX


def test_the_index_answers_the_same_way_the_old_scan_did(hh):
    """A path that is itself open, a path under it, and a path that merely
    shares a prefix all have to answer the same as the old prefix scan."""
    _reset_open_snapshot(hh)
    listing = "p1\nf3\nn/Users/jay/work/thing.bin\n"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(0, listing)):
        # The exact path is open.
        assert hh.open_handles("/Users/jay/work/thing.bin") == 1
        # Its parent holds it.
        assert hh.open_handles("/Users/jay/work") == 1
        # A sibling that only shares a prefix is not under it.
        assert hh.open_handles("/Users/jay/workspace") == 0
        assert hh.open_handles("/Users/jay/work/other") == 0


def test_the_snapshot_resolves_a_relative_name_against_the_working_directory(hh):
    """lsof prints a relative name for a file opened relative to a cwd.  An
    unresolved name would silently hide an open handle."""
    _reset_open_snapshot(hh)
    listing = "p1\nfcwd\nn/Users/jay/work\nf3\nn./thing.bin\n"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(0, listing)):
        # Both the cwd itself and the resolved ./thing.bin live under
        # /Users/jay/work, so a candidate for that directory counts 2.  A
        # snapshot that dropped the relative name would count only the cwd.
        assert hh.open_handles("/Users/jay/work") == 2
        assert hh.open_handles("/Users/jay/other") == 0


def test_a_snapshot_that_exited_badly_is_not_cached(hh):
    """lsof can print part of its listing and still fail.  Caching a partial
    set reads every file it failed to mention as closed, and the "no open
    handles" gate would pass on a directory a live process is holding."""
    _reset_open_snapshot(hh)
    listing = "p1\nf3\nn/Users/jay/work/thing.bin\n"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(1, listing)) as run:
        assert hh.open_handles("/Users/jay/work") == 1
    assert hh._OPEN_SNAPSHOT is None, "a partial listing must not be cached"
    assert run.call_count == 2, "one rejected snapshot attempt plus one per-path check"


def test_the_snapshot_is_retaken_once_it_goes_stale(hh):
    """A scan runs for the whole time budget, and the per-path lsof this
    snapshot replaced answered each candidate as it went.  A listing kept for
    the whole process answers for a candidate examined minutes later, so a
    file opened in between reads as absent."""
    _reset_open_snapshot(hh)
    hh._OPEN_SNAPSHOT_MAX_AGE_SEC = 60.0
    first = "p1\nf3\nn/Users/jay/work/first.bin\n"
    second = "p1\nf3\nn/Users/jay/work/second.bin\n"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(0, first)):
        assert hh.open_handles("/Users/jay/work/second.bin") == 0
    with mock.patch.object(hh.time, "monotonic", return_value=hh.time.monotonic() + 600.0), \
         mock.patch.object(hh.subprocess, "run", return_value=completed(0, second)):
        assert hh.open_handles("/Users/jay/work/first.bin") == 0
        assert hh.open_handles("/Users/jay/work/second.bin") == 1


def test_the_snapshot_age_is_stamped_after_the_listing_lands(hh):
    """The max-age clock used to start before the lsof pass, so a listing that
    took longer than the max age to produce arrived already stale and the next
    candidate paid for another system-wide lsof.  Stamped before the pass, a
    70s listing would be discarded the moment it finished."""
    _reset_open_snapshot(hh)
    hh._OPEN_SNAPSHOT_MAX_AGE_SEC = 60.0
    first = "p1\nf3\nn/Users/jay/work/first.bin\n"
    second = "p1\nf3\nn/Users/jay/work/second.bin\n"
    clock = hh.time.monotonic()

    def listing_takes_70s(*_a, **_kw):
        # The lsof pass itself consumes more than the whole max age.
        nonlocal clock
        clock += 70.0
        return completed(0, first)

    with mock.patch.object(hh.subprocess, "run", side_effect=listing_takes_70s):
        with mock.patch.object(hh.time, "monotonic", side_effect=lambda: clock):
            assert hh.open_handles("/Users/jay/work/second.bin") == 0

    # The listing is fresh the moment it lands, so the next candidate is
    # answered from it instead of paying for another system-wide lsof.
    with mock.patch.object(hh.subprocess, "run", return_value=completed(0, second)) as run:
        with mock.patch.object(hh.time, "monotonic", side_effect=lambda: clock):
            assert hh.open_handles("/Users/jay/work/first.bin") == 1
            assert hh.open_handles("/Users/jay/work/second.bin") == 0
    assert run.call_count == 0, "a listing that just landed must not be re-taken"


def test_the_snapshot_matches_a_candidate_spelled_through_a_symlink(hh):
    """lsof answers with resolved vnode paths, so a handle under the per-user
    TMPDIR arrives as /private/var/... while `getconf DARWIN_USER_TEMP_DIR`
    hands the rule the /var/... spelling.  Matched as plain strings, every open
    handle in TMPDIR reads as absent and an in-use scratch dir gets deleted."""
    _reset_open_snapshot(hh)
    real = Path(tempfile.mkdtemp(prefix="hhclean-real-"))
    holder = Path(tempfile.mkdtemp(prefix="hhclean-link-"))
    link = holder / "var"
    try:
        link.symlink_to(real)
        listing = f"p1\nf3\nn{real}/ssr-abc/thing.bin\n"
        with mock.patch.object(hh.subprocess, "run", return_value=completed(0, listing)):
            assert hh.open_handles(str(link / "ssr-abc")) == 1
            assert hh.open_handles(str(link / "other")) == 0
    finally:
        shutil.rmtree(real, ignore_errors=True)
        shutil.rmtree(holder, ignore_errors=True)


def test_an_untrustworthy_snapshot_falls_back_to_the_per_path_check(hh):
    """lsof answered but found nothing at all, which on a live Mac is not
    believable.  Treat it as untrustworthy rather than as 'nothing open'."""
    _reset_open_snapshot(hh)
    with mock.patch.object(hh.subprocess, "run", return_value=completed(1, "")) as run:
        assert hh.open_handles("/x") == 0
    assert run.call_count == 2, "one snapshot attempt plus one per-path check"


def test_a_snapshot_that_never_answers_falls_back_to_the_per_path_check(hh):
    _reset_open_snapshot(hh)
    with mock.patch.object(hh.subprocess, "run", side_effect=subprocess.TimeoutExpired("lsof", 180)):
        assert hh.open_handles("/x") == 1, "a look that failed is not an empty room"


# --------------------------------------------------------------------------
# HH-258: an lsof stuck in the kernel.  2026-12-03 the CoreDevice FSKit mount
# stopped answering, every lsof that looked at it sat in state U, SIGKILL
# could not end one, and subprocess.run waits for a killed child with no
# bound.  The engine blocked 3.5 hours while it held the housekeeper lock.
# --------------------------------------------------------------------------

@contextlib.contextmanager
def _lsof_clock_of_one_second(hh, grace=0.3):
    """Every lsof gets a 1 s timeout and the caller a short grace, so a stuck
    lsof costs this test about a second rather than the real 3 minutes."""
    _reset_open_snapshot(hh)
    real_grace = hh.LSOF_ABANDON_GRACE_SEC
    hh.LSOF_ABANDON_GRACE_SEC = grace
    hh.set_budget(600)
    hh._SCAN_PHASE = True
    hh._SCAN_DEADLINE = time.monotonic() - 1.0     # probe_timeout() answers 1.0
    try:
        yield 1.0 + grace
    finally:
        hh.LSOF_ABANDON_GRACE_SEC = real_grace
        hh.set_budget(0)
        hh._SCAN_PHASE = False
        _reset_open_snapshot(hh)


def test_an_lsof_that_blocks_forever_cannot_block_its_caller(hh):
    """The stub never returns, as subprocess.run never returned for a killed
    lsof in state U.  The caller still gets an answer within the timeout plus
    the grace, the answer is "in use", and the run starts no second lsof to
    get stuck beside the first."""
    release = threading.Event()
    calls = []

    def stuck_in_the_kernel(argv, **kw):
        calls.append(list(argv))
        # Never set while the caller waits.  Bounded anyway, so a regression
        # fails the elapsed-time assertion by name instead of hanging the suite.
        release.wait(30)
        return completed(0, "p1\nn/x/blob.bin\n")

    try:
        with _lsof_clock_of_one_second(hh) as bound:
            with mock.patch.object(hh.subprocess, "run", side_effect=stuck_in_the_kernel):
                started = time.monotonic()
                answer = hh.open_handles("/x")
                elapsed = time.monotonic() - started
                assert answer == 1, "a look that never came back is not an empty room"
                assert elapsed < bound + 1.0, f"the caller waited {elapsed:.1f}s, bound {bound:.1f}s"
                assert hh._LSOF_WEDGED, "an abandoned lsof marks the run's lsof as wedged"
                assert hh.stuck_lsof_count() == 1, hh.stuck_lsof_count()
                assert hh._load_open_snapshot() is None, "no listing is an untrustworthy listing"
                assert hh.tree_in_use("/y") is True
                assert hh.open_handles("/y") == 1
                assert hh.repo_has_process_cwd("/y") is True
                assert time.monotonic() - started < bound + 1.0, "later checks must not wait again"
            assert len(calls) == 1, f"no second lsof once one is stuck: {calls}"
            assert calls[0][-1] == "pfn", calls
    finally:
        release.set()


def test_a_stuck_per_path_lsof_is_left_behind_too(hh):
    """The system-wide listing can fail for an ordinary reason and the per-path
    look then hang.  That one is left behind the same way."""
    release = threading.Event()
    calls = []

    def run(argv, **kw):
        calls.append(list(argv))
        if argv[-1] == "pfn":
            return completed(1, "")          # untrustworthy listing, not a hang
        release.wait(30)                     # bounded, so a regression fails rather than hangs
        return completed(0, "")

    try:
        with _lsof_clock_of_one_second(hh) as bound:
            with mock.patch.object(hh.subprocess, "run", side_effect=run):
                started = time.monotonic()
                assert hh.open_handles("/x") == 1
                assert time.monotonic() - started < bound + 1.0
                assert hh._LSOF_WEDGED
                assert hh.open_handles("/z") == 1
            assert [c[-1] for c in calls] == ["pfn", "/x"], calls
    finally:
        release.set()


def test_a_reaped_lsof_timeout_is_not_a_wedge(hh):
    """A busy Mac makes lsof time out, and subprocess.run then kills and reaps
    it.  That look failed, but the next one may answer, so it does not stop
    the run's other checks."""
    with _lsof_clock_of_one_second(hh):
        with mock.patch.object(hh.subprocess, "run",
                               side_effect=subprocess.TimeoutExpired("lsof", 1)) as run:
            assert hh.open_handles("/x") == 1
            assert not hh._LSOF_WEDGED
            assert hh.stuck_lsof_count() == 0
            assert hh.open_handles("/y") == 1
        assert run.call_count == 4, "each look still asks lsof (listing, then the path)"


def test_three_lsof_already_stuck_stop_the_run_from_starting_another(hh):
    """Each run used to add its own stuck lsof, and 49 piled up.  With three
    stuck for ten minutes or more, the run starts none and its open-file
    checks read as "in use"."""
    _reset_open_snapshot(hh)
    probe = hh._count_stuck_lsof
    hh._count_stuck_lsof = lambda: 3
    try:
        with mock.patch.object(hh.subprocess, "run") as run:
            assert hh.open_handles("/x") == 1
            assert hh.tree_in_use("/x") is True
            assert hh._load_open_snapshot() is None
        run.assert_not_called()
        assert hh._LSOF_WEDGED
        assert hh.stuck_lsof_count() == 3
    finally:
        hh._count_stuck_lsof = probe
        _reset_open_snapshot(hh)


def test_two_stuck_lsof_still_allow_a_bounded_look(hh):
    _reset_open_snapshot(hh)
    probe = hh._count_stuck_lsof
    probes = []
    hh._count_stuck_lsof = lambda: probes.append(1) or 2

    def lsof(argv, **kw):
        # The listing fails for an ordinary reason, so no snapshot answers the
        # second look: both looks reach _lsof_allowed() twice (listing, then
        # the path), and only the first may run the probe.
        if argv[-1] == "pfn":
            return completed(1, "")
        return completed(0, "p1\n") if argv[-1] == "/Users/jay/work" else completed(1, "")

    try:
        with mock.patch.object(hh.subprocess, "run", side_effect=lsof) as run:
            assert hh.open_handles("/Users/jay/work") == 1
            assert hh.open_handles("/Users/jay/other") == 0
        assert [c.args[0][-1] for c in run.call_args_list] == \
            ["pfn", "/Users/jay/work", "pfn", "/Users/jay/other"], run.call_args_list
        assert not hh._LSOF_WEDGED
        assert hh.stuck_lsof_count() == 2
        assert probes == [1], "the probe runs once per run, not once per look"
    finally:
        hh._count_stuck_lsof = probe
        _reset_open_snapshot(hh)


def test_the_stuck_lsof_probe_reads_states_and_names_only(hh):
    """ps is asked for pid, state, elapsed time and the executable, never
    arguments.  Only lsof in uninterruptible wait (U on macOS, D on Linux) for
    ten minutes or more counts, and an executable name with spaces parses."""
    # ucomm, not comm: on macOS comm is argv[0], which a process sets itself,
    # so a field that is a path or argument text is not lsof's name.  macOS
    # pads ucomm to 16 characters.
    rows = "\n".join((
        "  101 U    14:02:33 lsof            ",
        "  102 U+   1-02:00:00 lsof",
        "  103 U    09:59 lsof",
        "  104 S    20:00 lsof",
        "  105 U    30:00 Some App Helper ",
        "  106 D    10:00 lsof",
        "  107 U    25:00 lsof",
        "  108 Z    40:00 (lsof)",
        "  109 U    30:00 /usr/sbin/lsof",
        "  110 U    30:00 npm exec lsof",
        "garbage",
    )) + "\n"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(0, rows)) as run:
        assert hh.real_count_stuck_lsof() == 4
    argv = run.call_args.args[0]
    assert argv == ["/bin/ps", "-axo", "pid=,stat=,etime=,ucomm="], argv
    assert run.call_args.kwargs["timeout"] == hh.STUCK_LSOF_PROBE_TIMEOUT_SEC
    for failure in (OSError("no ps"), subprocess.TimeoutExpired("ps", 5)):
        with mock.patch.object(hh.subprocess, "run", side_effect=failure):
            assert hh.real_count_stuck_lsof() == 0, "a failed probe goes on to the bounded lsof"
    with mock.patch.object(hh.subprocess, "run", return_value=completed(1, rows)):
        assert hh.real_count_stuck_lsof() == 0
    assert hh._etime_seconds("1-02:03:04") == 93784
    assert hh._etime_seconds("10:00") == 600
    assert hh._etime_seconds("x-10:00") is None
    assert hh._etime_seconds("10") is None


def test_the_json_report_says_when_lsof_is_wedged(hh):
    clock = FakeClock()

    def scan_that_asks_lsof(*_a, **_kw):
        hh.open_handles("/x")
        return []

    probe = hh._count_stuck_lsof
    hh._count_stuck_lsof = lambda: 4
    try:
        out, err = io.StringIO(), io.StringIO()
        with fake_time(hh, clock), \
                mock.patch.object(hh, "scan", side_effect=scan_that_asks_lsof), \
                mock.patch.object(hh, "read_band", return_value=calm_band(hh)), \
                mock.patch.object(hh.subprocess, "run") as run, \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            assert hh.main(["--clean", "--json", "--budget-sec=60"]) == 0
        report = json.loads(out.getvalue())
        assert report["lsof_wedged"] is True and report["stuck_lsof"] == 4, report
        assert report["lsof_probed"] is True, report
        run.assert_not_called()
        assert "4 lsof processes have been stuck" in err.getvalue(), err.getvalue()
        # A new run asks again.  One whose scan reaches no open-file check never
        # asks lsof, so it is no verdict: lsof_probed says so, and the engine
        # records nothing rather than "working again".
        probes = []
        hh._count_stuck_lsof = lambda: probes.append(1) or 0
        code, report, _err = run_main(hh, ["--scan", "--json"], [], calm_band(hh), clock)
        assert code == 0
        assert report["lsof_wedged"] is False and report["stuck_lsof"] == 0, report
        assert report["lsof_probed"] is False and probes == [], report
        # One that does ask, and finds nothing stuck, is a verdict that lsof works.
        _reset_open_snapshot(hh)
        out, err = io.StringIO(), io.StringIO()
        with fake_time(hh, clock), \
                mock.patch.object(hh, "scan", side_effect=scan_that_asks_lsof), \
                mock.patch.object(hh, "read_band", return_value=calm_band(hh)), \
                mock.patch.object(hh.subprocess, "run", return_value=completed(0, "p1\nn/y/blob.bin\n")), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            assert hh.main(["--clean", "--json", "--budget-sec=60"]) == 0
        report = json.loads(out.getvalue())
        assert (report["lsof_wedged"], report["stuck_lsof"], report["lsof_probed"]) == (False, 0, True), report
        assert probes == [1], probes
    finally:
        hh._count_stuck_lsof = probe
        _reset_open_snapshot(hh)


def test_app_caches_leaves_a_kept_cache_alone(hh):
    """A `.janitor-keep` marker is the operator's hands-off contract, and this
    rule deletes whole app-cache trees.  Nothing pinned that gate for this
    rule, so it could be dropped without a single test failing."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        cache = home / "Library" / "Caches" / "KeptApp"
        cache.mkdir(parents=True)
        (cache / ".janitor-keep").write_text("", encoding="utf-8")
        (cache / "blob.bin").write_bytes(b"x" * 1024)
        with mock.patch.object(hh, "HOME", home), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "dir_bytes", return_value=64 * 1024 * 1024):
            assert hh.rule_app_caches() == [], "a kept cache is not a candidate"
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_app_caches_leaves_a_cache_with_a_marker_inside_it_alone(hh):
    """A marker DEEPER in the tree protects the tree as well.  The rule deletes
    the whole tree, so a marker inside it would be deleted with the data the
    operator marked hands off, and the policy says a marked path is
    ask-first."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        cache = home / "Library" / "Caches" / "MarkedInside"
        (cache / "inner").mkdir(parents=True)
        (cache / "inner" / ".janitor-keep").write_text("", encoding="utf-8")
        (cache / "blob.bin").write_bytes(b"x" * 1024)
        with mock.patch.object(hh, "HOME", home), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "dir_bytes", return_value=64 * 1024 * 1024):
            assert hh.rule_app_caches() == [], "a marked tree is not a candidate"
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_marker_inside_a_tree_is_matched_case_insensitively(hh):
    """`find -iname` is the only thing that makes `.JANITOR-KEEP` inside a tree
    protect it.  The sibling `has_keep_sentinel` resolves the same marker with
    `Path.exists()`, which is case-insensitive on the default APFS volume, so
    with `-name` a differently cased marker was honored at a tree root and
    invisible inside one, and the walk deleted the tree and the marker
    together.  Both probes must recognize exactly the same markers."""
    root = Path(tempfile.mkdtemp(prefix="hhclean-case-"))
    try:
        (root / "inner").mkdir()
        (root / "inner" / ".JANITOR-KEEP").write_text("", encoding="utf-8")
        verdict = hh.holds_keep_sentinel(str(root), 30.0)
        assert verdict.found is True, verdict
        assert verdict.known is True, verdict
        # ...and a tree with no marker of any casing is still unmarked, so the
        # walk did not turn into "always true".
        (root / "inner" / ".JANITOR-KEEP").unlink()
        verdict = hh.holds_keep_sentinel(str(root), 30.0)
        assert verdict.found is False, verdict
        assert verdict.known is True, verdict
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_a_failed_marker_probe_is_not_a_marker(hh):
    """A probe that cannot answer is NOT the same as a probe that found a
    marker, and reading find's EXIT CODE as the answer is how an ordinary
    unreadable cache directory turned into a permanent "the operator marked
    this" block that recurred every run and reclaimed nothing.

    Measured on this Mac: 1247 real candidate trees, none exited nonzero, so
    the false positive is latent rather than active -- but the exit code is
    not a reliable answer and the report must not claim a marker that was
    never found.
    """
    def verdict_for(rc, out="", err=""):
        with mock.patch.object(hh.subprocess, "run",
                               return_value=subprocess.CompletedProcess([], rc, out, err)):
            return hh.holds_keep_sentinel("/x", 30.0)

    # find exits nonzero when it cannot read a subdirectory, and it still
    # prints every marker it did find.  The OUTPUT is the answer.
    v = verdict_for(1, "", "find: /x/inner: Permission denied")
    assert v.found is False, v
    assert v.known is True, v

    # A marker printed despite the nonzero exit is a marker.
    v = verdict_for(1, "/x/inner/.janitor-keep\n", "find: /x/inner: Permission denied")
    assert v.found is True, v
    assert v.known is True, v

    # A clean walk with no marker is a clean answer.
    v = verdict_for(0, "")
    assert v.found is False and v.known is True, v

    # A walk that failed for a reason OTHER than an unreadable subdirectory
    # is unknown, not a marker and not a clear answer.
    v = verdict_for(2, "", "find: illegal option")
    assert v.found is False, v
    assert v.known is False, v
    assert v.reason, v

    # A timeout is unknown too.
    with mock.patch.object(hh.subprocess, "run",
                           side_effect=subprocess.TimeoutExpired("find", 30)):
        v = hh.holds_keep_sentinel("/x", 30.0)
    assert v.found is False, v
    assert v.known is False, v
    assert "timed out" in v.reason, v


def test_an_unreadable_subdirectory_is_not_a_marker(hh):
    """The real thing, not a mock: a tree with an unreadable subdirectory and
    no marker anywhere.  find exits nonzero and prints nothing, and the
    verdict has to be "no marker" -- the unreadable parts are unreadable to
    the delete as well, so a marker inside one of them survives the delete
    instead of being taken with it."""
    root = Path(tempfile.mkdtemp(prefix="hhclean-perm-"))
    closed = root / "closed"
    try:
        (root / "open").mkdir()
        (root / "open" / "f.txt").write_text("x")
        closed.mkdir()
        (closed / "hidden").write_text("y")
        os.chmod(closed, 0o000)
        verdict = hh.holds_keep_sentinel(str(root), 30.0)
        assert verdict.found is False, "an unreadable subdirectory is not a marker"
        assert verdict.known is True, verdict
    finally:
        try:
            os.chmod(closed, 0o755)
        except OSError:
            pass
        shutil.rmtree(root, ignore_errors=True)


def test_the_delete_says_the_probe_failed_and_not_that_the_operator_marked_it(hh):
    """The report has to tell the two apart.  A blocked tree that was never
    marked must not be counted against the operator's marker."""
    work = Path(tempfile.mkdtemp(prefix="hhclean-fail-"))
    try:
        tree = work / "tree"
        tree.mkdir()
        (tree / "f").write_text("x")
        with mock.patch.object(hh, "holds_keep_sentinel",
                               return_value=hh.MarkerVerdict(False, False, "probe timed out")):
            freed, err = hh.apply_delete(str(tree))
        assert freed == 0, freed
        assert "probe failed" in err, err
        assert "sentinel" not in err, err
        assert tree.exists(), "an unprovable tree is never deleted"
    finally:
        shutil.rmtree(work, ignore_errors=True)


def test_the_apply_phase_does_not_walk_the_tree_again(hh):
    """The scan already asked whether the tree holds a marker, and the delete
    walks the tree anyway.  Asking again is a second full walk of the same
    tree -- measured at up to 5.99 s on one real cache tree -- so the verdict
    is carried on the candidate."""
    work = Path(tempfile.mkdtemp(prefix="hhclean-carry-"))
    try:
        tree = work / "tree"
        tree.mkdir()
        (tree / "f").write_text("x")
        with mock.patch.object(hh, "holds_keep_sentinel",
                               side_effect=AssertionError("walked the tree twice")) as probe:
            cand = hh.Candidate(category="app-caches", path=str(tree), bytes=10,
                                reason="r", keep_verdict=hh.MarkerVerdict(False, True, ""))
            hh.apply_candidate(cand)
        assert probe.call_count == 0, "the scan verdict was carried, so no second walk"
        assert not tree.exists(), "the delete still happened"
    finally:
        shutil.rmtree(work, ignore_errors=True)


def test_the_delete_refuses_a_tree_with_a_marker_inside_it(hh):
    """`apply_delete` is the choke point every delete passes through, so the
    check lands there and covers every rule, not only the new ones."""
    root = Path(tempfile.mkdtemp(prefix="hhclean-del-"))
    try:
        tree = root / "tree"
        (tree / "inner").mkdir(parents=True)
        (tree / "inner" / ".janitor-keep").write_text("", encoding="utf-8")
        (tree / "blob.bin").write_bytes(b"x" * 1024)
        freed, err = hh.apply_delete(str(tree))
        assert freed == 0, "nothing was deleted"
        assert "janitor-keep" in err, err
        assert tree.exists(), "the tree is still there"
        assert (tree / "inner" / ".janitor-keep").exists(), "the marker is still there"
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_app_caches_finds_an_idle_app_cache(hh):
    """The measured hog on this Mac was ~/Library/Caches/org.swift.swiftpm at
    3.6 GB.  The old rule set named a few toolchain caches and nothing else,
    so a host whose space went into app caches got nothing back."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        cache = home / "Library" / "Caches" / "SomeApp"
        cache.mkdir(parents=True)
        (cache / "blob.bin").write_bytes(b"x" * 1024)
        with mock.patch.object(hh, "HOME", home), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
             mock.patch.object(hh, "touched_since", return_value=False) as touched, \
             mock.patch.object(hh, "dir_bytes", return_value=64 * 1024 * 1024):
            found = hh.rule_app_caches()
        assert [c.path for c in found] == [str(cache)]
        assert found[0].category == "app-caches"
        assert found[0].tier == "safe"
        assert found[0].op == "delete"
        # The window is the gate: a wider one would delete a cache the app
        # wrote to in the last 90 minutes.
        touched.assert_called_once_with(str(cache), hh.IDLE_MIN_OK / (24 * 60))
    finally:
        shutil.rmtree(home, ignore_errors=True)


def _hoghunter_debug_builds(home, lanes=("lane-one-aaaa", "lane-two-bbbb")):
    """Each checkout's builds as Xcode leaves them, idle for a month, so that
    the one gate a test closes is the only thing that can keep them."""
    root = home / "Library" / "Caches" / "HogHunterDerivedData"
    for lane in lanes:
        _test_cache_fixture(home, lane)
    return root


@contextlib.contextmanager
def _month_idle(hh, home):
    """ctime cannot be faked, and no process here uses the builds."""
    with mock.patch.object(hh, "HOME", home), \
         mock.patch.object(hh, "changed_age_min", return_value=10.0 ** 9), \
         mock.patch.object(hh, "process_names_path", return_value=False), \
         mock.patch.object(hh, "repo_has_process_cwd", return_value=False):
        yield


def test_xcode_artifacts_sweeps_each_idle_hoghunter_checkout(hh):
    """Debug builds moved to the internal disk to stop permission prompts, at
    about 3.8 GB per lane, so they have to go when idle."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        root = _hoghunter_debug_builds(home)
        with _month_idle(hh, home), \
             mock.patch.object(hh, "proc_count", return_value=0), \
             mock.patch.object(hh, "proc_count_exact", return_value=0), \
             mock.patch.object(hh, "tree_in_use", return_value=False), \
             mock.patch.object(hh, "touched_since", return_value=False) as touched, \
             mock.patch.object(hh, "dir_bytes", return_value=4 * 1024 ** 3):
            found = hh.rule_xcode_artifacts()
        assert sorted(c.path for c in found) == [str(root / "lane-one-aaaa"), str(root / "lane-two-bbbb")]
        assert {c.category for c in found} == {"xcode-artifacts"}
        assert {c.tier for c in found} == {"safe"}
        touched.assert_any_call(str(root / "lane-one-aaaa"), hh.IDLE_MIN_OK / (24 * 60))
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_xcode_artifacts_keeps_hoghunter_checkouts_during_a_build(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        _hoghunter_debug_builds(home)
        for busy in ("xcodebuild", "clang", "swift-frontend"):
            with _month_idle(hh, home), \
                 mock.patch.object(hh, "proc_count", side_effect=lambda name: int(name == busy)), \
                 mock.patch.object(hh, "proc_count_exact", side_effect=lambda name: int(name == busy)), \
                 mock.patch.object(hh, "tree_in_use", return_value=False), \
                 mock.patch.object(hh, "touched_since", return_value=False):
                assert hh.rule_xcode_artifacts() == [], busy
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_xcode_artifacts_reads_a_failed_build_probe_as_busy(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        _hoghunter_debug_builds(home)
        with _month_idle(hh, home), \
             mock.patch.object(hh, "proc_count", return_value=hh.PROBE_FAILED), \
             mock.patch.object(hh, "proc_count_exact", return_value=hh.PROBE_FAILED), \
             mock.patch.object(hh, "tree_in_use", return_value=False), \
             mock.patch.object(hh, "touched_since", return_value=False):
            assert hh.rule_xcode_artifacts() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


# --- Xcode's DerivedData setting (HH-285) ---------------------------------
# The owner's Mac keeps DerivedData where Xcode's Locations setting names, a
# folder on the external volume: six project folders and four shared caches,
# 24.6 GB on 2026-12-16, while the default folder was empty.

ROOT_MOUNT = "/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)\n"


@contextlib.contextmanager
def xcode_setting_gates(hh, home, table=ROOT_MOUNT, **overrides):
    """Quiet gates for the setting's folder: no build, nothing open, nothing
    recent, and a mount table that names the path's volume as a local disk."""
    quiet = {
        "proc_count": {"return_value": 0},
        "proc_count_exact": {"return_value": 0},
        "tree_in_use": {"return_value": False},
        "touched_since": {"return_value": False},
        "newest_file_age_min": {"return_value": 10.0 ** 9},
        "dir_bytes": {"return_value": 4 * 1024 ** 3},
        "_mount_table": {"return_value": table},
    }
    quiet.update(overrides)
    with contextlib.ExitStack() as stack:
        stack.enter_context(mock.patch.object(hh, "HOME", home))
        for name, how in quiet.items():
            stack.enter_context(mock.patch.object(hh, name, **how))
        yield


def _xcode_setting_home(hh, root):
    """A fake home whose Xcode setting names `root` for DerivedData, with an
    empty default folder."""
    home = Path(os.path.realpath(tempfile.mkdtemp(prefix="hhclean-home-")))
    (home / "Library/Preferences").mkdir(parents=True)
    (home / "Library/Developer/Xcode/DerivedData").mkdir(parents=True)
    _xcode_setting_write(hh, home, root)
    return home


def _xcode_setting_write(hh, home, root):
    with open(home / hh._XCODE_PREFS, "wb") as fh:
        hh.plistlib.dump({hh._XCODE_DERIVED_DATA_KEY: str(root)}, fh)


def _xcode_location_project(root, name, built=True):
    """What Xcode writes for one project at a DerivedData location.  A
    resolution that never reached a build leaves Logs and SourcePackages."""
    tree = root / name
    (tree / "Logs/Build").mkdir(parents=True)
    (tree / "SourcePackages/checkouts").mkdir(parents=True)
    (tree / "SourcePackages/workspace-state.json").write_text("{}", encoding="utf-8")
    if built:
        (tree / "Build/Products").mkdir(parents=True)
        (tree / "Build/Intermediates.noindex").mkdir()
        (tree / "info.plist").write_text(INFO_PLIST, encoding="utf-8")
    return tree


def _xcode_setting_scratch():
    """A DerivedData location outside the home folder, as the owner's is."""
    return Path(os.path.realpath(tempfile.mkdtemp(prefix="hhclean-xcode-"))) / "DerivedData"


def _setting_found(hh, home, table=ROOT_MOUNT, **overrides):
    with xcode_setting_gates(hh, home, table, **overrides):
        return hh.rule_xcode_artifacts()


def test_xcode_artifacts_follows_xcodes_setting_to_another_folder(hh):
    root = _xcode_setting_scratch()
    try:
        built = _xcode_location_project(root, "App-abc")
        resolved = _xcode_location_project(root, "App-def", built=False)
        cache = root / "ModuleCache.noindex/SDKStat"
        cache.mkdir(parents=True)
        home = _xcode_setting_home(hh, root)
        try:
            found = _setting_found(hh, home)
        finally:
            shutil.rmtree(home, ignore_errors=True)
        assert sorted(c.path for c in found) == [str(built), str(resolved), str(cache.parent)]
        assert {c.category for c in found} == {"xcode-artifacts"}
        assert {c.tier for c in found} == {"safe"}, "the tier the default folder's children have"
        assert {c.op for c in found} == {"delete"}
        assert all(c.recheck is not None for c in found), "each delete asks its gates again"
        assert all(c.keep_verdict is None for c in found), "apply_delete walks for a marker itself"
        for c in found:
            assert c.pinned == hh.pin_path(root, Path(c.path)), c
            assert c.pinned.root[0] == str(root), c
            assert [p[0] for p in c.pinned.parts] == [Path(c.path).name], c
        assert "shared cache" in next(c.reason for c in found if c.path == str(cache.parent))
    finally:
        shutil.rmtree(root.parent, ignore_errors=True)


def test_xcode_setting_folder_on_a_share_is_never_read(hh):
    """Nothing on a network volume is a cache this Mac can rebuild, and the
    share a local disk has mounted inside it counts as the share."""
    root = _xcode_setting_scratch()
    try:
        _xcode_location_project(root, "App-abc")
        home = _xcode_setting_home(hh, root)
        try:
            share = f"//jay@fileserver.local/share on {root.parent} (smbfs, nodev, nosuid)\n"
            with xcode_setting_gates(hh, home, share + ROOT_MOUNT):
                assert hh._xcode_setting_root_refusal(root) == "on a network volume"
            with xcode_setting_gates(hh, home, ""):
                assert hh._xcode_setting_root_refusal(root) == "its volume is not in the mount table"
            with xcode_setting_gates(hh, home, "devfs on /dev (devfs, local, nobrowse)\n"):
                assert hh._xcode_setting_root_refusal(root) == "its volume is not in the mount table"
            for table in (share + ROOT_MOUNT, "", "devfs on /dev (devfs, local, nobrowse)\n"):
                assert not [c for c in _setting_found(hh, home, table) if c.path.startswith(str(root))], table
        finally:
            shutil.rmtree(home, ignore_errors=True)
    finally:
        shutil.rmtree(root.parent, ignore_errors=True)


def test_xcode_setting_folder_inside_the_fleets_trees_is_never_read(hh):
    """The forbid lists read a path as it is spelled under the home folder, so
    the setting's folder is asked by its real path against the trees that hold
    lanes, checkouts, botfleet work and Muse worktrees."""
    for place in ("apps/lanes/HogHunter/some-lane/DerivedData", "Code/DerivedData",
                  "apps/botfleet-x/DerivedData", "Code/App/.muse/worktrees/DerivedData"):
        home = Path(os.path.realpath(tempfile.mkdtemp(prefix="hhclean-home-")))
        try:
            root = home / place
            _xcode_location_project(root, "App-abc")
            (home / "Library/Preferences").mkdir(parents=True)
            _xcode_setting_write(hh, home, root)
            found = _setting_found(hh, home)
            assert not [c for c in found if c.path.startswith(str(root))], place
        finally:
            shutil.rmtree(home, ignore_errors=True)


def test_xcode_setting_folder_behind_a_link_or_under_a_marker_is_never_read(hh):
    root = _xcode_setting_scratch()
    try:
        _xcode_location_project(root, "App-abc")
        link = root.parent / "Link"
        link.symlink_to(root, target_is_directory=True)
        home = _xcode_setting_home(hh, link)
        try:
            with xcode_setting_gates(hh, home):
                assert hh._xcode_setting_root_refusal(link) == "not a real folder"
            found = _setting_found(hh, home)
            assert found == [], [c.path for c in found]
            (root / ".janitor-keep").write_text("", encoding="utf-8")
            _xcode_setting_write(hh, home, root)
            with xcode_setting_gates(hh, home):
                assert hh._xcode_setting_root_refusal(root) == "forbidden by policy, or marked to keep"
            assert _setting_found(hh, home) == []
        finally:
            shutil.rmtree(home, ignore_errors=True)
    finally:
        shutil.rmtree(root.parent, ignore_errors=True)


def test_xcode_setting_child_that_is_not_positively_xcodes_is_left_alone(hh):
    """The folder is outside the home volume, so a child goes only on proof:
    nothing at its top that Xcode did not write, nothing inside Build and
    SourcePackages that Xcode and SwiftPM did not write, and Xcode's info.plist
    beside a Build."""
    root = _xcode_setting_scratch()
    try:
        good = _xcode_location_project(root, "App-good")
        stray = _xcode_location_project(root, "App-stray")
        (stray / "notes.txt").write_text("mine", encoding="utf-8")
        build_stray = _xcode_location_project(root, "App-buildstray")
        (build_stray / "Build/scratch.bin").write_bytes(b"x")
        no_output = _xcode_location_project(root, "App-nooutput")
        shutil.rmtree(no_output / "Build/Products")
        shutil.rmtree(no_output / "Build/Intermediates.noindex")
        package_stray = _xcode_location_project(root, "App-pkgstray", built=False)
        (package_stray / "SourcePackages/MyEditedPackage").mkdir()
        no_plist = _xcode_location_project(root, "App-noplist")
        (no_plist / "info.plist").unlink()
        shutil.rmtree(_xcode_location_project(root, "App-nologs", built=False) / "Logs")
        (_xcode_location_project(root, "App-nostate", built=False) / "SourcePackages/workspace-state.json").unlink()
        (root / "App-empty").mkdir()
        (root / "App-link").symlink_to(good, target_is_directory=True)
        kept = _xcode_location_project(root, "App-kept")
        (kept / ".janitor-keep").write_text("", encoding="utf-8")
        (root / "plain-file").write_text("x", encoding="utf-8")
        home = _xcode_setting_home(hh, root)
        try:
            assert [c.path for c in _setting_found(hh, home)] == [str(good)]
        finally:
            shutil.rmtree(home, ignore_errors=True)
    finally:
        shutil.rmtree(root.parent, ignore_errors=True)


def test_xcode_setting_children_wait_until_quiet(hh):
    root = _xcode_setting_scratch()
    try:
        project = _xcode_location_project(root, "App-abc")
        home = _xcode_setting_home(hh, root)
        real_newest = hh.newest_file_age_min
        try:
            under = lambda found: [c.path for c in found if c.path.startswith(str(root))]  # noqa: E731
            assert len(under(_setting_found(hh, home))) == 1
            fresh = project / "Logs/Build/fresh.xcactivitylog"
            fresh.write_bytes(b"x")
            assert under(_setting_found(hh, home, newest_file_age_min={"new": real_newest})) == [], \
                "the capped walk saw a file written just now"
            fresh.unlink()
            for busy in ({"touched_since": {"return_value": True}}, {"tree_in_use": {"return_value": True}}):
                assert under(_setting_found(hh, home, **busy)) == [], busy
            assert len(under(_setting_found(hh, home))) == 1, "quiet again"
        finally:
            shutil.rmtree(home, ignore_errors=True)
    finally:
        shutil.rmtree(root.parent, ignore_errors=True)


def test_xcode_setting_delete_is_asked_again_right_before_it_happens(hh):
    """Minutes pass between the scan and the delete, and this is a folder
    outside the home volume, so the recheck asks every gate again."""
    root = _xcode_setting_scratch()
    try:
        project = _xcode_location_project(root, "App-abc")
        home = _xcode_setting_home(hh, root)
        try:
            found = [c for c in _setting_found(hh, home) if c.path == str(project)]
            assert len(found) == 1, [c.path for c in found]
            c = found[0]
            with xcode_setting_gates(hh, home):
                assert c.recheck() is None
            with xcode_setting_gates(hh, home, proc_count_exact={"side_effect": lambda name: int(name == "xcodebuild")}):
                assert c.recheck() == "a build is running"
            _xcode_setting_write(hh, home, root.parent / "Elsewhere")
            with xcode_setting_gates(hh, home):
                assert c.recheck() == "Xcode's setting no longer names its folder"
            _xcode_setting_write(hh, home, root)
            with xcode_setting_gates(hh, home, tree_in_use={"return_value": True}):
                assert c.recheck() == "used in the last 90 minutes, or held open"
            with xcode_setting_gates(hh, home, touched_since={"return_value": True}):
                assert c.recheck() == "used in the last 90 minutes, or held open"
            (project / "Build/scratch.bin").write_bytes(b"x")
            with xcode_setting_gates(hh, home):
                assert c.recheck() == "Build holds something Xcode did not write"
            (project / "Build/scratch.bin").unlink()
            with xcode_setting_gates(hh, home, _mount_table={"return_value": ""}):
                assert c.recheck() == "its volume is not in the mount table"
            shutil.rmtree(project)
            project.mkdir()
            with xcode_setting_gates(hh, home):
                assert c.recheck() == "the path now holds something else"
        finally:
            shutil.rmtree(home, ignore_errors=True)
    finally:
        shutil.rmtree(root.parent, ignore_errors=True)


def test_xcode_setting_delete_is_pinned_to_the_folders_the_scan_saw(hh):
    """The scan pins the setting's folder and the child by device and inode,
    and the delete goes through descriptors checked against that pin.  The
    setting's folder swapped for a link after the recheck, right before the
    delete, is refused and nothing outside is touched (Kody's finding on
    PR 485: a recheck by path, then a delete by path, deletes whatever holds
    the path by then)."""
    root = _xcode_setting_scratch()
    try:
        project = _xcode_location_project(root, "App-abc")
        home = _xcode_setting_home(hh, root)
        try:
            [c] = [c for c in _setting_found(hh, home) if c.path == str(project)]
            pin = hh.pin_path(root, project)
            assert c.pinned == pin and hh.pinned_path_refusal(pin) is None, c
            real_recheck, real_marker = c.recheck, hh.has_keep_sentinel
            rechecked, swapped = [], []

            def recheck_then_note():
                answer = real_recheck()
                rechecked.append(answer)
                return answer

            outside = home / "apps" / "lanes" / "App" / "claude-xcode-swap"
            (outside / "App-abc").mkdir(parents=True)
            (outside / "App-abc" / "work.swift").write_text("mine\n", encoding="utf-8")

            def link_after_the_recheck(path):
                if rechecked and not swapped:
                    os.rename(root, root.with_name(root.name + ".real"))
                    root.symlink_to(outside)
                    swapped.append(path)
                return real_marker(path)

            c.recheck = recheck_then_note
            with xcode_setting_gates(hh, home), \
                    mock.patch.object(hh, "has_keep_sentinel", side_effect=link_after_the_recheck):
                hh.apply_candidate(c)
            assert rechecked == [None] and swapped, "the recheck passed and the swap came after it"
            assert not c.applied and "not the one the scan saw; nothing was deleted" in c.error, \
                (c.refused, c.error)
            assert (outside / "App-abc" / "work.swift").is_file(), "nothing outside goes"
            assert (root.with_name(root.name + ".real") / "App-abc" / "info.plist").is_file()
        finally:
            shutil.rmtree(home, ignore_errors=True)
    finally:
        shutil.rmtree(root.parent, ignore_errors=True)


def test_xcode_setting_delete_refuses_a_real_folder_put_in_the_projects_place(hh):
    """No link anywhere: a new folder under the project's name, with work of
    its own, is not the folder the scan judged, so nothing in it goes."""
    root = _xcode_setting_scratch()
    try:
        project = _xcode_location_project(root, "App-abc")
        home = _xcode_setting_home(hh, root)
        try:
            [c] = [c for c in _setting_found(hh, home) if c.path == str(project)]
            real_recheck, real_marker = c.recheck, hh.has_keep_sentinel
            rechecked, swapped = [], []

            def recheck_then_note():
                answer = real_recheck()
                rechecked.append(answer)
                return answer

            def replace_after_the_recheck(path):
                if rechecked and not swapped:
                    os.rename(project, project.with_name(project.name + ".real"))
                    (project / "mine").mkdir(parents=True)
                    (project / "mine" / "work.swift").write_text("mine\n", encoding="utf-8")
                    swapped.append(path)
                return real_marker(path)

            c.recheck = recheck_then_note
            with xcode_setting_gates(hh, home), \
                    mock.patch.object(hh, "has_keep_sentinel", side_effect=replace_after_the_recheck):
                hh.apply_candidate(c)
            assert swapped and not c.applied and "not the one the scan saw" in c.error, (c.refused, c.error)
            assert (project / "mine" / "work.swift").is_file(), "the folder put in its place keeps its work"
            assert (project.with_name(project.name + ".real") / "info.plist").is_file()
        finally:
            shutil.rmtree(home, ignore_errors=True)
    finally:
        shutil.rmtree(root.parent, ignore_errors=True)


def test_xcode_setting_folder_replaced_after_its_gate_offers_nothing(hh):
    """The setting's folder is pinned before its gate and must still be that
    folder when each child is pinned.  A folder put in its place after the
    gate, or after the listing, offers nothing even when it holds Xcode-shaped
    children: the gate judged the folder that was there, not this one (Kody's
    second finding on PR 485)."""
    for moment in ("gate", "listing"):
        root = _xcode_setting_scratch()
        try:
            _xcode_location_project(root, "App-abc")
            home = _xcode_setting_home(hh, root)
            try:
                swapped = []

                def put_another_in_its_place():
                    os.rename(root, root.with_name(root.name + ".real"))
                    _xcode_location_project(root, "App-abc")
                    (root / "App-abc" / "Build" / "Products" / "mine.bin").write_bytes(b"mine\n")
                    swapped.append(moment)

                real_gate = hh._xcode_setting_root_refusal
                real_iterdir = Path.iterdir

                def gate_then_swap(path):
                    answer = real_gate(path)
                    if not swapped:
                        put_another_in_its_place()
                    return answer

                def iterdir_then_swap(self):
                    names = list(real_iterdir(self))
                    if self == root and not swapped:
                        put_another_in_its_place()
                    return iter(names)

                where = (mock.patch.object(hh, "_xcode_setting_root_refusal", side_effect=gate_then_swap)
                         if moment == "gate" else
                         mock.patch.object(Path, "iterdir", iterdir_then_swap))
                with xcode_setting_gates(hh, home), where:
                    found = hh.rule_xcode_artifacts()
                assert swapped, moment
                assert not [c for c in found if c.path.startswith(str(root))], (moment, [c.path for c in found])
                assert (root / "App-abc" / "Build" / "Products" / "mine.bin").is_file(), moment
                assert (root.with_name(root.name + ".real") / "App-abc" / "info.plist").is_file(), moment
            finally:
                shutil.rmtree(home, ignore_errors=True)
        finally:
            shutil.rmtree(root.parent, ignore_errors=True)


def test_xcode_setting_reads_only_an_absolute_path_and_otherwise_keeps_the_default(hh):
    home = Path(os.path.realpath(tempfile.mkdtemp(prefix="hhclean-home-")))
    try:
        default = home / "Library/Developer/Xcode/DerivedData"
        default.mkdir(parents=True)
        with mock.patch.object(hh, "HOME", home):
            assert hh.xcode_derived_data_setting() is None, "no preferences file"
            (home / "Library/Preferences").mkdir(parents=True)
            for value in ("relative/DerivedData", "", 42, None):
                _xcode_setting_write(hh, home, value)
                assert hh.xcode_derived_data_setting() is None, value
            with mock.patch.object(hh.plistlib, "load", return_value={hh._XCODE_DERIVED_DATA_KEY: "/Volumes/X/\x00y"}):
                assert hh.xcode_derived_data_setting() is None, "a path with a null in it"
            (home / hh._XCODE_PREFS).write_bytes(b"bplist00garbage")
            assert hh.xcode_derived_data_setting() is None, "a file that does not read"
            (home / hh._XCODE_PREFS).write_bytes(b"x" * (hh._XCODE_PREFS_MAX_BYTES + 1))
            assert hh.xcode_derived_data_setting() is None, "too big to be Xcode's preferences"
            _xcode_setting_write(hh, home, f"{default}/")
            assert hh.xcode_derived_data_roots() == [(default, False)], "the default spelled another way"
            elsewhere = Path("/Volumes/External/Excluded/Xcode/DerivedData")
            _xcode_setting_write(hh, home, f"{elsewhere}/../DerivedData/.")
            assert hh.xcode_derived_data_roots() == [(default, False), (elsewhere, True)]
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_volume_refusal_reads_the_longest_mount_point_and_decodes_its_escapes(hh):
    external = "/dev/disk5s1 on /Volumes/External (apfs, local, nodev, nosuid, journaled, noowners)\n"
    spaced = "/dev/disk9 on /Volumes/My\\040Book (apfs, local)\n"
    share = "//jay@fileserver.local/share on /Volumes/External/share (smbfs, nodev, nosuid)\n"
    table = ROOT_MOUNT + external + spaced + share
    ask = hh._volume_refusal
    assert ask("/Volumes/External/Excluded/Xcode/DerivedData", table) is None
    assert ask("/Volumes/My Book/DerivedData", table) is None, "an escaped space is one folder"
    assert ask("/Volumes/External/share/x", table) == "on a network volume", "the share inside the local disk"
    assert ask("/Volumes/External/share", table) == "on a network volume"
    assert ask("/Volumes/Externalized", table) is None, "a longer name is not that volume"
    assert ask("/Volumes/External/x", f"{share.split(' on ')[0]} on /Volumes/External (smbfs)\n" + ROOT_MOUNT) \
        == "on a network volume"
    assert ask("/Volumes/External/x", "") == "its volume is not in the mount table"
    assert ask("/Volumes/External/x", "devfs on /dev (devfs, local, nobrowse)\n") == "its volume is not in the mount table"
    if sys.platform != "darwin":
        assert hh._mount_table() == "", "nothing but a Mac has /sbin/mount's table"


def test_xcode_policy_row_says_where_the_setting_folder_is_read(hh):
    import json
    policy = json.loads((ENGINE.parent.parent / "config" / "reclaim-policy.json").read_text(encoding="utf-8"))
    rows = [r for r in policy["rules"] if r.get("name") == "xcode-artifacts"]
    assert len(rows) == 1, rows
    row = rows[0]
    assert row["tier"] == "safe" and row["op"] == "delete", row
    assert "IDECustomDerivedDataLocation" in row["$rationale"]
    proof = " ".join(row["positiveIdentification"])
    assert "local disk" in proof and "~/apps" in proof and "~/Code" in proof, proof
    assert any("right before the delete" in s for s in row["skipWhenAny"]), row["skipWhenAny"]


def _lanes_found_with_open_gates(hh, home, **patches):
    with _month_idle(hh, home), \
         mock.patch.object(hh, "proc_count", return_value=0), \
         mock.patch.object(hh, "proc_count_exact", return_value=0), \
         mock.patch.object(hh, "tree_in_use", return_value=False), \
         mock.patch.object(hh, "touched_since", return_value=False), \
         mock.patch.object(hh, "dir_bytes", return_value=4 * 1024 ** 3):
        if patches:
            with mock.patch.multiple(hh, **patches):
                return sorted(c.path for c in hh.rule_xcode_artifacts())
        return sorted(c.path for c in hh.rule_xcode_artifacts())


def test_the_sweep_never_walks_a_debug_builds_root_that_is_a_symlink(hh):
    """Pointed at the external volume, the root would take that volume's lanes with it."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        real = _hoghunter_debug_builds(home)
        moved = home / "elsewhere"
        real.rename(moved)
        real.symlink_to(moved, target_is_directory=True)
        assert _lanes_found_with_open_gates(hh, home) == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_the_sweep_skips_a_lane_that_is_a_symlink(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        root = _hoghunter_debug_builds(home)
        target = home / "elsewhere"
        target.mkdir()
        (root / "lane-link").symlink_to(target, target_is_directory=True)
        found = _lanes_found_with_open_gates(hh, home)
        assert found == [str(root / "lane-one-aaaa"), str(root / "lane-two-bbbb")]
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_the_sweep_skips_a_forbidden_lane(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        root = _hoghunter_debug_builds(home)
        forbidden = str(root / "lane-one-aaaa")
        found = _lanes_found_with_open_gates(hh, home, is_forbidden=lambda path: path == forbidden)
        assert found == [str(root / "lane-two-bbbb")]
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_keep_marker_above_the_lanes_keeps_them_all(hh):
    """holds_keep_sentinel only looks down, so this one rests on has_keep_sentinel."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        root = _hoghunter_debug_builds(home)
        (root / hh.KEEP_SENTINEL).touch()
        assert _lanes_found_with_open_gates(hh, home) == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_one_busy_hoghunter_checkout_does_not_keep_the_others(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        root = _hoghunter_debug_builds(home, ("lane-one-aaaa", "lane-two-bbbb", "lane-three-cccc"))
        busy, held = str(root / "lane-one-aaaa"), str(root / "lane-two-bbbb")
        idle = root / "lane-three-cccc"
        with _month_idle(hh, home), \
             mock.patch.object(hh, "proc_count", return_value=0), \
             mock.patch.object(hh, "proc_count_exact", return_value=0), \
             mock.patch.object(hh, "tree_in_use", side_effect=lambda p: p == held), \
             mock.patch.object(hh, "touched_since", side_effect=lambda p, _d: p == busy), \
             mock.patch.object(hh, "dir_bytes", return_value=4 * 1024 ** 3):
            found = hh.rule_xcode_artifacts()
        assert [c.path for c in found] == [str(idle)]
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_keep_marker_protects_a_hoghunter_checkout(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        root = _hoghunter_debug_builds(home)
        built, = (root / "lane-one-aaaa").glob("HogHunter-*/Build")
        (built / hh.KEEP_SENTINEL).write_text("")
        (root / "lane-two-bbbb" / hh.KEEP_SENTINEL).write_text("")
        with _month_idle(hh, home), \
             mock.patch.object(hh, "proc_count", return_value=0), \
             mock.patch.object(hh, "proc_count_exact", return_value=0), \
             mock.patch.object(hh, "tree_in_use", return_value=False), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "dir_bytes", return_value=4 * 1024 ** 3):
            assert hh.rule_xcode_artifacts() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_failed_lsof_listing_keeps_a_hoghunter_checkout(hh):
    """The per-path fallback cannot see a Debug host running from deep in the
    tree, so a listing that failed has to read as in use."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        _hoghunter_debug_builds(home)
        with _month_idle(hh, home), \
             mock.patch.object(hh, "proc_count", return_value=0), \
             mock.patch.object(hh, "proc_count_exact", return_value=0), \
             mock.patch.object(hh, "_load_open_snapshot", return_value=None), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "dir_bytes", return_value=4 * 1024 ** 3):
            assert hh.rule_xcode_artifacts() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def _hoghunter_lane_candidate(hh, home):
    """One lane the scan accepted, and the root it lives in."""
    root = _hoghunter_debug_builds(home, ("lane-one-aaaa",))
    with _month_idle(hh, home), \
         mock.patch.object(hh, "proc_count", return_value=0), \
         mock.patch.object(hh, "proc_count_exact", return_value=0), \
         mock.patch.object(hh, "tree_in_use", return_value=False), \
         mock.patch.object(hh, "touched_since", return_value=False), \
         mock.patch.object(hh, "dir_bytes", return_value=4 * 1024 ** 3):
        found = hh.rule_xcode_artifacts()
    assert len(found) == 1, found
    return found[0], root / "lane-one-aaaa"


def _apply_with_open_gates(hh, candidate, **overrides):
    gates = {"proc_count": 0, "proc_count_exact": 0, "tree_in_use": False, "touched_since": False}
    gates.update(overrides)
    home = Path(candidate.path).parents[3]
    with _month_idle(hh, home), \
         mock.patch.object(hh, "proc_count", return_value=gates["proc_count"]), \
         mock.patch.object(hh, "proc_count_exact", return_value=gates["proc_count_exact"]), \
         mock.patch.object(hh, "tree_in_use", return_value=gates["tree_in_use"]), \
         mock.patch.object(hh, "touched_since", return_value=gates["touched_since"]):
        hh.apply_candidate(candidate)


def test_a_hoghunter_checkout_is_deleted_when_its_gates_still_hold(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        candidate, lane = _hoghunter_lane_candidate(hh, home)
        assert candidate.recheck is not None
        _apply_with_open_gates(hh, candidate)
        assert candidate.applied, candidate
        assert not candidate.refused
        assert not lane.exists()
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_build_started_after_the_scan_keeps_a_hoghunter_checkout(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        for probe in ("proc_count", "proc_count_exact"):
            candidate, lane = _hoghunter_lane_candidate(hh, home)
            _apply_with_open_gates(hh, candidate, **{probe: 1})
            assert candidate.refused == "a build is running", candidate
            assert not candidate.applied
            assert lane.is_dir()
            shutil.rmtree(lane.parent)
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_hoghunter_checkout_used_after_the_scan_is_kept(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        for gate, why in (("touched_since", "touched in the last 90 minutes"), ("tree_in_use", "held open")):
            candidate, lane = _hoghunter_lane_candidate(hh, home)
            _apply_with_open_gates(hh, candidate, **{gate: True})
            assert candidate.refused == why, candidate
            assert lane.is_dir()
            shutil.rmtree(lane.parent)
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_keep_marker_added_after_the_scan_keeps_a_hoghunter_checkout(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        # The marker lands two folders down, so the lane folder's own mtime
        # stays old and only the recheck's walk can find it.
        candidate, lane = _hoghunter_lane_candidate(hh, home)
        built, = lane.glob("HogHunter-*/Build")
        (built / hh.KEEP_SENTINEL).write_text("")
        _apply_with_open_gates(hh, candidate)
        assert candidate.refused == "holds a keep marker, or the look failed", candidate
        assert not candidate.applied
        assert (built / hh.KEEP_SENTINEL).exists()
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_marker_walk_that_fails_at_the_recheck_keeps_a_hoghunter_checkout(hh):
    """The candidate says apply_delete need not walk, so this walk is the only one."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        candidate, lane = _hoghunter_lane_candidate(hh, home)
        with mock.patch.object(hh, "holds_keep_sentinel", return_value=hh.MarkerVerdict(False, False)):
            _apply_with_open_gates(hh, candidate)
        assert candidate.refused == "holds a keep marker, or the look failed", candidate
        assert not candidate.applied
        assert list(lane.glob("HogHunter-*/Build/Products"))
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_marker_walk_that_fails_at_the_scan_keeps_a_hoghunter_checkout(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        _hoghunter_debug_builds(home)
        with _month_idle(hh, home), \
             mock.patch.object(hh, "proc_count", return_value=0), \
             mock.patch.object(hh, "proc_count_exact", return_value=0), \
             mock.patch.object(hh, "tree_in_use", return_value=False), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "holds_keep_sentinel", return_value=hh.MarkerVerdict(False, False)), \
             mock.patch.object(hh, "dir_bytes", return_value=4 * 1024 ** 3):
            assert hh.rule_xcode_artifacts() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_the_hoghunter_checkout_loop_stops_at_the_scan_deadline(hh):
    """Each lane pays for a full-tree walk, so the loop has to consult the deadline."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        _hoghunter_debug_builds(home)
        walk = mock.Mock(return_value=hh.MarkerVerdict(False, True))
        with _month_idle(hh, home), \
             mock.patch.object(hh, "proc_count", return_value=0), \
             mock.patch.object(hh, "proc_count_exact", return_value=0), \
             mock.patch.object(hh, "tree_in_use", return_value=False), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "holds_keep_sentinel", walk), \
             mock.patch.object(hh, "dir_bytes", return_value=4 * 1024 ** 3), \
             mock.patch.object(hh, "_SCAN_DEADLINE", 1.0), \
             mock.patch.object(hh, "_SCAN_BUDGET_EXHAUSTED", False), \
             mock.patch.object(hh, "scan_budget_left", return_value=0.0):
            assert hh.rule_xcode_artifacts() == []
            assert hh._SCAN_BUDGET_EXHAUSTED is True, "a truncated scan has to say so"
        walk.assert_not_called()
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_hoghunter_checkout_swapped_after_the_scan_is_kept(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        candidate, lane = _hoghunter_lane_candidate(hh, home)
        shutil.rmtree(lane)
        lane.mkdir()
        (lane / "other.bin").write_bytes(b"x")
        _apply_with_open_gates(hh, candidate)
        assert candidate.refused == "the path now holds something else", candidate
        assert (lane / "other.bin").exists()
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_app_caches_leaves_the_hoghunter_debug_builds_to_xcode_artifacts(hh):
    """app-caches has no build gate and would treat every lane as one tree."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        _hoghunter_debug_builds(home)
        with mock.patch.object(hh, "HOME", home), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "dir_bytes", return_value=4 * 1024 ** 3):
            assert hh.rule_app_caches() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_app_caches_stops_at_its_own_deadline(hh):
    """Every candidate pays for two uncapped probes, so the rule's candidate
    loop has to consult the scan deadline itself.  Otherwise one rule overruns
    the 60% scan share inside the rule and the deletes get nothing."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    clock = FakeClock()
    try:
        root = home / "Library" / "Caches"
        root.mkdir(parents=True)
        for name in ("One", "Two", "Three"):
            (root / name).mkdir()
        probes = []

        def probing_age(_path, *a, **k):
            probes.append(_path)
            clock.now += 3.0     # three candidates x 3 s past a 6 s scan share
            return 10 ** 9

        with mock.patch.object(hh, "HOME", home), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "newest_file_age_min", probing_age), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "dir_bytes", return_value=64 * 1024 * 1024):
            with fake_time(hh, clock):
                hh.set_budget(10.0)
                found = hh.rule_app_caches()
                exhausted = hh._SCAN_BUDGET_EXHAUSTED
        assert len(probes) < 3, f"the loop kept probing past its deadline: {probes}"
        assert exhausted is True, "a truncated scan has to say so"
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_app_caches_leaves_a_busy_cache_alone(hh):
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        cache = home / "Library" / "Caches" / "BusyApp"
        cache.mkdir(parents=True)
        (cache / "blob.bin").write_bytes(b"x" * 1024)
        with mock.patch.object(hh, "HOME", home), \
             mock.patch.object(hh, "open_handles", return_value=1), \
             mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "dir_bytes", return_value=64 * 1024 * 1024):
            assert hh.rule_app_caches() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_app_caches_leaves_the_botfleet_update_generations_alone(hh):
    """The ask-first inventory reports BotFleet's update generations and never
    deletes them.  This rule works on whole directories, so without a skip it
    would purge a pending update before BotFleet ever applied it."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        gens = home / "Library" / "Caches" / "BotFleet" / "updates" / "gen-2"
        gens.mkdir(parents=True)
        (gens / "app.bin").write_bytes(b"x" * 1024)
        with mock.patch.object(hh, "HOME", home), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "dir_bytes", return_value=64 * 1024 * 1024):
            assert hh.rule_app_caches() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_app_caches_does_not_call_a_big_active_cache_idle(hh):
    """newest_file_age_min stops after 4000 entries, so an application cache
    tree bigger than that (Chrome, Slack, Electron are all past it) can hide a
    recent write past the cap and read as idle.  The uncapped touched_since
    probe answers on the first recent file, so the tree is left alone."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        cache = home / "Library" / "Caches" / "BigApp"
        cache.mkdir(parents=True)
        (cache / "blob.bin").write_bytes(b"x" * 1024)
        with mock.patch.object(hh, "HOME", home), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
             mock.patch.object(hh, "touched_since", return_value=True) as touched, \
             mock.patch.object(hh, "dir_bytes", return_value=64 * 1024 * 1024):
            assert hh.rule_app_caches() == [], "a cache with a recent write is not idle"
            # The window is the gate, and this is the destructive path: a
            # wider one would delete a cache the app wrote to recently.
            touched.assert_called_once_with(str(cache), hh.IDLE_MIN_OK / (24 * 60))
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_agent_state_reports_sessions_instead_of_deleting_them(hh):
    """The transient parts rebuild; the sessions are Jay's history."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        logs = home / ".claude" / "logs"
        logs.mkdir(parents=True)
        (logs / "a.log").write_text("x", encoding="utf-8")
        sessions = home / ".claude" / "sessions"
        sessions.mkdir(parents=True)
        (sessions / "s.jsonl").write_text("x", encoding="utf-8")
        with mock.patch.object(hh, "HOME", home), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "dir_bytes", return_value=128 * 1024 * 1024):
            found = hh.rule_agent_state()
        by_path = {c.path: c for c in found}
        assert by_path[str(logs)].tier == "safe", "transient state is safe to clear"
        assert by_path[str(sessions)].tier == "ask-first", "session history is not cache"
        assert by_path[str(sessions)].op == "report"
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_agent_state_does_not_call_a_big_active_tree_idle(hh):
    """newest_file_age_min stops after 4000 entries, so an agent tree bigger
    than that can hide a recent write past the cap and read as idle.  The
    uncapped touched_since probe answers on the first recent file, so a tree
    the agent is still writing to is left alone."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        logs = home / ".claude" / "logs"
        logs.mkdir(parents=True)
        (logs / "a.log").write_text("x", encoding="utf-8")
        with mock.patch.object(hh, "HOME", home), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
             mock.patch.object(hh, "touched_since", return_value=True) as touched, \
             mock.patch.object(hh, "dir_bytes", return_value=128 * 1024 * 1024):
            assert hh.rule_agent_state() == [], "a tree with a recent write is not idle"
            # The window is the gate: a wider one would delete a tree the
            # agent wrote to in the last 90 minutes.
            touched.assert_called_once_with(str(logs), hh.IDLE_MIN_OK / (24 * 60))
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_agent_state_leaves_a_project_working_tree_alone(hh):
    """`~/.gemini/tmp` is named like scratch but holds a `.project_root`
    marker per project the agent has opened -- a working copy of Jay's real
    code, with chat history beside it.  The name is not enough to call it
    transient."""
    home = Path(tempfile.mkdtemp(prefix="hhclean-home-"))
    try:
        tmp = home / ".gemini" / "tmp"
        proj = tmp / "code"
        proj.mkdir(parents=True)
        (proj / ".project_root").write_text("/Users/jay/Code\n", encoding="utf-8")
        (proj / "blob.bin").write_bytes(b"x" * 1024)
        with mock.patch.object(hh, "HOME", home), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
             mock.patch.object(hh, "touched_since", return_value=False), \
             mock.patch.object(hh, "dir_bytes", return_value=128 * 1024 * 1024):
            found = hh.rule_agent_state()
        assert [c.path for c in found] == [], "a project working tree is not transient state"
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_a_path_two_rules_name_is_only_claimed_once(hh):
    """dev-caches and app-caches can both name the same directory.  It has to
    be deleted once, not twice."""
    cand = hh.Candidate(category="dev-caches", path="/x/Cache", bytes=10, reason="r")
    with mock.patch.dict(hh.RULES, {"dev-caches": (lambda: [cand], "a"),
                                    "app-caches": (lambda: [cand], "b")}):
        found = hh.scan(["dev-caches", "app-caches"])
    assert len(found) == 1


def test_codex_markers_are_held_until_idle_and_unheld(hh):
    """The Codex markers are files, so the scratch gate reads the file itself.  A marker
    touched just now or still held open belongs to a running Codex, and only an old
    marker nobody holds is a candidate."""
    root = Path(tempfile.mkdtemp(prefix="hhclean-codex-"))
    try:
        fresh = root / ".com.openai.codex.fresh"
        idle = root / ".com.openai.codex.idle"
        held = root / ".com.openai.codex.held"
        for path in (fresh, idle, held):
            path.write_text("x\n", encoding="utf-8")
        old = time.time() - 4 * 3600
        for path in (idle, held):
            os.utime(path, (old, old))

        def handles(path):
            return 1 if path == str(held) else 0

        with mock.patch.object(hh, "_run", return_value=f"{root}/\n"), \
             mock.patch.object(hh, "open_handles", side_effect=handles), \
             mock.patch.object(hh, "rule_deadline", return_value=time.time() + 60):
            found = hh.rule_temp_scratch()
        by_path = {c.path: c for c in found if c.category == "temp-scratch"}
        assert str(idle) in by_path, by_path
        assert str(fresh) not in by_path, "a marker touched just now is not idle"
        assert str(held) not in by_path, "a marker still held open is not a candidate"
        assert by_path[str(idle)].reason == "Codex per-run marker file, no handles, idle over 3h"
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_codex_markers_respect_keep_sentinel_and_forbidden_paths(hh):
    """An old, unheld marker is still left alone when the operator marked its parent or
    policy forbids the path.  The scratch rules around it already honour both gates."""
    root = Path(tempfile.mkdtemp(prefix="hhclean-codex-"))
    try:
        marker = root / ".com.openai.codex.kept"
        marker.write_text("x\n", encoding="utf-8")
        old = time.time() - 4 * 3600
        os.utime(marker, (old, old))
        (root / ".janitor-keep").write_text("", encoding="utf-8")
        with mock.patch.object(hh, "_run", return_value=f"{root}/\n"), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "rule_deadline", return_value=time.time() + 60):
            kept = hh.rule_temp_scratch()
        assert str(marker) not in {c.path for c in kept}, "a kept marker is not a candidate"
        (root / ".janitor-keep").unlink()
        with mock.patch.object(hh, "_run", return_value=f"{root}/\n"), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "rule_deadline", return_value=time.time() + 60), \
             mock.patch.object(hh, "is_forbidden", side_effect=lambda path: path == str(marker)):
            forbidden = hh.rule_temp_scratch()
        assert str(marker) not in {c.path for c in forbidden}, "a forbidden marker is not a candidate"
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_codex_markers_stop_at_the_rule_deadline(hh):
    """The marker loop stops when the rule deadline has passed, like the loops
    above it.  A scan out of time returns what it found instead of walking on."""
    root = Path(tempfile.mkdtemp(prefix="hhclean-codex-"))
    try:
        marker = root / ".com.openai.codex.idle"
        marker.write_text("x\n", encoding="utf-8")
        old = time.time() - 4 * 3600
        os.utime(marker, (old, old))
        with mock.patch.object(hh, "_run", return_value=f"{root}/\n"), \
             mock.patch.object(hh, "open_handles", return_value=0), \
             mock.patch.object(hh, "rule_deadline", return_value=time.time() - 1):
            found = hh.rule_temp_scratch()
        assert str(marker) not in {c.path for c in found}, "the deadline is spent, so no marker is chosen"
    finally:
        shutil.rmtree(root, ignore_errors=True)


# --------------------------------------------------------------------------
# HH-213: the rules for the hogs the engine used to miss.  Fake homes and
# injected commands only: nothing here reads the real disk or runs simctl.
# --------------------------------------------------------------------------

RUNTIME_A = "14C02085-0000-4000-8000-000000000001"
RUNTIME_B = "9BB3D710-0000-4000-8000-000000000002"
IOS_RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
GIB = 1024 ** 3
SIMCTL_FAILED = object()


def runtime_image(identifier, build, last_used="2026-11-04T10:00:00Z", **over):
    image = {"identifier": identifier, "build": build, "deletable": True, "kind": "Disk Image",
             "lastUsedAt": last_used, "runtimeIdentifier": IOS_RUNTIME, "sizeBytes": 8 * GIB,
             "state": "Ready", "version": "27.2"}
    image.update(over)
    return image


class FakeSimctl:
    """Answers simctl from canned JSON and records every call."""

    def __init__(self, images=None, match=None, devices=None):
        self.images = images if images is not None else {
            RUNTIME_A: runtime_image(RUNTIME_A, "24B8117"),
            RUNTIME_B: runtime_image(RUNTIME_B, "24B91016s", last_used=None),
        }
        self.match = match if match is not None else {
            "iphoneos27.2": {"chosenRuntimeBuild": "24B8117", "sdkVersion": "27.2"}}
        self.devices = devices if devices is not None else {"devices": {IOS_RUNTIME: []}}
        self.calls = []

    @staticmethod
    def _answer(value):
        if value is SIMCTL_FAILED:
            return None
        return value if isinstance(value, str) else json.dumps(value)

    def __call__(self, args, timeout):
        args = list(args)
        self.calls.append(args)
        if args[:2] == ["list", "devices"]:
            return self._answer(self.devices)
        if args[:2] == ["runtime", "list"]:
            return self._answer(self.images)
        if args[:3] == ["runtime", "match", "list"]:
            return self._answer(self.match)
        if args[:2] == ["runtime", "delete"]:
            self.images.pop(args[2], None)
            return ""
        raise AssertionError(f"unexpected simctl call {args}")

    def deletes(self):
        return [c for c in self.calls if c[:2] == ["runtime", "delete"]]


@contextlib.contextmanager
def simctl_env(hh, fake, exact=0, pattern=0):
    with mock.patch.object(hh, "_simctl", fake), \
            mock.patch.object(hh, "proc_count_exact", return_value=exact) as exact_mock, \
            mock.patch.object(hh, "proc_count", return_value=pattern), \
            mock.patch.object(hh, "_simulator_service_alive", return_value=True, create=True), \
            mock.patch.object(hh, "_installed_xcodes", return_value=["/Applications/Xcode.app"], create=True), \
            mock.patch.object(hh, "read_disk_free", return_value=10.0, create=True):
        yield exact_mock


def test_duplicate_runtimes_picks_the_unused_image_and_never_the_chosen_one(hh):
    fake = FakeSimctl()
    with simctl_env(hh, fake):
        found = hh.rule_duplicate_sim_runtimes()
    assert [c.path for c in found] == [f"sim-runtime:{RUNTIME_B}"], found
    c = found[0]
    assert (c.tier, c.op, c.bytes, c.category) == (
        "semi-safe", "simctl-runtime-delete", 8 * GIB, "duplicate-sim-runtimes")
    assert fake.deletes() == [], "a scan deletes nothing"


def test_duplicate_runtimes_picks_an_image_older_than_the_most_recent(hh):
    fake = FakeSimctl(images={
        RUNTIME_A: runtime_image(RUNTIME_A, "24B8117", last_used="2026-11-01T10:00:00Z"),
        RUNTIME_B: runtime_image(RUNTIME_B, "24B91016s", last_used="2026-10-01T10:00:00Z"),
    })
    with simctl_env(hh, fake):
        assert [c.path for c in hh.rule_duplicate_sim_runtimes()] == [f"sim-runtime:{RUNTIME_B}"]


def test_duplicate_runtimes_keeps_the_most_recent_even_when_it_is_not_chosen(hh):
    fake = FakeSimctl(images={
        RUNTIME_A: runtime_image(RUNTIME_A, "24B8117", last_used="2026-10-01T10:00:00Z"),
        RUNTIME_B: runtime_image(RUNTIME_B, "24B91016s", last_used="2026-11-01T10:00:00Z"),
    })
    with simctl_env(hh, fake):
        assert hh.rule_duplicate_sim_runtimes() == []


def test_duplicate_runtimes_refusals(hh):
    one = {RUNTIME_A: runtime_image(RUNTIME_A, "24B8117")}
    other_version = {
        RUNTIME_A: runtime_image(RUNTIME_A, "24B8117"),
        RUNTIME_B: runtime_image(RUNTIME_B, "24A1", last_used=None, version="27.1"),
    }
    not_deletable = {
        RUNTIME_A: runtime_image(RUNTIME_A, "24B8117"),
        RUNTIME_B: runtime_image(RUNTIME_B, "24B91016s", last_used=None, deletable=False),
    }
    deletable_text = {
        RUNTIME_A: runtime_image(RUNTIME_A, "24B8117"),
        RUNTIME_B: runtime_image(RUNTIME_B, "24B91016s", last_used=None, deletable="true"),
    }
    other_not_ready = {
        RUNTIME_A: runtime_image(RUNTIME_A, "24B8117", state="Unusable"),
        RUNTIME_B: runtime_image(RUNTIME_B, "24B91016s", last_used=None),
    }
    both_chosen = FakeSimctl(match={"a": {"chosenRuntimeBuild": "24B8117"},
                                    "b": {"chosenRuntimeBuild": "24B91016s"}})
    cases = {
        "only one image": FakeSimctl(images=one),
        "another version is no duplicate": FakeSimctl(images=other_version),
        "not deletable": FakeSimctl(images=not_deletable),
        "deletable must be true, not truthy": FakeSimctl(images=deletable_text),
        "the other image is not Ready": FakeSimctl(images=other_not_ready),
        "chosen image is the unused one": FakeSimctl(
            match={"iphoneos27.2": {"chosenRuntimeBuild": "24B91016s"}}),
        "both are chosen by some SDK": both_chosen,
        "a simulator is booted": FakeSimctl(
            devices={"devices": {IOS_RUNTIME: [{"state": "Booted", "udid": "x"}]}}),
    }
    for why, fake in cases.items():
        with simctl_env(hh, fake):
            assert hh.rule_duplicate_sim_runtimes() == [], why


def test_duplicate_runtimes_refuses_while_a_build_or_simulator_runs(hh):
    for name in ("xcodebuild", "Simulator"):
        fake = FakeSimctl()
        with mock.patch.object(hh, "_simctl", fake), \
                mock.patch.object(hh, "proc_count", return_value=0), \
                mock.patch.object(hh, "proc_count_exact", side_effect=lambda n: int(n == name)):
            assert hh.rule_duplicate_sim_runtimes() == [], name
    # A failed look at the process table is a busy answer.
    with simctl_env(hh, FakeSimctl(), exact=hh.PROBE_FAILED):
        assert hh.rule_duplicate_sim_runtimes() == []


def test_duplicate_runtimes_fails_closed_on_bad_tool_output(hh):
    good_a = runtime_image(RUNTIME_A, "24B8117")
    good_b = runtime_image(RUNTIME_B, "24B91016s", last_used=None)
    cases = {
        "list is not JSON": FakeSimctl(images="not json {"),
        "list failed": FakeSimctl(images=SIMCTL_FAILED),
        "list is empty": FakeSimctl(images={}),
        "list is an array": FakeSimctl(images="[]"),
        "match is not JSON": FakeSimctl(match="<<<"),
        "match failed": FakeSimctl(match=SIMCTL_FAILED),
        "match is empty": FakeSimctl(match={}),
        "match has no chosen build": FakeSimctl(match={"iphoneos27.2": {"defaultBuild": "24B8117"}}),
        "chosen build is empty": FakeSimctl(match={"iphoneos27.2": {"chosenRuntimeBuild": ""}}),
        "chosen build is not installed": FakeSimctl(match={"iphoneos27.2": {"chosenRuntimeBuild": "24B8118"}}),
        "devices are not JSON": FakeSimctl(devices="nope"),
        "devices failed": FakeSimctl(devices=SIMCTL_FAILED),
        "devices have no devices key": FakeSimctl(devices={"other": {}}),
        "an image is not an object": FakeSimctl(images={RUNTIME_A: good_a, RUNTIME_B: "text"}),
        "lastUsedAt is garbage": FakeSimctl(images={
            RUNTIME_A: good_a, RUNTIME_B: runtime_image(RUNTIME_B, "24B91016s", last_used="yesterday")}),
        "lastUsedAt is a number": FakeSimctl(images={
            RUNTIME_A: good_a, RUNTIME_B: runtime_image(RUNTIME_B, "24B91016s", last_used=12)}),
        "no runtime identifier": FakeSimctl(images={
            RUNTIME_A: good_a, RUNTIME_B: {k: v for k, v in good_b.items() if k != "runtimeIdentifier"}}),
        "no build": FakeSimctl(images={
            RUNTIME_A: good_a, RUNTIME_B: {k: v for k, v in good_b.items() if k != "build"}}),
        "no reported size": FakeSimctl(images={
            RUNTIME_A: good_a, RUNTIME_B: {k: v for k, v in good_b.items() if k != "sizeBytes"}}),
        "size is a string": FakeSimctl(images={
            RUNTIME_A: good_a, RUNTIME_B: dict(good_b, sizeBytes="8")}),
        "identifier could be read as a flag": FakeSimctl(images={
            RUNTIME_A: good_a, RUNTIME_B: dict(good_b, identifier="--notUsedSinceDays")}),
    }
    for why, fake in cases.items():
        with simctl_env(hh, fake):
            assert hh.rule_duplicate_sim_runtimes() == [], why
        assert fake.deletes() == [], why


def test_duplicate_runtime_delete_goes_through_simctl_and_is_verified(hh):
    fake = FakeSimctl()
    with simctl_env(hh, fake):
        c = hh.rule_duplicate_sim_runtimes()[0]
        hh.apply_candidate(c)
    assert fake.deletes() == [["runtime", "delete", RUNTIME_B]], fake.calls
    assert c.applied and not c.error, c.error
    assert c.bytes == 8 * GIB, "the reported size stands"


def test_duplicate_runtime_delete_is_refused_when_things_change_after_the_scan(hh):
    fake = FakeSimctl()
    with simctl_env(hh, fake):
        c = hh.rule_duplicate_sim_runtimes()[0]
        fake.devices = {"devices": {IOS_RUNTIME: [{"state": "Booted"}]}}
        hh.apply_candidate(c)
    assert fake.deletes() == [], "a simulator booted after the scan stops the delete"
    assert not c.applied and c.refused and not c.error, (c.refused, c.error)

    fake = FakeSimctl()
    with simctl_env(hh, fake):
        c = hh.rule_duplicate_sim_runtimes()[0]
        fake.match = {"iphoneos27.2": {"chosenRuntimeBuild": "24B91016s"}}
        hh.apply_candidate(c)
    assert fake.deletes() == [], "the chooser moved onto it"


def test_duplicate_runtime_delete_reports_a_delete_that_did_not_take(hh):
    fake = FakeSimctl()
    real_call = fake.__call__

    def keeps_the_image(args, timeout):
        if list(args)[:2] == ["runtime", "delete"]:
            fake.calls.append(list(args))
            return ""
        return real_call(args, timeout)

    with simctl_env(hh, keeps_the_image):
        c = hh.rule_duplicate_sim_runtimes()[0]
        hh.apply_candidate(c)
    assert not c.applied and "still present" in c.error, c.error

    def fails(args, timeout):
        return None if list(args)[:2] == ["runtime", "delete"] else real_call(args, timeout)

    with simctl_env(hh, fails):
        c = hh.rule_duplicate_sim_runtimes()[0]
        hh.apply_candidate(c)
    assert not c.applied and "failed" in c.error, c.error


def test_new_rules_scan_makes_no_change(hh):
    """--scan with every new rule, on a fake home where each one has work."""
    with fake_home(hh) as home, gates_open(hh):
        version_store(home)
        tree = xcode_tree(home)
        repo = git_repo(home / "Code" / "App")
        target = old_tree(repo / ".build")
        before = sorted(str(p) for p in home.rglob("*"))
        fake = FakeSimctl()
        out, err = io.StringIO(), io.StringIO()
        band = hh.Band(100.0, 50.0, 0.0, 1.0, False, cpu_idle_pct=50.0)
        with mock.patch.object(hh, "_simctl", fake), \
                mock.patch.object(hh, "read_band", return_value=band), \
                mock.patch.object(hh, "apply_delete", side_effect=AssertionError("deleted in a scan")), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = hh.main(["--scan", "--json", "--band=full",
                            "--categories=duplicate-sim-runtimes,tool-versions,xcode-scratch,stale-build-output"])
        assert code == 0
        report = json.loads(out.getvalue())
        names = {c["category"] for c in report["candidates"]}
        assert names == {"duplicate-sim-runtimes", "tool-versions", "xcode-scratch", "stale-build-output"}, names
        assert report["applied_count"] == 0
        assert sorted(str(p) for p in home.rglob("*")) == before, "the fake home changed"
        assert fake.deletes() == []
        assert tree.is_dir() and target.is_dir()


def test_semi_safe_rules_wait_for_the_full_band(hh):
    clock = FakeClock()
    band = hh.Band(20.0, 50.0, 0.0, 1.0, False, cpu_idle_pct=50.0)
    runtime = hh.Candidate("duplicate-sim-runtimes", f"sim-runtime:{RUNTIME_B}", GIB, "x",
                           tier="semi-safe", op="simctl-runtime-delete")
    snapshot = hh.Candidate("snapshots", "apfs-snapshot:x", 0, "x", tier="semi-safe", op="snapshot-delete")
    _code, cheap, _err = run_main(hh, ["--clean", "--json"], [runtime, snapshot], band, clock)
    assert cheap["applied_count"] == 0, "the watch's cheap band never reaches semi-safe"
    _code, full, _err = run_main(hh, ["--clean", "--json", "--band=full"], [runtime, snapshot], band, clock)
    assert full["applied_count"] == 2


# --- a fake home ----------------------------------------------------------

@contextlib.contextmanager
def fake_home(hh):
    """A temporary home, with /private/tmp's rule pointed inside it.

    `realpath` so a macOS temp path spelled through /var compares equal to the
    resolved spelling, and the tree walks see no symlink above the home.
    """
    home = Path(os.path.realpath(tempfile.mkdtemp(prefix="hhclean-home-")))
    scratch = home / "private-tmp"
    scratch.mkdir()
    (home / "Code").mkdir()
    try:
        with mock.patch.object(hh, "HOME", home), mock.patch.object(hh, "XCODE_SCRATCH_ROOT", scratch):
            hh._STALE_BUILD_MEMO.clear()
            yield home
    finally:
        shutil.rmtree(home, ignore_errors=True)


@contextlib.contextmanager
def gates_open(hh):
    """Every process and handle probe says quiet, and ctime cannot be faked."""
    with mock.patch.object(hh, "tree_in_use", return_value=False), \
            mock.patch.object(hh, "process_names_path", return_value=False), \
            mock.patch.object(hh, "_build_running", return_value=False), \
            mock.patch.object(hh, "changed_age_min", return_value=10.0 ** 9), \
            mock.patch.object(hh, "proc_count_exact", return_value=0), \
            mock.patch.object(hh, "proc_count", return_value=0), \
            mock.patch.object(hh, "repo_has_process_cwd", return_value=False, create=True), \
            mock.patch.object(hh, "_simulator_service_alive", return_value=True, create=True), \
            mock.patch.object(hh, "_installed_xcodes", return_value=["/Applications/Xcode.app"], create=True), \
            mock.patch.object(hh, "read_disk_free", return_value=10.0, create=True):
        yield


def age(path, days):
    when = time.time() - days * 24 * 3600
    os.utime(path, (when, when))


def blob(path, days=30, size=64 * 1024 * 1024):
    """A sparse file: 64 MiB by st_size, which is what dir_bytes reads."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as fh:
        fh.truncate(size)
    age(path, days)
    return path


def old_tree(path, days=30):
    blob(path / "out.o", days)
    return path


def age_all(path, days):
    """Everything under path, as if it had sat there this long."""
    for root, dirs, files in os.walk(path):
        for name in dirs + files:
            full = os.path.join(root, name)
            if not os.path.islink(full):
                age(full, days)


def run_git(repo, *args):
    subprocess.run(["/usr/bin/git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com",
                    "-c", "commit.gpgsign=false", *args], check=True, capture_output=True)


def git_repo(path, ignore=".build/\n.next/\nbuild/\ntarget/\ndist/\nnode_modules/\n"):
    path.mkdir(parents=True)
    run_git(path, "init", "-q")
    (path / ".gitignore").write_text(ignore, encoding="utf-8")
    (path / "main.swift").write_text("print(1)\n", encoding="utf-8")
    run_git(path, "add", ".")
    run_git(path, "commit", "-q", "-m", "first")
    return path


def rule_paths(found):
    return {c.path for c in found}


# --- peer work ------------------------------------------------------------

def test_peer_work_is_forbidden_at_the_delete_choke_point(hh):
    with fake_home(hh) as home:
        for rel in ("Code/BotFleet/.muse/worktrees/mc-one", "apps/botfleet-mm-mcode"):
            tree = old_tree(home / rel)
            assert hh.is_forbidden(str(tree)), rel
            freed, err = hh.apply_delete(str(tree))
            assert (freed, err) == (0, "forbidden path"), rel
            assert tree.is_dir(), rel
        rollback = home / "apps/.botfleet-server.node_modules.rollback-1"
        assert not hh.is_forbidden(str(rollback)), "the rollback rule's own path stays open"
        assert not hh.is_forbidden(str(home / "Code/App/.build"))


# --- agent-state .tmp -----------------------------------------------------

@contextlib.contextmanager
def agent_gates(hh):
    with mock.patch.object(hh, "open_handles", return_value=0), \
            mock.patch.object(hh, "newest_file_age_min", return_value=10 ** 9), \
            mock.patch.object(hh, "touched_since", return_value=False), \
            mock.patch.object(hh, "dir_bytes", return_value=128 * 1024 * 1024):
        yield


def test_agent_state_refuses_a_tree_that_holds_a_checkout(hh):
    """A clone is not scratch whatever its folder is called."""
    with fake_home(hh) as home:
        tmp = home / ".codex" / "tmp"
        (tmp / "marketplaces" / "composio" / ".git").mkdir(parents=True)
        with agent_gates(hh):
            assert hh.rule_agent_state() == [], "a checkout inside is not scratch"
        shutil.rmtree(tmp / "marketplaces")
        # A linked worktree's `.git` is a file, and it counts the same.
        (tmp / "deep" / "er" / "lane").mkdir(parents=True)
        (tmp / "deep" / "er" / "lane" / ".git").write_text("gitdir: /x\n", encoding="utf-8")
        with agent_gates(hh):
            assert hh.rule_agent_state() == [], "a linked worktree inside is not scratch"


def test_agent_state_tmp_keeps_the_existing_gates(hh):
    with fake_home(hh) as home:
        tmp = home / ".codex" / "tmp"
        tmp.mkdir(parents=True)
        (tmp / "x").write_text("x", encoding="utf-8")
        with agent_gates(hh), mock.patch.object(hh, "open_handles", return_value=1), \
                mock.patch.object(hh, "proc_count", return_value=0):
            assert hh.rule_agent_state() == [], "held open"
        with agent_gates(hh), mock.patch.object(hh, "touched_since", return_value=True):
            assert hh.rule_agent_state() == [], "recently written"
        (tmp / "proj").mkdir()
        (tmp / "proj" / ".project_root").write_text("/x\n", encoding="utf-8")
        with agent_gates(hh):
            assert hh.rule_agent_state() == [], "an agent's project working tree"
        (tmp / "proj" / ".project_root").unlink()
        (tmp / "proj" / hh.KEEP_SENTINEL).write_text("", encoding="utf-8")
        with agent_gates(hh):
            assert hh.rule_agent_state() == [], "a keep marker inside"


def test_agent_state_refuses_when_the_checkout_probe_cannot_answer(hh):
    with fake_home(hh) as home:
        tmp = home / ".codex" / "tmp"
        tmp.mkdir(parents=True)
        real = hh.holds_keep_sentinel

        def git_probe_fails(path, timeout, name=hh.KEEP_SENTINEL):
            if name == ".git":
                return hh.MarkerVerdict(False, False, "probe timed out")
            return real(path, timeout)

        with agent_gates(hh), mock.patch.object(hh, "holds_keep_sentinel", side_effect=git_probe_fails):
            assert hh.rule_agent_state() == []


# --- tool-versions --------------------------------------------------------

def version_store(home):
    """The Claude Code layout: three versions, the newest linked from bin."""
    store = home / ".local/share/claude/versions"
    for name, days in (("2.1.301", 30), ("2.1.302", 20), ("2.1.303", 10)):
        blob(store / name, days)
    bin_dir = home / ".local/bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    (bin_dir / "claude").symlink_to(store / "2.1.303")
    return store


def cursor_store(home):
    store = home / ".local/share/cursor-agent/versions"
    for name, days in ((".2026.08.31-4057e58", 60), ("2026.08.01-aaaaaaa", 90),
                       ("2026.09.26-dd393fe", 30), ("2026.10.14-941492e", 20)):
        old_tree(store / name, days)
        age(store / name, days)
    bin_dir = home / ".local/bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    (bin_dir / "cursor-agent").symlink_to(store / "2026.10.14-941492e" / "out.o")
    return store


def muse_store(home, active="1.4.14-R7309.1"):
    bin_dir = home / ".local/bin"
    for version, days in (("1.4.10-R1", 40), ("1.4.12-R2.1", 30), ("1.4.14-R7309.1", 20)):
        blob(bin_dir / f"muse-bin-{version}", days)
    (bin_dir / "muse").write_text("#!/bin/bash\n", encoding="utf-8")
    (bin_dir / ".muse-version").write_text(active + "\n", encoding="utf-8")
    return bin_dir


def test_tool_versions_keeps_the_two_newest_and_what_a_symlink_names(hh):
    with fake_home(hh) as home, gates_open(hh):
        store = version_store(home)
        found = hh.rule_tool_versions()
        assert rule_paths(found) == {str(store / "2.1.301")}, found
        assert found[0].tier == "safe" and found[0].op == "delete"
        hh.apply_candidate(found[0])
        assert found[0].applied, found[0].error
        assert not (store / "2.1.301").exists() and (store / "2.1.302").exists()
        assert (store / "2.1.303").exists()


def test_tool_versions_a_symlink_keeps_an_old_version(hh):
    with fake_home(hh) as home, gates_open(hh):
        store = version_store(home)
        (home / ".local/bin/claude-old").symlink_to(store / "2.1.301")
        assert hh.rule_tool_versions() == []


def test_tool_versions_needs_to_know_which_version_is_live(hh):
    with fake_home(hh) as home, gates_open(hh):
        version_store(home)
        (home / ".local/bin/claude").unlink()
        assert hh.rule_tool_versions() == [], "no symlink means nobody knows what is active"


def test_tool_versions_leaves_an_ambiguous_layout_alone(hh):
    with fake_home(hh) as home, gates_open(hh):
        store = version_store(home)
        (store / "notes.txt").write_text("x", encoding="utf-8")
        assert hh.rule_tool_versions() == [], "a store that holds more than versions"
        (store / "notes.txt").unlink()
        (store / ".DS_Store").write_text("x", encoding="utf-8")
        assert len(hh.rule_tool_versions()) == 1, "Finder's file is not a layout change"
        (store / "2.1.299").mkdir()
        assert hh.rule_tool_versions() == [], "a directory where versions are files"


def test_tool_versions_per_version_refusals(hh):
    with fake_home(hh) as home, gates_open(hh):
        store = version_store(home)
        victim = store / "2.1.301"
        for name, days in (("2.1.301", 6), ("2.1.302", 5), ("2.1.303", 4)):
            age(store / name, days)
        assert hh.rule_tool_versions() == [], "under 7 days"
        for name, days in (("2.1.301", 30), ("2.1.302", 20), ("2.1.303", 10)):
            age(store / name, days)
        with mock.patch.object(hh, "tree_in_use", return_value=True):
            assert hh.rule_tool_versions() == [], "held open"
        with mock.patch.object(hh, "process_names_path", return_value=True):
            assert hh.rule_tool_versions() == [], "a running process"
        with mock.patch.object(hh, "changed_age_min", return_value=60.0):
            assert hh.rule_tool_versions() == [], "just moved into place"
        locks = home / ".local/state/claude/locks"
        locks.mkdir(parents=True)
        (locks / "2.1.301.lock").write_text("", encoding="utf-8")
        assert hh.rule_tool_versions() == [], "the tool holds a lock on it"
        (locks / "2.1.301.lock").unlink()
        (store.parent / hh.KEEP_SENTINEL).write_text("", encoding="utf-8")
        assert hh.rule_tool_versions() == [], "a keep marker on a parent"
        (store.parent / hh.KEEP_SENTINEL).unlink()
        with victim.open("wb") as fh:
            fh.truncate(1024)
        age(victim, 30)
        assert hh.rule_tool_versions() == [], "too small to be worth the delete"


def test_tool_versions_cursor_layout(hh):
    with fake_home(hh) as home, gates_open(hh):
        store = cursor_store(home)
        found = hh.rule_tool_versions()
        assert rule_paths(found) == {str(store / ".2026.08.31-4057e58"), str(store / "2026.08.01-aaaaaaa")}, found


def test_tool_versions_a_new_dotted_copy_does_not_push_out_a_real_version(hh):
    """A dotted copy is never one of the two newest, so a fresh one cannot make
    a version anyone could be running look old."""
    with fake_home(hh) as home, gates_open(hh):
        store = cursor_store(home)
        fresh = store / ".2026.10.30-ccccccc"
        old_tree(fresh, 8)
        age(fresh, 8)
        found = rule_paths(hh.rule_tool_versions())
        assert str(store / "2026.09.26-dd393fe") not in found, found
        assert str(store / "2026.10.14-941492e") not in found, found


def test_tool_versions_a_marker_inside_a_version_directory_keeps_it(hh):
    with fake_home(hh) as home, gates_open(hh):
        store = cursor_store(home)
        (store / "2026.08.01-aaaaaaa" / "sub").mkdir()
        (store / "2026.08.01-aaaaaaa" / "sub" / hh.KEEP_SENTINEL).write_text("", encoding="utf-8")
        age_all(store / "2026.08.01-aaaaaaa", 90)
        assert str(store / "2026.08.01-aaaaaaa") not in rule_paths(hh.rule_tool_versions())


def test_tool_versions_muse_layout(hh):
    with fake_home(hh) as home, gates_open(hh):
        bin_dir = muse_store(home)
        found = hh.rule_tool_versions()
        assert rule_paths(found) == {str(bin_dir / "muse-bin-1.4.10-R1")}, found
        (bin_dir / ".muse-version").write_text("1.4.10-R1\n", encoding="utf-8")
        assert hh.rule_tool_versions() == [], "the pointer names the oldest one; the other is inside the newest two"
        (bin_dir / ".muse-version").write_text("9.9.9\n", encoding="utf-8")
        assert hh.rule_tool_versions() == [], "the pointer names something not installed"
        (bin_dir / ".muse-version").unlink()
        assert hh.rule_tool_versions() == [], "no pointer"


def test_tool_versions_refuses_at_apply_when_the_path_was_replaced(hh):
    with fake_home(hh) as home, gates_open(hh):
        store = version_store(home)
        c = hh.rule_tool_versions()[0]
        (store / "2.1.301").unlink()
        blob(store / "2.1.301", 30)
        hh.apply_candidate(c)
        assert not c.applied and c.refused and not c.error, (c.refused, c.error)
        assert (store / "2.1.301").exists()


# --- tmp-build-trees ------------------------------------------------------

def tmp_tree(home, name="hh212-candidate-3", days=3):
    tree = home / "private-tmp" / name
    blob(tree / "out.o", days)
    age(tree, days)
    return tree


def test_tmp_build_trees_only_looks_at_candidate_and_rebase_names(hh):
    with fake_home(hh) as home, gates_open(hh):
        want = {str(tmp_tree(home, n)) for n in ("hh212-candidate-3", "feature-rebase", "x-rebase-2")}
        tmp_tree(home, "something-else")
        tmp_tree(home, "candidate")
        (home / "private-tmp" / "link-candidate-1").symlink_to(home)
        assert rule_paths(hh.rule_tmp_build_trees()) == want


def test_tmp_build_trees_never_deletes_and_is_report_only(hh):
    with fake_home(hh) as home, gates_open(hh):
        tmp_tree(home)
        found = hh.rule_tmp_build_trees()
        assert found and all(c.op == "report" and c.tier == "ask-first" for c in found)
        assert "tmp-build-trees" in hh.REPORT_ONLY_WALK_RULES
        assert "nothing the checks can see keeps it" in found[0].reason


def test_tmp_build_trees_reports_what_keeps_a_tree(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = tmp_tree(home)
        assert hh._tmp_build_tree_refusal(tree) is None, "the control"
        with mock.patch.object(hh, "tree_in_use", return_value=True):
            assert "held open" in str(hh._tmp_build_tree_refusal(tree))
        with mock.patch.object(hh, "process_names_path", return_value=True):
            assert "names it" in str(hh._tmp_build_tree_refusal(tree))
        with mock.patch.object(hh, "changed_age_min", return_value=5.0):
            assert "last hour" in str(hh._tmp_build_tree_refusal(tree))
        keep = tree / hh.KEEP_SENTINEL
        keep.write_text("", encoding="utf-8")
        age_all(tree, 3)
        assert "protected" in str(hh._tmp_build_tree_refusal(tree)), "a keep marker"
        keep.unlink()
        assert hh.rule_tmp_build_trees()[0].path == str(tree)


def test_tmp_build_trees_git_checkouts(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = home / "private-tmp" / "fix-rebase"
        git_repo(tree, ignore="out.o\n")
        blob(tree / "out.o", 3)
        age_all(tree, 3)
        assert "no remote" in str(hh._tmp_build_tree_refusal(tree)), "a commit no remote holds"
        (tree / "dirty.txt").write_text("x", encoding="utf-8")
        age_all(tree, 3)
        assert "uncommitted" in str(hh._tmp_build_tree_refusal(tree))
        (tree / "dirty.txt").unlink()
        run_git(tree, "update-index", "--skip-worktree", "main.swift")
        (tree / "main.swift").write_text("print(2)\n", encoding="utf-8")
        age_all(tree, 3)
        assert "skip-worktree" in str(hh._tmp_build_tree_refusal(tree)), "edits hidden from git status"
        run_git(tree, "update-index", "--no-skip-worktree", "main.swift")
        run_git(tree, "update-index", "--assume-unchanged", "main.swift")
        age_all(tree, 3)
        assert "assume-unchanged" in str(hh._tmp_build_tree_refusal(tree))
        run_git(tree, "update-index", "--no-assume-unchanged", "main.swift")
        run_git(tree, "checkout", "--", "main.swift")
        (tree / "dirty.txt").write_text("x", encoding="utf-8")
        wt = home / "private-tmp" / "wt-candidate-1"
        wt.mkdir()
        (wt / ".git").write_text("gitdir: /nowhere\n", encoding="utf-8")
        blob(wt / "out.o", 3)
        age_all(wt, 3)
        assert "worktree" in str(hh._tmp_build_tree_refusal(wt))



# --- xcode-scratch --------------------------------------------------------

INFO_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>LastAccessedDate</key>
	<date>2026-11-01T10:00:00Z</date>
	<key>WorkspacePath</key>
	<string>/Users/someone/Code/App/App.xcodeproj</string>
</dict>
</plist>
"""


def xcode_tree(home, name="seat-build", days=3, root=None):
    """A DerivedData root the way `xcodebuild -derivedDataPath` leaves it,
    everything in it last changed `days` ago."""
    tree = (root or home / "private-tmp") / name
    blob(tree / "Build" / "Products" / "Debug" / "App.app" / "App", days)
    (tree / "Build" / "Intermediates.noindex" / "XCBuildData").mkdir(parents=True)
    (tree / "CompilationCache.noindex").mkdir()
    (tree / "ModuleCache.noindex").mkdir()
    (tree / "Logs" / "Build").mkdir(parents=True)
    (tree / "info.plist").write_text(INFO_PLIST, encoding="utf-8")
    settle(tree, days)
    return tree


def settle(tree, days=3):
    """Everything in the tree, and the tree itself, as if untouched for days."""
    age_all(tree, days)
    age(tree, days)


def test_xcode_scratch_refuses_anything_that_looks_like_source(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        (tree / ".git").mkdir()
        assert hh._xcode_scratch_refusal(tree) is not None, ".git"
        (tree / ".git").rmdir()
        for name in ("Package.swift", "main.swift", "README.md", "x.txt"):
            (tree / name).write_text("x", encoding="utf-8")
            assert hh._xcode_scratch_refusal(tree) is not None, name
            (tree / name).unlink()
        for name in ("App.xcodeproj", "App.xcworkspace", "Sources"):
            (tree / name).mkdir()
            assert hh._xcode_scratch_refusal(tree) is not None, name
            (tree / name).rmdir()
        settle(tree)
        assert hh._xcode_scratch_refusal(tree) is None, "and the clean tree still passes"


def test_xcode_scratch_needs_the_whole_shape(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        shutil.rmtree(tree / "CompilationCache.noindex")
        shutil.rmtree(tree / "ModuleCache.noindex")
        assert hh._xcode_scratch_refusal(tree) is not None, "no Xcode cache"
        (tree / "CompilationCache.noindex").mkdir()
        shutil.rmtree(tree / "Build" / "Intermediates.noindex")
        shutil.rmtree(tree / "Build" / "Products")
        assert hh._xcode_scratch_refusal(tree) is not None, "Build holds none of Xcode's folders"
        shutil.rmtree(tree / "Build")
        assert hh._xcode_scratch_refusal(tree) is not None, "no Build"


def test_xcode_scratch_refuses_links_and_other_owners(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        link = home / "private-tmp" / "link-to-it"
        link.symlink_to(tree)
        assert rule_paths(hh.rule_xcode_scratch()) == {str(tree)}, "a symlink is not followed"
        (tree / "TestResults").symlink_to(home)
        assert hh._xcode_scratch_refusal(tree) is not None, "a link inside at the top"
        (tree / "TestResults").unlink()
        with mock.patch.object(hh.os, "getuid", return_value=os.getuid() + 1):
            assert hh._xcode_scratch_refusal(tree) is not None, "another user's tree"


def test_xcode_scratch_per_tree_findings(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "read_disk_free", return_value=30.0):
        tree = xcode_tree(home, days=0.5)
        assert "24 hours" in str(hh._xcode_scratch_refusal(tree))
        shutil.rmtree(tree)
        tree = xcode_tree(home)
        assert hh._xcode_scratch_refusal(tree) is None, "the control"
        with mock.patch.object(hh, "tree_in_use", return_value=True):
            assert "held open" in str(hh._xcode_scratch_refusal(tree))
        with mock.patch.object(hh, "process_names_path", return_value=True):
            assert "names it" in str(hh._xcode_scratch_refusal(tree))
        with mock.patch.object(hh, "changed_age_min", return_value=60.0):
            assert "24 hours" in str(hh._xcode_scratch_refusal(tree))
        with mock.patch.object(hh, "repo_has_process_cwd", return_value=True):
            assert "runs from it" in str(hh._xcode_scratch_refusal(tree))
        with mock.patch.object(hh, "process_names_path", side_effect=lambda p: p == tree.name):
            assert "names it" in str(hh._xcode_scratch_refusal(tree)), "a relative -derivedDataPath"
        deep = tree / "Build" / "Products" / hh.KEEP_SENTINEL
        deep.write_text("", encoding="utf-8")
        settle(tree)
        assert "marker" in str(hh._xcode_scratch_refusal(tree))
        deep.unlink()
        (tree / "Build" / "Products" / "Debug" / "App.app" / "App").unlink()
        assert hh.rule_xcode_scratch() == [], "too small to be worth a row"


def test_xcode_scratch_nested_repositories(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        (tree / "Build" / "Products" / "clone").mkdir()
        (tree / "Build" / "Products" / "clone" / ".git").mkdir()
        settle(tree)
        assert hh._xcode_scratch_refusal(tree) == "holds a git repository at Build/Products/clone/.git", \
            "a repository outside SwiftPM's folder"
        shutil.rmtree(tree / "Build" / "Products" / "clone")
        settle(tree)
        assert hh._xcode_scratch_refusal(tree) is None, "the control"
        # HH-261: a clean SwiftPM clone of its upstream keeps the tree too.
        clone = upstream_clone(home, tree / "SourcePackages" / "checkouts" / "dep")
        settle(tree)
        held = "holds a git repository at SourcePackages/checkouts/dep/.git"
        assert hh._xcode_scratch_refusal(tree) == held, "a clean SwiftPM clone"
        (clone / "edit.swift").write_text("x", encoding="utf-8")
        settle(tree)
        assert hh._xcode_scratch_refusal(tree) == held, "an edit in the clone"
        (clone / "edit.swift").unlink()
        shutil.rmtree(clone / ".git")
        (clone / ".git").write_text("gitdir: /elsewhere\n", encoding="utf-8")
        settle(tree)
        # The content walk names it first: a `.git` file is no SwiftPM clone.
        assert hh._xcode_scratch_refusal(tree) == "holds dep in SwiftPM's checkouts, which is not a clone", \
            "a linked worktree at SwiftPM's path"
        assert hh.repository_refusal(tree) == held, "and the repository walk finds it too"


# --- stale-build-output ---------------------------------------------------

def test_stale_build_takes_a_named_nested_path_and_no_other(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "CodeCaps")
        nested = old_tree(repo / "ios" / "CodeCapsCompanion" / "build")
        unnamed = old_tree(repo / "ios" / "Other" / "build")
        assert rule_paths(hh.rule_stale_build_output()) == {str(nested)}
        assert unnamed.is_dir()
        (repo / "ios" / "CodeCapsCompanion" / ".git").write_text("gitdir: /x\n", encoding="utf-8")
        hh._STALE_BUILD_MEMO.clear()
        assert hh.rule_stale_build_output() == [], "a nested repo between the repo and the tree"


def test_stale_build_refusals(hh):
    def refusal(repo, rel=".build"):
        return hh.stale_build_refusal(repo, rel)

    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        target = old_tree(repo / ".build")
        assert refusal(repo) is None, refusal(repo)

        # 14 days is the line, including just inside it.
        age(target / "out.o", 13)
        assert "14 days" in str(refusal(repo)), refusal(repo)
        age(target / "out.o", 30)

        (repo / ".gitignore").write_text("", encoding="utf-8")
        assert "does not ignore" in str(refusal(repo)), refusal(repo)
        (repo / ".gitignore").write_text(".build/\n", encoding="utf-8")

        # Tracked after it was ignored: git stops calling the folder ignored,
        # and the tracked check stands behind that if it ever answers otherwise.
        small = target / "tracked.txt"
        small.write_text("x", encoding="utf-8")
        age(small, 30)
        run_git(repo, "add", "-f", ".build/tracked.txt")
        assert "does not ignore" in str(refusal(repo)), refusal(repo)
        run_git(repo, "reset", "-q")
        small.unlink()

        def ignored_but_tracked(_cwd, *args):
            out = "x\0" if args[0] == "ls-files" else ""
            return subprocess.CompletedProcess([], 0, out, "")

        with mock.patch.object(hh, "_git", side_effect=ignored_but_tracked):
            assert "tracks" in str(refusal(repo)), refusal(repo)

        with mock.patch.object(hh, "tree_in_use", return_value=True):
            assert "held open" in str(refusal(repo)), refusal(repo)
        with mock.patch.object(hh, "process_names_path", return_value=True):
            assert "process" in str(refusal(repo)), refusal(repo)
        with mock.patch.object(hh, "changed_age_min", return_value=60.0):
            assert "14 days" in str(refusal(repo)), refusal(repo)
        (target / "sub").mkdir()
        (target / "sub" / hh.KEEP_SENTINEL).write_text("", encoding="utf-8")
        age_all(target, 30)
        assert "marker" in str(refusal(repo)), refusal(repo)
        shutil.rmtree(target / "sub")
        (repo / hh.KEEP_SENTINEL).write_text("", encoding="utf-8")
        assert refusal(repo) == "protected"
        (repo / hh.KEEP_SENTINEL).unlink()
        with mock.patch.object(hh.os, "getuid", return_value=os.getuid() + 1):
            assert "someone else" in str(refusal(repo)), refusal(repo)
        assert refusal(repo) is None, refusal(repo)


def test_stale_build_refuses_symlinks_at_every_step(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        elsewhere = old_tree(home / "elsewhere" / ".build")
        (repo / ".build").symlink_to(elsewhere)
        assert hh.rule_stale_build_output() == [], "a symlinked tree"
        assert "symlink" in hh.stale_build_refusal(repo, ".build")
        (repo / ".build").unlink()

        real = git_repo(home / "real" / "Linked")
        old_tree(real / ".build")
        (home / "Code" / "Linked").symlink_to(real)
        assert hh.rule_stale_build_output() == [], "a symlinked repo"
        assert real.joinpath(".build").is_dir()


def test_stale_build_refuses_worktrees_and_never_names_them(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        old_tree(repo / ".build")
        muse = repo / ".muse" / "worktrees" / "mc-lane"
        run_git(repo, "worktree", "add", "-q", "-b", "mc-lane", str(muse))
        old_tree(muse / ".build")
        claude = repo / ".claude" / "worktrees" / "c-lane"
        run_git(repo, "worktree", "add", "-q", "-b", "c-lane", str(claude))
        old_tree(claude / ".build")
        found = rule_paths(hh.rule_stale_build_output())
        assert found == {str(repo / ".build")}, found
        # Even asked directly about these, the answer is no.
        for rel in (".muse/worktrees/mc-lane/.build", ".claude/worktrees/c-lane/.build"):
            assert hh.stale_build_refusal(repo, rel) is not None, rel
        # A checkout whose `.git` is a file is a linked worktree of something.
        linked = home / "Code" / "Linked"
        run_git(repo, "worktree", "add", "-q", "-b", "linked", str(linked))
        old_tree(linked / ".build")
        (linked / ".gitignore").write_text(".build/\n", encoding="utf-8")
        hh._STALE_BUILD_MEMO.clear()
        assert str(linked / ".build") not in rule_paths(hh.rule_stale_build_output())
        assert "linked worktree" in hh.stale_build_refusal(linked, ".build")


def test_stale_build_keeps_any_nested_repository(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        target = old_tree(repo / ".build")

        hidden = target / "deep" / "clone"
        hidden.mkdir(parents=True)
        (hidden / ".git").mkdir()
        assert hh.stale_build_refusal(repo, ".build") == "holds a git repository at deep/clone/.git"
        shutil.rmtree(target / "deep")

        # HH-261: SwiftPM's own clones keep it too, clean or not.
        clone = upstream_clone(home, target / "checkouts" / "dep")
        age_all(target, 30)
        held = "holds a git repository at checkouts/dep/.git"
        assert hh.stale_build_refusal(repo, ".build") == held, "a clean clone of its upstream"
        (clone / "edit.swift").write_text("x", encoding="utf-8")
        age_all(target, 30)
        assert hh.stale_build_refusal(repo, ".build") == held, "a clone with local changes"
        run_git(clone, "add", ".")
        run_git(clone, "commit", "-q", "-m", "local")
        age_all(target, 30)
        assert hh.stale_build_refusal(repo, ".build") == held, "a commit only this clone has"
        shutil.rmtree(target / "checkouts")

        other = old_tree(repo / "build")
        (other / "checkouts" / "dep" / ".git").mkdir(parents=True)
        age_all(other, 30)
        assert hh.stale_build_refusal(repo, "build") == "holds a git repository at checkouts/dep/.git"
        shutil.rmtree(other / "checkouts")
        upstream_clone(home, other / "derivedData" / "SourcePackages" / "checkouts" / "dep2")
        age_all(other, 30)
        assert hh.stale_build_refusal(repo, "build") == \
            "holds a git repository at derivedData/SourcePackages/checkouts/dep2/.git", \
            "SwiftPM's folder inside derived data"


def test_stale_build_fails_closed_when_git_cannot_answer(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        old_tree(repo / ".build")
        with mock.patch.object(hh, "_git", return_value=None):
            assert hh.rule_stale_build_output() == []
        hh._STALE_BUILD_MEMO.clear()
        broke = subprocess.CompletedProcess([], 128, "", "fatal")
        with mock.patch.object(hh, "_git", return_value=broke):
            assert hh.rule_stale_build_output() == []
        hh._STALE_BUILD_MEMO.clear()
        with mock.patch.object(hh, "find_paths", side_effect=subprocess.TimeoutExpired("find", 1)):
            assert hh.rule_stale_build_output() == [], "a nested-repo walk that timed out"
        hh._STALE_BUILD_MEMO.clear()
        with mock.patch.object(hh, "touched_since", return_value=True):
            assert hh.rule_stale_build_output() == [], "a failed find reads as touched"


def test_stale_build_never_takes_node_modules_or_dist(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        old_tree(repo / "node_modules")
        old_tree(repo / "dist")
        assert hh.rule_stale_build_output() == []
        assert hh.stale_build_refusal(repo, "node_modules") is not None
        assert hh.stale_build_refusal(repo, "dist") is not None
        with mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            report = {c.path: c for c in hh.rule_ask_first_inventory()}
        for name in ("node_modules", "dist"):
            assert report[str(repo / name)].op == "report", name


def test_stale_build_ask_first_reports_only_what_the_rule_cannot_take(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App", ignore=".next/\n")
        eligible = old_tree(repo / ".next")
        not_ignored = old_tree(repo / ".build")
        hh.rule_stale_build_output()
        with mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            report = {c.path: c for c in hh.rule_ask_first_inventory()}
        assert str(eligible) not in report, "the rule owns it"
        c = report[str(not_ignored)]
        assert (c.tier, c.op) == ("ask-first", "report")
        assert "does not ignore" in c.reason, c.reason


def test_stale_build_stops_with_the_scan_share(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        old_tree(repo / ".build")
        clock = FakeClock()
        with fake_time(hh, clock):
            hh.set_budget(100)
            clock.now += 61
            hh._SCAN_BUDGET_EXHAUSTED = False
            assert hh.rule_stale_build_output() == []
            assert hh._SCAN_BUDGET_EXHAUSTED, "the report has to learn the scan was cut short"
            hh.set_budget(0)


# --- ask-first peer work --------------------------------------------------

def peer_work_home(home):
    (home / "BotFleet-migration-backups" / "20261030-mac").mkdir(parents=True)
    releases = home / ".botfleet" / "releases"
    (releases / "aaaa").mkdir(parents=True)
    (releases / "bbbb").mkdir()
    (home / ".botfleet" / "current").symlink_to(releases / "bbbb")
    (home / "apps" / "botfleet-mm-mcode").mkdir(parents=True)
    (home / "apps" / "botfleet-companion-start.sh").write_text("x", encoding="utf-8")
    (home / "apps" / "botfleet-linked").symlink_to(home / "apps" / "botfleet-mm-mcode")
    (home / "Code" / "BotFleet" / ".muse" / "worktrees" / "one").mkdir(parents=True)
    (home / ".minimax" / "v2" / "sqlite" / "backups").mkdir(parents=True)
    (home / ".codex" / ".tmp" / "marketplaces" / ".staging" / "marketplace-upgrade-x").mkdir(parents=True)


def test_ask_first_surfaces_peer_work_and_never_applies_it(hh):
    with fake_home(hh) as home:
        peer_work_home(home)
        found = {c.path: c for c in hh.rule_ask_first_inventory()}
        want = [
            home / "BotFleet-migration-backups",
            home / ".botfleet" / "releases" / "aaaa",
            home / "apps" / "botfleet-mm-mcode",
            home / "Code" / "BotFleet" / ".muse" / "worktrees",
            home / ".minimax" / "v2" / "sqlite" / "backups",
            home / ".codex" / ".tmp" / "marketplaces" / ".staging",
        ]
        for path in want:
            assert str(path) in found, path
            c = found[str(path)]
            assert (c.tier, c.op) == ("ask-first", "report"), path
            hh.apply_candidate(c)
            assert not c.applied and path.exists(), path
        assert str(home / ".botfleet" / "releases" / "bbbb") not in found, "the current release"
        assert str(home / "apps" / "botfleet-companion-start.sh") not in found, "a file is not a tree"
        assert str(home / "apps" / "botfleet-linked") not in found, "a symlink is not a tree"


def test_ask_first_does_not_size_peer_work_unless_asked(hh):
    with fake_home(hh) as home:
        peer_work_home(home)
        blob(home / "BotFleet-migration-backups" / "big.bin", 1)
        with mock.patch.object(hh, "dir_bytes", side_effect=AssertionError("sized")):
            found = {c.path: c for c in hh.rule_ask_first_inventory()}
        assert found[str(home / "BotFleet-migration-backups")].bytes == 0
        with mock.patch.object(hh, "SIZE_ASK_FIRST", True):
            found = {c.path: c for c in hh.rule_ask_first_inventory()}
        assert found[str(home / "BotFleet-migration-backups")].bytes >= 64 * 1024 * 1024


def test_ask_first_peer_work_stops_with_the_scan_share(hh):
    with fake_home(hh) as home:
        peer_work_home(home)
        clock = FakeClock()
        with fake_time(hh, clock):
            hh.set_budget(100)
            clock.now += 61
            hh._SCAN_BUDGET_EXHAUSTED = False
            assert hh._ask_first_peer_work(lambda _p: 0) == []
            assert hh._SCAN_BUDGET_EXHAUSTED
            hh.set_budget(0)


# --- gate helpers ---------------------------------------------------------

def test_tree_in_use_treats_a_failed_snapshot_as_in_use(hh):
    with mock.patch.object(hh, "_load_open_snapshot", return_value=None), \
            mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
        assert hh.tree_in_use("/some/tree"), "the per-path fallback cannot see deep files"
    with mock.patch.object(hh, "_load_open_snapshot", return_value={"/x"}), \
            mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
        assert not hh.tree_in_use("/some/tree")
    with mock.patch.object(hh, "_load_open_snapshot", return_value={"/x"}), \
            mock.patch.object(hh, "open_handles", return_value=2):
        assert hh.tree_in_use("/some/tree")


def test_process_names_path_passes_the_path_as_a_literal_and_fails_busy(hh):
    with mock.patch.object(hh, "proc_count", return_value=0) as count:
        assert not hh.process_names_path("/private/tmp/a.b (c)")
    pattern = count.call_args.args[0]
    assert pattern == r"/private/tmp/a\.b \(c\)", pattern
    with mock.patch.object(hh, "proc_count", return_value=hh.PROBE_FAILED):
        assert hh.process_names_path("/x"), "a failed look is busy"


def test_a_recheck_that_raises_deletes_nothing(hh):
    with fake_home(hh) as home:
        tree = old_tree(home / "tree")

        def broken():
            raise OSError("nope")

        c = hh.Candidate("x", str(tree), 1, "x", recheck=broken)
        hh.apply_candidate(c)
        assert not c.applied and "nope" in c.error
        assert tree.is_dir()


def test_a_recheck_is_not_in_the_report(hh):
    c = hh.Candidate("x", "/x", 1, "x", recheck=lambda: None)
    assert "recheck" not in c.as_dict()
    json.dumps(c.as_dict())


# --- policy registration --------------------------------------------------

def test_every_rule_is_in_the_policy_and_the_engine_only_rules_are_not_schedulable(hh):
    policy = json.loads(hh.POLICY_PATH.read_text())
    rules = {r["name"]: r for r in policy["rules"]}
    missing = [name for name in hh.RULES if name not in rules]
    assert not missing, f"a rule that is not in the policy: {missing}"
    swift = (ENGINE.parent.parent / "Sources/Storage/CleanRegimen.swift").read_text()
    block = swift.split("schedulableRules: [String] = [", 1)[1].split("]", 1)[0]
    for name, tier, op in (("duplicate-sim-runtimes", "semi-safe", "simctl-runtime-delete"),
                           ("stale-build-output", "ask-first", "report"),
                           ("tool-versions", "safe", "delete"),
                           ("tmp-build-trees", "ask-first", "report"),
                           ("xcode-scratch", "safe", "delete"),
                           ("temp-staged", "semi-safe", "delete"),
                           ("botfleet-releases", "safe", "delete")):
        assert rules[name]["tier"] == tier, name
        assert rules[name]["op"] == op, name
        assert f'"{name}"' not in block, f"the regimen cannot run {name}, so it must not offer it"


def test_simulator_runtimes_keeps_the_newest_runtime_of_each_platform(hh):
    """The newest runtime of a platform (a fresh release or beta) is never
    offered; an older runtime of the same platform still is.  The iOS-27
    gate is disabled here so the keep guard, not that gate, is what protects
    the 27.2 bundle; the Xcode SDK read is pinned to 27."""
    with fake_home(hh) as home, gates_open(hh), mock.patch.object(hh, "open_handles", return_value=0), \
            mock.patch.object(hh, "_xcode_iphoneos_sdk_version", return_value=(27, 2), create=True):
        runtimes = home / "Library/Developer/CoreSimulator/Profiles/Runtimes"
        old_ios = old_tree(runtimes / "iOS_26_5.simruntime")
        new_ios = old_tree(runtimes / "iOS_27_2.simruntime")
        hh.CLEAN_IOS27 = True
        try:
            paths = rule_paths(hh.rule_simulator_runtimes())
        finally:
            hh.CLEAN_IOS27 = False
        assert str(old_ios) in paths, paths
        assert str(new_ios) not in paths, paths


def test_simulator_runtimes_offers_nothing_when_one_runtime_is_installed(hh):
    """A platform with exactly one runtime: with nothing newer beside it the
    rule must offer nothing, even with every process gate open and the bundle
    long idle."""
    with fake_home(hh) as home, gates_open(hh), mock.patch.object(hh, "open_handles", return_value=0), \
            mock.patch.object(hh, "_xcode_iphoneos_sdk_version", return_value=(26, 5), create=True):
        old_tree(home / "Library/Developer/CoreSimulator/Profiles/Runtimes/iOS_26_5.simruntime")
        assert hh.rule_simulator_runtimes() == []


def test_simulator_runtimes_keeps_unparseable_and_per_platform_newest(hh):
    """The guard is per platform: an old watchOS bundle is still offered next
    to a newer one, and a bundle whose name does not parse is kept rather
    than risk deleting a runtime Xcode needs."""
    with fake_home(hh) as home, gates_open(hh), mock.patch.object(hh, "open_handles", return_value=0), \
            mock.patch.object(hh, "_xcode_iphoneos_sdk_version", return_value=(27, 2), create=True):
        rt = home / "Library/Developer/CoreSimulator/Profiles/Runtimes"
        old_watch = old_tree(rt / "watchOS_11_0.simruntime")
        new_watch = old_tree(rt / "watchOS_11_4.simruntime")
        odd = old_tree(rt / "OddBundle.simruntime")
        paths = rule_paths(hh.rule_simulator_runtimes())
        assert str(old_watch) in paths, paths
        assert str(new_watch) not in paths, paths
        assert str(odd) not in paths, paths


def test_simulator_runtimes_keeps_the_sdk_runtime_beside_a_newer_beta(hh):
    """A newer beta makes the release runtime not-the-newest, and the release
    is still the one the selected Xcode is built to use: the iOS runtime
    matching the Xcode SDK's major version is never offered."""
    with fake_home(hh) as home, gates_open(hh), mock.patch.object(hh, "open_handles", return_value=0), \
            mock.patch.object(hh, "_xcode_iphoneos_sdk_version", return_value=(27, 2), create=True):
        rt = home / "Library/Developer/CoreSimulator/Profiles/Runtimes"
        release = old_tree(rt / "iOS_27_2.simruntime")
        beta = old_tree(rt / "iOS_28_0.simruntime")
        hh.CLEAN_IOS27 = True
        try:
            assert hh.rule_simulator_runtimes() == []
        finally:
            hh.CLEAN_IOS27 = False
        assert release.is_dir() and beta.is_dir()


def test_simulator_runtimes_fail_closed_when_the_sdk_version_is_unreadable(hh):
    """When the selected Xcode's SDK version cannot be read, the identity of
    the runtime Xcode needs is unknown: no iOS runtime is offered at all.
    Other platforms still follow the keep-newest rule."""
    with fake_home(hh) as home, gates_open(hh), mock.patch.object(hh, "open_handles", return_value=0), \
            mock.patch.object(hh, "_xcode_iphoneos_sdk_version", return_value=None, create=True):
        rt = home / "Library/Developer/CoreSimulator/Profiles/Runtimes"
        old_ios = old_tree(rt / "iOS_26_5.simruntime")
        old_watch = old_tree(rt / "watchOS_11_0.simruntime")
        old_tree(rt / "watchOS_11_4.simruntime")
        paths = rule_paths(hh.rule_simulator_runtimes())
        assert str(old_ios) not in paths, paths
        assert str(old_watch) in paths, paths


def test_xcode_sdk_version_parsing(hh):
    """The SDK reader takes the leading version tuple and nothing else."""
    import subprocess as sp
    reader = hh._xcode_iphoneos_sdk_version
    for result, want in (
        (sp.CompletedProcess([], 0, "27.2\n", ""), (27, 2)),
        (sp.CompletedProcess([], 1, "", "err"), None),
    ):
        reader.cache_clear()
        with mock.patch.object(hh.subprocess, "run", return_value=result):
            assert reader() == want
    reader.cache_clear()
    with mock.patch.object(hh.subprocess, "run", side_effect=OSError("no xcrun")):
        assert reader() is None
    reader.cache_clear()


def test_xcode_sdk_version_probe_runs_once_per_process(hh):
    """xcrun can take seconds on a cold start and the selected Xcode does not
    change during a run: repeat readers share the first probe's answer."""
    import subprocess as sp
    reader = hh._xcode_iphoneos_sdk_version
    reader.cache_clear()
    try:
        with mock.patch.object(hh.subprocess, "run",
                               return_value=sp.CompletedProcess([], 0, "27.2\n", "")) as run:
            assert reader() == (27, 2)
            assert reader() == (27, 2)
        assert run.call_count == 1
    finally:
        reader.cache_clear()


def test_runtime_name_parser_is_anchored(hh):
    """Only a name that STARTS with the platform parses.  A directory that
    merely contains a platform word is not read as a runtime, and whatever
    does not parse is kept, never offered."""
    parse = hh._runtime_platform_version
    assert parse("iOS 27.2.simruntime") == ("ios", (27, 2))
    assert parse("iOS_27_2.simruntime") == ("ios", (27, 2))
    assert parse("watchOS 11.4.simruntime") == ("watchos", (11, 4))
    assert parse("tvOS-26-2.simruntime") == ("tvos", (26, 2))
    assert parse("com.apple.CoreSimulator.SimRuntime.iOS-27-2") is None
    assert parse("Old iOS_26_5 backup.simruntime") is None
    assert parse("iOS27.simruntime") is None


def test_the_policy_states_the_tier_the_simulator_rule_really_runs_at(hh):
    """The code files whole runtimes under `expensive`, opened only at real space
    pressure, and the policy said semi-safe.  Nothing reads the JSON's tier, so
    the code was right and the words were wrong."""
    policy = json.loads(hh.POLICY_PATH.read_text())
    rule = next(r for r in policy["rules"] if r["name"] == "simulator-runtimes")
    assert rule["tier"] == "expensive"
    assert "expensive" in policy["tiers"]
    src = ENGINE.read_text()
    body = src.split("def rule_simulator_runtimes", 1)[1].split("def split_find_output", 1)[0]
    assert 'tier="expensive"' in body


# --------------------------------------------------------------------------
# HH-213 review of 5cab1de: one regression per confirmed finding, each built
# from the reviewer's scenario in a fake home.  F<n> is the finding's number.
# --------------------------------------------------------------------------

def upstream_clone(home, clone):
    """A real clone of a real upstream, the way SwiftPM's checkouts are."""
    up = home / "upstream" / clone.name
    if not up.exists():
        git_repo(up, ignore="")
    clone.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["/usr/bin/git", "clone", "-q", str(up), str(clone)], check=True, capture_output=True)
    return clone


def seed_open_snapshot(hh, paths=("/unrelated/path",), cwds=()):
    """A trustworthy lsof listing, without running lsof."""
    hh._OPEN_SNAPSHOT = set(paths)
    hh._OPEN_INDEX = hh._build_open_index(hh._OPEN_SNAPSHOT)
    hh._OPEN_CWDS = set(cwds)
    hh._OPEN_SNAPSHOT_AT = time.monotonic()


def test_f1_a_tracked_folder_differing_only_in_case_is_not_build_output(hh):
    with fake_home(hh) as home, gates_open(hh):
        for on_disk, rel, ignore in (("Build", "build", "build/\n"), ("Target", "target", "/target\n")):
            repo = git_repo(home / "Code" / f"App{on_disk}", ignore=ignore)
            blob(repo / on_disk / "big.bin", 30)
            (repo / on_disk / "deploy.sh").write_text("v1\n", encoding="utf-8")
            run_git(repo, "add", "-f", f"{on_disk}/deploy.sh")
            run_git(repo, "commit", "-q", "-m", "tracked")
            (repo / on_disk / "deploy.sh").write_text("uncommitted edit\n", encoding="utf-8")
            age_all(repo / on_disk, 30)
            refusal = hh.stale_build_refusal(repo, rel)
            assert refusal is not None, f"tracked {on_disk}/ passed as {rel}"
            hh._STALE_BUILD_MEMO.clear()
            assert str(repo / rel) not in rule_paths(hh.rule_stale_build_output()), on_disk
            assert (repo / on_disk / "deploy.sh").read_text(encoding="utf-8") == "uncommitted edit\n"


def test_f2_a_process_running_from_the_repo_keeps_its_build_output(hh):
    """`next start` reads .next and closes it, and `python3 build/server.py`
    has only a relative path in argv.  Neither holds anything open under the
    tree, so only the process's working directory shows it."""
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        old_tree(repo / ".next")
        with mock.patch.object(hh, "repo_has_process_cwd", side_effect=None, return_value=True, create=True):
            assert "working directory" in str(hh.stale_build_refusal(repo, ".next"))
    with fake_home(hh) as home:
        repo = git_repo(home / "Code" / "App")
        old_tree(repo / ".next")
        seed_open_snapshot(hh, cwds=[str(repo)])
        with mock.patch.object(hh, "process_names_path", return_value=False), \
                mock.patch.object(hh, "changed_age_min", return_value=10.0 ** 9):
            assert "working directory" in str(hh.stale_build_refusal(repo, ".next"))
            seed_open_snapshot(hh, cwds=[str(repo / "src" / "deep")])
            assert "working directory" in str(hh.stale_build_refusal(repo, ".next")), "a subfolder counts"
            seed_open_snapshot(hh, cwds=[str(repo) + "-other"])
            assert hh.stale_build_refusal(repo, ".next") is None, "a sibling's name is not inside"


def test_f2_the_listing_records_working_directories_and_fails_closed(hh):
    listing = "p41\nfcwd\nn/some/repo\nf3\nn/some/file\nfrtd\nn/\n"
    with mock.patch.object(hh.subprocess, "run",
                           return_value=subprocess.CompletedProcess([], 0, listing, "")):
        assert hh.repo_has_process_cwd("/some/repo")
        assert not hh.repo_has_process_cwd("/some/file"), "an open file is not a working directory"
        assert not hh.repo_has_process_cwd("/other"), "the root directory line is not a cwd"
    hh._OPEN_SNAPSHOT = None
    with mock.patch.object(hh, "_load_open_snapshot", return_value=None):
        assert hh.repo_has_process_cwd("/other"), "no listing means nobody can tell"


def test_f3_f4_a_clone_keeps_the_tree_whatever_git_would_say_about_it(hh):
    """F3 and F4 found stashes, local branches and tags, config that hides
    files and skip-worktree flags slipping past the clone proof.  HH-261
    retired the proof: any clone keeps the tree, the clean one included, and
    no git command is run on it to decide that."""
    def scene(name, act):
        with fake_home(hh) as home, gates_open(hh):
            repo = git_repo(home / "Code" / "App")
            target = old_tree(repo / ".build")
            clone = upstream_clone(home, target / "checkouts" / "dep")
            act(clone)
            age_all(target, 30)
            real_git = hh._git

            def no_git_on_the_clone(cwd, *args):
                assert not str(cwd).startswith(str(target)), f"{name}: git ran on the clone"
                return real_git(cwd, *args)

            with mock.patch.object(hh, "_git", side_effect=no_git_on_the_clone):
                assert hh.stale_build_refusal(repo, ".build") == \
                    "holds a git repository at checkouts/dep/.git", name

    def clean(_c):
        pass

    def stash(c):
        (c / "main.swift").write_text("edit\n", encoding="utf-8")
        run_git(c, "stash")

    def local_branch(c):
        run_git(c, "checkout", "-q", "-b", "wip")
        (c / "wip.swift").write_text("x\n", encoding="utf-8")
        run_git(c, "add", ".")
        run_git(c, "commit", "-q", "-m", "wip")
        run_git(c, "checkout", "-q", "-")

    def local_tag(c):
        (c / "wip.swift").write_text("x\n", encoding="utf-8")
        run_git(c, "add", ".")
        run_git(c, "commit", "-q", "-m", "wip")
        run_git(c, "tag", "wip")
        run_git(c, "reset", "-q", "--hard", "HEAD~1")

    def hidden_untracked(c):
        run_git(c, "config", "status.showUntrackedFiles", "no")
        (c / "handwritten.swift").write_text("x\n", encoding="utf-8")

    def flagged(flag):
        def act(c):
            run_git(c, "update-index", flag, "main.swift")
            (c / "main.swift").write_text("hidden edit\n", encoding="utf-8")
        return act

    scene("clean", clean)
    scene("stash", stash)
    scene("local branch", local_branch)
    scene("local tag", local_tag)
    scene("untracked file hidden by config", hidden_untracked)
    scene("skip-worktree", flagged("--skip-worktree"))
    scene("assume-unchanged", flagged("--assume-unchanged"))


def test_f5_ignored_build_output_with_precious_contents_stays(hh):
    secret_name = "." + "env.local"
    cases = ("release-key.p12", "signing.pem", "App.xcarchive/Info.plist", "notes.md", "sub/dir/notes.md",
             "backup.git/config", "foo/.hg/store", "foo/.jj/repo", "foo/.svn/entries",
             "plain-bare/HEAD", "data.sqlite", secret_name, "sub/App.xcodeproj/project.pbxproj",
             "sub/Package.swift", "main.swift")
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        target = old_tree(repo / "build")
        assert hh.stale_build_refusal(repo, "build") is None, "the control is plain build output"
        for rel in cases:
            path = target / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x", encoding="utf-8")
            if rel == "plain-bare/HEAD":
                (path.parent / "objects").mkdir()
                (path.parent / "refs").mkdir()
            age_all(target, 30)
            assert hh.stale_build_refusal(repo, "build") is not None, rel
            shutil.rmtree(target / Path(rel).parts[0]) if len(Path(rel).parts) > 1 else path.unlink()
        assert hh.stale_build_refusal(repo, "build") is None, "and it passes again once they are gone"


def test_f5_generated_files_a_build_really_makes_do_not_refuse(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        target = old_tree(repo / ".next")
        for rel in ("package.json", "server/chunks/a.js", "types/routes.d.ts", "trace"):
            path = target / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x", encoding="utf-8")
        target2 = old_tree(repo / ".build")
        for rel in ("build.db", "debug.yaml", "arm64-apple-macosx/debug/App.derived/resource.swift",
                    "artifacts/dep/Headers/a.h"):
            path = target2 / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x", encoding="utf-8")
        age_all(repo / ".next", 30)
        age_all(repo / ".build", 30)
        assert hh.stale_build_refusal(repo, ".next") is None, hh.stale_build_refusal(repo, ".next")
        assert hh.stale_build_refusal(repo, ".build") is None, hh.stale_build_refusal(repo, ".build")


def test_f5_a_folder_in_a_swiftpm_store_that_is_not_a_clone_keeps_the_tree(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        target = old_tree(repo / ".build")
        (target / "checkouts" / "mine").mkdir(parents=True)
        (target / "checkouts" / "mine" / "secrets.p12").write_text("x", encoding="utf-8")
        age_all(target, 30)
        assert hh.stale_build_refusal(repo, ".build") is not None


def test_f6_xcode_scratch_identifies_the_structure_xcode_writes(hh):
    """Since Nov 5 (HH-219) the rule identifies a DerivedData root by what Xcode
    writes, not by hunting for what it should not hold.  Build and
    SourcePackages hold only Xcode's and SwiftPM's own folders; deeper down
    the tree is Xcode's output and is not judged file by file."""
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        (tree / "SourcePackages").mkdir()
        settle(tree)
        assert hh._xcode_scratch_refusal(tree) is None, "the control"
        for rel in ("Build/Package.swift", "Build/main.swift", "Build/Sources/x.swift",
                    "SourcePackages/mine/App.xcodeproj/project.pbxproj", "SourcePackages/notes.md"):
            path = tree / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x", encoding="utf-8")
            settle(tree)
            assert hh._xcode_scratch_refusal(tree) is not None, rel
            top = tree / Path(rel).parts[0] / Path(rel).parts[1]
            shutil.rmtree(top) if top.is_dir() else top.unlink()
        settle(tree)
        assert hh._xcode_scratch_refusal(tree) is None, "and the clean tree still passes"
        for missing in ("Logs", "info.plist"):
            moved = tree.parent / f"aside-{missing}"
            (tree / missing).rename(moved)
            settle(tree)
            assert hh._xcode_scratch_refusal(tree) is not None, f"no {missing}"
            moved.rename(tree / missing)
        for body in ("<plist/>\n", "not a plist", INFO_PLIST.replace("WorkspacePath", "Other")):
            (tree / "info.plist").write_text(body, encoding="utf-8")
            settle(tree)
            assert "info.plist" in str(hh._xcode_scratch_refusal(tree)), body


def test_f6_xcode_scratch_allows_what_xcode_generates(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        for rel in ("Build/Intermediates.noindex/App.build/gen.swift",
                    "Build/Intermediates.noindex/App.build/gen.h",
                    "Build/Intermediates.noindex/XCBuildData/manifest.txt",
                    "Build/Products/Debug/Dep.framework/Headers/Dep.h",
                    "SourcePackages/artifacts/dep/Headers/a.h",
                    "SourcePackages/workspace-state.json"):
            path = tree / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x", encoding="utf-8")
        settle(tree)
        assert hh._xcode_scratch_refusal(tree) is None, hh._xcode_scratch_refusal(tree)


def test_f6_a_walk_that_cannot_finish_fails_closed(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        with mock.patch.object(hh, "probe_timeout", return_value=-1.0):
            assert hh._xcode_scratch_refusal(tree) is not None, "out of time"
        assert tree.is_dir()


def test_f7_a_wrapper_or_outside_symlink_keeps_an_old_version(hh):
    with fake_home(hh) as home, gates_open(hh):
        store = version_store(home)
        wrapper = home / ".local/bin/claude-pinned"
        wrapper.write_text(f'#!/bin/sh\nexec "{store}/2.1.301" "$@"\n', encoding="utf-8")
        assert hh.rule_tool_versions() == [], "a wrapper names it"
        wrapper.unlink()
        (home / "bin").mkdir()
        (home / "bin" / "claude-lts").symlink_to(store / "2.1.301")
        assert hh.rule_tool_versions() == [], "a symlink in ~/bin resolves to it"
        (home / "bin" / "claude-lts").unlink()
        agents = home / "Library/LaunchAgents"
        agents.mkdir(parents=True)
        (agents / "com.x.plist").write_text(f"<string>{store}/2.1.301</string>", encoding="utf-8")
        assert hh.rule_tool_versions() == [], "a LaunchAgent runs it"
        (agents / "com.x.plist").unlink()
        assert len(hh.rule_tool_versions()) == 1, "the control"


def test_f7_a_version_run_recently_stays_by_access_time(hh):
    with fake_home(hh) as home, gates_open(hh):
        store = version_store(home)
        old = time.time() - 30 * 24 * 3600
        os.utime(store / "2.1.301", (time.time(), old))
        assert hh.rule_tool_versions() == [], "mtime says old and atime says it ran today"
        os.utime(store / "2.1.301", (old, old))
        cursor = cursor_store(home)
        victim = cursor / "2026.08.01-aaaaaaa"
        assert str(victim) in rule_paths(hh.rule_tool_versions())
        os.utime(victim / "out.o", (time.time(), old))
        assert str(victim) not in rule_paths(hh.rule_tool_versions()), "a file at the top of the version"


def test_f7_the_default_launcher_must_resolve_or_the_tool_is_left_out(hh):
    with fake_home(hh) as home, gates_open(hh):
        store = version_store(home)
        launcher = home / ".local/bin/claude"
        launcher.unlink()
        (home / ".local/bin/claude-other").symlink_to(store / "2.1.303")
        assert hh.rule_tool_versions() == [], "another link does not say what `claude` runs"
        launcher.write_text("#!/bin/sh\nexec something\n", encoding="utf-8")
        assert hh.rule_tool_versions() == [], "a launcher that is not a link cannot be proved"
        launcher.unlink()
        launcher.symlink_to(home / "elsewhere" / "claude")
        assert hh.rule_tool_versions() == [], "a launcher that resolves outside the store"
        launcher.unlink()
        launcher.symlink_to(store / "2.1.301")
        assert hh.rule_tool_versions() == [], "the launcher's own version is the oldest, and stays"


def test_f7_a_running_version_stays(hh):
    with fake_home(hh) as home, gates_open(hh):
        store = version_store(home)
        running = str(store / "2.1.301")
        with mock.patch.object(hh, "tree_in_use", side_effect=lambda p: p == running):
            assert hh.rule_tool_versions() == []
    with fake_home(hh) as home, gates_open(hh):
        version_store(home)
        with mock.patch.object(hh, "tree_in_use", wraps=None, return_value=True):
            assert hh.rule_tool_versions() == [], "no trustworthy listing means no pick"


def test_f8_f12_the_recheck_takes_a_fresh_lsof_listing(hh):
    with fake_home(hh) as home:
        tree = old_tree(home / "tree")
        seed_open_snapshot(hh)
        assert not hh.tree_in_use(str(tree)), "the cached listing says closed"
        fresh = f"p7\nf3\nn{tree}/out.o\n"
        runs = []

        def lsof(argv, **kw):
            runs.append(argv)
            return subprocess.CompletedProcess(argv, 0, fresh, "")

        c = hh.Candidate("x", str(tree), 1, "x",
                         recheck=lambda: "held open" if hh.tree_in_use(str(tree)) else None)
        with mock.patch.object(hh.subprocess, "run", side_effect=lsof), \
                mock.patch.object(hh, "apply_delete", side_effect=AssertionError("deleted")):
            hh.apply_candidate(c)
        assert runs and runs[0][0].endswith("lsof"), runs
        assert not c.applied and c.refused == "held open", (c.applied, c.refused)
        assert tree.is_dir()


def test_f11_the_recheck_cannot_spend_the_deletes_reserve(hh):
    clock = FakeClock()
    with fake_time(hh, clock):
        hh.set_budget(100)
        seen = []

        def recheck():
            seen.append(hh.probe_timeout(600.0))
            clock.now += 50
            return None

        c = hh.Candidate("x", "/fake/tree", 64 * 1024 * 1024, "x", recheck=recheck)
        clock.now += 60  # 40 s left
        with mock.patch.object(hh, "apply_delete", side_effect=AssertionError("started a delete it cannot finish")):
            hh.apply_candidate(c)
        assert seen[0] <= 10.0, f"a recheck gets a slice, not all of what is left: {seen[0]}"
        assert not c.applied and c.deferred, (c.applied, c.deferred, c.refused)
        assert not c.error, "out of time is not a failure"
        hh.set_budget(0)


def test_f11_a_repository_walk_that_runs_out_of_time_keeps_the_tree(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        target = old_tree(repo / ".build")
        assert hh.stale_build_refusal(repo, ".build") is None, "the control"
        real_find = hh.find_paths

        def slow_walk(args, *rest, **kwargs):
            if "repositories" in args:
                raise subprocess.TimeoutExpired("find", 1)
            return real_find(args, *rest, **kwargs)

        with mock.patch.object(hh, "find_paths", side_effect=slow_walk):
            assert hh.repository_refusal(target) == "could not walk it for repositories (TimeoutExpired)"
            assert hh.stale_build_refusal(repo, ".build") == \
                "could not walk it for repositories (TimeoutExpired)"


def test_f11_the_intermediates_clone_check_stops_when_the_clock_runs_out(hh):
    with fake_home(hh) as home, gates_open(hh):
        _, _, tree = _test_cache_fixture(home)
        upstream_clone(home, tree / "SourcePackages" / "checkouts" / "dep")
        assert hh._clones_allow_intermediates(tree), "the control: a clean clone a remote holds"
        clock = FakeClock()
        with fake_time(hh, clock):
            hh.set_budget(100)
            clock.now += 200
            with mock.patch.object(hh, "_git", side_effect=AssertionError("kept going")):
                assert not hh._clones_allow_intermediates(tree)
            hh.set_budget(0)


def test_f9_more_than_one_xcode_gives_no_candidate(hh):
    fake = FakeSimctl()
    with simctl_env(hh, fake), \
            mock.patch.object(hh, "_installed_xcodes", return_value=["/Applications/Xcode.app", "/Applications/Xcode-beta.app"], create=True):
        assert hh.rule_duplicate_sim_runtimes() == []
    with simctl_env(hh, FakeSimctl()), \
            mock.patch.object(hh, "_installed_xcodes", return_value=None, create=True):
        assert hh.rule_duplicate_sim_runtimes() == [], "the list of Xcodes could not be read"
    with simctl_env(hh, FakeSimctl()), \
            mock.patch.object(hh, "_installed_xcodes", return_value=[], create=True):
        assert hh.rule_duplicate_sim_runtimes() == [], "no Xcode found means nothing is proved"


def test_f9_the_installed_xcodes_are_read_from_every_source(hh):
    with fake_home(hh) as home:
        apps = home / "Applications"
        (apps / "Xcode.app").mkdir(parents=True)

        def run(argv, **kw):
            if argv[0].endswith("mdfind"):
                return subprocess.CompletedProcess(argv, 0, "/Volumes/X/Xcode-beta.app\n", "")
            return subprocess.CompletedProcess(argv, 0, "/Applications/Xcode.app/Contents/Developer\n", "")

        with mock.patch.object(hh.subprocess, "run", side_effect=run):
            found = hh._installed_xcodes()
        assert set(found) == {str(apps / "Xcode.app"), "/Volumes/X/Xcode-beta.app", "/Applications/Xcode.app"}, found
        failed = subprocess.CompletedProcess([], 1, "", "")
        with mock.patch.object(hh.subprocess, "run", return_value=failed):
            assert hh._installed_xcodes() is None, "a look that failed does not say one"


def test_f10_an_absent_or_renamed_last_used_gives_no_candidate(hh):
    a = runtime_image(RUNTIME_A, "24B8117", last_used="2026-01-01T00:00:00Z")
    b = runtime_image(RUNTIME_B, "24B91016s", last_used=None)
    del b["lastUsedAt"]
    renamed = dict(b, lastMountedAt="2026-11-04T00:00:00Z")
    for image in (b, renamed):
        with simctl_env(hh, FakeSimctl(images={RUNTIME_A: a, RUNTIME_B: image})):
            assert hh.rule_duplicate_sim_runtimes() == [], image


def test_f10_only_a_disk_image_is_a_victim(hh):
    a = runtime_image(RUNTIME_A, "24B8117")
    for kind in ("Legacy Download", "Bundled with Xcode", None):
        b = runtime_image(RUNTIME_B, "24B91016s", last_used=None, kind=kind)
        with simctl_env(hh, FakeSimctl(images={RUNTIME_A: a, RUNTIME_B: b})):
            assert hh.rule_duplicate_sim_runtimes() == [], kind


def test_f13_any_device_not_shut_down_counts_as_active(hh):
    for state in ("Booting", "Shutting Down", "Creating", "Booted", None):
        fake = FakeSimctl(devices={"devices": {IOS_RUNTIME: [{"state": state, "udid": "x"}]}})
        with simctl_env(hh, fake):
            assert hh.rule_duplicate_sim_runtimes() == [], state
    fake = FakeSimctl(devices={"devices": {IOS_RUNTIME: [{"state": "Shutdown", "udid": "x"}]}})
    with simctl_env(hh, fake):
        assert len(hh.rule_duplicate_sim_runtimes()) == 1, "a shut down device is not in use"


def test_f14_a_rules_own_deadline_is_reported_as_truncation(hh):
    for rule, build in ((hh.rule_stale_build_output, lambda home: old_tree(git_repo(home / "Code" / "App") / ".build")),
                        (hh.rule_xcode_scratch, xcode_tree),
                        (hh.rule_tool_versions, version_store)):
        with fake_home(hh) as home, gates_open(hh):
            build(home)
            hh._SCAN_BUDGET_EXHAUSTED = False
            with mock.patch.object(hh, "rule_deadline", return_value=0.0):
                assert rule() == [], rule.__name__
            assert hh._SCAN_BUDGET_EXHAUSTED, f"{rule.__name__} stopped early without saying so"
            hh._SCAN_BUDGET_EXHAUSTED = False


def test_f14_a_tree_no_rule_listed_stays_on_the_report(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        eligible = old_tree(repo / ".next")
        with mock.patch.object(hh, "rule_deadline", return_value=0.0):
            hh.rule_stale_build_output()
        hh._SCAN_BUDGET_EXHAUSTED = False
        with mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            report = {c.path: c for c in hh.rule_ask_first_inventory()}
        assert str(eligible) in report, "neither a candidate nor a report row"
        assert "not checked" in report[str(eligible)].reason


def test_f14_the_report_row_walks_nothing_of_its_own(hh):
    """The expensive answer belongs to the rule.  A cheap-band run that skipped
    the rule must not pay for it on the report."""
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        old_tree(repo / ".next")
        with mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "stale_build_refusal", side_effect=AssertionError("walked")):
            assert any(".next" in c.path for c in hh.rule_ask_first_inventory())


def test_f16_a_recheck_refusal_is_not_a_failure_in_the_report(hh):
    clock = FakeClock()
    band = hh.Band(20.0, 95.0, 0.0, 1.0, False, cpu_idle_pct=50.0)

    def refuses():
        return "a build is running"

    c = hh.Candidate("xcode-scratch", "/fake/tree", 64 * 1024 * 1024, "x", recheck=refuses)
    out, err = io.StringIO(), io.StringIO()
    with fake_time(hh, clock), \
            mock.patch.object(hh, "scan", return_value=[c]), \
            mock.patch.object(hh, "read_band", return_value=band), \
            mock.patch.object(hh, "read_disk_free", return_value=20.0), \
            contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        assert hh.main(["--clean", "--json"]) == 0
    report = json.loads(out.getvalue())
    assert report["failed_count"] == 0, report
    assert report["refused_count"] == 1, report
    assert report["applied_count"] == 0
    assert report["candidates"][0]["refused"] == "a build is running"
    assert report["candidates"][0]["error"] == ""
    assert "applied 0" in err.getvalue(), err.getvalue()
    assert report["remaining_count"] == 0, "a refusal was handled, not left over"


def test_f17_a_killed_runtime_delete_asks_simctl_before_calling_it_failed(hh):
    fake = FakeSimctl()
    real = fake.__call__

    def killed_but_gone(args, timeout):
        if list(args)[:2] == ["runtime", "delete"]:
            fake.images.pop(args[2], None)
            return None
        return real(args, timeout)

    with simctl_env(hh, killed_but_gone):
        c = hh.rule_duplicate_sim_runtimes()[0]
        hh.apply_candidate(c)
    assert c.applied and not c.error, c.error

    fake = FakeSimctl()
    real = fake.__call__

    def killed_and_still_there(args, timeout):
        return None if list(args)[:2] == ["runtime", "delete"] else real(args, timeout)

    with simctl_env(hh, killed_and_still_there):
        c = hh.rule_duplicate_sim_runtimes()[0]
        hh.apply_candidate(c)
    assert not c.applied and "failed" in c.error, c.error


def test_f18_read_band_says_when_it_could_not_read_the_disk(hh):
    with mock.patch.object(hh, "_run", return_value=""), \
            mock.patch.object(hh, "_read_cpu_pressures", return_value=(50.0, 0.0)):
        assert hh.read_band().disk_free_known is False
        assert hh.read_disk_free() is None


def test_f19_the_new_rule_never_starts_the_simulator_service(hh):
    """simulator-runtimes stays shut while CoreSimulatorService is alive, and
    asking simctl anything starts it.  So this rule only asks when it is
    already alive, and the older reclaim path is exactly as it was."""
    fake = FakeSimctl()
    with simctl_env(hh, fake), mock.patch.object(hh, "_simulator_service_alive", return_value=False, create=True):
        assert hh.rule_duplicate_sim_runtimes() == []
        assert hh.duplicate_runtime_victims() == []
    assert fake.calls == [], fake.calls
    with mock.patch.object(hh, "proc_count", return_value=0) as count:
        assert hh._simulator_service_alive() is False
    assert count.call_args.args[0] == "CoreSimulatorService"
    with mock.patch.object(hh, "proc_count", return_value=1):
        assert hh._simulator_service_alive() is True
    with mock.patch.object(hh, "proc_count", return_value=hh.PROBE_FAILED):
        assert hh._simulator_service_alive() is False, "a failed look must not start it"


def test_f22_the_policy_tier_is_a_tier_the_rule_really_gives_its_candidates(hh):
    """Read from each rule's own source, for every rule, so a tier that drifts
    between the words and the code fails here."""
    policy = {r["name"]: r for r in json.loads(hh.POLICY_PATH.read_text())["rules"]}
    tree = ast.parse(ENGINE.read_text())
    funcs = {n.name: n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)}

    def tiers_in(fn):
        out = set()
        for node in ast.walk(fn):
            if isinstance(node, ast.Call) and getattr(node.func, "id", "") == "Candidate":
                kw = {k.arg: k.value for k in node.keywords}
                t = kw.get("tier")
                out.add(t.value if isinstance(t, ast.Constant) else "safe" if t is None else "?")
        return out

    for name, (fn, _desc) in hh.RULES.items():
        got = tiers_in(funcs[fn.__name__])
        assert policy[name]["tier"] in got, f"{name}: policy says {policy[name]['tier']}, code gives {got}"
    assert hh.Candidate("x", "/x", 1, "x").tier == "safe", "the default this test assumes"


def test_f23_peer_work_is_surfaced_and_a_rule_naming_it_deletes_nothing(hh):
    """A rule that did name a peer tree is what the guard is for, so that is what
    this feeds it.  With is_peer_work out of is_forbidden, this fails."""
    with fake_home(hh) as home, gates_open(hh):
        peer_work_home(home)
        worktree = home / "Code" / "BotFleet" / ".muse" / "worktrees" / "one"
        lane_build = old_tree(worktree / ".build")
        tree_build = old_tree(home / "apps" / "botfleet-mm-mcode" / ".build")
        with mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            report = {c.path: c for c in hh.rule_ask_first_inventory()}
        for path in (worktree.parent, home / "apps" / "botfleet-mm-mcode"):
            assert report[str(path)].op == "report", path

        def rogue_rule():
            return [hh.Candidate("rogue", str(lane_build), GIB, "x"),
                    hh.Candidate("rogue", str(tree_build), GIB, "x")]

        with mock.patch.dict(hh.RULES, {"rogue": (rogue_rule, "")}, clear=True):
            found = hh.scan(None)
        assert len(found) == 2
        for c in found:
            hh.apply_candidate(c)
            assert not c.applied and c.error == "forbidden path", (c.path, c.error)
        assert lane_build.is_dir() and tree_build.is_dir()


# --------------------------------------------------------------------------
# Second review: stale-build-output and xcode-scratch became report-only, and
# `.tmp` left the delete targets.  A refuse-list kept leaking.
# --------------------------------------------------------------------------

def test_report_rules_can_never_produce_a_deletable_candidate(hh):
    """With every gate open and the disk at the line, at the rule, the run and
    the delete itself."""
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        targets = [old_tree(repo / n) for n in (".build", ".next", "build", "target")]

        rows = hh.rule_stale_build_output()
        assert rule_paths(rows) == {str(t) for t in targets}, rows
        for c in rows:
            assert (c.tier, c.op) == ("ask-first", "report"), c
            assert c.recheck is None, c
            assert "report only" in c.reason, c.reason
            hh.apply_candidate(c)
            assert not c.applied, c.path
        assert all(t.is_dir() for t in targets)

        band = hh.Band(1.0, 99.0, 0.0, 1.0, False, cpu_idle_pct=50.0)
        for argv in (["--clean", "--json", "--band=full"], ["--scan", "--json", "--band=full"]):
            out, err = io.StringIO(), io.StringIO()
            with mock.patch.object(hh, "read_band", return_value=band), \
                    mock.patch.object(hh, "apply_delete", side_effect=AssertionError("deleted")), \
                    contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                assert hh.main(argv + ["--categories=stale-build-output"]) == 0
            report = json.loads(out.getvalue())
            assert report["actionable_count"] == 0 and report["applied_count"] == 0, report
        assert all(t.is_dir() for t in targets)


def test_report_rules_have_no_way_to_build_a_deleting_candidate(hh):
    tree = ast.parse(ENGINE.read_text())
    funcs = {n.name: n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)}
    calls = [n for n in ast.walk(funcs["rule_stale_build_output"])
             if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "Candidate"]
    assert calls
    for call in calls:
        kw = {k.arg: k.value for k in call.keywords}
        assert kw["tier"].value == "ask-first" and kw["op"].value == "report"
        assert "recheck" not in kw
    # xcode-scratch deletes since HH-219, and every delete it builds is asked
    # again right before it happens; every other row it builds is a report.
    for call in (n for n in ast.walk(funcs["rule_xcode_scratch"])
                 if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "Candidate"):
        kw = {k.arg: k.value for k in call.keywords}
        if kw["op"].value == "delete":
            assert kw["tier"].value == "safe" and "recheck" in kw
        else:
            assert (kw["tier"].value, kw["op"].value) == ("ask-first", "report")
    assert not hh.PRESSURE_ONLY_RULES & hh.REPORT_ONLY_WALK_RULES


def test_stale_build_lists_each_name_with_nothing_found_against_it(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        old_tree(repo / ".build")
        old_tree(repo / "dist")
        found = hh.rule_stale_build_output()
        assert rule_paths(found) == {str(repo / ".build")}, found


def test_partial_xcode_dependencies_are_report_only_even_in_clean_mode(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        shutil.rmtree(tree / "Build")
        blob(tree / "SourcePackages" / "artifacts" / "framework.bin", 3, 9 * 1024 * 1024)
        settle(tree)
        assert hh._xcode_scratch_refusal(tree) is not None
        [row] = hh.rule_xcode_scratch()
        assert (row.op, row.tier) == ("report", "ask-first")
        assert "Build is absent" in row.reason and row.recheck is None
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 10.0)
        assert report["applied_count"] == 0 and tree.is_dir()
        assert report["actionable_count"] == 0


def test_partial_xcode_reports_require_workspace_shape_and_preserve_protections(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        shutil.rmtree(tree / "Build")
        blob(tree / "SourcePackages" / "artifacts" / "framework.bin", 3, 9 * 1024 * 1024)
        assert hh._partial_xcode_scratch_reportable(tree)
        for name in (".janitor-keep", ".git", "note.md", "Package.swift"):
            (tree / name).write_text("keep")
            assert not hh._partial_xcode_scratch_reportable(tree), name
            (tree / name).unlink()
        (tree / "info.plist").write_text("not a plist")
        assert not hh._partial_xcode_scratch_reportable(tree)
        (tree / "info.plist").write_text(INFO_PLIST)
        link = tree.parent / "linked-partial"
        link.symlink_to(tree, target_is_directory=True)
        assert not hh._partial_xcode_scratch_reportable(link)
        (tree / "SourcePackages" / "unique-work").mkdir()
        assert not hh._partial_xcode_scratch_reportable(tree)


def test_xcode_scratch_lists_what_it_found_and_ignores_what_is_not_xcode(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        other = home / "private-tmp" / "not-xcode"
        old_tree(other, 30)
        found = {c.path: c for c in hh.rule_xcode_scratch()}
        assert list(found) == [str(tree)], found
        assert (found[str(tree)].tier, found[str(tree)].op) == ("safe", "delete")
        with mock.patch.object(hh, "tree_in_use", return_value=True):
            row = hh.rule_xcode_scratch()[0]
        assert (row.tier, row.op) == ("ask-first", "report") and "held open" in row.reason


def test_a_clean_run_does_not_walk_for_report_rows_or_a_closed_pressure_rule(hh):
    def rules_scanned(argv, free):
        ran = []
        fakes = {}
        for name in hh.RULES:
            def fn(name=name):
                ran.append(name)
                return []
            fakes[name] = (fn, "")
        band = hh.Band(free, 50.0, 0.0, 1.0, False, cpu_idle_pct=50.0)
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(hh, "RULES", fakes), mock.patch.object(hh, "read_band", return_value=band), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            assert hh.main(argv) == 0
        return set(ran)

    report = {"stale-build-output", "tmp-build-trees"}
    dup, scratch = "duplicate-sim-runtimes", "xcode-scratch"
    cheap = rules_scanned(["--clean", "--json"], 10.0)
    # Under the 40 GB early-warning line the report walk runs on a clean run
    # too, because top_report_only reads its rows (review of PR 274).
    assert dup not in cheap and scratch in cheap, "cheap band: the safe 60 GB rule runs"
    assert report <= cheap, "under 40 GB free the early warning needs the report rows"
    assert not (report | {dup, scratch}) & rules_scanned(["--clean", "--json", "--band=full"], 80.0), "above both lines"
    between = rules_scanned(["--clean", "--json", "--band=full"], 40.0)
    assert scratch in between and dup not in between, "under 60 GB, above 25 GB"
    assert not report & between, "at 40 GB the early warning is off, so the report walk is skipped"
    assert scratch not in rules_scanned(["--clean", "--json"], 60.01), "just above the 60 GB line"
    at_line = rules_scanned(["--clean", "--json", "--band=full"], 10.0)
    assert report | {dup, scratch} <= at_line, "at the line"
    for argv in (["--scan", "--json"], ["--scan", "--json", "--band=full"]):
        assert report | {dup, scratch} <= rules_scanned(argv, 80.0), "a read-only scan shows what they see"
    assert "snapshots" in rules_scanned(["--clean", "--json"], 80.0), "older rules are not skipped"
    order = list(hh.RULES)
    for name in report | {scratch}:
        assert order.index(name) > order.index("brew"), "report rows cost nothing the safe rules need"


def test_the_duplicate_rule_applies_only_at_25_gb_free_or_less(hh):
    def run(free, known=True, argv=("--clean", "--json", "--band=full")):
        clock = FakeClock()
        band = hh.Band(free, 50.0, 0.0, 1.0, False, cpu_idle_pct=50.0, disk_free_known=known)
        cands = [
            hh.Candidate("duplicate-sim-runtimes", f"sim-runtime:{RUNTIME_B}", GIB, "x",
                         tier="semi-safe", op="simctl-runtime-delete"),
            hh.Candidate("snapshots", "apfs-snapshot:x", 0, "x", tier="semi-safe", op="snapshot-delete"),
        ]
        _code, report, _err = run_main(hh, list(argv), cands, band, clock)
        return {c["category"] for c in report["candidates"] if c["applied"]}

    dup = "duplicate-sim-runtimes"
    assert dup in run(25.0), "25 GB is inside the line"
    assert dup in run(10.0)
    assert dup not in run(25.01), "just above the line"
    assert dup not in run(78.14), "the measured 15 GB drop at 78 GB free"
    assert dup not in run(0.0, known=False), "a df that failed reads as 0.0 and is not pressure"
    assert "snapshots" in run(200.0), "an existing semi-safe rule keeps its schedule"
    assert dup not in run(10.0, argv=("--clean", "--json")), "and the cheap band never reaches it"


def test_the_duplicate_rule_rereads_free_space_at_the_delete(hh):
    fake = FakeSimctl()
    for free, why in ((26.0, "the disk has recovered"), (None, "df could not answer")):
        with simctl_env(hh, fake), mock.patch.object(hh, "read_disk_free", return_value=free):
            c = hh.rule_duplicate_sim_runtimes()[0]
            hh.apply_candidate(c)
        assert not c.applied and c.refused and not c.error, why
        assert fake.deletes() == [], why
    with simctl_env(hh, fake), mock.patch.object(hh, "read_disk_free", return_value=24.0):
        c = hh.rule_duplicate_sim_runtimes()[0]
        hh.apply_candidate(c)
    assert c.applied and fake.deletes() == [["runtime", "delete", RUNTIME_B]], (c.error, c.refused)


def test_the_policy_and_docs_state_the_line_and_the_report_rules(hh):
    policy = json.loads(hh.POLICY_PATH.read_text())
    rules = {r["name"]: r for r in policy["rules"]}
    assert hh.PRESSURE_RULE_FREE_GB == 25.0
    assert hh.XCODE_SCRATCH_DELETE_FREE_GB == 60.0
    assert set(hh.PRESSURE_ONLY_RULES) == {"duplicate-sim-runtimes", "xcode-scratch", "temp-staged"}
    for name, (tier, line) in hh.PRESSURE_RULES.items():
        assert rules[name]["maxFreeGb"] == line, name
        assert rules[name]["tier"] == tier, name
    early = policy["earlyWarning"]
    assert (early["freeGbBelow"], early["reportOnlyGbAbove"], early["top"]) == (
        hh.EARLY_WARNING_FREE_GB, hh.EARLY_WARNING_REPORT_BYTES / 1024 ** 3, hh.TOP_REPORT_ONLY_COUNT)
    for name in hh.REPORT_ONLY_WALK_RULES:
        assert (rules[name]["tier"], rules[name]["op"]) == ("ask-first", "report"), name
        assert "maxFreeGb" not in rules[name], name
    root = ENGINE.parent.parent
    for doc in ("docs/DEV-CLEANUP-PLAYBOOK.md", "AGENTS.md", "docs/rollouts/2026-11-04-internal-disk-rules.md"):
        text = (root / doc).read_text(encoding="utf-8").replace("\u00a0", " ")
        assert "25 GB" in text and "duplicate-sim-runtimes" in text, doc
        assert "report only" in text.lower() or "report-only" in text.lower(), doc
        assert "not used" in text, f"{doc} must say the Nov 4 narrowing was not used"


def test_a_clean_run_does_not_walk_node_modules_for_the_report(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        modules = old_tree(repo / "node_modules")
        band = hh.Band(100.0, 50.0, 0.0, 1.0, False, cpu_idle_pct=50.0)

        def rows(argv):
            walked = []
            real = hh.touched_since

            def spy(path, days):
                walked.append(path)
                return real(path, days)

            out, err = io.StringIO(), io.StringIO()
            with mock.patch.object(hh, "read_band", return_value=band), \
                    mock.patch.object(hh, "open_handles", return_value=0), \
                    mock.patch.object(hh, "touched_since", side_effect=spy), \
                    contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                assert hh.main(argv) == 0
            return walked, {c["path"] for c in json.loads(out.getvalue())["candidates"]}

        walked, found = rows(["--clean", "--json", "--categories=ask-first"])
        assert str(modules) not in walked and str(modules) not in found
        walked, found = rows(["--scan", "--json", "--categories=ask-first"])
        assert str(modules) in walked and str(modules) in found, "a scan still shows it"


def test_agent_state_asks_about_a_checkout_only_after_the_cheap_gates(hh):
    with fake_home(hh) as home:
        tmp = home / ".claude" / "logs"
        tmp.mkdir(parents=True)
        (tmp / "a.log").write_text("x", encoding="utf-8")
        names = []
        real = hh.holds_keep_sentinel

        def spy(path, timeout, name=hh.KEEP_SENTINEL):
            names.append(name)
            return real(path, timeout, name=name)

        with agent_gates(hh), mock.patch.object(hh, "holds_keep_sentinel", side_effect=spy), \
                mock.patch.object(hh, "touched_since", return_value=True):
            assert hh.rule_agent_state() == []
        assert ".git" not in names, "an active tree is turned away without that walk"


def test_a_dot_tmp_is_never_a_delete_even_with_no_checkout_in_it(hh):
    """A live source with no `.git`: ~/.codex/config.toml names
    ~/.codex/.tmp/bundled-marketplaces/openai-bundled, and only a sibling clone
    was keeping the tree from being deleted."""
    with fake_home(hh) as home:
        tmp = home / ".codex" / ".tmp"
        bundled = tmp / "bundled-marketplaces" / "openai-bundled"
        blob(bundled / "plugins.bin", 30, 9 * 1024 * 1024)
        (home / ".codex" / "config.toml").write_text(f'source = "{bundled}"\n', encoding="utf-8")
        assert ".tmp" not in hh._AGENT_TRANSIENT
        with agent_gates(hh):
            found = hh.rule_agent_state()
        assert str(tmp) not in rule_paths(found), found
        report = {c.path: c for c in hh.rule_ask_first_inventory()}
        assert report[str(tmp)].op == "report", "and it stays visible"
        assert report[str(tmp)].tier == "ask-first"
        (home / ".grok" / "sub" / ".tmp").mkdir(parents=True)
        with agent_gates(hh):
            assert not any(c.path.endswith("/.tmp") for c in hh.rule_agent_state()), "a level down too"


def test_git_answers_for_the_repo_it_was_asked_about(hh):
    """GIT_DIR outranks -C, so a wrapper or hook that exported it had the tracked
    and ignored checks answer for another repository."""
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App", ignore="")
        blob(repo / "build" / "deploy.bin", 30)
        run_git(repo, "add", "build/deploy.bin")
        run_git(repo, "commit", "-q", "-m", "tracked")
        age_all(repo / "build", 30)
        assert "does not ignore" in str(hh.stale_build_refusal(repo, "build")), "the control"
        other = git_repo(home / "other", ignore="build/\n")
        for env in ({"GIT_DIR": str(other / ".git")},
                    {"GIT_DIR": str(other / ".git"), "GIT_WORK_TREE": str(other)},
                    {"GIT_INDEX_FILE": str(other / ".git" / "index")}):
            with mock.patch.dict(os.environ, env):
                assert "does not ignore" in str(hh.stale_build_refusal(repo, "build")), env
        names = {"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
                 "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_PREFIX", "GIT_CEILING_DIRECTORIES"}
        with mock.patch.dict(os.environ, {n: "/x" for n in names} | {"HOME": str(home)}):
            env = hh._git_env()
        assert not names & set(env), env
        assert env["HOME"] == str(home) and env["GIT_OPTIONAL_LOCKS"] == "0"
    assert ENGINE.read_text().count('"/usr/bin/git"') == 1, "every git call goes through _git"


# --------------------------------------------------------------------------
# HH-219: disk upkeep.  xcode-scratch deletes a positively identified
# DerivedData root at 60 GB free or less, superseded BotFleet releases go, and
# the report carries an early warning.  Owner decision of Nov 5.
# --------------------------------------------------------------------------

def clean_main(hh, argv, free, apply_free=None, pause=0.0):
    """Run main() for real against a fake home, with the band at `free` GB and
    df at the delete reading `apply_free`.  Returns the parsed JSON.

    `pause` is the band's pause between chunks.  It is 0 here because these
    tests pin what is deleted, not the pacing, and a run of more than one
    chunk would otherwise sleep 5 s of real time; the pacing tests drive the
    pause through calm_band and FakeClock."""
    band = hh.Band(free, 90.0, 0.0, 1.0, False, cpu_idle_pct=50.0, chunk_pause_sec=pause)
    out, err = io.StringIO(), io.StringIO()
    with mock.patch.object(hh, "read_band", return_value=band), \
            mock.patch.object(hh, "read_disk_free", return_value=free if apply_free is None else apply_free), \
            contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        assert hh.main(argv) == 0, err.getvalue()
    return json.loads(out.getvalue())


def _test_cache_fixture(home, base_name="zc-lane-92524eaa8430"):
    """The layout a plain workspace build really leaves: xcodegen-post points
    the checkout at <cache>/<checkout>-<hash>, and Xcode appends its own
    HogHunter-<hash> below that, with ever-refreshing module caches beside
    it."""
    cache_root = home / "Library" / "Caches" / "HogHunterDerivedData"
    base = cache_root / base_name
    tree = xcode_tree(home, "HogHunter-gypzzncfdrkbjcaurhenaphjrkpw", root=base)
    for noise in ("SDKExplicitPrecompiledModules", "SDKStatCaches.noindex"):
        blob(base / noise / "pad", 30)
    settle(base, 30)
    return cache_root, base, tree


def _test_cache_with_unproven_history(home):
    _, base, tree = _test_cache_fixture(home)
    clone = git_repo(tree / "SourcePackages" / "checkouts" / "dependency")
    artifact = blob(tree / "SourcePackages" / "artifacts" / "Dependency.xcframework" / "binary")
    output = tree / "Build" / "Intermediates.noindex"
    blob(output / "XCBuildData" / "build.db")
    settle(base, 30)
    return base, tree, output, clone, artifact


def test_test_cache_keeps_unproven_history_and_cleans_only_intermediates(hh):
    with fake_home(hh) as home, gates_open(hh):
        base, tree, output, clone, artifact = _test_cache_with_unproven_history(home)
        args = ["--clean", "--json", "--categories=xcode-artifacts,xcode-scratch"]
        above_floor = clean_main(hh, args, 61.0)
        assert above_floor["applied_count"] == 0 and output.is_dir(), above_floor
        report = clean_main(hh, args, 30.0)
        assert report["applied_count"] == 1, report
        assert any(c["op"] == "report" and c["path"] == str(base) and "holds a git repository at " in c["reason"]
                   and "SourcePackages/checkouts/dependency/.git" in c["reason"] for c in report["candidates"]), report
        assert not output.exists()
        assert all(p.exists() for p in (
            clone / ".git", clone / "main.swift", artifact, tree / "Build" / "Products",
            tree / "Logs", tree / "info.plist", base / "SDKStatCaches.noindex",
        ))


def test_xcode_artifacts_rechecks_for_a_repository_before_removing_a_checkout(hh):
    with fake_home(hh) as home, gates_open(hh):
        _, base, tree = _test_cache_fixture(home)
        candidate, = (c for c in hh.rule_xcode_artifacts() if c.path == str(base))
        clone = git_repo(tree / "SourcePackages" / "checkouts" / "dependency")
        settle(tree, 30)
        hh.apply_candidate(candidate)
        held = f"holds a git repository at {tree.name}/SourcePackages/checkouts/dependency/.git"
        # It has no upstream, so its commit is its own (HH-302).
        kept = f"{held}, kept: a package clone holds work of its own, or could not be checked"
        assert not candidate.applied and candidate.refused == kept, candidate
        assert clone.is_dir()


def test_test_cache_incomplete_git_walk_reports_and_refuses_both_rules(hh):
    with fake_home(hh) as home, gates_open(hh):
        _, base, tree = _test_cache_fixture(home)
        rules = (hh.rule_xcode_artifacts, hh.rule_xcode_scratch)
        candidates = [next(c for c in rule() if c.path == str(base) and c.op == "delete") for rule in rules]
        actual_run = subprocess.run

        def partial_walk(argv, *args, **kwargs):
            if argv[0] == "/usr/bin/find" and argv[2:6] == ["(", "-iname", ".git", "-prune"]:
                return subprocess.CompletedProcess(argv, 1, b"", b"find: unreadable directory")
            return actual_run(argv, *args, **kwargs)

        with mock.patch.object(hh.subprocess, "run", side_effect=partial_walk), \
                mock.patch.object(hh, "tree_in_use", side_effect=AssertionError("probed open files")):
            for rule, candidate in zip(rules, candidates):
                report, = (c for c in rule() if c.path == str(base))
                assert report.op == "report" and report.tier == "ask-first", report
                assert "could not walk it for repositories (OSError)" in report.reason, report
                hh.apply_candidate(candidate)
                assert not candidate.applied and "could not walk it for repositories" in candidate.refused, \
                    candidate
        assert base.is_dir() and tree.is_dir()


def test_test_cache_existing_base_refusal_skips_the_repository_walk(hh):
    with fake_home(hh) as home, gates_open(hh):
        _, base, tree = _test_cache_fixture(home)
        with mock.patch.object(hh, "_test_cache_scope", return_value=(tree, base, "base refused")), \
                mock.patch.object(hh, "_test_cache_scratch_finding", side_effect=AssertionError("walked for repositories")):
            report, = hh.rule_xcode_scratch()
        assert report.op == "report" and "base refused" in report.reason, report


def test_test_cache_active_build_skips_open_file_probe_for_intermediates(hh):
    with fake_home(hh) as home, gates_open(hh):
        _, _, output, _, _ = _test_cache_with_unproven_history(home)
        with mock.patch.object(hh, "_build_running", return_value=True), \
                mock.patch.object(hh, "tree_in_use", side_effect=AssertionError("probed open files")):
            report, = hh.rule_xcode_scratch()
        assert report.op == "report" and "holds a git repository at SourcePackages/checkouts/dependency/.git" in report.reason, report
        assert output.is_dir()


def test_test_cache_intermediates_preserve_other_refusals(hh):
    for obstruction in ("dirty-clone", "foreign-repo", "link", "marker", "recent"):
        with fake_home(hh) as home, gates_open(hh):
            base, tree, output, _, _ = _test_cache_with_unproven_history(home)
            if obstruction == "dirty-clone":
                clone = upstream_clone(home, tree / "SourcePackages" / "checkouts" / "other")
                (clone / "edit.swift").write_text("local edits", encoding="utf-8")
            elif obstruction == "foreign-repo":
                git_repo(tree / "Build" / "Products" / "other")
            elif obstruction == "link":
                (output / "redirect").symlink_to(home)
            elif obstruction == "marker":
                (output / "XCBuildData" / hh.KEEP_SENTINEL).touch()
            settle(base, 30)
            if obstruction == "recent":
                (output / "XCBuildData" / "build.db").touch()
            assert not any(c.op == "delete" for c in hh.rule_xcode_scratch()), obstruction
            assert output.is_dir(), obstruction


def test_test_cache_intermediates_recheck_refuses_pressure_activity_or_replacement(hh):
    for gate in ("pressure", "build", "handles", "cwd", "process", "replacement", "marker"):
        with fake_home(hh) as home, gates_open(hh):
            _, _, output, clone, _ = _test_cache_with_unproven_history(home)
            candidate, = (c for c in hh.rule_xcode_scratch() if c.op == "delete")
            assert candidate.path == str(output)
            if gate == "replacement":
                output.rename(output.with_name("old-intermediates"))
                output.mkdir()
            elif gate == "marker":
                marker = output / "XCBuildData" / hh.KEEP_SENTINEL
                marker.touch()
                age(marker.parent, 30)
                age(marker, 30)
            probe, reading = {
                "pressure": ("read_disk_free", 61),
                "build": ("_build_running", True),
                "handles": ("tree_in_use", True),
                "cwd": ("repo_has_process_cwd", True),
                "process": ("process_names_path", True),
            }.get(gate, ("read_disk_free", 30))
            with mock.patch.object(hh, probe, return_value=reading):
                hh.apply_candidate(candidate)
            assert candidate.refused and not candidate.applied, (gate, candidate)
            assert output.is_dir() and clone.is_dir(), gate


def test_test_cache_intermediates_refuse_mount_and_ownership_changes(hh):
    with fake_home(hh) as home, gates_open(hh):
        _, _, output, _, _ = _test_cache_with_unproven_history(home)
        original_lstat = os.lstat
        for field in ("st_dev", "st_uid"):
            def changed_lstat(path, *args, **kwargs):
                st = original_lstat(path, *args, **kwargs)
                if os.fspath(path) != str(output):
                    return st
                values = {name: getattr(st, name) for name in dir(st) if name.startswith("st_")}
                values[field] += 1
                return types.SimpleNamespace(**values)

            candidate, = (c for c in hh.rule_xcode_scratch() if c.op == "delete")
            with mock.patch.object(hh.os, "lstat", side_effect=changed_lstat):
                assert not any(c.op == "delete" for c in hh.rule_xcode_scratch()), field
                hh.apply_candidate(candidate)
            assert candidate.refused and not candidate.applied and output.is_dir(), (field, candidate)


# --------------------------------------------------------------------------
# HH-261: the older rules keep any repository.  Owner decision of Dec 5: a
# clean SwiftPM clone, or a SwiftPM mirror, inside a tree an older rule would
# delete keeps the tree, decided without git, as HH-258 decided it for the
# nested caches.  Each rule has a clone test and a mirror test apart, and each
# fails on the engine before HH-261, which took the tree in both cases.  The
# tests after the stale-build pair pin the two gates on the test cache's
# intermediates, from the review of the first version.
# --------------------------------------------------------------------------

def swiftpm_mirror(home, store, name="dep"):
    """A bare mirror the way SwiftPM keeps one in `repositories/`, alone."""
    up = home / "upstream" / name
    if not up.exists():
        git_repo(up, ignore="")
    mirror = store / f"{name}-1a2b3c4d"
    mirror.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["/usr/bin/git", "clone", "-q", "--mirror", str(up), str(mirror)],
                   check=True, capture_output=True)
    return mirror


def _hh261_put(home, stores, kind):
    """A clean clone of its upstream in `stores`/checkouts, or a mirror alone
    in `stores`/repositories, and the reason each keeps a tree with."""
    if kind == "clone":
        rel = "checkouts/dep/.git"
        kept = upstream_clone(home, stores / "checkouts" / "dep")
    else:
        rel = "repositories/dep-1a2b3c4d"
        kept = swiftpm_mirror(home, stores / "repositories")
    return kept, rel


def _hh261_integration_cache(hh, kind):
    with fake_home(hh) as home, gates_open(hh):
        _, build = integration_cache(home)
        assert hh._integration_cache_refusal(str(build)) is None, "the control"
        kept, rel = _hh261_put(home, build / "SourcePackages", kind)
        settle(build, 30)
        assert hh._integration_cache_refusal(str(build)) == f"holds a git repository at SourcePackages/{rel}", kind
        assert str(build) not in rule_paths(hh.rule_xcode_artifacts()), kind
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-artifacts"], 30.0)
        assert report["applied_count"] == 0 and build.is_dir() and kept.is_dir(), report


def test_hh261_integration_cache_keeps_a_clean_swiftpm_clone(hh):
    _hh261_integration_cache(hh, "clone")


def test_hh261_integration_cache_keeps_a_swiftpm_mirror(hh):
    _hh261_integration_cache(hh, "mirror")


def _hh261_direct_child(hh, kind):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        assert hh._xcode_scratch_refusal(tree) is None, "the control"
        kept, rel = _hh261_put(home, tree / "SourcePackages", kind)
        settle(tree)
        held = f"holds a git repository at SourcePackages/{rel}"
        assert hh._xcode_scratch_refusal(tree) == held, kind
        row, = (c for c in hh.rule_xcode_scratch() if c.path == str(tree))
        assert row.op == "report" and held in row.reason, row
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0 and tree.is_dir() and kept.is_dir(), report


def test_hh261_direct_child_xcode_scratch_keeps_a_clean_swiftpm_clone(hh):
    _hh261_direct_child(hh, "clone")


def test_hh261_direct_child_xcode_scratch_keeps_a_swiftpm_mirror(hh):
    _hh261_direct_child(hh, "mirror")


def _hh261_test_cache(hh, kind):
    """The app's test cache is read by two rules: xcode-artifacts per checkout
    and xcode-scratch's test-cache sweep.  Neither takes a base used in the
    last week (HH-302 lets xcode-artifacts take it after that).  The
    root's intermediates still go, because the rules before HH-261 took them
    with the whole root here, and the git-free gate finds no repository in
    them."""
    with fake_home(hh) as home, gates_open(hh):
        _, base, tree = _test_cache_fixture(home)
        output = tree / "Build" / "Intermediates.noindex"
        blob(output / "XCBuildData" / "build.db")
        kept, rel = _hh261_put(home, tree / "SourcePackages", kind)
        settle(base, 3)
        assert not any(c.op == "delete" and c.path in (str(base), str(tree))
                       for c in hh.rule_xcode_artifacts()), kind
        found = hh.rule_xcode_scratch()
        assert [c.path for c in found if c.op == "delete"] == [str(output)], (kind, found)
        assert [c.reason for c in found if c.op == "delete"] == [_HH261_INTERMEDIATES_REASON], (kind, found)
        row, = (c for c in found if c.op == "report")
        assert row.path == str(base) and f"holds a git repository at SourcePackages/{rel}" in row.reason, row
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-artifacts,xcode-scratch"], 30.0)
        assert report["applied_count"] == 1 and not output.exists(), (kind, report)
        assert kept.is_dir() and (tree / "Build" / "Products").is_dir() and base.is_dir(), kind


# HH-302: a checkout's test builds go after a week unused, package clones and
# all, when nothing in them is ours.

def _spent_build(home, days=8):
    """A built checkout's cache as a real one looks: SwiftPM's clone checked
    out at a commit, its mirror, an unpacked artifact and a result bundle."""
    _, base, tree = _test_cache_fixture(home)
    packages = tree / "SourcePackages"
    clone = upstream_clone(home, packages / "checkouts" / "dep")
    run_git(clone, "checkout", "-q", "--detach", "HEAD")
    swiftpm_mirror(home, packages / "repositories")
    (packages / "workspace-state.json").write_text("{}", encoding="utf-8")
    blob(packages / "artifacts" / "dep" / "Dep.xcframework" / "binary", size=10)
    blob(tree / "Logs" / "Test" / "Test-HogHunter.xcresult" / "Data" / "d", size=10)
    settle(base, days)
    return base, tree, clone


def _clean_test_builds(hh, free=300.0):
    return clean_main(hh, ["--clean", "--json", "--categories=xcode-artifacts"], free)


def test_hh302_a_test_build_unused_for_a_week_goes_with_its_package_clones(hh):
    """At any free space, because nothing needs it."""
    with fake_home(hh) as home, gates_open(hh):
        base, _, _ = _spent_build(home)
        report = _clean_test_builds(hh)
        assert report["applied_count"] == 1 and not base.exists(), report
        assert base.parent.is_dir() and (home / "upstream" / "dep" / "main.swift").is_file()


def test_hh302_a_test_build_used_this_week_stays(hh):
    with fake_home(hh) as home, gates_open(hh):
        base, tree, _ = _spent_build(home, 6)
        assert "used in the last 7 days" in hh._hoghunter_lane_refusal(str(base))[0]
        settle(base, 8)
        assert hh._hoghunter_lane_refusal(str(base)) == (None, False), "the control"
        age(tree / "Logs" / "Build", 6)  # a folder's own time counts too
        assert "used in the last 7 days" in hh._hoghunter_lane_refusal(str(base))[0]
        assert _clean_test_builds(hh)["applied_count"] == 0 and base.is_dir()


def _own_commit(clone):
    (clone / "own.swift").write_text("let own = 1\n", encoding="utf-8")
    run_git(clone, "add", "own.swift")
    run_git(clone, "commit", "-q", "-m", "own")


def _plumbing_commit(clone):
    """A commit HEAD never pointed at, so no log mentions it."""
    def git(*args):
        return subprocess.run(["/usr/bin/git", "-C", str(clone), "-c", "user.name=t", "-c", "user.email=t@example.com",
                               *args], check=True, capture_output=True, text=True).stdout.strip()
    return git("commit-tree", "-m", "own", git("rev-parse", "HEAD^{tree}"))


def _tag_a_plumbing_commit(clone):
    run_git(clone, "tag", "mine", _plumbing_commit(clone))


def _spent_build_changes(base, tree, clone):
    """What a person or an agent may have left, each with the reason it is kept."""
    start = subprocess.run(["/usr/bin/git", "-C", str(clone), "rev-parse", "HEAD"], check=True,
                           capture_output=True, text=True).stdout.strip()

    def edit():
        (clone / "main.swift").write_text("print(2)\n", encoding="utf-8")

    def hidden_edit():
        run_git(clone, "update-index", "--skip-worktree", "main.swift")
        edit()

    def stash():
        edit()
        run_git(clone, "stash")

    def commit_left_behind():
        _own_commit(clone)
        run_git(clone, "checkout", "-q", start)

    def commit_tagged_and_left_behind():
        _own_commit(clone)
        run_git(clone, "tag", "mine")
        run_git(clone, "checkout", "-q", start)

    def commit_pushed_to_its_origin():
        """SwiftPM's origin is the mirror in the same cache, so a branch there
        is no copy anywhere else."""
        _own_commit(clone)
        run_git(clone, "push", "-q", "origin", "HEAD:refs/heads/mine")

    def branch_without_a_log_line():
        """Plumbing writes no HEAD log, so only the refs tell."""
        run_git(clone, "update-ref", "refs/heads/mine", _plumbing_commit(clone))

    def put(path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("x", encoding="utf-8")

    edited, own = "a package clone was edited", "a package clone holds work of its own"
    return {
        "an edit": (edit, edited),
        "a hidden edit": (hidden_edit, edited),
        "an untracked file": (lambda: put(clone / "fix.patch"), edited),
        "a stash": (stash, own),
        "a commit": (lambda: _own_commit(clone), own),
        "a commit only the log reaches": (commit_left_behind, own),
        "a commit only a tag reaches": (commit_tagged_and_left_behind, own),
        "a commit pushed to its origin": (commit_pushed_to_its_origin, own),
        "a branch with no log line": (branch_without_a_log_line, own),
        "a linked worktree": (lambda: (clone / ".git" / "worktrees").mkdir(), own),
        "a submodule store": (lambda: (clone / ".git" / "modules").mkdir(), own),
        "no log": (lambda: (clone / ".git" / "logs" / "HEAD").unlink(), own),
        "a repository in the products": (lambda: git_repo(tree / "Build" / "Products" / "work"), "the repository at Build/Products/work/.git is not one of SwiftPM's own"),
        "a note": (lambda: put(tree / "Logs" / "findings.md"), "holds a note"),
        "a key": (lambda: put(tree / "Build" / "Products" / "AuthKey.p8"), "AuthKey.p8"),
        "a database": (lambda: put(tree / "Build" / "Products" / "app.sqlite3"), "app.sqlite3"),
        "saved test results": (lambda: put(tree / "TestResults" / "qa.xcresult" / "d"), "saved test results"),
        "a file beside the build": (lambda: put(base / "fl-91.patch"), "not one Xcode build"),
        "a result saved in the products": (lambda: put(tree / "Build" / "Products" / "qa.xcresult" / "Info.plist"),
                                           "a test result saved outside Logs"),
        "a products file": (lambda: (shutil.rmtree(tree / "Build" / "Products"), put(tree / "Build" / "Products")),
                            "Build/Products is not a directory"),
        "a keep marker": (lambda: put(tree / "Logs" / ".janitor-keep"), "keep marker"),
    }


def test_hh302_anything_of_ours_keeps_a_spent_test_build(hh):
    """Each change alone, aged with the rest so only what it is can keep the
    builds, and beside a control that goes."""
    with fake_home(hh) as home, gates_open(hh):
        names = list(_spent_build_changes(*_spent_build(home)))
    for name in names:
        with fake_home(hh) as home, gates_open(hh):
            base, tree, clone = _spent_build(home)
            assert hh._hoghunter_lane_refusal(str(base)) == (None, False), ("the control", name)
            change, reason = _spent_build_changes(base, tree, clone)[name]
            change()
            settle(base, 8)
            why, listed = hh._hoghunter_lane_refusal(str(base))
            assert why is not None and reason in why, (name, why)
            report = _clean_test_builds(hh)
            assert report["applied_count"] == 0 and clone.is_dir(), (name, report)
            rows = [c["reason"] for c in report["candidates"] if c["path"] == str(base)]
            # A keep marker is someone's own choice, so it is not listed.
            assert listed == (name != "a keep marker") and len(rows) == int(listed), (name, rows)
            assert all("report only" in row and reason in row for row in rows), (name, rows)


def test_hh302_a_build_without_packages_is_held_to_the_same_terms(hh):
    """A build that never resolved its packages holds no repository.  It used
    to go after 90 minutes with nothing asked about what it held."""
    with fake_home(hh) as home, gates_open(hh):
        _, base, tree = _test_cache_fixture(home)
        settle(base, 6)
        assert hh._hoghunter_lane_refusal(str(base)) == ("kept: used in the last 7 days", False)
        for rel, reason in (("TestResults/qa.xcresult/d", "saved test results"), ("Logs/findings.md", "holds a note")):
            mine = tree / rel
            mine.parent.mkdir(parents=True, exist_ok=True)
            mine.write_text("x", encoding="utf-8")
            settle(base, 8)
            why, listed = hh._hoghunter_lane_refusal(str(base))
            assert reason in why and listed, (rel, why)
            assert _clean_test_builds(hh)["applied_count"] == 0 and mine.is_file(), rel
            shutil.rmtree(tree / "TestResults", ignore_errors=True)
            mine.unlink(missing_ok=True)
        settle(base, 8)
        assert _clean_test_builds(hh)["applied_count"] == 1 and not base.exists()


def test_hh302_a_spent_test_build_in_use_stays(hh):
    with fake_home(hh) as home, gates_open(hh):
        base, _, _ = _spent_build(home)
        for probe, reason in (("repo_has_process_cwd", "a process runs from it"),
                              ("process_names_path", "a running process names it"), ("tree_in_use", "held open")):
            with mock.patch.object(hh, probe, return_value=True):
                assert reason in hh._hoghunter_lane_refusal(str(base))[0], probe
        with mock.patch.object(hh, "_git", return_value=None):
            assert "could not be checked" in hh._hoghunter_lane_refusal(str(base))[0]
        with mock.patch.object(hh, "changed_age_min", return_value=60.0):
            assert "used in the last 7 days" in hh._hoghunter_lane_refusal(str(base))[0], "moved into place"
        with mock.patch.object(hh, "process_names_path", side_effect=lambda p: p == base.name):
            assert "a running process names it" in hh._hoghunter_lane_refusal(str(base))[0], \
                "a process naming only the base's short name keeps it too"
        assert hh._hoghunter_lane_refusal(str(base)) == (None, False), "the control"


def test_hh302_an_unfinished_age_walk_is_listed_not_called_recent_use(hh):
    # A deep walk that cannot finish is a failed check, not a fresh build:
    # it is listed with its own reason, so the strict check shows itself.
    with fake_home(hh) as home, gates_open(hh):
        base, _, _ = _spent_build(home)
        with mock.patch.object(hh, "_deep_newest_age_min_if_known", return_value=None):
            why, listed = hh._hoghunter_lane_refusal(str(base))
        assert listed and "could not finish" in why and "used in the last 7 days" not in why, (why, listed)
        assert hh._hoghunter_lane_refusal(str(base)) == (None, False), "the control"


def test_tree_content_refusal_does_not_spend_its_budget_inside_git(hh):
    # A clone's .git objects are never judged by tree_content_refusal, so
    # they must not eat the walk cap and starve the rest of the tree.
    with fake_home(hh) as home:
        tree = home / "tree"
        gitdir = tree / ".git" / "objects"
        gitdir.mkdir(parents=True)
        for i in range(30):
            (gitdir / f"obj{i}").write_text("x", encoding="utf-8")
        (tree / "keep.txt").write_text("x", encoding="utf-8")
        with mock.patch.object(hh, "_MAX_WALK_ENTRIES", 10):
            assert hh.tree_content_refusal(tree, lambda *a: None) is None, \
                "30 unjudged .git entries must not exhaust a cap of 10"


def test_tree_content_refusal_keeps_a_tree_whose_git_folder_cannot_be_read(hh):
    """Not judged is not the same as not looked at: what could not be read is
    not known to be ours to delete (review of PR 502)."""
    with fake_home(hh) as home:
        tree = home / "tree"
        shut = tree / ".git" / "objects"
        shut.mkdir(parents=True)
        real = os.scandir

        def scandir(path):
            if str(path) == str(shut):
                raise PermissionError(13, "Permission denied")
            return real(path)

        assert hh.tree_content_refusal(tree, lambda *a: None) is None, "the control"
        with mock.patch.object(hh.os, "scandir", side_effect=scandir):
            why = hh.tree_content_refusal(tree, lambda *a: None)
        assert why == "could not read a folder inside it (PermissionError)", why


def test_hh302_the_low_space_rule_and_this_one_agree_on_a_spent_test_build(hh):
    """At 30 GB free xcode-scratch offers the same build's intermediates.  The
    whole build goes first, and what is then missing is no failure."""
    with fake_home(hh) as home, gates_open(hh):
        base, tree, _ = _spent_build(home)
        blob(tree / "Build" / "Intermediates.noindex" / "XCBuildData" / "build.db", 8)
        settle(base, 8)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-artifacts,xcode-scratch"], 30.0)
        assert not base.exists() and report["failed_count"] == 0, report


def test_hh302_a_change_after_the_scan_keeps_a_spent_test_build(hh):
    with fake_home(hh) as home, gates_open(hh):
        base, _, clone = _spent_build(home)
        candidate, = (c for c in hh.rule_xcode_artifacts() if c.path == str(base))
        _own_commit(clone)
        age_all(base, 8)  # not the base itself: its mtime is part of the identity the recheck holds it to
        hh.apply_candidate(candidate)
        assert not candidate.applied and "work of its own" in candidate.refused, candidate
        assert (clone / "own.swift").is_file()


def test_hh302_a_commit_no_log_and_no_branch_tells_of_is_the_known_limit(hh):
    """A commit made without moving HEAD and reached only by a hand-made tag
    looks like upstream's.  Written down in the rollout, not wished away."""
    with fake_home(hh) as home, gates_open(hh):
        base, _, clone = _spent_build(home)
        _tag_a_plumbing_commit(clone)
        settle(base, 8)
        assert hh._hoghunter_lane_refusal(str(base)) == (None, False)


def test_hh302_a_package_moved_to_another_version_still_goes(hh):
    """What SwiftPM does when a package is updated: fetch, then check out."""
    with fake_home(hh) as home, gates_open(hh):
        base, _, clone = _spent_build(home)
        up = home / "upstream" / "dep"
        _own_commit(up)
        run_git(up, "tag", "v2")
        run_git(clone, "fetch", "-q", "--tags", "origin")
        run_git(clone, "checkout", "-q", "-f", "v2")
        settle(base, 8)
        assert hh._hoghunter_lane_refusal(str(base)) == (None, False)


def test_hh302_reading_a_test_result_does_not_keep_the_build_for_good(hh):
    """xcresulttool writes database.sqlite3 into a bundle it reads."""
    with fake_home(hh) as home, gates_open(hh):
        base, tree, _ = _spent_build(home)
        (tree / "Logs" / "Test" / "Test-HogHunter.xcresult" / "database.sqlite3").write_text("x", encoding="utf-8")
        settle(base, 8)
        assert hh._hoghunter_lane_refusal(str(base)) == (None, False)


def test_hh302_a_result_saved_beside_the_build_or_under_another_name_keeps_it(hh):
    """-resultBundlePath takes any folder and any name.  Only the build's own
    Logs folder is Xcode's to fill, and Xcode ends every bundle there in
    .xcresult."""
    saved = {
        "in a Logs folder beside the build": ("base", "Logs/Test/qa.xcresult", ("Info.plist", "Data/d")),
        "with no ending": ("tree", "Build/Products/qa-run", ("Info.plist", "Data/d")),
        "with another ending, beside the build": ("base", "SDKStatCaches.noindex/qa.results", ("Info.plist", "Data/d")),
        "that never finished": ("tree", "Build/Products/qa-run", ("Staging/s", "Data/d")),
    }
    for why, (where, place, files) in saved.items():
        with fake_home(hh) as home, gates_open(hh):
            base, tree, _ = _spent_build(home)
            settle(base, 8)
            assert hh._hoghunter_lane_refusal(str(base)) == (None, False), "the control"
            for rel in files:
                f = {"base": base, "tree": tree}[where] / place / rel
                f.parent.mkdir(parents=True, exist_ok=True)
                f.write_text("x", encoding="utf-8")
            settle(base, 8)
            reason = hh._hoghunter_lane_refusal(str(base))[0]
            assert reason and "saved outside Logs" in reason, (why, reason)
    with fake_home(hh) as home, gates_open(hh):
        base, tree, _ = _spent_build(home)
        app = tree / "Build" / "Products" / "Debug" / "HogHunter.app" / "Contents"
        (app / "Resources" / "Data").mkdir(parents=True)
        for f in (app / "Info.plist", app / "Resources" / "Data" / "d"):
            f.write_text("x", encoding="utf-8")
        settle(base, 8)
        assert hh._hoghunter_lane_refusal(str(base)) == (None, False), "an app's own Info.plist and data are output"


def test_hh261_test_cache_keeps_a_clean_swiftpm_clone_and_takes_only_intermediates(hh):
    _hh261_test_cache(hh, "clone")


def test_hh261_test_cache_keeps_a_swiftpm_mirror_and_takes_only_intermediates(hh):
    _hh261_test_cache(hh, "mirror")


def test_hh261_test_cache_base_keeps_a_clean_swiftpm_clone_beside_the_root(hh):
    """The whole-base delete asks the same question of the base: a clean
    clone at a SwiftPM path in a whitelisted sibling of the root shrinks the
    delete to the root alone."""
    with fake_home(hh) as home, gates_open(hh):
        _, base, tree = _test_cache_fixture(home)
        clone = upstream_clone(home, base / "SDKStatCaches.noindex" / "SourcePackages" / "checkouts" / "dep")
        settle(base, 30)
        assert hh._test_cache_base_delete_refusal(base) == \
            "holds a git repository at SDKStatCaches.noindex/SourcePackages/checkouts/dep/.git"
        found = [c for c in hh.rule_xcode_scratch() if c.op == "delete"]
        assert [c.path for c in found] == [str(tree)], found
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 1 and not tree.exists(), report
        assert clone.is_dir() and base.is_dir()


def test_hh261_a_test_cache_walk_that_cannot_finish_takes_no_intermediates(hh):
    """A repository walk that did not finish keeps the root and its
    intermediates.  The mock fails only the repository walk, and the clone
    proof's own walk still finishes and passes, so this guards the git-free
    gate's refusal of an incomplete walk rather than a difference from the
    engine before HH-261."""
    with fake_home(hh) as home, gates_open(hh):
        _, _, output, _, _ = _test_cache_with_unproven_history(home)
        assert [c.path for c in hh.rule_xcode_scratch() if c.op == "delete"] == [str(output)], "the control"
        real_find = hh.find_paths

        def unreadable(args, *rest, **kwargs):
            if "repositories" in args:
                raise OSError("find exited 1")
            return real_find(args, *rest, **kwargs)

        with mock.patch.object(hh, "find_paths", side_effect=unreadable):
            found = hh.rule_xcode_scratch()
        assert not any(c.op == "delete" for c in found), found
        row, = found
        assert "could not walk it for repositories (OSError)" in row.reason, row
        assert output.is_dir()


def _hh261_stale_build(hh, kind):
    with fake_home(hh) as home, gates_open(hh):
        repo = git_repo(home / "Code" / "App")
        target = old_tree(repo / ".build")
        assert hh.stale_build_refusal(repo, ".build") is None, "the control"
        _, rel = _hh261_put(home, target, kind)
        age_all(target, 30)
        assert hh.stale_build_refusal(repo, ".build") == f"holds a git repository at {rel}", kind
        hh._STALE_BUILD_MEMO.clear()
        assert str(target) not in rule_paths(hh.rule_stale_build_output()), kind


def test_hh261_stale_build_output_keeps_a_clean_swiftpm_clone(hh):
    _hh261_stale_build(hh, "clone")


def test_hh261_stale_build_output_keeps_a_swiftpm_mirror(hh):
    _hh261_stale_build(hh, "mirror")


def _hh261_git_dir(parent, shape):
    """A git directory with no `.git` name, of a shape the content walk does
    not name but repository_finding does."""
    parent.mkdir(parents=True, exist_ok=True)
    head = "head" if shape == "lower-case head" else "HEAD"
    (parent / head).write_text("ref: refs/heads/main\n", encoding="utf-8")
    if shape == "HEAD and commondir":
        (parent / "commondir").write_text("../..\n", encoding="utf-8")
    if shape in ("HEAD and objects", "lower-case head"):
        (parent / "objects").mkdir()
    if shape in ("HEAD and refs", "lower-case head"):
        (parent / "refs").mkdir()
    return parent


_HH261_GIT_DIR_SHAPES = ("HEAD and commondir", "HEAD and objects", "HEAD and refs", "lower-case head")
_HH261_INTERMEDIATES_REASON = ("Idle Xcode build intermediates from a DerivedData root kept for the SwiftPM "
                               "repositories in its SourcePackages")


def _hh261_offered(hh):
    return [c.path for c in hh.rule_xcode_scratch() if c.op == "delete"]


def test_hh261_repository_hits_names_every_repository_in_order(hh):
    """The walk reports every hit, in the order repository_finding names the
    first, each with where it is.  An unreadable folder ends the list."""
    with fake_home(hh) as home:
        tree = home / "tree"
        # Upper case, so both sort before SourcePackages.
        (tree / "A" / "clone" / ".git").mkdir(parents=True)
        _hh261_git_dir(tree / "B" / "gitdir", "HEAD and refs")
        mirror = swiftpm_mirror(home, tree / "SourcePackages" / "repositories")
        hits = list(hh.repository_hits(tree))
        assert [(h.where, h.incomplete_walk) for h in hits] == [
            ("A/clone/.git", False), ("B/gitdir", False),
            ("SourcePackages/repositories/dep-1a2b3c4d", False), ("SourcePackages/repositories", False),
        ], hits
        assert [h.reason for h in hits] == [
            "holds a git repository at A/clone/.git", "holds a git repository at B/gitdir",
            "holds a git repository at SourcePackages/repositories/dep-1a2b3c4d",
            "holds a mirror in SourcePackages/repositories/",
        ], hits
        assert [h.kind for h in hits] == ["git", "gitdir", "gitdir", "mirror"], hits
        assert hh.repository_finding(tree) == hits[0]
        real_listdir = os.listdir

        def sealed(path, *args):
            if os.fspath(path) == str(mirror):
                raise PermissionError(13, "sealed")
            return real_listdir(path, *args)

        with mock.patch.object(hh.os, "listdir", side_effect=sealed):
            hits = list(hh.repository_hits(tree))
            # Kody on PR 449: the finding names the folder it could not read over the
            # first repository, so a caller's incomplete_walk flag survives.
            assert hh.repository_finding(tree) == hits[-1], hits
        assert [(h.where, h.incomplete_walk) for h in hits] == [
            ("A/clone/.git", False), ("B/gitdir", False),
            ("SourcePackages/repositories/dep-1a2b3c4d", True),
        ], hits
        assert hits[-1].reason == "could not read SourcePackages/repositories/dep-1a2b3c4d (PermissionError)"


def test_hh261_intermediates_stay_beside_a_repository_outside_swiftpm_stores(hh):
    """Reviewers' probe of the first HH-261 draft: a git directory that
    repository_finding names, with no `.git` anywhere for the clone proof to
    see, let the intermediates go, and with them the one inside them.  A
    repository anywhere in the root but its own SourcePackages/checkouts and
    SourcePackages/repositories now keeps them, found without git.  Each
    scene is checked against a control that offers the intermediates."""
    def scene(shape, place, clone):
        with fake_home(hh) as home, gates_open(hh):
            _, base, tree = _test_cache_fixture(home)
            output = tree / "Build" / "Intermediates.noindex"
            blob(output / "XCBuildData" / "build.db")
            if clone:
                upstream_clone(home, tree / "SourcePackages" / "checkouts" / "dep")
                settle(base, 30)
                assert _hh261_offered(hh) == [str(output)], (shape, place, "the control")
            parent = output / "XCBuildData" if place == "intermediates" else tree / "Build" / "Products" / "Debug"
            kept = _hh261_git_dir(parent / "kept", shape)
            settle(base, 30)
            reason = f"holds a git repository at {kept.relative_to(tree)}"
            assert hh.repository_finding(tree).reason == reason, (shape, place)
            assert hh._test_cache_scratch_finding(tree) == (reason, False), (shape, place, clone)
            found = hh.rule_xcode_scratch()
            assert not any(c.op == "delete" for c in found), (shape, place, clone, found)
            row, = found
            assert reason in row.reason, row
            if shape == "HEAD and commondir":
                report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
                assert report["applied_count"] == 0, report
            assert kept.is_dir() and output.is_dir() and tree.is_dir(), (shape, place)

    for shape in _HH261_GIT_DIR_SHAPES:
        for place in ("intermediates", "products"):
            scene(shape, place, clone=True)
        scene(shape, "intermediates", clone=False)


def test_hh261_intermediates_stay_beside_swiftpm_stores_deeper_in_the_root(hh):
    """SwiftPM's stores count only at the root's own SourcePackages.  The
    mirror store here sorts after the clone, so a gate that read only the
    first hit, or matched SourcePackages at any depth, would offer the
    intermediates."""
    for store in ("repositories", "checkouts"):
        with fake_home(hh) as home, gates_open(hh):
            _, base, tree = _test_cache_fixture(home)
            output = tree / "Build" / "Intermediates.noindex"
            blob(output / "XCBuildData" / "build.db")
            upstream_clone(home, tree / "SourcePackages" / "checkouts" / "dep")
            settle(base, 30)
            assert _hh261_offered(hh) == [str(output)], "the control"
            deeper = tree / "Build" / "Products" / "Debug" / "SourcePackages"
            if store == "repositories":
                (deeper / "repositories" / "other-1a2b3c4d").mkdir(parents=True)
                first = "holds a git repository at SourcePackages/checkouts/dep/.git"
                reason = "holds a mirror in Build/Products/Debug/SourcePackages/repositories/"
            else:
                upstream_clone(home, deeper / "checkouts" / "other")
                first = reason = "holds a git repository at Build/Products/Debug/SourcePackages/checkouts/other/.git"
            settle(base, 30)
            hits = list(hh.repository_hits(tree))
            assert hits[0].reason == first and len(hits) == 2, hits
            # Kody on PR 449: the row names what keeps the intermediates, not the clone every root has.
            assert hh._test_cache_scratch_finding(tree) == (reason, False), store
            assert _hh261_offered(hh) == [], store
            assert output.is_dir()


def test_hh261_intermediates_stay_when_a_later_folder_cannot_be_read(hh):
    """The walk must finish for the intermediates to go, even when the first
    hit it reports is in SwiftPM's checkouts and the folder it could not read
    is in SwiftPM's repositories."""
    with fake_home(hh) as home, gates_open(hh):
        _, base, tree = _test_cache_fixture(home)
        output = tree / "Build" / "Intermediates.noindex"
        blob(output / "XCBuildData" / "build.db")
        upstream_clone(home, tree / "SourcePackages" / "checkouts" / "dep")
        mirror = swiftpm_mirror(home, tree / "SourcePackages" / "repositories")
        settle(base, 30)
        assert _hh261_offered(hh) == [str(output)], "the control"
        real_listdir = os.listdir

        def sealed(path, *args):
            if os.fspath(path) == str(mirror):
                raise PermissionError(13, "sealed")
            return real_listdir(path, *args)

        with mock.patch.object(hh.os, "listdir", side_effect=sealed):
            # The reason is the folder that kept them, not the clone every built root has.
            assert hh._test_cache_scratch_finding(tree) == \
                ("could not read SourcePackages/repositories/dep-1a2b3c4d (PermissionError)", False)
            assert _hh261_offered(hh) == []
        assert output.is_dir()


def test_hh261_the_git_free_gate_reads_where_each_hit_is(hh):
    """Only the root's own SwiftPM stores, spelled as Xcode spells them, and a walk that finished."""
    def hit(where, incomplete=False):
        return hh.RepositoryFinding("a reason", incomplete, where)

    allowed = ("SourcePackages/checkouts/dep/.git", "SourcePackages/repositories/dep-1a2b3c4d",
               "SourcePackages/repositories", "SourcePackages/checkouts/dep/Tests/fixture/.git")
    for where in allowed:
        assert hh._hits_allow_intermediates([hit(where)]) is True, where
    kept = ("Build/Intermediates.noindex/XCBuildData/kept", "Build/Products/Debug/kept",
            "Build/Products/Debug/SourcePackages/checkouts/dep/.git", "Build/Products/Debug/SourcePackages/repositories",
            "sourcepackages/checkouts/dep/.git", "SourcePackages/Checkouts/dep/.git", "SourcePackages/artifacts/x",
            "SourcePackages/checkouts-old/dep/.git", "SourcePackages", "repositories/dep-1a2b3c4d", ".")
    for where in kept:
        assert hh._hits_allow_intermediates([hit("SourcePackages/checkouts/a/.git"), hit(where)]) is False, where
    assert hh._hits_allow_intermediates([hit("SourcePackages/repositories/dep-1a2b3c4d", True)]) is False
    assert hh._hits_allow_intermediates([]) is False, "a root kept for no repository is not this gate's"


def test_hh261_a_name_find_matches_as_git_is_a_repository_whatever_python_reads(hh):
    """Pre-merge review of PR 449: in a UTF-8 locale find's -iname .git also
    matches ".g\u0130t" (capital I with dot above) and prunes it, while
    Python lowercases it to ".gi\u0307t".  The walk read such a match as a
    HEAD, found nothing beside it, and dropped it with everything inside, so
    the test cache's intermediates went with the repository in them.  Every
    match that is not HEAD or a `repositories` folder is now a `.git`, and
    the clone proof gets it by kind."""
    with fake_home(hh) as home, gates_open(hh):
        _, base, tree = _test_cache_fixture(home)
        output = tree / "Build" / "Intermediates.noindex"
        blob(output / "XCBuildData" / "build.db")
        upstream_clone(home, tree / "SourcePackages" / "checkouts" / "dep")
        odd = output / ".g\u0130t"
        (odd / "wt").mkdir(parents=True)
        (odd / "wt" / "HEAD").write_text("ref: refs/heads/main\n", encoding="utf-8")
        (odd / "wt" / "commondir").write_text("../common\n", encoding="utf-8")
        settle(base, 30)
        real_find = hh.find_paths

        def folding_find(args, *rest, **kw):
            # find in a UTF-8 locale, on any host: the odd name matches -iname .git and is pruned.
            found = real_find(args, *rest, **kw)
            if "HEAD" in args and ".git" in args:
                found = [p for p in found if p != str(odd) and not p.startswith(str(odd) + os.sep)] + [str(odd)]
            return found

        with mock.patch.object(hh, "find_paths", side_effect=folding_find):
            hits = list(hh.repository_hits(tree))
            assert [(h.where, h.kind) for h in hits] == [
                ("Build/Intermediates.noindex/.g\u0130t", "git"), ("SourcePackages/checkouts/dep/.git", "git")], hits
            assert hh._test_cache_scratch_finding(tree) == (
                "holds a git repository at Build/Intermediates.noindex/.g\u0130t", False)
            assert _hh261_offered(hh) == []
        # Whatever this host's own find makes of the name, it keeps the intermediates.
        reason, intermediates_only = hh._test_cache_scratch_finding(tree)
        assert intermediates_only is False and ".g\u0130t" in reason, reason
        assert _hh261_offered(hh) == []
        assert output.is_dir() and (odd / "wt" / "HEAD").is_file()


def test_hh261_the_test_cache_finding_walks_the_root_once(hh):
    """Kody on PR 449: the clone proof takes the `.git` paths the repository
    walk found, so a multi-gigabyte root is walked for them once, and the
    answer matches the proof's own walk.  A dirty clone found that way still
    keeps the intermediates."""
    with fake_home(hh) as home, gates_open(hh):
        _, base, tree = _test_cache_fixture(home)
        blob(tree / "Build" / "Intermediates.noindex" / "XCBuildData" / "build.db")
        upstream_clone(home, tree / "SourcePackages" / "checkouts" / "dep")
        other = upstream_clone(home, tree / "SourcePackages" / "checkouts" / "other")
        settle(base, 30)
        walks = []
        real_find = hh.find_paths

        def counted(args, *rest, **kw):
            if ".git" in args:
                walks.append(list(args))
            return real_find(args, *rest, **kw)

        with mock.patch.object(hh, "find_paths", side_effect=counted):
            answer = hh._test_cache_scratch_finding(tree)
        assert answer == ("holds a git repository at SourcePackages/checkouts/dep/.git", True), answer
        assert len(walks) == 1, walks
        assert hh._clones_allow_intermediates(tree) is True, "the proof's own walk agrees"
        (other / "edited.txt").write_text("local work", encoding="utf-8")
        settle(base, 30)
        assert hh._clones_allow_intermediates(tree) is False, "the control: the dirty clone is seen"
        assert hh._test_cache_scratch_finding(tree)[1] is False


def test_hh261_xcode_artifacts_reports_a_checkout_whose_walk_ends_unread_after_a_clone(hh):
    """Kody on PR 449: a checkout base holding SwiftPM's clone and a folder
    the walk could not read is a report row, as the rollout says, not
    skipped as if the walk had finished."""
    with fake_home(hh) as home, gates_open(hh):
        _, base, tree = _test_cache_fixture(home)
        upstream_clone(home, tree / "SourcePackages" / "checkouts" / "dep")
        mirror = swiftpm_mirror(home, tree / "SourcePackages" / "repositories")
        settle(base, 3)
        refusal, incomplete = hh._hoghunter_lane_refusal(str(base))
        assert incomplete is False and "SourcePackages/checkouts/dep/.git, kept: used in" in refusal, refusal
        assert not any(c.path == str(base) for c in hh.rule_xcode_artifacts()), "the control: kept, no row"
        real_listdir = os.listdir

        def sealed(path, *args):
            if os.fspath(path) == str(mirror):
                raise PermissionError(13, "sealed")
            return real_listdir(path, *args)

        with mock.patch.object(hh.os, "listdir", side_effect=sealed):
            refusal, incomplete = hh._hoghunter_lane_refusal(str(base))
            rows = [c for c in hh.rule_xcode_artifacts() if c.path == str(base)]
        assert incomplete is True and refusal.startswith("could not read "), refusal
        assert "SourcePackages/repositories/dep-1a2b3c4d" in refusal, refusal
        assert [(c.op, c.tier) for c in rows] == [("report", "ask-first")], rows
        assert base.is_dir() and mirror.is_dir()


def test_hh261_the_intermediates_recheck_finds_a_repository_written_after_the_scan(hh):
    with fake_home(hh) as home, gates_open(hh):
        _, base, tree = _test_cache_fixture(home)
        output = tree / "Build" / "Intermediates.noindex"
        blob(output / "XCBuildData" / "build.db")
        upstream_clone(home, tree / "SourcePackages" / "checkouts" / "dep")
        settle(base, 30)
        candidate, = (c for c in hh.rule_xcode_scratch() if c.op == "delete")
        assert candidate.path == str(output) and candidate.reason == _HH261_INTERMEDIATES_REASON, candidate
        kept = _hh261_git_dir(output / "XCBuildData" / "kept", "HEAD and commondir")
        # Not the intermediates folder itself: its mtime is part of the
        # identity the recheck holds it to.
        settle(output / "XCBuildData", 30)
        hh.apply_candidate(candidate)
        assert not candidate.applied, candidate
        assert candidate.refused == "holds a git repository at Build/Intermediates.noindex/XCBuildData/kept", candidate
        assert kept.is_dir() and output.is_dir()


def _hh261_skip_worktree(c):
    run_git(c, "update-index", "--skip-worktree", "main.swift")
    (c / "main.swift").write_text("hidden edit\n", encoding="utf-8")


def _hh261_assume_unchanged(c):
    run_git(c, "update-index", "--assume-unchanged", "main.swift")
    (c / "main.swift").write_text("hidden edit\n", encoding="utf-8")


def _hh261_hidden_untracked(c):
    run_git(c, "config", "status.showUntrackedFiles", "no")
    (c / "handwritten.swift").write_text("x\n", encoding="utf-8")


def _hh261_ignored(c):
    (c / ".git" / "info").mkdir(exist_ok=True)
    (c / ".git" / "info" / "exclude").write_text("scratch.swift\n", encoding="utf-8")
    (c / "scratch.swift").write_text("x\n", encoding="utf-8")


def _hh261_edit(c):
    (c / "main.swift").write_text("edit\n", encoding="utf-8")


def _hh261_stash(c):
    (c / "main.swift").write_text("edit\n", encoding="utf-8")
    run_git(c, "stash", "-q")


def _hh261_local_branch(c):
    run_git(c, "checkout", "-q", "-b", "wip")
    (c / "wip.swift").write_text("x\n", encoding="utf-8")
    run_git(c, "add", ".")
    run_git(c, "commit", "-q", "-m", "wip")
    run_git(c, "checkout", "-q", "-")


def _hh261_local_tag(c):
    (c / "wip.swift").write_text("x\n", encoding="utf-8")
    run_git(c, "add", ".")
    run_git(c, "commit", "-q", "-m", "wip")
    run_git(c, "tag", "wip")
    run_git(c, "reset", "-q", "--hard", "HEAD~1")


def _hh261_unpushed(c):
    (c / "new.swift").write_text("x\n", encoding="utf-8")
    run_git(c, "add", ".")
    run_git(c, "commit", "-q", "-m", "local")


def test_hh261_intermediates_stay_beside_a_clone_the_old_proof_refuses(hh):
    """The clone proof still gates the intermediates (F3 and F4 found these
    slipping past it before).  A direct SwiftPM checkout with local
    changes, an untracked file hidden by status.showUntrackedFiles=no, an
    ignored file, or an edit hidden by skip-worktree or assume-unchanged
    keeps them.  So does a root with more clones than the proof reads."""
    def scene(name, act=None, clones=1, limit=None):
        with fake_home(hh) as home, gates_open(hh):
            _, base, tree = _test_cache_fixture(home)
            output = tree / "Build" / "Intermediates.noindex"
            blob(output / "XCBuildData" / "build.db")
            made = [upstream_clone(home, tree / "SourcePackages" / "checkouts" / f"dep{i}") for i in range(clones)]
            settle(base, 30)
            with mock.patch.object(hh, "_MAX_NESTED_CLONES", limit or hh._MAX_NESTED_CLONES):
                if act is None:
                    assert _hh261_offered(hh) == [str(output)], name
                    return
                act(made[0])
                settle(base, 30)
                assert hh._clones_allow_intermediates(tree) is False, name
                assert _hh261_offered(hh) == [], name
                report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
            assert report["applied_count"] == 0 and output.is_dir() and made[0].is_dir(), (name, report)

    scene("the control: a clean clone a remote holds")
    scene("a local edit", _hh261_edit)
    scene("skip-worktree", _hh261_skip_worktree)
    scene("assume-unchanged", _hh261_assume_unchanged)
    scene("an untracked file hidden by config", _hh261_hidden_untracked)
    scene("an ignored file", _hh261_ignored)
    scene("the control: two clean clones at a limit of two", clones=2, limit=2)
    scene("two clean clones at a limit of one", lambda _c: None, clones=2, limit=1)


def test_hh261_the_old_clone_proof_reads_history_and_the_git_entry_itself(hh):
    """The checks the other gate or the content walk hides end to end, asked
    of the proof directly.  A clone deeper than the root's own
    SourcePackages/checkouts goes only with every ref a remote holds: a
    stash, a local branch, a local tag or an unpushed commit keeps the
    intermediates (the git-free gate keeps them there too).  A clone
    directly in it may have history no remote holds, as on main since
    HH-257.  A `.git` file at SwiftPM's path is not a clone, even one
    whose git directory elsewhere is clean."""
    def proof(where, act):
        with fake_home(hh) as home, gates_open(hh):
            _, _, tree = _test_cache_fixture(home)
            stores = tree / "SourcePackages" if where == "direct" else \
                tree / "Build" / "Products" / "Debug" / "SourcePackages"
            clone = upstream_clone(home, stores / "checkouts" / "dep")
            act(clone)
            return hh._clones_allow_intermediates(tree)

    assert proof("deeper", lambda _c: None) is True, "the control: a clean deeper clone a remote holds"
    for name, act in (("stash", _hh261_stash), ("local branch", _hh261_local_branch),
                      ("local tag", _hh261_local_tag), ("unpushed commit", _hh261_unpushed)):
        assert proof("deeper", act) is False, name
    assert proof("direct", _hh261_unpushed) is True, "a direct checkout's history, as on main"
    assert proof("direct", _hh261_stash) is True, "a direct checkout's stash, as on main"

    with fake_home(hh) as home, gates_open(hh):
        _, _, tree = _test_cache_fixture(home)
        up = git_repo(home / "upstream" / "dep", ignore="")
        clone = tree / "SourcePackages" / "checkouts" / "dep"
        clone.parent.mkdir(parents=True)
        (home / "elsewhere").mkdir()
        subprocess.run(["/usr/bin/git", "clone", "-q", "--separate-git-dir", str(home / "elsewhere" / "dep.git"),
                        str(up), str(clone)], check=True, capture_output=True)
        assert (clone / ".git").is_file()
        status = subprocess.run(["/usr/bin/git", "-C", str(clone), "status", "--porcelain", "--ignored",
                                 "--untracked-files=all"], capture_output=True, text=True, check=True)
        assert status.stdout == "", "the git directory it names is clean"
        assert hh._clones_allow_intermediates(tree) is False, "a .git file at SwiftPM's path"


def test_test_cache_sweep_covers_the_app_deriveddata_cache(hh):
    """The app's own test-build cache (xcodegen-post's default DerivedData)
    joins the sweep: same shape gates, same pressure line.  17 GB of
    repeated full-suite runs sat idle there while the disk was at 23 GB."""
    with fake_home(hh) as home, gates_open(hh):
        cache_root, base, tree = _test_cache_fixture(home)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 1, report
        assert not base.exists(), "the whole checkout base goes"
        assert cache_root.is_dir(), "the cache folder stays"


def test_test_cache_scan_refuses_content_under_the_cache_root(hh):
    with fake_home(hh) as home, gates_open(hh):
        cache_root, base, tree = _test_cache_fixture(home)
        (tree / "Package.swift").write_text("x", encoding="utf-8")
        settle(base, 30)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert tree.exists(), "content that looks like source keeps the root"
        assert base.exists(), "nothing under the cache root is deleted"
        assert report["applied_count"] == 0, report


def test_test_cache_stray_at_the_base_spares_the_base(hh):
    """A file the checkout's owner dropped beside the build caches is not
    build noise: the DerivedData root still goes, the base stays."""
    with fake_home(hh) as home, gates_open(hh):
        cache_root, base, tree = _test_cache_fixture(home)
        (base / "notes.txt").write_text("mine", encoding="utf-8")
        settle(base, 30)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 1, report
        assert not tree.exists(), "the identified DerivedData root goes"
        assert base.exists(), "the stray keeps the base"


def test_test_cache_flat_base_joins_the_sweep(hh):
    """An explicit -derivedDataPath run writes the DerivedData root at the
    base itself; it is the same positive identification."""
    with fake_home(hh) as home, gates_open(hh):
        cache_root = home / "Library" / "Caches" / "HogHunterDerivedData"
        flat = xcode_tree(home, "hh-dd-flat", root=cache_root)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 1, report
        assert not flat.exists(), "the flat base goes"


def test_test_cache_symlinked_base_is_skipped(hh):
    """A link under the cache is never scoped through its target: the flat
    read refuses links by lstat and the nested read must not follow one."""
    with fake_home(hh) as home, gates_open(hh):
        cache_root = home / "Library" / "Caches" / "HogHunterDerivedData"
        target = home / "elsewhere"
        tree = xcode_tree(home, "HogHunter-gypzzncfdrkbjcaurhenaphjrkpw", root=target)
        blob(target / "SDKStatCaches.noindex" / "pad", 30)
        settle(target, 30)
        base = cache_root / "linked-checkout"
        base.parent.mkdir(parents=True, exist_ok=True)
        base.symlink_to(target)
        assert hh._test_cache_scope(base) is None
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0, report
        assert base.is_symlink() and tree.exists(), "the link and its target stay"


def test_test_cache_base_gate_shrinks_to_the_root(hh):
    """A whitelisted sibling can hold something the root's gates never saw --
    here a nested repository inside Build/ -- and the base-level gate must
    stop the whole-base delete: the root still goes, the base keeps the
    sibling."""
    with fake_home(hh) as home, gates_open(hh):
        cache_root, base, tree = _test_cache_fixture(home)
        blob(base / "Build" / "keep-repo" / "file", 30)
        (base / "Build" / "keep-repo" / ".git").mkdir()
        settle(base, 30)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 1, report
        assert not tree.exists(), "the identified root still goes"
        assert base.exists(), "the sibling keeps the base"


def test_test_cache_base_marker_spares_the_base(hh):
    """A keep marker inside a whitelisted sibling is invisible to the root's
    gates; the base-level gate walks the base and shrinks the delete."""
    with fake_home(hh) as home, gates_open(hh):
        cache_root, base, tree = _test_cache_fixture(home)
        (base / "SDKStatCaches.noindex" / ".janitor-keep").write_text("", encoding="utf-8")
        settle(base, 30)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 1, report
        assert not tree.exists(), "the identified root still goes"
        assert base.exists(), "the marker keeps the base"


def test_the_roots_list_names_the_test_cache(hh):
    with fake_home(hh) as home:
        roots = [(str(r), mode) for r, mode in hh._xcode_scratch_roots()]
    want = (str(home / "Library" / "Caches" / "HogHunterDerivedData"), "test-cache")
    assert want in roots, f"the test cache is one of the sweep roots; got {roots}"


def test_the_roots_list_names_the_seat_staging_folder(hh):
    with fake_home(hh) as home:
        roots = [(str(r), mode) for r, mode in hh._xcode_scratch_roots()]
    want = (str(home / "apps" / "mm-logs" / "dd"), "staged")
    assert want in roots, f"the seat staging folder is one of the sweep roots; got {roots}"


def test_a_seat_staged_derived_data_root_is_deleted(hh):
    with fake_home(hh) as home, gates_open(hh):
        staged = xcode_tree(home, "c171-ios9", root=home / "apps" / "mm-logs" / "dd")
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 1, report
        assert not staged.exists()
        assert (home / "apps" / "mm-logs" / "dd").is_dir(), "only the child goes"


def test_a_seat_staged_root_kept_for_swiftpm_loses_only_its_intermediates(hh):
    with fake_home(hh) as home, gates_open(hh):
        staged = xcode_tree(home, "k4-fix9", root=home / "apps" / "mm-logs" / "dd")
        output = staged / "Build" / "Intermediates.noindex"
        blob(output / "XCBuildData" / "build.db")
        kept, rel = _hh261_put(home, staged / "SourcePackages", "mirror")
        settle(staged, 30)
        found = hh.rule_xcode_scratch()
        assert [c.path for c in found if c.op == "delete"] == [str(output)], found
        row, = (c for c in found if c.path == str(staged))
        assert (row.tier, row.op) == ("ask-first", "report"), row
        assert f"holds a git repository at SourcePackages/{rel}" in row.reason, row
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 1 and not output.exists(), report
        assert kept.is_dir() and (staged / "Build" / "Products").is_dir(), "the SwiftPM stores stay"


def test_hh219_a_derived_data_root_is_deleted(hh):
    with fake_home(hh) as home, gates_open(hh):
        tmp_tree = xcode_tree(home, "hh-push-dd")
        clutch_tree = xcode_tree(home, "Clutch-abc", root=home / ".clutch" / "derived-data")
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 2, report
        assert not tmp_tree.exists() and not clutch_tree.exists()
        assert (home / ".clutch" / "derived-data").is_dir(), "only the child goes"
        assert report["pressure_rules_open_by_rule"] == ["xcode-scratch"]


def test_hh219_a_git_checkout_in_tmp_is_never_deleted(hh):
    with fake_home(hh) as home, gates_open(hh):
        checkout = git_repo(home / "private-tmp" / "hh-verify-1")
        inner = xcode_tree(home, "build-ios", root=checkout)
        settle(checkout, 3)
        shaped = xcode_tree(home, "hh212-candidate-x")
        (shaped / "Build" / "Products" / "clone" / ".git").mkdir(parents=True)
        settle(shaped, 3)
        found = {c.path: c for c in hh.rule_xcode_scratch()}
        assert str(checkout) not in found, "a checkout is not Xcode's shape at all"
        assert (found[str(shaped)].tier, found[str(shaped)].op) == ("ask-first", "report"), found
        assert "holds a git repository at Build/Products/clone/.git" in found[str(shaped)].reason
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 10.0)
        assert report["applied_count"] == 0, report
        assert inner.is_dir() and (checkout / ".git").is_dir() and shaped.is_dir()


def test_hh219_a_symlink_is_never_followed_or_deleted(hh):
    with fake_home(hh) as home, gates_open(hh):
        outside = xcode_tree(home, "dd", root=home / "elsewhere")
        (home / "private-tmp" / "link-dd").symlink_to(outside)
        (home / ".clutch").mkdir()
        (home / ".clutch" / "derived-data").symlink_to(home / "elsewhere")
        assert hh.rule_xcode_scratch() == [], "neither a linked child nor a linked root is walked"
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 10.0)
        assert report["applied_count"] == 0
        assert outside.is_dir() and (home / "private-tmp" / "link-dd").is_symlink()


def test_hh219_a_recently_touched_root_is_not_deleted(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "read_disk_free", return_value=30.0):
        tree = xcode_tree(home)
        # Xcode writes each build's log into Logs/Build, which moves that
        # folder, two levels down.
        (tree / "Logs" / "Build" / "today.xcactivitylog").write_text("x", encoding="utf-8")
        assert "24 hours" in str(hh._xcode_scratch_refusal(tree)), "a log written today"
        settle(tree)
        (tree / "Logs" / "today.txt").write_text("x", encoding="utf-8")
        age(tree / "Logs", 3)
        age(tree, 3)
        assert "24 hours" in str(hh._xcode_scratch_refusal(tree)), "a file two levels down"
        settle(tree)
        age(tree / "Build" / "Intermediates.noindex", 0.5)
        assert "24 hours" in str(hh._xcode_scratch_refusal(tree)), "a folder two levels down"
        settle(tree)
        with mock.patch.object(hh, "changed_age_min", return_value=60.0):
            assert "24 hours" in str(hh._xcode_scratch_refusal(tree)), "moved in an hour ago"
        age(tree / "Logs" / "Build", 0.5)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0 and tree.is_dir()
        row = report["candidates"][0]
        assert row["op"] == "report" and "24 hours" in row["reason"], row


def test_hh219_an_open_file_at_delete_time_blocks_the_delete(hh):
    real_tree_in_use = hh.tree_in_use
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        [c] = hh.rule_xcode_scratch()
        assert c.op == "delete" and c.recheck is not None
        held = str(tree / "Build" / "Products" / "Debug" / "App.app" / "App")
        listings = []

        def fresh_listing():
            listings.append(1)
            hh._OPEN_SNAPSHOT = {"/unrelated/path", held}
            hh._OPEN_INDEX = hh._build_open_index(hh._OPEN_SNAPSHOT)
            hh._OPEN_CWDS = set()
            return hh._OPEN_SNAPSHOT

        with mock.patch.object(hh, "tree_in_use", real_tree_in_use), \
                mock.patch.object(hh, "_load_open_snapshot", side_effect=fresh_listing):
            hh.apply_candidate(c)
        assert listings, "the recheck asked for a listing"
        assert not c.applied and c.refused == "held open" and not c.error, (c.refused, c.error)
        assert tree.is_dir()


def test_hh219_above_60_gb_free_xcode_scratch_deletes_nothing(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        for free in (60.01, 80.0, 200.0):
            report = clean_main(hh, ["--clean", "--json", "--band=full", "--categories=xcode-scratch"], free)
            assert report["applied_count"] == 0 and report["candidates"] == [], (free, report)
            assert "xcode-scratch" not in report["pressure_rules_open_by_rule"]
        scan = clean_main(hh, ["--scan", "--json", "--categories=xcode-scratch"], 80.0)
        assert [c["op"] for c in scan["candidates"]] == ["delete"], "a scan still lists what it would take"
        assert scan["actionable_count"] == 0
        [c] = hh.rule_xcode_scratch()
        with mock.patch.object(hh, "read_disk_free", return_value=61.0):
            hh.apply_candidate(c)
        assert not c.applied and "60 GB line" in c.refused, c.refused
        with mock.patch.object(hh, "read_disk_free", return_value=None):
            [c] = hh.rule_xcode_scratch()
            hh.apply_candidate(c)
        assert not c.applied and "df" in c.refused, "a df that failed is not pressure"
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0, apply_free=70.0)
        assert report["applied_count"] == 0 and report["refused_count"] == 1, "df is read again at the delete"
        assert tree.is_dir()


def test_hh219_at_25_gb_or_less_xcode_scratch_always_runs(hh):
    for free, argv in ((25.0, ["--clean", "--json"]), (10.0, ["--clean", "--json"]),
                       (25.0, ["--clean", "--json", "--band=full"]), (59.9, ["--clean", "--json"])):
        with fake_home(hh) as home, gates_open(hh):
            tree = xcode_tree(home)
            report = clean_main(hh, argv + ["--categories=xcode-scratch"], free)
            assert report["applied_count"] == 1, (free, argv, report)
            assert not tree.exists()


def release_home(home, store=".botfleet", names=None, current=1):
    """Five read-only releases, oldest first, `current` pointing at one."""
    names = names or [f"{i:x}" * 40 for i in range(10, 15)]
    releases = home / store / "releases"
    for days, name in zip((50, 40, 30, 20, 10), names):
        blob(releases / name / "server.js", days, 16 * 1024 * 1024)
        age(releases / name, days)
        os.chmod(releases / name, 0o555)
    (home / store / "current").symlink_to(releases / names[current])
    return releases, names


def unlock_all(path):
    for root, dirs, _files in os.walk(path):
        for d in dirs:
            full = os.path.join(root, d)
            if not os.path.islink(full):
                os.chmod(full, 0o755)


def test_hh219_release_store_keeps_current_and_newest_two(hh):
    for store in hh._RELEASE_STORES:
        with fake_home(hh) as home, gates_open(hh):
            releases, names = release_home(home, store)
            try:
                victims = [p.name for p in hh.release_victims(home / store)]
                assert victims == [names[0], names[2]], (store, victims)
                found = hh.rule_botfleet_releases()
                assert rule_paths(found) == {str(releases / names[0]), str(releases / names[2])}, found
                for c in found:
                    assert (c.tier, c.op) == ("safe", "delete") and c.recheck is not None
                    hh.apply_candidate(c)
                    assert c.applied, (c.path, c.error, c.refused)
                left = sorted(p.name for p in releases.iterdir())
                assert left == sorted([names[1], names[3], names[4]]), left
                report = {c.path for c in hh.rule_ask_first_inventory()}
                assert str(releases / names[1]) not in report, "the current release"
                assert str(releases / names[3]) in report, "a kept release stays on the report"
            finally:
                unlock_all(home)


def test_hh219_release_store_must_read_true(hh):
    with fake_home(hh) as home, gates_open(hh):
        releases, names = release_home(home)
        try:
            (releases / "notes.txt").write_text("x", encoding="utf-8")
            assert hh.release_victims(home / ".botfleet") == [], "a stray file"
            (releases / "notes.txt").unlink()
            (releases / "not-a-sha").mkdir()
            assert hh.release_victims(home / ".botfleet") == [], "a folder that is not a release"
            (releases / "not-a-sha").rmdir()
            (home / ".botfleet" / "current").unlink()
            assert hh.release_victims(home / ".botfleet") == [], "no current link"
            (home / ".botfleet" / "current").symlink_to(home)
            assert hh.release_victims(home / ".botfleet") == [], "current points outside the store"
            (home / ".botfleet" / "current").unlink()
            (home / ".botfleet" / "current").symlink_to(releases / names[1])
            (home / ".local" / "bin").mkdir(parents=True)
            (home / ".local" / "bin" / "bf-pinned").symlink_to(releases / names[0])
            assert [p.name for p in hh.release_victims(home / ".botfleet")] == [names[2]], "a link pins one"
            (home / ".local" / "bin" / "bf-pinned").unlink()
            assert len(hh.release_victims(home / ".botfleet")) == 2, "the control"
            age(releases / names[0], 3)
            with mock.patch.object(hh, "changed_age_min", return_value=60.0):
                assert hh.rule_botfleet_releases() == [], "changed in the last 7 days"
            with mock.patch.object(hh, "tree_in_use", return_value=True):
                assert hh.rule_botfleet_releases() == [], "held open"
            [c] = [c for c in hh.rule_botfleet_releases() if c.path.endswith(names[2])]
            with mock.patch.object(hh, "process_names_path", return_value=True):
                hh.apply_candidate(c)
            assert not c.applied and "names it" in c.refused and (releases / names[2]).is_dir()
        finally:
            unlock_all(home)


def big_row(hh, path, gib, rule="ask-first"):
    return hh.Candidate(rule, path, int(gib * GIB), "x", tier="ask-first", op="report")


def test_hh219_top_report_only_appears_only_under_its_conditions(hh):
    rows = [big_row(hh, f"/r/{i}", 1.5) for i in range(9)]
    rows.append(big_row(hh, "/r/0/inside", 1.4))
    rows.append(hh.Candidate("tool-versions", "/v", 50 * GIB, "x"))
    low = hh.Band(30.0, 95.0, 0.0, 1.0, False)
    top = hh.top_report_only(rows, low)
    assert top is not None and len(top) == 8, top
    assert all(r["rule"] == "ask-first" for r in top), "deletable rows are not report rows"
    assert "/r/0/inside" not in {r["path"] for r in top}, "a row inside another is not counted twice"
    assert [r["bytes"] for r in top] == sorted((r["bytes"] for r in top), reverse=True)
    assert set(top[0]) == {"path", "bytes", "rule"}
    assert hh.top_report_only(rows, hh.Band(40.0, 95.0, 0.0, 1.0, False)) is None, "at 40 GB free"
    assert hh.top_report_only(rows, hh.Band(30.0, 95.0, 0.0, 1.0, False, disk_free_known=False)) is None
    small = [big_row(hh, f"/s/{i}", 1.0) for i in range(10)]
    assert hh.top_report_only(small, low) is None, "10 GB is not more than 10 GB"

    clock = FakeClock()
    _code, quiet, _err = run_main(hh, ["--scan", "--json"], rows, hh.Band(80.0, 50.0, 0.0, 1.0, False), clock)
    assert "top_report_only" not in quiet, "additive: absent when there is nothing to warn about"
    _code, loud, _err = run_main(hh, ["--clean", "--json"], rows, low, clock)
    assert len(loud["top_report_only"]) == 8 and "candidates" in loud and "applied_count" in loud


def test_hh219_the_early_warning_sizes_the_ask_first_trees(hh):
    with fake_home(hh) as home:
        peer_work_home(home)
        blob(home / "BotFleet-migration-backups" / "big.bin", 30)
        backups = str(home / "BotFleet-migration-backups")
        for free, sized in ((80.0, False), (30.0, True)):
            hh.SIZE_ASK_FIRST = False
            with mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
                report = clean_main(hh, ["--scan", "--json", "--categories=ask-first"], free)
            row = next(c for c in report["candidates"] if c["path"] == backups)
            assert (row["bytes"] > 0) == sized, (free, row)
        hh.SIZE_ASK_FIRST = False


# --- review of PR 274 -----------------------------------------------------

def test_pr274_precious_files_deep_in_the_build_output_keep_the_root(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        assert hh._xcode_scratch_refusal(tree) is None, "the control"
        products = tree / "Build" / "Products" / "Release"
        cases = ("AuthKey_TEST.p8", "Shipped.xcarchive/Info.plist", "Shipped.xcarchive/notes.md",
                 "Sub/Dir/cert.p12", "notes.md")
        for rel in cases:
            path = products / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x", encoding="utf-8")
            refusal = hh._xcode_scratch_refusal(tree)
            assert refusal is not None, f"fresh {rel}"
            settle(tree)
            refusal = hh._xcode_scratch_refusal(tree)
            assert refusal is not None and "Products" in refusal, f"old {rel}: {refusal}"
            top = products / Path(rel).parts[0]
            shutil.rmtree(top) if top.is_dir() else top.unlink()
        note = tree / "SourcePackages" / "artifacts" / "dep" / "README.md"
        note.parent.mkdir(parents=True)
        note.write_text("x", encoding="utf-8")
        settle(tree)
        assert "artifacts" in str(hh._xcode_scratch_refusal(tree)), "a note in SwiftPM's artifacts"
        shutil.rmtree(tree / "SourcePackages")
        settle(tree)
        assert hh._xcode_scratch_refusal(tree) is None, "and the clean tree still passes"


def test_pr274_a_fresh_file_anywhere_in_the_tree_keeps_the_root(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "read_disk_free", return_value=30.0):
        tree = xcode_tree(home)
        deep = tree / "Build" / "Intermediates.noindex" / "App.build" / "Release" / "obj.o"
        deep.parent.mkdir(parents=True)
        deep.write_text("x", encoding="utf-8")
        settle(tree)
        os.utime(deep, None)
        assert hh._shallow_newest_age_min(tree) > hh.IDLE_MIN_XCODE_SCRATCH, "the shallow look cannot see it"
        assert "24 hours" in str(hh._xcode_scratch_refusal(tree)), "a file written now at depth 5"


def test_pr274_an_old_fully_idle_root_with_deep_output_is_still_deleted(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        for rel in ("Build/Products/Release/App.app/Contents/MacOS/App",
                    "Build/Intermediates.noindex/App.build/Release/obj.o",
                    "SourcePackages/artifacts/dep/Dep.xcframework/Info.plist"):
            blob(tree / rel, 30, 1024)
        settle(tree, 30)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 1, report
        assert not tree.exists()


def test_pr274_deletes_and_unlocks_stay_on_the_trees_own_volume(hh):
    with fake_home(hh) as home:
        tree = old_tree(home / "tree")
        calls = []
        real = subprocess.run

        def spy(cmd, *a, **kw):
            calls.append(list(cmd))
            return real(cmd, *a, **kw)

        with mock.patch.object(hh.subprocess, "run", side_effect=spy), \
                mock.patch.object(hh, "holds_keep_sentinel", return_value=hh.MarkerVerdict(False, True)):
            freed, err = hh.apply_delete(str(tree), known_bytes=1, unlock=True)
        assert (freed, err) == (1, ""), err
        finds = [c for c in calls if c[0] == "/usr/bin/find"]
        assert len(finds) == 2 and all("-xdev" in c for c in finds), finds
        unlock = finds[0]
        assert unlock[unlock.index("-type") + 1] == "d", "only directories are made writable"
        assert not any(c[0] == "/bin/chmod" for c in calls), "no recursive chmod of files"


def test_pr274_unlocking_a_release_leaves_a_hardlinked_file_alone(hh):
    with fake_home(hh) as home, gates_open(hh):
        releases, names = release_home(home)
        try:
            outside = home / "pnpm-store" / "shared.js"
            outside.parent.mkdir()
            outside.write_text("x", encoding="utf-8")
            os.chmod(outside, 0o444)
            victim = releases / names[0]
            os.chmod(victim, 0o755)
            os.link(outside, victim / "shared.js")
            age(victim / "shared.js", 50)
            age(victim, 50)
            os.chmod(victim, 0o555)
            [c] = [c for c in hh.rule_botfleet_releases() if c.path == str(victim)]
            hh.apply_candidate(c)
            assert c.applied, (c.error, c.refused)
            assert not victim.exists()
            assert outside.exists() and (os.stat(outside).st_mode & 0o777) == 0o444, oct(os.stat(outside).st_mode)
        finally:
            unlock_all(home)


def test_pr274_the_same_path_from_two_rules_is_counted_once(hh):
    low = hh.Band(30.0, 95.0, 0.0, 1.0, False)
    rows = [big_row(hh, "/same", 6.0, rule="ask-first"), big_row(hh, "/same", 6.5, rule="xcode-scratch")]
    assert hh.top_report_only(rows, low) is None, "12.5 GB counted is really 6.5 GB"
    rows.append(big_row(hh, "/other", 4.0))
    top = hh.top_report_only(rows, low)
    assert top is not None and [r["path"] for r in top] == ["/same", "/other"], top
    assert top[0]["bytes"] == int(6.5 * GIB) and top[0]["rule"] == "xcode-scratch", "the larger row is kept"


# --- second review of PR 274 ----------------------------------------------

def test_pr274_a_precious_file_anywhere_in_the_root_keeps_it(hh):
    """Logs, Intermediates, the indexes and the caches are walked too, not only
    the build output, because the rule deletes on this answer."""
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        assert hh._xcode_scratch_refusal(tree) is None, "the control"
        secret_name = "." + "env"
        for rel in ("Logs/deep/down/key.p12", "Build/Intermediates.noindex/App.build/signing.pem",
                    "ModuleCache.noindex/notes.md", f"CompilationCache.noindex/{secret_name}",
                    "Logs/Build/AuthKey_TEST.p8"):
            path = tree / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x", encoding="utf-8")
            settle(tree)
            assert hh._xcode_scratch_refusal(tree) is not None, rel
            path.unlink()
        settle(tree)
        assert hh._xcode_scratch_refusal(tree) is None, "and the clean tree still passes"


def test_pr274_the_idle_gate_sees_past_4000_files_and_fails_closed(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "read_disk_free", return_value=30.0):
        tree = xcode_tree(home)
        many = tree / "Build" / "Intermediates.noindex" / "App.build" / "Objects"
        many.mkdir(parents=True)
        for i in range(4100):
            (many / f"f{i}.o").write_bytes(b"")
        fresh = tree / "Build" / "Intermediates.noindex" / "App.build" / "Release" / "deep" / "obj.o"
        fresh.parent.mkdir(parents=True)
        fresh.write_text("x", encoding="utf-8")
        settle(tree)
        assert hh._xcode_scratch_refusal(tree) is None, "the control, all old"
        os.utime(fresh, None)
        assert hh._shallow_newest_age_min(tree) > hh.IDLE_MIN_XCODE_SCRATCH
        assert "24 hours" in str(hh._xcode_scratch_refusal(tree)), "one fresh file among 4100"
        settle(tree)
        with mock.patch.object(hh, "_MAX_WALK_ENTRIES", 50):
            assert hh._deep_newest_age_min(tree) == 0.0, "a capped walk reads as just now"
        with mock.patch.object(hh, "probe_timeout", return_value=-1.0):
            assert hh._deep_newest_age_min(tree) == 0.0, "no time left reads as just now"


def test_pr274_a_truncated_xml_info_plist_is_a_refusal_not_a_crash(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home)
        (tree / "info.plist").write_text(INFO_PLIST[:len(INFO_PLIST) // 2], encoding="utf-8")
        settle(tree)
        assert "info.plist" in str(hh._xcode_scratch_refusal(tree))
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0 and tree.is_dir(), report


def test_pr274_a_clean_run_under_the_warning_line_walks_the_report_rules(hh):
    """top_report_only reads the stale-build-output rows, so a clean run under
    40 GB free must not skip that walk."""
    with fake_home(hh):
        for free, skipped in ((80.0, True), (30.0, False)):
            with mock.patch.object(hh, "scan", return_value=[]) as scan:
                clean_main(hh, ["--clean", "--json"], free)
            skip = scan.call_args.kwargs["skip"]
            assert bool(hh.REPORT_ONLY_WALK_RULES & skip) == skipped, (free, skip)
        hh.SIZE_ASK_FIRST = False


def _staged_fixture(hh):
    """A fake DARWIN_USER_TEMP_DIR layout: .../<uuid>/T beside .../<uuid>/X."""
    home = Path(os.path.realpath(tempfile.mkdtemp(prefix="hhclean-staged-")))
    base = home / "0b" / "uuid"
    tdir = base / "T"
    xdir = base / "X"
    tdir.mkdir(parents=True)
    xdir.mkdir()
    return home, tdir, xdir


def _age(path, hours):
    old = time.time() - hours * 3600
    os.utime(path, (old, old))


def test_temp_staged_offers_idle_owned_entries(hh):
    home, tdir, xdir = _staged_fixture(hh)
    try:
        stale = xdir / "29E28E95-dead-beef"
        stale.mkdir()
        f = stale / "payload.bin"
        f.write_bytes(b"x" * 1024)
        _age(f, 5); _age(stale, 5)
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            cands = hh.rule_temp_staged()
        assert [c.path for c in cands] == [str(stale)], cands
        assert all(c.tier == "semi-safe" and c.category == "temp-staged" for c in cands)
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_temp_staged_refuses_a_symlinked_or_foreign_stage(hh):
    home, tdir, xdir = _staged_fixture(hh)
    try:
        real = home / "elsewhere"
        real.mkdir()
        link = xdir.parent / "X2"
        xdir.rename(link)
        xdir.symlink_to(link)
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"):
            assert hh.rule_temp_staged() == []
        xdir.unlink()
        link.rename(xdir)
        entry = xdir / "stale"
        entry.mkdir()
        _age(entry, 5)
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh.os, "getuid", return_value=os.getuid() + 1):
            assert hh.rule_temp_staged() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_temp_staged_skips_fresh_handled_sentinel_and_symlink_entries(hh):
    home, tdir, xdir = _staged_fixture(hh)
    try:
        fresh = xdir / "fresh"
        fresh.mkdir()
        ff = fresh / "in-flight.tmp"
        ff.write_bytes(b"y" * 64)          # written now: inside the idle window
        stale = xdir / "stale"
        stale.mkdir()
        sf = stale / "old.bin"
        sf.write_bytes(b"z" * 64)
        _age(sf, 5); _age(stale, 5)
        kept = xdir / "kept"
        kept.mkdir()
        (kept / ".janitor-keep").write_text("keep")
        _age(kept, 5)
        victim = xdir / "victim-dir"
        victim.mkdir()
        _age(victim, 5)
        link = xdir / "a-link"
        link.symlink_to(victim)
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            paths = [c.path for c in hh.rule_temp_staged()]
        assert str(stale) in paths and str(victim) in paths, paths
        for refused in (fresh, kept, link):
            assert str(refused) not in paths, (refused, paths)
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh, "open_handles", return_value=1), \
                mock.patch.object(hh, "proc_count", return_value=0):
            assert hh.rule_temp_staged() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_ask_first_reports_the_trash_without_applying_it(hh):
    with fake_home(hh) as home:
        trash = home / ".Trash"
        trash.mkdir()
        (trash / "junk.app").write_bytes(b"x" * 64)
        cands = hh.rule_ask_first_inventory()
    rows = [c for c in cands if c.path == str(trash)]
    assert len(rows) == 1, cands
    assert rows[0].tier == "ask-first" and rows[0].op == "report", rows[0]


def _snap_run(list_out):
    def fake_run(cmd, **kw):
        if "listlocalsnapshots" in cmd:
            return list_out
        return ""
    return fake_run


def _snap_full(dest_out="", dest_err="", dest_rc=0):
    def fake_full(cmd, **kw):
        if "destinationinfo" in cmd:
            return dest_out, dest_err, dest_rc
        return "", "", 0
    return fake_full


def test_snapshots_report_a_broken_destination_but_still_keep_the_newest(hh):
    listed = ("com.apple.TimeMachine.2026-11-13-040000.local\n"
              "com.apple.TimeMachine.2026-11-14-180602.local\n")
    # tmutil prints the mount failure to stderr and exits non-zero.
    with mock.patch.object(hh, "_run", side_effect=_snap_run(listed)), \
            mock.patch.object(hh, "_run_full", side_effect=_snap_full(
                dest_err="Failed to mount backup destination, error: boop\n", dest_rc=1)):
        cands = hh.rule_snapshots()
    deletes = [c for c in cands if c.op == "snapshot-delete"]
    assert [c.path for c in deletes] == ["apfs-snapshot:com.apple.TimeMachine.2026-11-13-040000.local"], deletes
    diag = [c for c in cands if c.path == "tm-destination:unreachable"]
    assert len(diag) == 1 and diag[0].tier == "ask-first" and diag[0].op == "report", cands


def test_snapshots_no_diagnostic_when_the_destination_is_healthy(hh):
    listed = ("com.apple.TimeMachine.2026-11-13-040000.local\n"
              "com.apple.TimeMachine.2026-11-14-180602.local\n")
    healthy = "==================================================\nName: Backups\nKind: Local\nID: 1234\n"
    with mock.patch.object(hh, "_run", side_effect=_snap_run(listed)), \
            mock.patch.object(hh, "_run_full", side_effect=_snap_full(dest_out=healthy)):
        cands = hh.rule_snapshots()
    assert [c.path for c in cands] == ["apfs-snapshot:com.apple.TimeMachine.2026-11-13-040000.local"], cands


def test_snapshots_diagnostic_when_no_destination_is_configured(hh):
    listed = "com.apple.TimeMachine.2026-11-14-180602.local\n"
    with mock.patch.object(hh, "_run", side_effect=_snap_run(listed)), \
            mock.patch.object(hh, "_run_full", side_effect=_snap_full(
                dest_out="No destinations configured\n")):
        cands = hh.rule_snapshots()
    assert [c.path for c in cands] == ["tm-destination:absent"], cands
    assert cands[0].tier == "ask-first" and cands[0].op == "report"


def test_temp_staged_applies_the_apple_staging_orphan_test(hh):
    home, tdir, xdir = _staged_fixture(hh)
    try:
        live = xdir / "A1000000-live"
        (live / "data").mkdir(parents=True)
        (live / "data" / "chunk.bin").write_bytes(b"x" * 64)
        _age(live / "data" / "chunk.bin", 400); _age(live / "data", 400); _age(live, 400)
        young = xdir / "B2000000-young"
        (young / "data").mkdir(parents=True)
        _age(young / "data", 96); _age(young, 96)
        orphan = xdir / "C3000000-orphan"
        (orphan / "data").mkdir(parents=True)
        _age(orphan / "data", 200); _age(orphan, 200)
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            paths = [c.path for c in hh.rule_temp_staged()]
        assert paths == [str(orphan)], paths
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_temp_staged_skips_a_writer_naming_the_entry(hh):
    home, tdir, xdir = _staged_fixture(hh)
    try:
        stale = xdir / "29E28E95-writer"
        stale.mkdir()
        f = stale / "payload.bin"
        f.write_bytes(b"x" * 64)
        _age(f, 5); _age(stale, 5)
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=2):
            assert hh.rule_temp_staged() == []
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_temp_staged_recheck_reruns_the_gates_before_the_delete(hh):
    home, tdir, xdir = _staged_fixture(hh)
    try:
        stale = xdir / "29E28E95-recheck"
        stale.mkdir()
        f = stale / "payload.bin"
        f.write_bytes(b"x" * 64)
        _age(f, 5); _age(stale, 5)
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            cands = hh.rule_temp_staged()
        assert len(cands) == 1 and cands[0].recheck is not None, cands
        # A fresh file lands after the scan: the recheck must refuse.
        (stale / "late.bin").write_bytes(b"y" * 16)
        with mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            refusal = cands[0].recheck()
        assert refusal, "recheck must refuse a freshened entry"
        # Once everything ages out again the recheck passes.
        _age(stale / "late.bin", 5); _age(stale, 5)
        with mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            assert cands[0].recheck() is None
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_temp_staged_refuses_a_nested_keep_marker(hh):
    home, tdir, xdir = _staged_fixture(hh)
    try:
        stale = xdir / "29E28E95-marked"
        (stale / "deep" / "deeper").mkdir(parents=True)
        f = stale / "deep" / "deeper" / "payload.bin"
        f.write_bytes(b"x" * 64)
        marker = stale / "deep" / ".janitor-keep"
        marker.write_text("keep")
        # The marker must be aged too: a fresh one trips the idle gate first
        # and this test would pass without ever reaching the marker probe.
        _age(f, 5); _age(marker, 5)
        _age(stale / "deep" / "deeper", 5); _age(stale / "deep", 5); _age(stale, 5)
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            assert hh.rule_temp_staged() == []
        # Control: the same idle tree WITHOUT the marker is offered, so the
        # refusal above really comes from the nested-marker gate.
        marker.unlink()
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0):
            assert [c.path for c in hh.rule_temp_staged()] == [str(stale)]
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_temp_staged_confirms_idle_with_the_uncapped_probe(hh):
    home, tdir, xdir = _staged_fixture(hh)
    try:
        stale = xdir / "29E28E95-capped"
        stale.mkdir()
        f = stale / "payload.bin"
        f.write_bytes(b"x" * 64)
        _age(f, 5); _age(stale, 5)
        # A recent write hidden past the capped walk: the probe says touched.
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0), \
                mock.patch.object(hh, "touched_since", return_value=True):
            assert hh.rule_temp_staged() == []
        # A failed probe fails closed the same way; touched_since already
        # returns True on failure, so both shapes are the True above.  With a
        # quiet probe the entry is offered.
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", return_value=0), \
                mock.patch.object(hh, "touched_since", return_value=False):
            assert [c.path for c in hh.rule_temp_staged()] == [str(stale)]
    finally:
        shutil.rmtree(home, ignore_errors=True)


def test_temp_staged_escapes_the_writer_pattern(hh):
    home, tdir, xdir = _staged_fixture(hh)
    try:
        odd = xdir / "stale(1).tmp+[v2]"
        odd.mkdir()
        f = odd / "payload.bin"
        f.write_bytes(b"x" * 64)
        _age(f, 5); _age(odd, 5)
        seen = []
        def fake_proc_count(pattern):
            seen.append(pattern)
            return 0
        with mock.patch.object(hh, "_run", return_value=str(tdir) + "\n"), \
                mock.patch.object(hh, "open_handles", return_value=0), \
                mock.patch.object(hh, "proc_count", side_effect=fake_proc_count):
            cands = hh.rule_temp_staged()
        assert [c.path for c in cands] == [str(odd)], cands
        assert seen, "writer check must run"
        import re as _re
        assert all(p == _re.sub(r"([.\[\]()*+?{}|^$\\])", r"\\\1", "stale(1).tmp+[v2]") for p in seen), seen
    finally:
        shutil.rmtree(home, ignore_errors=True)


def _cursor_rules(hh, names, clock=None, slow=None):
    """Point RULES at stub rules and return the list that records the order."""
    called = []

    def make(name):
        def rule():
            called.append(name)
            if slow == name and clock is not None:
                clock.now += 8.0   # past the scan's 6 s share, short of a 10 s run budget
            return []
        return rule

    hh.RULES = {n: (make(n), n) for n in names}
    return called


def test_the_scan_cursor_carries_on_where_the_last_scan_stopped(hh):
    """A truncated scan must not repeat the same prefix for ever.

    The scan walks the rules in a fixed order and the scan's share of the
    budget can run out before the walk finishes.  Without a cursor the rules
    after the cut are never reached, so every run scans the same prefix, finds
    nothing, and reports "nothing reclaimable" while the disk keeps filling.
    That is the livelock.  The cursor makes the next run carry on from the
    rule that did not run, so the rules rotate instead of repeating.
    """
    home = Path(tempfile.mkdtemp(prefix="hoghunter-cursor-"))
    original_rules = hh.RULES
    original_home = hh.HOME
    try:
        hh.HOME = home
        clock = FakeClock()
        called = _cursor_rules(hh, ["slow", "later"], clock=clock, slow="slow")

        out, err = io.StringIO(), io.StringIO()
        with fake_time(hh, clock), \
                mock.patch.object(hh, "read_band", return_value=calm_band(hh)), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            hh.main(["--clean", "--json", "--budget-sec=10"])
        assert called == ["slow"], called
        cursor = hh.scan_cursor_path()
        assert cursor.exists(), "a truncated clean run must remember where it stopped"
        assert json.loads(cursor.read_text())["rule"] == "later", cursor.read_text()

        # The next run starts at the rule that did not run, so "later" is
        # reached instead of the prefix being scanned for a second time.
        called.clear()
        clock.now = 0.0
        out, err = io.StringIO(), io.StringIO()
        with fake_time(hh, clock), \
                mock.patch.object(hh, "read_band", return_value=calm_band(hh)), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            hh.main(["--clean", "--json", "--budget-sec=10"])
        assert called == ["later", "slow"], called
    finally:
        hh.RULES = original_rules
        hh.HOME = original_home
        shutil.rmtree(home, ignore_errors=True)


def test_a_read_only_scan_does_not_move_the_cursor(hh):
    """--scan is read-only, so it must not write the cursor.  A scan that
    changed the state would mean the next clean run started somewhere the
    operator never asked for."""
    home = Path(tempfile.mkdtemp(prefix="hoghunter-cursor-ro-"))
    original_rules = hh.RULES
    original_home = hh.HOME
    try:
        hh.HOME = home
        clock = FakeClock()
        called = _cursor_rules(hh, ["slow", "later"], clock=clock, slow="slow")
        out, err = io.StringIO(), io.StringIO()
        with fake_time(hh, clock), \
                mock.patch.object(hh, "read_band", return_value=calm_band(hh)), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            hh.main(["--scan", "--json", "--budget-sec=10"])
        assert called == ["slow"], called
        assert not hh.scan_cursor_path().exists(), "a read-only scan must not write the cursor"
    finally:
        hh.RULES = original_rules
        hh.HOME = original_home
        shutil.rmtree(home, ignore_errors=True)


def test_a_cursor_naming_a_rule_that_is_gone_is_ignored(hh):
    """A rule that was renamed or removed must not strand the cursor: the
    scan starts at the first rule again rather than never running the rest."""
    home = Path(tempfile.mkdtemp(prefix="hoghunter-cursor-stale-"))
    original_rules = hh.RULES
    original_home = hh.HOME
    try:
        hh.HOME = home
        cursor = hh.scan_cursor_path()
        cursor.parent.mkdir(parents=True, exist_ok=True)
        cursor.write_text(json.dumps({"rule": "a-rule-that-no-longer-exists"}))
        assert hh.read_scan_cursor() is None
    finally:
        hh.RULES = original_rules
        hh.HOME = original_home
        shutil.rmtree(home, ignore_errors=True)


def test_a_run_that_skips_a_rule_does_not_clear_the_cursor(hh):
    """A pass that skipped a rule did not cover it.

    The cursor is only cleared when every rule ran.  Clearing it on a pass
    that skipped a rule would put the rotation back at the start, and the same
    prefix would be scanned again on every run.
    """
    home = Path(tempfile.mkdtemp(prefix="hoghunter-cursor-skip-"))
    original_rules = hh.RULES
    original_home = hh.HOME
    try:
        hh.HOME = home
        cursor = hh.scan_cursor_path()
        cursor.parent.mkdir(parents=True, exist_ok=True)
        cursor.write_text(json.dumps({"rule": "two"}))
        _cursor_rules(hh, ["one", "two"])
        hh.set_budget(600)
        try:
            hh.scan(None, skip={"two"}, advance_cursor=True)
            assert hh.read_scan_cursor() == "two", "a skipped rule must not clear the rotation"
        finally:
            hh.set_budget(0)
    finally:
        hh.RULES = original_rules
        hh.HOME = original_home
        shutil.rmtree(home, ignore_errors=True)


def test_ask_first_still_runs_after_the_rules_that_feed_it(hh):
    """The rules are not independent and the rotation must not break that.

    botfleet-releases and stale-build-output fill the memos that ask-first
    reads, so ask-first has to run after them.  A rotation that put ask-first
    first would have it list the same folder twice.
    """
    home = Path(tempfile.mkdtemp(prefix="hoghunter-cursor-order-"))
    original_rules = hh.RULES
    original_home = hh.HOME
    try:
        hh.HOME = home
        cursor = hh.scan_cursor_path()
        cursor.parent.mkdir(parents=True, exist_ok=True)
        cursor.write_text(json.dumps({"rule": "middle"}))
        called = _cursor_rules(hh, ["middle", "ask-first", "botfleet-releases"])
        hh.set_budget(600)
        try:
            hh.scan(None, advance_cursor=True)
        finally:
            hh.set_budget(0)
        assert called.index("botfleet-releases") < called.index("ask-first"), called
        assert called[-1] == "ask-first", called
    finally:
        hh.RULES = original_rules
        hh.HOME = original_home
        shutil.rmtree(home, ignore_errors=True)


def test_the_budget_running_out_after_the_last_rule_is_not_a_truncated_pass(hh):
    """A pass where the budget runs out after the last rule is complete.

    Nothing was left to scan, so the run is not truncated and the rotation
    starts fresh instead of pointing at a rule that had already run.
    """
    home = Path(tempfile.mkdtemp(prefix="hoghunter-cursor-last-"))
    original_rules = hh.RULES
    original_home = hh.HOME
    try:
        hh.HOME = home
        clock = FakeClock()
        _cursor_rules(hh, ["one", "two"], clock=clock, slow="two")
        hh.set_budget(10)
        try:
            hh.scan(None, advance_cursor=True)
            assert hh._SCAN_BUDGET_EXHAUSTED is False, "the pass was complete, not truncated"
            assert hh.read_scan_cursor() is None, "a complete pass starts the rotation over"
        finally:
            hh.set_budget(0)
    finally:
        hh.RULES = original_rules
        hh.HOME = original_home
        shutil.rmtree(home, ignore_errors=True)


def test_a_skip_for_a_rule_the_pass_never_walked_does_not_block_the_reset(hh):
    """A skip entry for a rule this pass never reached says nothing about
    whether the pass was complete.

    The reset used to test the whole skip set, so an unrelated entry blocked
    it and a stale cursor survived a complete pass.  The next run then
    rotated instead of starting fresh, and repeated rules that had already
    run.
    """
    home = Path(tempfile.mkdtemp(prefix="hoghunter-cursor-unrelated-"))
    original_rules = hh.RULES
    original_home = hh.HOME
    try:
        hh.HOME = home
        cursor = hh.scan_cursor_path()
        cursor.parent.mkdir(parents=True, exist_ok=True)
        cursor.write_text(json.dumps({"rule": "one"}))
        _cursor_rules(hh, ["one", "two"])
        hh.set_budget(600)
        try:
            hh.scan(None, skip={"a-rule-that-is-not-walked"}, advance_cursor=True)
            assert hh.read_scan_cursor() is None, "a complete pass must reset the rotation"
        finally:
            hh.set_budget(0)
    finally:
        hh.RULES = original_rules
        hh.HOME = original_home
        shutil.rmtree(home, ignore_errors=True)


# --- integration-tree build caches (HH-229) -------------------------------

def integration_cache(home, days=30, name="HogHunter"):
    repo = home / "Code" / name
    (repo / ".git").mkdir(parents=True, exist_ok=True)
    sources = repo / "Sources"
    sources.mkdir(parents=True, exist_ok=True)
    (sources / "App.swift").write_text("x", encoding="utf-8")
    (repo / "Package.swift").write_text("// swift-tools-version:5.9", encoding="utf-8")
    build = xcode_tree(home, name="build", days=days, root=repo)
    return repo, build


def test_integration_build_cache_is_swept_and_sources_stay(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo, build = integration_cache(home)
        sources = repo / "Sources"
        sources.mkdir(parents=True, exist_ok=True)
        (sources / "App.swift").write_text("x", encoding="utf-8")

        found = hh.rule_xcode_artifacts()
        assert str(build) in rule_paths(found), "the positively identified cache is the candidate"

        cand = next(c for c in found if c.path == str(build))
        hh.apply_candidate(cand)

        assert not build.exists(), "the cache is reclaimed"
        assert (repo / ".git").is_dir(), "the checkout stays"
        assert (sources / "App.swift").exists(), "sources stay"


def test_integration_build_cache_survives_active_merges(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo, build = integration_cache(home, days=30)
        age(repo / ".git", 0)
        age(repo / "Sources", 0)

        found = hh.rule_xcode_artifacts()
        assert str(build) in rule_paths(found), "an active checkout does not hide an idle cache"


def test_integration_build_cache_needs_the_xcode_shape(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo = home / "Code" / "HogHunter"
        repo.mkdir(parents=True, exist_ok=True)
        build = repo / "build"
        build.mkdir()
        (build / "stuff").write_text("x", encoding="utf-8")
        settle(build, 30)
        assert str(build) not in rule_paths(hh.rule_xcode_artifacts()), \
            "a build/ that is not positively Xcode's stays"


def test_fresh_integration_cache_waits_for_idleness(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "read_disk_free", return_value=30.0):
        repo, build = integration_cache(home, days=0.5)
        assert str(build) not in rule_paths(hh.rule_xcode_artifacts()), \
            "a cache written in the last 24 hours is not spent output"


def test_integration_cache_keeps_markers(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo, build = integration_cache(home)
        marker = build / "Build" / "Products" / hh.KEEP_SENTINEL
        marker.write_text("", encoding="utf-8")
        settle(build, 30)
        assert str(build) not in rule_paths(hh.rule_xcode_artifacts()), \
            "a keep marker anywhere in the cache keeps the whole cache"


def test_the_probes_answer_without_bsd_quit(hh):
    """GNU find (Linux CI) refuses -quit outright, so the marker probe and the
    touched probe must answer identically without it -- this is the exact
    failure the first CI run caught on this branch."""
    with fake_home(hh) as home, gates_open(hh):
        repo, build = integration_cache(home)
        deep = build / "Build" / "Intermediates.noindex" / "deep"
        deep.mkdir(parents=True, exist_ok=True)
        (deep / hh.KEEP_SENTINEL).write_text("", encoding="utf-8")
        _, quiet = integration_cache(home, name="OtherApp")
        with mock.patch.object(hh, "FIND_QUIT", ()):
            verdict = hh.holds_keep_sentinel(str(build), 30.0)
            assert verdict.found and verdict.known, "the deep marker is found without -quit"
            assert not hh.touched_since(str(quiet), 1.0), "a quiet tree reads as idle without -quit"
            (quiet / "fresh.o").write_text("x", encoding="utf-8")
            assert hh.touched_since(str(quiet), 1.0), "a fresh file reads as touched without -quit"


def test_integration_cache_respects_the_pressure_line(hh):
    """The pool rides the xcode-scratch category, so the 60 GB line gates the
    scan, the clean, and the df re-read at the delete exactly as the review
    round demanded."""
    with fake_home(hh) as home, gates_open(hh):
        repo, build = integration_cache(home)
        for free in (60.01, 80.0, 200.0):
            report = clean_main(hh, ["--clean", "--json", "--band=full", "--categories=xcode-artifacts"], free)
            assert report["applied_count"] == 0 and build.exists(), (free, report["applied_count"])
        scan = clean_main(hh, ["--scan", "--json", "--categories=xcode-artifacts"], 80.0)
        assert [c["op"] for c in scan["candidates"]] == ["delete"], "a scan still lists what it would take"
        assert scan["actionable_count"] == 0
        [cand] = [c for c in hh.rule_xcode_artifacts() if c.path == str(build)]
        with mock.patch.object(hh, "read_disk_free", return_value=61.0):
            hh.apply_candidate(cand)
        assert build.exists(), "the df re-read at the delete still applies the line"
        with mock.patch.object(hh, "read_disk_free", return_value=10.0):
            hh.apply_candidate(cand)
        assert not build.exists(), "at or under the line it deletes"


def test_integration_cache_recheck_reruns_the_gates(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo, build = integration_cache(home)
        [cand] = [c for c in hh.rule_xcode_artifacts() if c.path == str(build)]
        (build / hh.KEEP_SENTINEL).write_text("", encoding="utf-8")
        hh.apply_candidate(cand)
        assert build.exists(), "a marker placed after the scan keeps the cache"


def test_integration_cache_refuses_precious_and_nested_state(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo, build = integration_cache(home)
        products = build / "Build" / "Products"
        (products / "clone").mkdir(parents=True, exist_ok=True)
        (products / "clone" / ".git").mkdir(parents=True, exist_ok=True)
        assert str(build) not in rule_paths(hh.rule_xcode_artifacts()), \
            "a repository nested in the products keeps the cache"
        shutil.rmtree(products / "clone")
        (products / "release-key.p12").write_bytes(b"x")
        settle(build, 30)
        assert str(build) not in rule_paths(hh.rule_xcode_artifacts()), \
            "a signing key anywhere in the cache keeps it"
        (products / "release-key.p12").unlink()
        settle(build, 30)
        assert str(build) in rule_paths(hh.rule_xcode_artifacts()), \
            "with the key gone the cache is a candidate again"


def test_integration_pool_skips_a_symlinked_checkout(hh):
    with fake_home(hh) as home, gates_open(hh):
        repo, build = integration_cache(home)
        target = home / "elsewhere"
        target.mkdir(parents=True, exist_ok=True)
        shutil.move(str(repo), str(target / "Repo"))
        link = home / "Code" / "Linked"
        link.symlink_to(target / "Repo", target_is_directory=True)
        assert str(link / "build") not in rule_paths(hh.rule_xcode_artifacts()), \
            "a checkout reached through a symlink is never named"


def test_tmp_large_trees_reports_big_trees_of_any_name(hh):
    with fake_home(hh) as home, gates_open(hh):
        scratch = home / "private-tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        tree = scratch / "mm-dd-p3s3"
        blob(tree / "payload.bin", 30)
        blob(scratch / "small" / "tiny.bin", 0, size=1024)
        settle(tree, 30)
        with mock.patch.object(hh, "XCODE_SCRATCH_ROOT", scratch), \
                mock.patch.object(hh, "TMP_LARGE_TREE_BYTES", 64 * 1024 * 1024):
            found = {c.path: c for c in hh.rule_tmp_large_trees()}
        assert str(tree) in found, "a big seat scratch tree is surfaced"
        row = found[str(tree)]
        assert row.op == "report" and row.tier == "ask-first", "report only, ask-first"
        assert str(scratch / "small") not in found, "a small tree is not surfaced"


def test_tmp_large_trees_surfaces_keep_marker_and_skips_symlinks(hh):
    with fake_home(hh) as home, gates_open(hh):
        scratch = home / "private-tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        marked = scratch / "keepme"
        blob(marked / "data.bin", 30)
        (marked / hh.KEEP_SENTINEL).write_text("", encoding="utf-8")
        settle(marked, 30)
        real = scratch / "realtree"
        blob(real / "data.bin", 30)
        settle(real, 30)
        (scratch / "link").symlink_to(real, target_is_directory=True)
        with mock.patch.object(hh, "XCODE_SCRATCH_ROOT", scratch), \
                mock.patch.object(hh, "TMP_LARGE_TREE_BYTES", 64 * 1024 * 1024):
            found = {c.path: c for c in hh.rule_tmp_large_trees()}
        assert str(marked) in found, "a marked tree is still surfaced"
        assert "marker" in found[str(marked)].reason, "the row says it carries a keep marker"
        assert not any(c.path.endswith("/link") for c in found.values()), "a symlink is never named"


def test_tmp_large_trees_leaves_candidate_names_to_tmp_build_trees(hh):
    with fake_home(hh) as home, gates_open(hh):
        scratch = home / "private-tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        tree = scratch / "feature-rebase"
        blob(tree / "payload.bin", 30)
        settle(tree, 30)
        with mock.patch.object(hh, "XCODE_SCRATCH_ROOT", scratch), \
                mock.patch.object(hh, "TMP_LARGE_TREE_BYTES", 64 * 1024 * 1024):
            found = {c.path for c in hh.rule_tmp_large_trees()}
        assert str(tree) not in found, "tmp-build-trees owns candidate and rebase names"


def test_tmp_large_trees_phrases_a_fresh_tree_honestly(hh):
    with fake_home(hh) as home, gates_open(hh):
        scratch = home / "private-tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        tree = scratch / "hot-scratch"
        blob(tree / "payload.bin", 30)
        (tree / "fresh.bin").write_text("x", encoding="utf-8")
        with mock.patch.object(hh, "XCODE_SCRATCH_ROOT", scratch), \
                mock.patch.object(hh, "TMP_LARGE_TREE_BYTES", 64 * 1024 * 1024):
            found = {c.path: c for c in hh.rule_tmp_large_trees()}
        row = found[str(tree)]
        assert "newest write 0 min ago" in row.reason, \
            "a fresh file the capped walk sees is phrased as measured age"


def test_tmp_large_trees_phrases_an_ambiguous_probe_honestly(hh):
    """A capped walk that reads old plus an unbounded find that says touched
    is ambiguous -- a fresh file past the cap and a failed probe look the
    same -- so the row says the tree could not be proven quiet instead of
    asserting a write age nobody measured."""
    with fake_home(hh) as home, gates_open(hh):
        scratch = home / "private-tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        tree = scratch / "quiet-looking"
        blob(tree / "payload.bin", 30)
        (tree / "fresh.bin").write_text("x", encoding="utf-8")
        with mock.patch.object(hh, "XCODE_SCRATCH_ROOT", scratch), \
                mock.patch.object(hh, "TMP_LARGE_TREE_BYTES", 64 * 1024 * 1024), \
                mock.patch.object(hh, "newest_file_age_min", return_value=3000.0):
            found = {c.path: c for c in hh.rule_tmp_large_trees()}
        assert "could not prove the tree quiet" in found[str(tree)].reason, \
            "an ambiguous probe is never phrased as a measured write age"


def test_tmp_large_trees_reports_an_unproven_probe_honestly(hh):
    with fake_home(hh) as home, gates_open(hh):
        scratch = home / "private-tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        tree = scratch / "unprovable"
        blob(tree / "payload.bin", 30)
        with mock.patch.object(hh, "XCODE_SCRATCH_ROOT", scratch), \
                mock.patch.object(hh, "TMP_LARGE_TREE_BYTES", 64 * 1024 * 1024), \
                mock.patch.object(hh, "newest_file_age_min", return_value=3000.0), \
                mock.patch.object(hh, "touched_since", return_value=True):
            found = {c.path: c for c in hh.rule_tmp_large_trees()}
        assert "could not prove the tree quiet" in found[str(tree)].reason, \
            "a failed probe is never phrased as a measured write age"


def test_tmp_large_trees_states_measured_age_inside_the_probe_window(hh):
    with fake_home(hh) as home, gates_open(hh):
        scratch = home / "private-tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        tree = scratch / "hours-old"
        blob(tree / "payload.bin", 30)
        with mock.patch.object(hh, "XCODE_SCRATCH_ROOT", scratch), \
                mock.patch.object(hh, "TMP_LARGE_TREE_BYTES", 64 * 1024 * 1024), \
                mock.patch.object(hh, "newest_file_age_min", return_value=300.0), \
                mock.patch.object(hh, "touched_since", return_value=True):
            found = {c.path: c for c in hh.rule_tmp_large_trees()}
        row = found[str(tree)]
        assert "newest write 5.0 h ago" in row.reason, \
            "a measured age inside the 24 h window needs no probe phrase"


def test_tmp_large_trees_respects_the_rule_deadline(hh):
    with fake_home(hh) as home, gates_open(hh):
        scratch = home / "private-tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        for n in range(3):
            blob(scratch / f"tree{n}" / "data.bin", 30)
        with mock.patch.object(hh, "XCODE_SCRATCH_ROOT", scratch), \
                mock.patch.object(hh, "TMP_LARGE_TREE_BYTES", 64 * 1024 * 1024), \
                mock.patch.object(hh, "rule_out_of_time", return_value=True):
            found = hh.rule_tmp_large_trees()
        assert found == [], "a spent rule deadline reports nothing further"
def test_dev_caches_includes_puppeteer_and_dot_cache_playwright(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "open_handles", return_value=0):
        pup = home / ".cache" / "puppeteer"
        pw = home / ".cache" / "ms-playwright"
        for d in (pup, pw):
            d.mkdir(parents=True)
            f = d / "chromium.bin"
            f.write_bytes(b"x" * (9 * 1024 * 1024))
            settle(f)
            settle(d)
        paths = {c.path for c in hh.rule_dev_caches()}
        assert str(pup) in paths and str(pw) in paths, paths


def test_agent_state_prunes_stale_minimax_background_tasks(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "open_handles", return_value=0):
        bg_root = home / ".minimax" / "background-tasks"
        stale = bg_root / "bg_old-task"
        fresh = bg_root / "bg_recent-task"
        kept = bg_root / "bg_kept-task"
        for d in (stale, fresh, kept):
            d.mkdir(parents=True)
            (d / "out.log").write_bytes(b"x" * 1024)
        (kept / ".janitor-keep").write_text("keep")
        old_hours = 4 * 24
        _age(stale / "out.log", old_hours)
        _age(stale, old_hours)
        _age(kept / "out.log", old_hours)
        _age(kept, old_hours)
        paths = {c.path for c in hh.rule_agent_state()}
        assert str(stale) in paths, paths
        assert str(fresh) not in paths, paths
        assert str(kept) not in paths, paths


def test_agent_state_prunes_old_minimax_sqlite_migration_backups(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "open_handles", return_value=0):
        backups = home / ".minimax" / "v2" / "sqlite" / "backups"
        backups.mkdir(parents=True)
        old_bak = backups / "runtime-state-before-v2-migration-123.sqlite"
        fresh_bak = backups / "runtime-state-before-v3-migration-456.sqlite"
        other = backups / "notes.txt"
        for f in (old_bak, fresh_bak, other):
            f.write_bytes(b"x" * (9 * 1024 * 1024))
        _age(old_bak, 8 * 24)
        _age(other, 8 * 24)
        paths = {c.path for c in hh.rule_agent_state()}
        assert str(old_bak) in paths, paths
        assert str(fresh_bak) not in paths, paths
        assert str(other) not in paths, paths
        (backups / hh.KEEP_SENTINEL).write_text("keep", encoding="utf-8")
        assert str(old_bak) not in {c.path for c in hh.rule_agent_state()}


def _zcode_logs(home):
    """Z Code's two log folders in a fake home, with one log of each kind.

    Every file is real bytes, because a candidate is sized by what it costs
    the disk and a sparse file costs nothing."""
    rollout = home / ".zcode" / "cli" / "rollout"
    debug = home / ".zcode" / "cli" / "debug"
    big = b"x" * (9 * 1024 * 1024)
    idle_hours = 2 * 24
    files = {}
    for folder, name, age_hours, payload in (
        (rollout, "model-io-sess_old.jsonl", idle_hours, big),
        (rollout, "model-io-sess_fresh.jsonl", 1, big),
        (rollout, "notes.jsonl", idle_hours, big),
        (rollout, "model-io-sess_small.jsonl", idle_hours, b"x" * 1024),
        (debug, "model-io-sess_devold.jsonl", idle_hours, big),
        (debug, "trace-devold.log", idle_hours, big),
    ):
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / name
        path.write_bytes(payload)
        _age(path, age_hours)
        files[name] = path
    # A link with the recorder's name is not a log: whatever it points at
    # stays, wherever it is.
    elsewhere = home / "elsewhere"
    elsewhere.mkdir()
    (elsewhere / "real.jsonl").write_bytes(big)
    _age(elsewhere / "real.jsonl", idle_hours)
    files["link"] = rollout / "model-io-sess_link.jsonl"
    files["link"].symlink_to(elsewhere / "real.jsonl")
    return rollout, files


def test_agent_state_prunes_idle_zcode_model_io_logs(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "open_handles", return_value=0):
        rollout, files = _zcode_logs(home)
        found = {c.path: c for c in hh.rule_agent_state()}
        paths = set(found)
        assert str(files["model-io-sess_old.jsonl"]) in paths, paths
        # A development build records into cli/debug: the same logs.
        assert str(files["model-io-sess_devold.jsonl"]) in paths, paths
        # The chat that wrote this one an hour ago is still recording.
        assert str(files["model-io-sess_fresh.jsonl"]) not in paths, paths
        # The folder name is not the whole test: only the recorder's files.
        assert str(files["notes.jsonl"]) not in paths, paths
        assert str(files["trace-devold.log"]) not in paths, paths
        assert str(files["model-io-sess_small.jsonl"]) not in paths, paths
        assert str(files["link"]) not in paths, paths
        assert str(rollout) not in paths, "the folder itself is never a candidate"
        row = found[str(files["model-io-sess_old.jsonl"])]
        assert row.category == "agent-state" and row.tier == "safe" and row.op == "delete"
        assert "Z Code model-io" in row.reason, row.reason
        (rollout / hh.KEEP_SENTINEL).write_text("keep", encoding="utf-8")
        after = {c.path for c in hh.rule_agent_state()}
        assert str(files["model-io-sess_old.jsonl"]) not in after, after
        # The marker protects its folder, not the other one.
        assert str(files["model-io-sess_devold.jsonl"]) in after, after


def test_agent_state_leaves_a_zcode_model_io_log_that_is_held_open(hh):
    with fake_home(hh) as home, gates_open(hh):
        _rollout, files = _zcode_logs(home)
        with mock.patch.object(hh, "open_handles", return_value=1):
            paths = {c.path for c in hh.rule_agent_state()}
        assert str(files["model-io-sess_old.jsonl"]) not in paths, paths
        assert str(files["model-io-sess_devold.jsonl"]) not in paths, paths


def test_zcode_model_io_recheck_refuses_a_log_that_changed_since_the_scan(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "open_handles", return_value=0):
        _rollout, files = _zcode_logs(home)
        log = files["model-io-sess_old.jsonl"]
        row = {c.path: c for c in hh.rule_agent_state()}[str(log)]
        assert row.recheck() is None
        # Written since the scan: a chat came back to it.
        _age(log, 0)
        assert row.recheck() == "the log was written since the scan"
        _age(log, 2 * 24)
        # Opened since the scan.
        with mock.patch.object(hh, "open_handles", return_value=1):
            assert row.recheck() == "the log is held open"
        # The name now holds another file.  It is made beside the log and
        # moved over it, so it cannot reuse the inode the log just freed.
        other = log.with_name("replacement.jsonl")
        other.write_bytes(b"y" * (9 * 1024 * 1024))
        _age(other, 2 * 24)
        os.replace(other, log)
        assert row.recheck() == "the path now holds something else"


def test_xcode_scratch_tightens_idle_window_under_critical_disk_pressure(hh):
    with fake_home(hh) as home, gates_open(hh):
        tree = xcode_tree(home, days=4.0 / 24.0)
        with mock.patch.object(hh, "read_disk_free", return_value=30.0):
            refusal = hh._xcode_scratch_refusal(tree)
            assert refusal is not None and "24 hours" in refusal, refusal
        with mock.patch.object(hh, "read_disk_free", return_value=20.0):
            assert hh._xcode_scratch_refusal(tree) is None
        with mock.patch.object(hh, "read_disk_free", return_value=None):
            refusal = hh._xcode_scratch_refusal(tree)
            assert refusal is not None and "24 hours" in refusal, refusal


def test_agent_state_prunes_idle_muse_worktree_next_cache(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "open_handles", return_value=0), \
            mock.patch.object(hh, "read_disk_free", return_value=20.0):
        wt_root = home / "Code" / "Socratic-Trade" / ".muse" / "worktrees"
        stale_wt = wt_root / "subagent-v2-stale"
        fresh_wt = wt_root / "subagent-v2-fresh"
        kept_wt = wt_root / "subagent-v2-kept"
        busy_wt = wt_root / "subagent-v2-busy"
        sym_wt = wt_root / "subagent-v2-sym"
        elsewhere = home / "elsewhere-next"
        elsewhere.mkdir(parents=True)
        (elsewhere / "bundle.bin").write_bytes(b"x" * (9 * 1024 * 1024))
        for wt in (stale_wt, fresh_wt, kept_wt, busy_wt):
            nd = wt / ".next"
            nd.mkdir(parents=True)
            (nd / "cache.bin").write_bytes(b"x" * (9 * 1024 * 1024))
            (wt / "src").mkdir(parents=True)
            (wt / "src" / "index.ts").write_text("export {};\n", encoding="utf-8")
        sym_wt.mkdir(parents=True)
        (sym_wt / ".next").symlink_to(elsewhere)
        (kept_wt / ".next" / hh.KEEP_SENTINEL).write_text("keep", encoding="utf-8")
        for wt in (stale_wt, kept_wt, busy_wt):
            _age(wt / ".next" / "cache.bin", 5)
            _age(wt / ".next", 5)
        _age(kept_wt / ".next" / hh.KEEP_SENTINEL, 5)

        def fake_cwd(path):
            return path == str(busy_wt)

        with mock.patch.object(hh, "repo_has_process_cwd", side_effect=fake_cwd):
            assert hh.is_forbidden(str(stale_wt))
            assert not hh.is_forbidden(str(stale_wt / ".next"))
            cands = hh.rule_agent_state()
            paths = {c.path for c in cands}
        assert str(stale_wt / ".next") in paths, paths
        assert str(fresh_wt / ".next") not in paths, paths
        assert str(kept_wt / ".next") not in paths, paths
        assert str(busy_wt / ".next") not in paths, paths
        assert str(sym_wt / ".next") not in paths, paths
        cand = next(c for c in cands if c.path == str(stale_wt / ".next"))
        assert cand.recheck is not None
        (stale_wt / ".next" / "fresh.bin").write_bytes(b"x")
        assert cand.recheck() is not None, "recheck must block delete if cache became active"


DOCKER_DF = """TYPE            TOTAL     ACTIVE    SIZE      RECLAIMABLE
Images          12        2         9.1GB     3.62GB (39%)
Containers      3         0         1.39GB    1.39GB (100%)
Local Volumes   4         0         1.79GB    1.79GB (100%)
Build Cache     40        0         {cache}
"""


def _docker_stub(df, dangling="", running=""):
    calls = []

    def fake_run(cmd, timeout=20):
        calls.append(list(cmd))
        if cmd[:3] == ["docker", "system", "df"]:
            return df
        if cmd[:3] == ["docker", "image", "ls"]:
            return dangling
        return ""

    def fake_run_full(cmd, timeout=20):
        calls.append(list(cmd))
        return running, "", 0

    return calls, fake_run, fake_run_full


def test_docker_rule_never_prunes_containers_or_volumes(hh):
    """A safe-tier rule runs unattended: stopped containers hold work in their writable layer and volumes hold data,
    so the candidate and the commands it runs name only the build cache and dangling images."""
    calls, fake_run, fake_run_full = _docker_stub(DOCKER_DF.format(cache="2.5GB"))
    with mock.patch.object(shutil, "which", return_value="/usr/local/bin/docker"), \
            mock.patch.object(hh, "proc_count", return_value=0), \
            mock.patch.object(hh, "_run", side_effect=fake_run), \
            mock.patch.object(hh, "_run_full", side_effect=fake_run_full):
        cands = hh.rule_docker()
        assert len(cands) == 1 and cands[0].op == "docker-prune-cache", cands
        assert "volume" in cands[0].detail and "never touched" in cands[0].detail
        hh.apply_candidate(cands[0])
    issued = [" ".join(c) for c in calls]
    assert "docker builder prune --force" in issued, issued
    assert "docker image prune --force" in issued, issued
    for line in issued:
        assert " volume " not in f" {line} " and "system prune" not in line, line
        assert "container prune" not in line and " -a" not in line and "--all" not in line, line


def test_docker_rule_ignores_reclaimable_volumes_and_containers_alone(hh):
    """Reclaimable stopped containers or volumes are no reason to run: with a zero build cache and no dangling image
    the rule reports nothing, so it never reaches the data-bearing rows."""
    calls, fake_run, fake_run_full = _docker_stub(DOCKER_DF.format(cache="0B"))
    with mock.patch.object(shutil, "which", return_value="/usr/local/bin/docker"), \
            mock.patch.object(hh, "proc_count", return_value=0), \
            mock.patch.object(hh, "_run", side_effect=fake_run):
        assert hh.rule_docker() == []
    _c, fake_run2, _f = _docker_stub(DOCKER_DF.format(cache="0B"), dangling="sha256:abc\n")
    with mock.patch.object(shutil, "which", return_value="/usr/local/bin/docker"), \
            mock.patch.object(hh, "proc_count", return_value=0), \
            mock.patch.object(hh, "_run", side_effect=fake_run2):
        assert len(hh.rule_docker()) == 1, "a dangling image alone is reclaimable"


def test_docker_apply_stops_when_a_container_is_running(hh):
    calls, fake_run, fake_run_full = _docker_stub(DOCKER_DF.format(cache="2.5GB"), running="abc123\n")
    cand = hh.Candidate(category="docker", path="/x", bytes=0, reason="d", op="docker-prune-cache")
    with mock.patch.object(hh, "_run", side_effect=fake_run), \
            mock.patch.object(hh, "_run_full", side_effect=fake_run_full):
        hh.apply_candidate(cand)
    assert cand.error == "running containers; aborting prune", cand.error
    assert [c for c in calls if "prune" in c] == [], calls


def test_docker_policy_row_matches_the_engine_op(hh):
    import json
    policy = json.loads((ENGINE.parent.parent / "config" / "reclaim-policy.json").read_text())
    rows = [r for group in policy.values() if isinstance(group, list) for r in group
            if isinstance(r, dict) and r.get("name") == "docker"]
    assert len(rows) == 1, rows
    assert rows[0]["op"] == "docker-prune-cache" and rows[0]["tier"] == "safe", rows[0]
    assert "volume" in rows[0]["$rationale"] and "container" in rows[0]["$rationale"]


# --------------------------------------------------------------------------
# HH-258 Part B: the build caches agent verify folders keep one and two levels
# inside themselves in /private/tmp.  The shapes are the ones measured on the
# owner's Mac on 2026-12-03.
# --------------------------------------------------------------------------

CACHEDIR_TAG = ("Signature: 8a477f597d28d172789f06886806bc55\n"
                "# This file is a cache directory tag created by swiftpm.\n")
WORKSPACE_STATE = '{"object": {"artifacts": [], "dependencies": []}, "version": 6}\n'


def verify_folder(home, name="bf2745-ios.Xq3Lp9"):
    """An agent verify folder the way mktemp leaves it, with the agent's own
    sources, log and fixture, which every clean must leave alone."""
    holder = home / "private-tmp" / name
    (holder / "src").mkdir(parents=True)
    (holder / "src" / "main.swift").write_text("print(1)\n", encoding="utf-8")
    (holder / "verify.log").write_text("ok\n", encoding="utf-8")
    (holder / "fixtures").mkdir()
    (holder / "fixtures" / "case.json").write_text("{}\n", encoding="utf-8")
    return holder


def agent_files(holder):
    return [holder / "src" / "main.swift", holder / "verify.log", holder / "fixtures" / "case.json"]


def age_link(link, days):
    """A link's own times.  age_all leaves links alone, and the idle walks read
    a link's own mtime without following it."""
    when = time.time() - days * 24 * 3600
    os.utime(link, (when, when), follow_symlinks=False)


def swiftpm_scratch(home, path, layout="swift-build", clone=False):
    """A SwiftPM scratch path: the cache tag, the workspace state, its two
    stores and build output.  The stores are empty; `clone` puts a clean clone
    in checkouts and its mirror in repositories, either of which keeps a
    nested cache (HH-258).

    `layout` is the build output and the link SwiftPM keeps at the top for it:
    "swift-build" is the shape measured on the owner's Mac 2026-12-03
    (manifest.pif, out/Products/Debug and `debug -> out/Products/Debug`),
    "classic" is `debug -> arm64-apple-macosx/debug` with
    `release -> arm64-apple-macosx/release`, and None leaves no link."""
    path.mkdir(parents=True)
    (path / "CACHEDIR.TAG").write_text(CACHEDIR_TAG, encoding="utf-8")
    (path / "workspace-state.json").write_text(WORKSPACE_STATE, encoding="utf-8")
    (path / ".lock").write_text("", encoding="utf-8")
    (path / "checkouts").mkdir()
    (path / "repositories").mkdir()
    if clone:
        upstream_clone(home, path / "checkouts" / "swift-argument-parser")
        mirror = path / "repositories" / "swift-argument-parser-1a2b3c4d"
        (mirror / "objects").mkdir(parents=True)
        (mirror / "refs").mkdir()
        (mirror / "HEAD").write_text("ref: refs/heads/main\n", encoding="utf-8")
    blob(path / "arm64-apple-macosx" / "debug" / "App", 3)
    links = {}
    if layout == "swift-build":
        (path / "manifest.pif").write_text("{}\n", encoding="utf-8")
        blob(path / "out" / "Products" / "Debug" / "App", 3)
        links = {"debug": "out/Products/Debug"}
    elif layout == "classic":
        blob(path / "arm64-apple-macosx" / "release" / "App", 3)
        links = {"debug": "arm64-apple-macosx/debug", "release": "arm64-apple-macosx/release"}
    for name, target in links.items():
        (path / name).symlink_to(target)
        age_link(path / name, 3)
    return path


def package_clones(home, path, clone=False):
    """What -clonedSourcePackagesDirPath leaves: SwiftPM's stores and nothing
    else.  The stores are empty; `clone` puts a clean clone in checkouts and
    a mirror folder in repositories, either of which keeps it (HH-258)."""
    path.mkdir(parents=True)
    (path / "workspace-state.json").write_text(WORKSPACE_STATE, encoding="utf-8")
    (path / "checkouts").mkdir()
    if clone:
        upstream_clone(home, path / "checkouts" / "swift-collections")
        (path / "repositories" / "swift-collections-0f9e8d7c").mkdir(parents=True)
    blob(path / "artifacts" / "swift-collections" / "Collections.xcframework" / "Collections.bin", 3)
    return path


def nested_caches(home, name="bf2745-ios.Xq3Lp9"):
    """One verify folder holding each kind, one of them two levels down."""
    holder = verify_folder(home, name)
    caches = {
        "derived-data": xcode_tree(home, "XcodeMac", root=holder),
        "deep": xcode_tree(home, "DerivedData", root=holder / "final-preview-5f2a"),
        "swiftpm-scratch": swiftpm_scratch(home, holder / ".build"),
        "source-packages": package_clones(home, holder / "XcodePackages"),
    }
    settle(holder, 3)
    return holder, caches


NESTED_KINDS = {"derived-data": "derived-data", "deep": "derived-data",
                "swiftpm-scratch": "swiftpm-scratch", "source-packages": "source-packages"}


def test_hh258_each_nested_kind_is_found_and_deleted_and_the_agent_files_stay(hh):
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        # The SwiftPM scratch path carries the Swift Build layout's own link,
        # as every real one on the owner's Mac did (owner direction 2026-12-03).
        assert os.readlink(caches["swiftpm-scratch"] / "debug") == "out/Products/Debug"
        for key, path in caches.items():
            assert hh._nested_cache_kind(path) == NESTED_KINDS[key], key
            assert hh._nested_cache_refusal(path, NESTED_KINDS[key]) is None, (key, hh._nested_cache_refusal(path, NESTED_KINDS[key]))
        found = {c.path: c for c in hh.rule_xcode_scratch()}
        assert set(found) == {str(p) for p in caches.values()}, sorted(found)
        for c in found.values():
            assert (c.tier, c.op, c.category) == ("safe", "delete", "xcode-scratch") and c.recheck is not None, c
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 4, report
        assert not any(p.exists() for p in caches.values())
        assert all(f.is_file() for f in agent_files(holder)), "the agent's sources, log and fixture stay"
        assert (holder / "final-preview-5f2a").is_dir(), "only the cache two levels down goes, not its folder"


def test_hh258_nested_caches_wait_for_the_60_gb_line(hh):
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        for free in (60.01, 120.0):
            report = clean_main(hh, ["--clean", "--json", "--band=full", "--categories=xcode-scratch"], free)
            assert report["applied_count"] == 0 and report["candidates"] == [], (free, report)
        scan = clean_main(hh, ["--scan", "--json", "--categories=xcode-scratch"], 80.0)
        assert sorted(c["op"] for c in scan["candidates"]) == ["delete"] * 4, "a scan still lists what it would take"
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0, apply_free=70.0)
        assert report["applied_count"] == 0 and report["refused_count"] == 4, "df is read again at each delete"
        assert all(p.is_dir() for p in caches.values())


def test_hh258_recent_activity_keeps_a_nested_cache(hh):
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "read_disk_free", return_value=30.0):
        holder, caches = nested_caches(home)
        for key, rel in (("derived-data", "Logs/Build/today.xcactivitylog"),
                         ("swiftpm-scratch", "arm64-apple-macosx/debug/today.o"),
                         ("source-packages", "artifacts/swift-collections/today.bin")):
            (caches[key] / rel).write_text("x", encoding="utf-8")
            assert "24 hours" in str(hh._nested_cache_refusal(caches[key], NESTED_KINDS[key])), key
        with mock.patch.object(hh, "changed_age_min", return_value=60.0):
            # The cache's own ctime, not the holding folder's, whose refusal
            # also names 24 hours.
            assert str(hh._nested_cache_refusal(caches["deep"], "derived-data")) == "used in the last 24 hours", \
                "moved in an hour ago"
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 1, report
        assert not caches["deep"].exists(), "the idle one still goes"
        assert all(caches[k].is_dir() for k in ("derived-data", "swiftpm-scratch", "source-packages"))
        rows = [c for c in report["candidates"] if c["op"] == "report"]
        assert len(rows) == 3 and all("24 hours" in c["reason"] for c in rows), rows


def test_hh258_a_keep_marker_on_the_cache_inside_it_or_on_the_folder_that_holds_it(hh):
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        spm = caches["swiftpm-scratch"]
        (spm / hh.KEEP_SENTINEL).write_text("", encoding="utf-8")
        settle(holder, 3)
        assert hh._nested_cache_refusal(spm, "swiftpm-scratch") == "protected"
        (spm / hh.KEEP_SENTINEL).unlink()
        deep = caches["source-packages"] / "artifacts" / "swift-collections" / hh.KEEP_SENTINEL
        deep.write_text("", encoding="utf-8")
        settle(holder, 3)
        assert "marker" in str(hh._nested_cache_refusal(caches["source-packages"], "source-packages"))
        deep.unlink()
        (holder / hh.KEEP_SENTINEL).write_text("", encoding="utf-8")
        settle(holder, 3)
        for key, path in caches.items():
            assert hh._nested_cache_refusal(path, NESTED_KINDS[key]) == "protected", key
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0, report
        assert all(p.is_dir() for p in caches.values())


def test_hh258_an_open_file_check_that_fails_or_finds_a_holder_keeps_a_nested_cache(hh):
    real_tree_in_use, real_cwd = hh.tree_in_use, hh.repo_has_process_cwd
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        spm = caches["swiftpm-scratch"]
        real = (mock.patch.object(hh, "tree_in_use", real_tree_in_use),
                mock.patch.object(hh, "repo_has_process_cwd", real_cwd))
        with real[0], real[1], mock.patch.object(hh, "_load_open_snapshot", return_value=None):
            for key, path in caches.items():
                assert hh._nested_cache_refusal(path, NESTED_KINDS[key]) == "held open", key
            report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0, "an open-file check that did not answer is not an empty room"
        assert all(p.is_dir() for p in caches.values())
        seed_open_snapshot(hh, paths=("/unrelated/path", str(spm / "arm64-apple-macosx" / "debug" / "App")))
        with real[0], real[1]:
            assert hh._nested_cache_refusal(spm, "swiftpm-scratch") == "held open"
        seed_open_snapshot(hh, cwds=(str(spm / "arm64-apple-macosx"),))
        with real[0], real[1]:
            assert hh._nested_cache_refusal(spm, "swiftpm-scratch") == "a process runs from it"
        seed_open_snapshot(hh, cwds=(str(holder),))
        with real[0], real[1]:
            for key, path in caches.items():
                assert hh._nested_cache_refusal(path, NESTED_KINDS[key]) == \
                    "a process runs from the folder that holds it", key
        with mock.patch.object(hh, "process_names_path", side_effect=lambda p: p == holder.name):
            assert "names the folder that holds it" in str(hh._nested_cache_refusal(spm, "swiftpm-scratch")), \
                "a build that spells the folder through /tmp"
        with mock.patch.object(hh, "process_names_path", side_effect=lambda p: p == str(spm)):
            assert hh._nested_cache_refusal(spm, "swiftpm-scratch") == "a running process names it"
        with mock.patch.object(hh, "process_names_path", side_effect=lambda p: p in (".build", "XcodeMac")):
            assert hh._nested_cache_refusal(spm, "swiftpm-scratch") is None, \
                "a nested leaf's bare name is not distinctive, so it is not asked about"


def test_hh258_a_checkout_with_unsaved_work_keeps_its_nested_caches(hh):
    with fake_home(hh) as home, gates_open(hh):
        up = git_repo(home / "upstream" / "verify-app")
        holder = home / "private-tmp" / "jet-codecaps-widget.Ab12Cd"
        subprocess.run(["/usr/bin/git", "clone", "-q", str(up), str(holder)], check=True, capture_output=True)
        spm = swiftpm_scratch(home, holder / ".build")
        settle(holder, 3)
        assert hh._nested_cache_refusal(spm, "swiftpm-scratch") is None, \
            "a clean checkout a remote holds may lose its ignored build cache"
        [c] = hh.rule_xcode_scratch()
        assert c.op == "delete", c
        (holder / "late.txt").write_text("mine", encoding="utf-8")
        hh.apply_candidate(c)
        assert not c.applied and "uncommitted" in c.refused, (c.refused, c.error)
        assert spm.is_dir(), "the recheck asks the checkout again"
        settle(holder, 3)
        [row] = hh.rule_xcode_scratch()
        assert (row.op, row.tier) == ("report", "ask-first") and "uncommitted" in row.reason, row
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0 and spm.is_dir(), report
        (holder / "late.txt").unlink()
        run_git(holder, "commit", "--allow-empty", "-q", "-m", "local only")
        settle(holder, 3)
        assert "no remote holds" in str(hh._nested_cache_refusal(spm, "swiftpm-scratch"))
        # Two levels down, the folder in between can be the checkout.
        outer = verify_folder(home, "botfleet-codex-verify.Zz9Qa1")
        inner = git_repo(outer / "repo")
        spm2 = swiftpm_scratch(home, inner / ".build")
        settle(outer, 3)
        refusal = str(hh._nested_cache_refusal(spm2, "swiftpm-scratch"))
        assert "(repo)" in refusal and "no remote holds" in refusal, refusal
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0 and spm.is_dir() and spm2.is_dir(), report


def test_hh258_any_repository_or_mirror_keeps_a_nested_cache(hh):
    """Three adversarial reviews broke every proof that a clone inside a cache
    holds nothing a rebuild cannot bring back (a push to the in-cache mirror
    and `git gc`, push URLs, insteadOf rules, stale remote-tracking refs,
    loopback spellings, transport helpers), so a nested cache with any git
    repository inside, clean or not, or anything in a `repositories/` store
    stays a report row, and no git command is run to decide it."""
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        spm, pkgs = caches["swiftpm-scratch"], caches["source-packages"]
        upstream_clone(home, spm / "checkouts" / "swift-argument-parser")
        (pkgs / "repositories" / "swift-collections-0f9e8d7c" / "objects").mkdir(parents=True)
        settle(holder, 3)
        assert hh._nested_cache_refusal(spm, "swiftpm-scratch") == \
            "holds a git repository at checkouts/swift-argument-parser/.git"
        assert hh._nested_cache_refusal(pkgs, "source-packages") == "holds a mirror in repositories/"
        # A DerivedData root's SourcePackages, in a verify folder of its own.
        dd = xcode_tree(home, "XcodeSP", root=home / "private-tmp" / "bf2799-sp.Xq3Lp9")
        swiftpm_shared_checkout(home, dd / "SourcePackages")
        assert hh.repository_refusal(dd) == "holds a git repository at SourcePackages/checkouts/Foo/.git"
        shutil.rmtree(dd / "SourcePackages" / "checkouts")
        assert hh.repository_refusal(dd) == \
            "holds a git repository at SourcePackages/repositories/Foo-1a2b3c4d", "the mirror is a bare repository"
        shutil.rmtree(dd / "SourcePackages" / "repositories" / "Foo-1a2b3c4d")
        (dd / "SourcePackages" / "repositories" / "Foo-1a2b3c4d" / "objects").mkdir(parents=True)
        assert hh.repository_refusal(dd) == "holds a mirror in SourcePackages/repositories/"
        # A bare repository has no .git to find: HEAD with objects/ and refs/.
        bare_cache = swiftpm_scratch(home, home / "private-tmp" / "bf2799-bare.Xq3Lp9" / ".build")
        subprocess.run(["/usr/bin/git", "init", "-q", "--bare", str(bare_cache / "checkouts" / "Bar")],
                       check=True, capture_output=True)
        assert hh.repository_refusal(bare_cache) == "holds a git repository at checkouts/Bar"
        (bare_cache / "out" / "notes").mkdir(parents=True)
        (bare_cache / "out" / "notes" / "HEAD").write_text("not a repository\n", encoding="utf-8")
        shutil.rmtree(bare_cache / "checkouts" / "Bar")
        assert hh.repository_refusal(bare_cache) is None, "a file named HEAD alone is not a repository"
        # Kody on feb4bb6: a folder find cannot read can hide a repository, so
        # a walk that did not finish keeps the cache.  (Run as root, the walk
        # reads it anyway and finds the repository.)
        hidden = swiftpm_scratch(home, home / "private-tmp" / "bf2799-hidden.Xq3Lp9" / ".build")
        sealed = hidden / "out" / "sealed"
        (sealed / "dep" / ".git").mkdir(parents=True)
        sealed.chmod(0)
        try:
            refusal = hh.repository_refusal(hidden)
        finally:
            sealed.chmod(0o700)
        assert refusal in ("could not walk it for repositories (OSError)",
                           "holds a git repository at out/sealed/dep/.git"), refusal
        # The final scoped review: HEAD of any type and in any case, a git
        # directory that reaches its store through commondir, and a SwiftPM
        # store below the top, each keep the cache.
        odd = swiftpm_scratch(home, home / "private-tmp" / "bf2799-odd.Xq3Lp9" / ".build")
        deep = odd / "out" / "nested" / "SourcePackages" / "repositories"
        linked = deep / "Foo-1a2b3c4d"
        subprocess.run(["/usr/bin/git", "init", "-q", "--bare", str(linked)], check=True, capture_output=True)
        (linked / "HEAD").unlink()
        (linked / "HEAD").symlink_to("refs/heads/main")
        assert hh.repository_refusal(odd) == \
            "holds a git repository at out/nested/SourcePackages/repositories/Foo-1a2b3c4d", "a linked HEAD"
        shutil.rmtree(linked)
        lower = odd / "out" / "lower"
        subprocess.run(["/usr/bin/git", "init", "-q", "--bare", str(lower)], check=True, capture_output=True)
        (lower / "HEAD").rename(lower / "head")
        assert hh.repository_refusal(odd) == "holds a git repository at out/lower", "a head in lower case"
        shutil.rmtree(lower)
        common = odd / "out" / "worktree-gitdir"
        common.mkdir(parents=True)
        (common / "HEAD").write_text("ref: refs/heads/main\n", encoding="utf-8")
        (common / "commondir").write_text("../../elsewhere\n", encoding="utf-8")
        assert hh.repository_refusal(odd) == "holds a git repository at out/worktree-gitdir", "commondir"
        shutil.rmtree(common)
        (deep / "signing.p12").write_text("x", encoding="utf-8")
        assert hh.repository_refusal(odd) == "holds a mirror in out/nested/SourcePackages/repositories/"
        shutil.rmtree(odd / "out" / "nested")
        (odd / "out" / "other" / "repositories" / "x").mkdir(parents=True)
        assert hh.repository_refusal(odd) is None, "a folder named repositories that is no SwiftPM store"
        with mock.patch.object(hh, "_git", side_effect=AssertionError("a git command was run")):
            assert hh.repository_refusal(spm) is not None
            assert hh.repository_refusal(dd) is not None
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 2, "the two DerivedData roots still go"
        assert spm.is_dir() and pkgs.is_dir()


def test_hh258_only_the_exact_shapes_are_identified(hh):
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        spm, pkgs = caches["swiftpm-scratch"], caches["source-packages"]
        (spm / "CACHEDIR.TAG").write_text("Signature: 0000000000000000000000000000000\n", encoding="utf-8")
        (pkgs / "build.log").write_text("x", encoding="utf-8")
        settle(holder, 3)
        assert "signature" in str(hh._nested_shape_refusal(spm, "swiftpm-scratch"))
        assert "does not write" in str(hh._nested_shape_refusal(pkgs, "source-packages"))
        for body in ("[1, 2]", "not json", ""):
            (pkgs / "build.log").unlink(missing_ok=True)
            (pkgs / "workspace-state.json").write_text(body, encoding="utf-8")
            assert "workspace-state" in str(hh._nested_shape_refusal(pkgs, "source-packages")), body
        (pkgs / "workspace-state.json").write_text(WORKSPACE_STATE, encoding="utf-8")
        (pkgs / "build.log").write_text("x", encoding="utf-8")
        settle(holder, 3)
        found = rule_paths(hh.rule_xcode_scratch())
        assert str(spm) not in found and str(pkgs) not in found, "a shape that fails is not even a report row"
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 2, report
        assert spm.is_dir() and pkgs.is_dir()


def test_hh258_a_classic_swiftpm_layout_with_its_build_links_goes(hh):
    """Before Swift Build, SwiftPM pointed `debug` at `<triple>/debug` and
    `release` at `<triple>/release`.  Both are its own links, so the scratch
    path goes and the agent's files beside it stay."""
    with fake_home(hh) as home, gates_open(hh):
        holder = verify_folder(home, "botfleet-codex-verify.Cl4ss1")
        spm = swiftpm_scratch(home, holder / ".build", layout="classic")
        settle(holder, 3)
        assert os.readlink(spm / "debug") == "arm64-apple-macosx/debug"
        assert os.readlink(spm / "release") == "arm64-apple-macosx/release"
        assert hh._nested_cache_refusal(spm, "swiftpm-scratch") is None, \
            hh._nested_cache_refusal(spm, "swiftpm-scratch")
        [c] = hh.rule_xcode_scratch()
        assert (c.path, c.op) == (str(spm), "delete"), c
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 1, report
        assert not os.path.lexists(spm)
        assert all(f.is_file() for f in agent_files(holder)), "the agent's sources, log and fixture stay"


# Each case breaks one condition of SwiftPM's own build link and keeps the
# others, so a gate that dropped that condition would delete the cache.  A
# target is a string, or a function of the cache's path for an absolute one.
def _bad_top_link_cases(home):
    outside = home / "outside"
    return {
        # Absolute, and resolves outside: two conditions at once.
        "absolute-outside": ([("debug", str(outside / "Debug"))], ()),
        # Absolute alone: it resolves to a folder inside the cache.
        "absolute-inside": ([("debug", lambda spm: str(spm / "out" / "Products" / "Debug"))], ()),
        # `..` that climbs out of the cache and the holding folder.
        "dotdot-outside": ([("debug", "../../../outside/Debug")], ()),
        # `..` alone: it climbs back into the cache.
        "dotdot-inside": ([("debug", "out/../out/Products/Debug")], ()),
        # Relative with no `..`, but a link one level down leads outside.
        "escapes-through-a-link": ([("debug", "out/esc")], [("out/esc", str(outside))]),
        # The cache itself, not a folder strictly inside it.
        "itself": ([("debug", ".")], ()),
        # A plain file inside the cache, and a link to nothing.
        "to-a-file": ([("debug", "out/Products/Debug/App")], ()),
        "dangling": ([("debug", "out/Products/Gone")], ()),
        # A name SwiftPM does not keep, and a third link beside debug.
        "another-name": ([("build", "out")], ()),
        "a-third-link": ([("debug", "out/Products/Debug"), ("current", "out/Products/Debug")], ()),
    }


def test_hh258_only_swiftpms_own_build_link_is_accepted_at_the_top(hh):
    """Owner direction 2026-12-03: a SwiftPM scratch path may carry `debug` or
    `release` at its top when the link is relative, has no `..`, and resolves to
    a folder strictly inside the cache.  Any other link keeps the cache, as a
    report row with nothing applied, and nothing a link points at outside is
    touched.  DerivedData roots and package clone folders still take no link at
    their top at all."""
    with fake_home(hh) as home, gates_open(hh):
        outside = home / "outside"
        (outside / "Debug").mkdir(parents=True)
        sentinel = outside / "Debug" / "keep.txt"
        sentinel.write_text("mine\n", encoding="utf-8")
        cases = {}
        for name, (links, inner) in _bad_top_link_cases(home).items():
            holder = verify_folder(home, f"{name}.Xq3Lp9")
            spm = swiftpm_scratch(home, holder / ".build", layout=None)
            blob(spm / "out" / "Products" / "Debug" / "App", 3)
            for rel, target in list(inner) + list(links):
                (spm / rel).symlink_to(target(spm) if callable(target) else target)
                age_link(spm / rel, 3)
            settle(holder, 3)
            cases[name] = spm
        # A DerivedData root and a package clone folder, each with a link that
        # would pass at the top of a SwiftPM scratch path, and one to the home.
        holder, others = nested_caches(home, "others.Xq3Lp9")
        dd, pkgs = others["derived-data"], others["source-packages"]
        (dd / "debug").symlink_to("Build/Products/Debug")
        (dd / "TestResults").symlink_to(home)
        (pkgs / "debug").symlink_to("checkouts")
        for link in (dd / "debug", dd / "TestResults", pkgs / "debug"):
            age_link(link, 3)
        settle(holder, 3)

        for name, spm in cases.items():
            refusal = hh._nested_cache_refusal(spm, "swiftpm-scratch")
            assert refusal is not None and "link" in refusal, (name, refusal)
        assert hh._nested_cache_refusal(dd, "derived-data") is not None
        assert hh._nested_shape_refusal(pkgs, "source-packages") is not None
        assert hh._nested_top_refusal(pkgs, "source-packages") == "holds a link or another owner's entry", \
            "a package clone folder takes no link at its top, not even SwiftPM's own"
        found = {c.path: c for c in hh.rule_xcode_scratch()}
        for name, spm in cases.items():
            row = found.get(str(spm))
            assert row is not None and row.op == "report" and "link" in row.reason, (name, row)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        applied = sorted(c["path"] for c in report["candidates"] if c["applied"])
        assert applied == sorted(str(others[k]) for k in ("deep", "swiftpm-scratch")), applied
        for name, spm in cases.items():
            assert spm.is_dir() and (spm / "out" / "Products" / "Debug" / "App").is_file(), name
        assert dd.is_dir() and pkgs.is_dir()
        assert sentinel.read_text(encoding="utf-8") == "mine\n", "nothing a link points at outside is touched"
        assert sorted(os.listdir(outside)) == ["Debug"] and os.listdir(outside / "Debug") == ["keep.txt"]


def test_hh258_the_delete_takes_a_link_and_never_what_it_points_at(hh):
    """apply_delete runs `find <tree> -xdev -depth -delete`, and find follows no
    link without -L or -H, so a link inside the tree is unlinked and its target
    stays.  dir_bytes does not count what a link points at either."""
    with fake_home(hh) as home:
        outside = home / "outside"
        outside.mkdir()
        keep = outside / "keep.txt"
        keep.write_text("mine\n", encoding="utf-8")
        tree = home / "private-tmp" / "v.Xq3Lp9" / ".build"
        blob(tree / "out" / "Products" / "Debug" / "App", 3, size=4096)
        (tree / "debug").symlink_to("out/Products/Debug")
        (tree / "elsewhere").symlink_to(outside)
        (tree / "out" / "esc").symlink_to(str(outside), target_is_directory=True)
        assert hh.dir_bytes(str(tree)) == 4096, "a link's target is not counted"
        freed, err = hh.apply_delete(str(tree))
        assert (freed, err) == (4096, ""), (freed, err)
        assert not os.path.lexists(tree)
        assert keep.read_text(encoding="utf-8") == "mine\n" and os.listdir(outside) == ["keep.txt"]


def test_hh258_nested_caches_stay_inside_private_tmp(hh):
    with fake_home(hh) as home, gates_open(hh):
        outside = swiftpm_scratch(home, home / "Code" / "App" / ".build")
        lane = swiftpm_scratch(home, home / "apps" / "lanes" / "App" / "claude-x" / ".build")
        muse = swiftpm_scratch(home, home / "private-tmp" / "seat-work" / ".muse" / ".build")
        elsewhere = swiftpm_scratch(home, home / "elsewhere" / ".build")
        (home / "private-tmp" / "linked-verify").symlink_to(home / "elsewhere")
        too_deep = swiftpm_scratch(home, home / "private-tmp" / "a" / "b" / "c" / ".build")
        for path in (outside, lane, muse, elsewhere, too_deep):
            settle(path, 3)
            age(path.parent, 3)
        assert hh._nested_cache_refusal(outside, "swiftpm-scratch") == "not inside /private/tmp"
        assert hh._nested_cache_refusal(lane, "swiftpm-scratch") == "not inside /private/tmp"
        assert hh._nested_cache_refusal(muse, "swiftpm-scratch") == "inside a .git or .muse folder"
        assert hh._nested_cache_refusal(home / "private-tmp" / "linked-verify" / ".build",
                                        "swiftpm-scratch") == "reached through a link"
        assert "one or two levels" in str(hh._nested_cache_refusal(too_deep, "swiftpm-scratch"))
        assert "one or two levels" in str(hh._nested_cache_refusal(home / "private-tmp" / "a", "swiftpm-scratch"))
        assert hh.rule_xcode_scratch() == [], "none of them is walked to"
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 10.0)
        assert report["applied_count"] == 0, report
        assert all(p.is_dir() for p in (outside, lane, muse, elsewhere, too_deep))


def test_hh258_a_piece_of_a_cache_that_failed_is_never_offered(hh):
    """SourcePackages inside a DerivedData root is exactly an Xcode package
    clone folder.  When the root fails its own shape, the walk stops there."""
    with fake_home(hh) as home, gates_open(hh):
        holder = verify_folder(home)
        dd = xcode_tree(home, "Derived", root=holder)
        pkgs = package_clones(home, dd / "SourcePackages")
        (dd / "notes.txt").write_text("mine", encoding="utf-8")
        settle(holder, 3)
        assert hh._nested_cache_kind(dd) == "derived-data"
        assert hh._nested_shape_refusal(dd, "derived-data") is not None
        assert hh._nested_shape_refusal(pkgs, "source-packages") is None, "on its own it would pass"
        assert hh.rule_xcode_scratch() == []
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 10.0)
        assert report["applied_count"] == 0 and pkgs.is_dir() and dd.is_dir(), report
        # Without its info.plist the root is still Xcode's by its own names, and
        # the walk still stops there: it is no more than a report row.
        (dd / "notes.txt").unlink()
        (dd / "info.plist").unlink()
        settle(holder, 3)
        assert hh._nested_cache_kind(dd) == "derived-data"
        found = {c.path: c for c in hh.rule_xcode_scratch()}
        assert str(pkgs) not in found and all(c.op == "report" for c in found.values()), found
        shutil.rmtree(dd / "Build")
        for name in ("CompilationCache.noindex", "ModuleCache.noindex"):
            shutil.rmtree(dd / name)
        settle(holder, 3)
        assert set(os.listdir(dd)) == {"Logs", "SourcePackages"} and hh._nested_cache_kind(dd) == "derived-data"
        assert str(pkgs) not in rule_paths(hh.rule_xcode_scratch()), "a partial root's packages stay too"
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 10.0)
        assert report["applied_count"] == 0 and pkgs.is_dir(), report


def test_hh258_a_direct_child_that_failed_as_a_cache_is_never_walked_into(hh):
    """A /private/tmp child that is itself a DerivedData root is the flat
    read's to judge.  When it fails its shape, the nested read must not walk
    into it and offer its SourcePackages, which on its own passes every gate
    as an Xcode package clone folder."""
    with fake_home(hh) as home, gates_open(hh):
        dd = xcode_tree(home, "Derived-direct")
        pkgs = package_clones(home, dd / "SourcePackages")
        (dd / "notes.txt").write_text("mine", encoding="utf-8")
        settle(dd, 3)
        assert hh._xcode_shape_refusal(dd) is not None, "the direct child fails its shape"
        assert not hh._partial_xcode_scratch_reportable(dd), "and is not a partial root's report row"
        assert hh._nested_cache_kind(dd) == "derived-data"
        assert hh._nested_shape_refusal(pkgs, "source-packages") is None, "on its own it would pass"
        assert hh._nested_cache_refusal(pkgs, "source-packages") is None, "every gate of its own lets it go"
        assert hh.rule_xcode_scratch() == []
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0 and pkgs.is_dir() and dd.is_dir(), report


def test_hh258_something_a_rebuild_does_not_bring_back_keeps_a_nested_cache(hh):
    """A key, an archive or a note anywhere below a nested cache's top keeps
    it, as a report row that names it.  The SwiftPM kinds get the content
    check with their own stores judged as stores; a DerivedData root gets its
    own."""
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        planted = {
            "swiftpm-scratch": ("arm64-apple-macosx/debug/signing.p12",
                                "signing.p12, which a rebuild does not bring back"),
            "source-packages": ("artifacts/swift-collections/release.xcarchive/Info.plist",
                                "release.xcarchive, which a rebuild does not bring back"),
            "derived-data": ("Logs/Build/notes.md", "holds a note, Logs/Build/notes.md"),
            "deep": ("Build/Products/Debug/AuthKey.p8", "AuthKey.p8, which a rebuild does not bring back"),
        }
        for key, (rel, _why) in planted.items():
            blob(caches[key] / rel, 3, size=4096)
        settle(holder, 3)
        for key, (rel, why) in planted.items():
            refusal = str(hh._nested_cache_refusal(caches[key], NESTED_KINDS[key]))
            assert why in refusal, (key, refusal)
        found = {c.path: c for c in hh.rule_xcode_scratch()}
        for key, (_rel, why) in planted.items():
            row = found[str(caches[key])]
            assert row.op == "report" and why in row.reason, (key, row)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0, report
        assert all((caches[k] / rel).exists() for k, (rel, _why) in planted.items())


def test_hh258_a_verify_folder_that_just_arrived_keeps_its_caches(hh):
    """A rename refreshes the ctime of the folder moved and of nothing inside
    it, so a verify folder moved into /private/tmp a moment ago holds caches
    whose own ctimes look old.  The folder that holds them, and the folder
    between for a cache two levels down, are asked too."""
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        between = holder / "final-preview-5f2a"
        young = {str(holder)}

        def ages(path):
            return 60.0 if str(path) in young else 10.0 ** 9

        with mock.patch.object(hh, "changed_age_min", side_effect=ages):
            for key, path in caches.items():
                refusal = str(hh._nested_cache_refusal(path, NESTED_KINDS[key]))
                assert f"({holder.name}) arrived or changed in the last" in refusal, (key, refusal)
            found = {c.path: c.op for c in hh.rule_xcode_scratch()}
            assert found == {str(p): "report" for p in caches.values()}, found
            report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
            assert report["applied_count"] == 0 and all(p.is_dir() for p in caches.values()), report
            young = {str(between)}
            assert "(final-preview-5f2a) arrived or changed" in str(
                hh._nested_cache_refusal(caches["deep"], "derived-data"))
            for key in ("derived-data", "swiftpm-scratch", "source-packages"):
                assert hh._nested_cache_refusal(caches[key], NESTED_KINDS[key]) is None, key


def test_hh258_deleting_one_cache_does_not_strand_the_others_beside_it(hh):
    """Deleting a cache removes an entry from the folder that holds it, which
    moves that folder's ctime to now.  The scan asked it, and the recheck does
    not ask again, so one run takes every cache in the folder rather than one
    per idle window."""
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        between = holder / "final-preview-5f2a"

        def ages(path):
            if str(path) in (str(holder), str(between)) and not all(p.exists() for p in caches.values()):
                return 0.0
            return 10.0 ** 9

        with mock.patch.object(hh, "changed_age_min", side_effect=ages):
            report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 4, report
        assert not any(p.exists() for p in caches.values())
        assert all(f.is_file() for f in agent_files(holder))


def test_hh258_the_nested_pass_runs_last_so_its_clock_never_costs_other_rows(hh):
    """A slow walk of many verify folders must not starve the direct children
    sorted after them, Clutch's derived data or the app's test cache."""
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        flat = xcode_tree(home, "zz-push-dd")
        clutch = xcode_tree(home, "Clutch-abc", root=home / ".clutch" / "derived-data")
        cache_root, base, tree = _test_cache_fixture(home)
        walked = []
        real_dirs = hh._nested_cache_dirs

        def walk_then_run_out_of_time(folder, deadline):
            found = real_dirs(folder, deadline)
            walked.append(folder)
            return found

        with mock.patch.object(hh, "_nested_cache_dirs", side_effect=walk_then_run_out_of_time), \
                mock.patch.object(hh, "rule_out_of_time", side_effect=lambda deadline: bool(walked)):
            found = rule_paths(hh.rule_xcode_scratch())
        assert walked == [holder], walked
        assert {str(flat), str(clutch), str(base)} <= found, sorted(found)
        assert not found & {str(p) for p in caches.values()}, "the clock ran out inside the nested pass"


def test_hh258_the_nested_walk_is_bounded(hh):
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        with mock.patch.object(hh, "_NESTED_CACHE_MAX_ENTRIES", 3):
            assert hh.rule_xcode_scratch() == [], "a folder past the entry cap is left to the report rules"
        with mock.patch.object(hh, "rule_out_of_time", return_value=True):
            assert hh._nested_cache_dirs(holder, 0.0) == []
        real_lstat = os.lstat

        def holder_on_another_device(path, *args, **kwargs):
            st = real_lstat(path, *args, **kwargs)
            if str(path) == str(holder):
                return os.stat_result((st.st_mode, st.st_ino, st.st_dev + 1) + tuple(st)[3:])
            return st

        with mock.patch.object(hh.os, "lstat", side_effect=holder_on_another_device):
            assert hh._nested_cache_dirs(holder, time.time() + 60) == [], "a mount point is never listed"
        assert {p for p, _ in hh._nested_cache_dirs(holder, time.time() + 60)} == set(caches.values())


def test_hh258_the_nested_walk_stops_reading_a_folder_at_the_cap(hh):
    """The cap bounds the read itself, not only the verdict: a folder with a
    huge listing is read no further than one entry past the cap, rather than
    listed and sorted whole before the cap is checked (Kody, PR 441)."""
    with fake_home(hh) as home:
        holder = home / "wide-verify"
        holder.mkdir()
        for i in range(50):
            (holder / f"d{i:02d}").mkdir()
        real_scandir = os.scandir
        read = []

        class CountingScandir:
            def __init__(self, path):
                self._it = real_scandir(path)

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                self._it.close()
                return False

            def __iter__(self):
                for entry in self._it:
                    read.append(entry.name)
                    yield entry

        with mock.patch.object(hh, "_NESTED_CACHE_MAX_ENTRIES", 3), \
                mock.patch.object(hh.os, "scandir", side_effect=CountingScandir):
            assert hh._nested_cache_dirs(holder, time.time() + 60) == []
        assert len(read) <= 4, f"read {len(read)} entries of a folder past a cap of 3"


# Entries a person or an agent might leave at the top of a SwiftPM scratch
# path, none of which SwiftPM writes there: a file whose text is given, a
# folder (None) holding a person's own file, or one of SwiftPM's own names as
# the wrong kind of entry.
_FOREIGN_SCRATCH_TOP = {
    "id_ed25519": "a stand-in for a private key, which has no suffix\n",
    ".netrc": "a stand-in for credentials\n",
    "notes.txt": "what I tried\n",
    "fix.patch": "--- a\n+++ b\n",
    "verify.sh": "#!/bin/sh\n",
    "mywork": None,
    "debug": None,                  # SwiftPM's link name, as a real folder
    "manifest.pif": None,           # one of its file names, as a folder
    "plugins": "",                  # one of its folder names, as a file
    "x86_64-apple-macosx": "",      # a build triple, as a file
}


def test_hh258_a_scratch_path_holds_only_what_swiftpm_keeps_at_its_top(hh):
    """The content walk names only what is on its lists, so a key with no
    suffix, a patch or a person's folder at the top of a SwiftPM scratch path
    used to go with the cache.  The top may now hold only the names SwiftPM
    keeps there, each as the kind of entry it is; anything else keeps the
    cache as a report row that names it, and nothing is applied.  A scratch
    path with every name SwiftPM keeps still goes."""
    with fake_home(hh) as home, gates_open(hh):
        cases = {}
        for index, (name, body) in enumerate(_FOREIGN_SCRATCH_TOP.items()):
            holder = verify_folder(home, f"bf2799-top{index}.Xq3Lp9")
            spm = swiftpm_scratch(home, holder / ".build")
            entry = spm / name
            if os.path.lexists(entry):
                entry.unlink()
            if body is None:
                entry.mkdir()
                (entry / "Feature.swift").write_text("struct Mine {}\n", encoding="utf-8")
            else:
                entry.write_text(body, encoding="utf-8")
            settle(holder, 3)
            cases[name] = spm
        good_holder = verify_folder(home, "bf2799-every-name.Xq3Lp9")
        good = swiftpm_scratch(home, good_holder / ".build")
        (good / ".buildSystem_debug").write_text("", encoding="utf-8")
        (good / ".DS_Store").write_bytes(b"\0")
        blob(good / "plugins" / "outputs" / "Generated.swift", 3, size=16)
        blob(good / "x86_64-apple-macosx" / "debug" / "App", 3)
        (good / "artifacts").mkdir()
        settle(good_holder, 3)
        assert hh._nested_cache_refusal(good, "swiftpm-scratch") is None, \
            hh._nested_cache_refusal(good, "swiftpm-scratch")

        for name, spm in cases.items():
            want = f"holds {name}, which SwiftPM does not keep at the top of a scratch path"
            assert hh._nested_shape_refusal(spm, "swiftpm-scratch") is None, "it is still identified"
            assert hh._nested_cache_refusal(spm, "swiftpm-scratch") == want, \
                (name, hh._nested_cache_refusal(spm, "swiftpm-scratch"))
        found = {c.path: c for c in hh.rule_xcode_scratch()}
        for name, spm in cases.items():
            row = found.get(str(spm))
            assert row is not None and row.op == "report" and f"holds {name}," in row.reason, (name, row)
        assert found[str(good)].op == "delete"
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        applied = [c["path"] for c in report["candidates"] if c["applied"]]
        assert applied == [str(good)], applied
        for name, spm in cases.items():
            assert spm.is_dir() and os.path.lexists(spm / name), name
        assert (cases["mywork"] / "mywork" / "Feature.swift").is_file()
        assert (cases["id_ed25519"] / "id_ed25519").read_text(encoding="utf-8").startswith("a stand-in")


def test_hh258_a_folder_swapped_for_a_link_cannot_carry_the_delete_out_of_private_tmp(hh):
    """The location gates run first, and the slow probes after them read the
    path by name.  A folder on the path swapped for a link meanwhile made them
    judge the link's target, and `find <path>` then deleted it, outside
    /private/tmp.  The recheck now asks last whether each folder is still the
    one the scan saw, and the delete runs from a descriptor of the cache's
    parent, reached without following a link, so a swap that lands even after
    the recheck deletes nothing."""
    with fake_home(hh) as home, gates_open(hh):
        def outside_work(name):
            # Plain work outside /private/tmp in a folder named like the cache.
            where = home / "apps" / "lanes" / "App" / name
            (where / ".build" / "mine").mkdir(parents=True)
            (where / ".build" / "mine" / "work.swift").write_text("mine\n", encoding="utf-8")
            (where / "DerivedData" / "mine").mkdir(parents=True)
            (where / "DerivedData" / "mine" / "work.swift").write_text("mine\n", encoding="utf-8")
            settle(where, 3)
            return where

        def swap(folder, target):
            os.rename(folder, folder.with_name(folder.name + ".real"))
            folder.symlink_to(target)

        # During the recheck: the holder of a cache one level down, and the
        # folder between for a cache two levels down.
        for index, (label, swapped_rel) in enumerate(((".build in the holder", ""),
                                                      ("DerivedData two down", "final-preview-5f2a"))):
            holder = verify_folder(home, f"bf2799-swap-{index}.Xq3Lp9")
            if swapped_rel:
                cache = xcode_tree(home, "DerivedData", root=holder / swapped_rel)
            else:
                cache = swiftpm_scratch(home, holder / ".build")
            settle(holder, 3)
            outside = outside_work(f"claude-{index}")
            [c] = [c for c in hh.rule_xcode_scratch() if c.path == str(cache)]
            assert c.op == "delete" and isinstance(c.pinned, hh.PinnedPath), c
            assert [p[0] for p in c.pinned.parts] == list(cache.relative_to(home / "private-tmp").parts)
            moved = holder / swapped_rel if swapped_rel else holder
            real_walk = hh.holds_keep_sentinel
            swapped = []

            def walk_after_a_swap(path, timeout, *a, moved=moved, outside=outside, swapped=swapped, **kw):
                if not swapped:
                    swap(moved, outside)
                    swapped.append(path)
                return real_walk(path, timeout, *a, **kw)

            with mock.patch.object(hh, "holds_keep_sentinel", side_effect=walk_after_a_swap):
                hh.apply_candidate(c)
            assert swapped, "the swap landed inside the recheck, after the location gates"
            assert not c.applied and c.refused == "a folder on its path is not the one the scan saw", \
                (label, c.refused, c.error)
            assert (outside / cache.name / "mine" / "work.swift").is_file(), label
            real_moved = moved.with_name(moved.name + ".real")
            assert (real_moved / cache.relative_to(moved)).is_dir(), "the real cache is kept too"

        # After the recheck, right before find: only the pinned delete stops it.
        holder = verify_folder(home, "bf2799-late-swap.Xq3Lp9")
        cache = swiftpm_scratch(home, holder / ".build")
        settle(holder, 3)
        outside = outside_work("claude-late")
        [c] = [c for c in hh.rule_xcode_scratch() if c.path == str(cache)]
        real_recheck, real_marker = c.recheck, hh.has_keep_sentinel
        rechecked, swapped = [], []

        def recheck_then_note():
            answer = real_recheck()
            rechecked.append(answer)
            return answer

        def marker_after_the_recheck(path):
            if rechecked and not swapped:
                swap(holder, outside)
                swapped.append(path)
            return real_marker(path)

        c.recheck = recheck_then_note
        with mock.patch.object(hh, "has_keep_sentinel", side_effect=marker_after_the_recheck):
            hh.apply_candidate(c)
        assert rechecked == [None] and swapped, "the recheck passed and the swap came after it"
        assert not c.applied and "nothing was deleted" in c.error, (c.refused, c.error)
        assert (outside / ".build" / "mine" / "work.swift").is_file(), "nothing outside /private/tmp goes"
        assert (holder.with_name(holder.name + ".real") / ".build").is_dir()

        # A real folder put in the holder's place, with work of its own in a
        # folder named like the cache: no link anywhere, but it is not the
        # folder the scan judged, so nothing in it goes either.
        holder = verify_folder(home, "bf2799-replaced.Xq3Lp9")
        cache = swiftpm_scratch(home, holder / ".build")
        settle(holder, 3)
        [c] = [c for c in hh.rule_xcode_scratch() if c.path == str(cache)]
        real_recheck = c.recheck
        rechecked, swapped = [], []
        c.recheck = recheck_then_note

        def replace_after_the_recheck(path):
            if rechecked and not swapped:
                os.rename(holder, holder.with_name(holder.name + ".real"))
                (holder / ".build" / "mine").mkdir(parents=True)
                (holder / ".build" / "mine" / "work.swift").write_text("mine\n", encoding="utf-8")
                swapped.append(path)
            return real_marker(path)

        with mock.patch.object(hh, "has_keep_sentinel", side_effect=replace_after_the_recheck):
            hh.apply_candidate(c)
        assert swapped and not c.applied and "not the one the scan saw" in c.error, (c.refused, c.error)
        assert (holder / ".build" / "mine" / "work.swift").is_file(), "the folder put in its place keeps its work"
        assert (holder.with_name(holder.name + ".real") / ".build").is_dir()


def test_hh258_a_pinned_delete_never_reads_the_path_by_name(hh):
    """Independent review of the pinned delete: apply_delete decided by name
    whether the tree was a folder.  A holding folder swapped for a link after
    the recheck, to a folder where the cache's name is a file or a link, sent
    `p.unlink()` through the link and removed that entry outside
    /private/tmp, and a tree moved away read as already deleted and was
    counted freed.  A pinned delete now asks the pin and refuses."""
    with fake_home(hh) as home, gates_open(hh):
        keep = hh.MarkerVerdict(False, True)
        for index, shape in enumerate(("file", "link to a folder", "gone")):
            holder = verify_folder(home, f"bf2799-byname-{index}.Xq3Lp9")
            cache = swiftpm_scratch(home, holder / ".build")
            settle(holder, 3)
            pin = hh.pin_path(hh.XCODE_SCRATCH_ROOT, cache)
            outside = home / "apps" / "lanes" / "App" / f"claude-byname-{index}"
            kept = outside / "kept"
            kept.mkdir(parents=True)
            (kept / "work.swift").write_text("mine\n", encoding="utf-8")
            os.rename(holder, holder.with_name(holder.name + ".real"))
            if shape == "file":
                (outside / ".build").write_text("mine\n", encoding="utf-8")
                holder.symlink_to(outside)
            elif shape == "link to a folder":
                (outside / ".build").symlink_to(kept)
                holder.symlink_to(outside)
            freed, error = hh.apply_delete(str(cache), known_bytes=123, keep_verdict=keep, pinned=pin)
            assert freed == 0 and "nothing was deleted" in error, (shape, freed, error)
            if shape != "gone":
                assert os.path.lexists(outside / ".build"), f"{shape}: the entry outside /private/tmp stays"
            assert (kept / "work.swift").is_file(), shape
            assert (holder.with_name(holder.name + ".real") / ".build" / "CACHEDIR.TAG").is_file(), shape


def test_hh258_a_folder_renamed_into_the_caches_place_during_the_delete_is_not_walked(hh):
    """Independent review: the pinned delete checked the cache by name, then
    let find walk `./<name>` by name again, so a folder renamed into its
    place in that window was deleted instead of it.  find now runs inside the
    cache's own descriptor, and the emptied cache is removed only while its
    name still holds it."""
    with fake_home(hh) as home, gates_open(hh):
        holder = verify_folder(home, "bf2799-leafswap.Xq3Lp9")
        cache = swiftpm_scratch(home, holder / ".build")
        settle(holder, 3)
        pin = hh.pin_path(hh.XCODE_SCRATCH_ROOT, cache)
        aside = holder / ".build.judged"
        real_run = subprocess.run
        swapped = []

        def swap_then_run(argv, *args, **kwargs):
            if hh._FCHDIR_EXEC in argv and not swapped:
                os.rename(cache, aside)
                (cache / "mine").mkdir(parents=True)
                (cache / "mine" / "work.swift").write_text("mine\n", encoding="utf-8")
                swapped.append(argv)
            return real_run(argv, *args, **kwargs)

        with mock.patch.object(hh.subprocess, "run", side_effect=swap_then_run):
            freed, error = hh.apply_delete(str(cache), known_bytes=123,
                                           keep_verdict=hh.MarkerVerdict(False, True), pinned=pin)
        assert swapped, "the swap landed between the check and find"
        assert freed == 0 and "moved while it was deleted" in error, (freed, error)
        assert (cache / "mine" / "work.swift").is_file(), "the folder renamed into its place keeps its work"
        assert aside.is_dir() and not any(aside.iterdir()), "the judged cache was emptied, and only it"
        assert all(f.is_file() for f in agent_files(holder))


def test_hh258_a_holder_replaced_while_the_scan_gates_run_is_not_offered(hh):
    """Independent review: the pin was taken after the scan's slow gates, and
    the recheck does not ask the holding folder's arrival again, so a holder
    replaced while those gates ran was pinned as it then stood, and its cache
    was deleted without that gate.  The pin is now taken as the cache is
    found, and the scan asks it once its gates are done."""
    with fake_home(hh) as home, gates_open(hh):
        holder = verify_folder(home, "bf2799-arrive.Xq3Lp9")
        swiftpm_scratch(home, holder / ".build")
        settle(holder, 3)
        staged = verify_folder(home, "bf2799-staged.Xq3Lp9")
        swiftpm_scratch(home, staged / ".build")
        settle(staged, 3)
        real_walk = hh.holds_keep_sentinel
        swapped = []

        def walk_after_a_swap(path, *a, **kw):
            if not swapped and str(path).startswith(str(holder) + os.sep):
                os.rename(holder, holder.with_name(holder.name + ".old"))
                os.rename(staged, holder)
                swapped.append(path)
            return real_walk(path, *a, **kw)

        with mock.patch.object(hh, "holds_keep_sentinel", side_effect=walk_after_a_swap):
            found = [c for c in hh.rule_xcode_scratch() if c.path == str(holder / ".build")]
        assert swapped, "the holder was replaced while the scan's gates ran"
        assert len(found) == 1 and found[0].op == "report", [(c.op, c.reason) for c in found]
        assert "not the one the scan saw" in found[0].reason, found[0].reason


def swiftpm_shared_checkout(home, cache, name="Foo"):
    """A checkout the way SwiftPM makes one (read on the owner's Mac
    2026-12-03): a --mirror of the upstream in repositories/, and
    `git clone --shared --no-checkout` from it in checkouts/, left on a
    detached HEAD, so origin is the mirror inside the cache."""
    up = home / "upstream" / name
    if not up.exists():
        git_repo(up, ignore="")
    mirror = cache / "repositories" / f"{name}-1a2b3c4d"
    mirror.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["/usr/bin/git", "clone", "-q", "--mirror", str(up), str(mirror)],
                   check=True, capture_output=True)
    checkout = cache / "checkouts" / name
    checkout.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["/usr/bin/git", "clone", "-q", "--shared", "--no-checkout", str(mirror), str(checkout)],
                   check=True, capture_output=True)
    head = subprocess.run(["/usr/bin/git", "-C", str(mirror), "rev-parse", "HEAD"],
                          check=True, capture_output=True, text=True).stdout.strip()
    run_git(checkout, "checkout", "-q", "--detach", head)
    return checkout, head


def test_hh258_a_pinned_delete_that_left_something_is_never_a_success(hh):
    """Second review: the last rmdir asks the cache's name and then removes it
    by name, so an empty folder swapped in between them was removed instead,
    and when find had stopped partway the run counted the whole cache as
    freed.  The judged folder is now read through its own descriptor first,
    and anything left in it is an error, whatever happens to the name."""
    with fake_home(hh) as home, gates_open(hh):
        holder = verify_folder(home, "bf2799-partial.Xq3Lp9")
        cache = swiftpm_scratch(home, holder / ".build")
        locked = cache / "out" / "locked"
        locked.mkdir(parents=True)
        (locked / "stuck.o").write_text("x", encoding="utf-8")
        settle(holder, 3)
        pin = hh.pin_path(hh.XCODE_SCRATCH_ROOT, cache)
        real_stat = os.stat
        swapped = []

        def swap_after_the_name_check(path, *args, **kwargs):
            st = real_stat(path, *args, **kwargs)
            if kwargs.get("dir_fd") is not None and path == ".build" and not swapped:
                os.rename(cache, holder / ".build.judged")
                cache.mkdir()
                swapped.append(path)
            return st

        locked.chmod(0o500)
        try:
            with mock.patch.object(hh.os, "stat", side_effect=swap_after_the_name_check):
                freed, error = hh.apply_delete(str(cache), known_bytes=123,
                                               keep_verdict=hh.MarkerVerdict(False, True), pinned=pin)
        finally:
            for where in (locked, holder / ".build.judged" / "out" / "locked"):
                if where.is_dir():
                    where.chmod(0o700)
        assert freed == 0 and error == "the tree is still there after the delete", (freed, error, swapped)
        assert not swapped, "the name is never asked once the judged folder is known not to be empty"
        assert (locked / "stuck.o").is_file()


def test_hh258_the_descriptor_walk_alone_refuses_a_swapped_path(hh):
    """Second review: once apply_delete asked the pin first, every late-swap
    test stopped there, and nothing tested _delete_pinned's own walk.  Here a
    folder on the path is swapped after every check but the walk's own, and
    the walk alone must delete nothing outside the judged cache."""
    with fake_home(hh) as home, gates_open(hh):
        for index, (label, between) in enumerate((("holder to a link", ""),
                                                   ("folder between to a link", "final-preview-5f2a"),
                                                   ("holder replaced", ""))):
            holder = verify_folder(home, f"bf2799-walk-{index}.Xq3Lp9")
            if between:
                cache = xcode_tree(home, "DerivedData", root=holder / between)
            else:
                cache = swiftpm_scratch(home, holder / ".build")
            settle(holder, 3)
            pin = hh.pin_path(hh.XCODE_SCRATCH_ROOT, cache)
            moved = holder / between if between else holder
            outside = home / "apps" / "lanes" / "App" / f"claude-walk-{index}"
            (outside / cache.name / "mine").mkdir(parents=True)
            (outside / cache.name / "mine" / "work.swift").write_text("mine\n", encoding="utf-8")
            os.rename(moved, moved.with_name(moved.name + ".real"))
            if label == "holder replaced":
                (moved / cache.name / "mine").mkdir(parents=True)
                (moved / cache.name / "mine" / "work.swift").write_text("mine\n", encoding="utf-8")
                kept = moved / cache.name / "mine" / "work.swift"
            else:
                moved.symlink_to(outside)
                kept = outside / cache.name / "mine" / "work.swift"
            error = hh._delete_pinned(pin)
            assert "nothing was deleted" in error, (label, error)
            assert kept.is_file(), label
            real = moved.with_name(moved.name + ".real")
            assert (real / cache.relative_to(moved)).is_dir(), (label, "the judged cache is left too")


def test_hh258_a_marker_walk_that_fails_keeps_every_nested_cache(hh):
    """The candidate tells apply_delete the recheck walked for a marker, so the
    delete does not walk again.  A walk that could not finish, at the scan or
    only at the recheck, must therefore keep the cache."""
    failed = hh.MarkerVerdict(False, False, "probe timed out")
    with fake_home(hh) as home, gates_open(hh):
        holder, caches = nested_caches(home)
        with mock.patch.object(hh, "holds_keep_sentinel", return_value=failed):
            for key, path in caches.items():
                assert hh._nested_cache_refusal(path, NESTED_KINDS[key]) == \
                    "holds a keep marker, or the look failed", key
            assert {c.op for c in hh.rule_xcode_scratch()} == {"report"}
            report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0, report
        assert all(p.is_dir() for p in caches.values())
        # The scan's walk answers and only the recheck's fails.
        real_walk, real_recheck = hh.holds_keep_sentinel, hh._run_recheck
        rechecking = []

        def walk(path, timeout, *a, **kw):
            return failed if rechecking else real_walk(path, timeout, *a, **kw)

        def recheck(c):
            rechecking.append(c.path)
            return real_recheck(c)

        with mock.patch.object(hh, "holds_keep_sentinel", side_effect=walk), \
                mock.patch.object(hh, "_run_recheck", side_effect=recheck):
            report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert sorted(rechecking) == sorted(str(p) for p in caches.values()), rechecking
        assert report["applied_count"] == 0 and report["refused_count"] == 4, report
        assert all(p.is_dir() for p in caches.values())


def test_hh258_a_write_deep_inside_a_nested_cache_keeps_it(hh):
    """The idle clock reads the whole tree, not only its top two levels.  A
    build writing into a folder three levels down moves no time the shallow
    walk reads, so each cache here gets one such write and nothing shallower,
    and the shallow walk is shown to miss it first."""
    deep_writes = {
        "derived-data": "Build/Intermediates.noindex/XCBuildData/fresh.db",
        "deep": "Build/Products/Debug/fresh.o",
        "swiftpm-scratch": "out/Products/Debug/fresh.o",
        "source-packages": "artifacts/swift-collections/Collections.xcframework/fresh.bin",
    }
    with fake_home(hh) as home, gates_open(hh), \
            mock.patch.object(hh, "read_disk_free", return_value=30.0):
        holder, caches = nested_caches(home)
        for key, rel in deep_writes.items():
            assert (caches[key] / rel).parent.is_dir(), "a folder that already existed"
            (caches[key] / rel).write_text("x", encoding="utf-8")
            assert hh._shallow_newest_age_min(caches[key]) > 24 * 60, key
            refusal = str(hh._nested_cache_refusal(caches[key], NESTED_KINDS[key]))
            assert refusal.startswith("used in the last"), (key, refusal)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0, report
        assert all(p.is_dir() for p in caches.values())
        rows = [c for c in report["candidates"] if c["op"] == "report"]
        assert len(rows) == 4 and all("used in the last" in c["reason"] for c in rows), rows


def test_hh258_each_identity_condition_of_the_swiftpm_kinds_is_needed(hh):
    """Each fixture breaks one condition that identifies a SwiftPM scratch path
    or a package clone folder, and keeps the others, so a gate that dropped it
    would delete the folder.  None is identified, so none is even a row."""
    with fake_home(hh) as home, gates_open(hh):
        fixtures = {}

        def scratch(name):
            holder = verify_folder(home, f"bf2799-{name}.Xq3Lp9")
            return holder, swiftpm_scratch(home, holder / ".build")

        def clones(name):
            holder = verify_folder(home, f"bf2799-{name}.Xq3Lp9")
            return holder, package_clones(home, holder / "XcodePackages")

        holder, spm = scratch("no-state")
        (spm / "workspace-state.json").unlink()
        fixtures["no-state"] = (holder, spm, "swiftpm-scratch", "workspace-state.json is not SwiftPM's")
        holder, spm = scratch("no-stores")
        shutil.rmtree(spm / "checkouts")
        shutil.rmtree(spm / "repositories")
        fixtures["no-stores"] = (holder, spm, "swiftpm-scratch", "neither checkouts nor repositories")
        holder, spm = scratch("artifacts-file")
        blob(spm / "artifacts", 3)
        fixtures["scratch-artifacts-file"] = (holder, spm, "swiftpm-scratch", "artifacts is not a directory")
        holder, pkgs = clones("no-checkouts")
        shutil.rmtree(pkgs / "checkouts")
        fixtures["no-checkouts"] = (holder, pkgs, "source-packages", "no checkouts folder")
        holder, pkgs = clones("clone-artifacts-file")
        shutil.rmtree(pkgs / "artifacts")
        blob(pkgs / "artifacts", 3)
        fixtures["clone-artifacts-file"] = (holder, pkgs, "source-packages", "artifacts is not a directory")
        for holder, *_rest in fixtures.values():
            settle(holder, 3)

        for name, (_holder, tree, kind, want) in fixtures.items():
            assert hh._nested_cache_kind(tree) == kind, name
            assert hh._nested_shape_refusal(tree, kind) == want, (name, hh._nested_shape_refusal(tree, kind))
        found = rule_paths(hh.rule_xcode_scratch())
        assert not found & {str(t) for _h, t, _k, _w in fixtures.values()}, sorted(found)
        report = clean_main(hh, ["--clean", "--json", "--categories=xcode-scratch"], 30.0)
        assert report["applied_count"] == 0, report
        assert all(t.is_dir() for _h, t, _k, _w in fixtures.values())


def test_a_reaped_lsof_timeout_is_no_verdict_that_lsof_works(hh):
    """A run whose every lsof timed out and was reaped asked lsof (lsof_probed)
    but learned nothing, so it must not report lsof as working: the engine
    would record 0 and post "can check open files again" while every check
    read as in use.  lsof_answered says whether any lsof gave an answer."""
    clock = FakeClock()

    def scan_that_asks_lsof(*_a, **_kw):
        hh.open_handles("/x")
        return []

    def run_report(run_side_effect):
        _reset_open_snapshot(hh)
        out, err = io.StringIO(), io.StringIO()
        with fake_time(hh, clock), \
                mock.patch.object(hh, "scan", side_effect=scan_that_asks_lsof), \
                mock.patch.object(hh, "read_band", return_value=calm_band(hh)), \
                mock.patch.object(hh.subprocess, "run", side_effect=run_side_effect), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            assert hh.main(["--clean", "--json", "--budget-sec=60"]) == 0
        report = json.loads(out.getvalue())
        return (report["lsof_wedged"], report["lsof_probed"], report["lsof_answered"])

    try:
        reaped = subprocess.TimeoutExpired("lsof", 1)
        assert run_report(reaped) == (False, True, False), "every look timed out and was reaped"
        listing = completed(0, "p1\nn/y/blob.bin\n")
        assert run_report(lambda argv, **kw: listing) == (False, True, True), "the listing answered"
        per_path = {"pfn": completed(1, ""), "/x": completed(1, "")}
        assert run_report(lambda argv, **kw: per_path[argv[-1]]) == (False, True, True), \
            "the listing failed and the per-path look answered nothing open"
        bad = {"pfn": completed(1, ""), "/x": completed(2, "")}
        assert run_report(lambda argv, **kw: bad[argv[-1]]) == (False, True, False), \
            "a per-path look that exited badly is no answer"
    finally:
        _reset_open_snapshot(hh)


def main() -> int:
    hh = load_engine()
    # The stuck-lsof probe runs ps.  Every test reads "nothing stuck" from it, so
    # a mocked subprocess.run sees only the calls the test expects.  The probe's
    # own tests use the real one, kept here.
    hh.real_count_stuck_lsof = hh._count_stuck_lsof
    hh._count_stuck_lsof = lambda: 0
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    failed = 0
    for t in tests:
        try:
            # The engine keeps one lsof snapshot per process.  Reset it so a
            # test never inherits an earlier test's answer.
            _reset_open_snapshot(hh)
            # main() sets these per run; a direct rule call must not inherit them.
            hh.SIZE_ASK_FIRST = False
            hh._REPORT_DEPENDENCY_TREES = True
            t(hh)
            print(f"  ok   {t.__name__}")
        except AssertionError as e:
            failed += 1
            print(f"  FAIL {t.__name__}: {e}")
        except Exception as e:                       # noqa: BLE001
            failed += 1
            print(f"  ERR  {t.__name__}: {type(e).__name__}: {e}")
    print(f"\n{len(tests) - failed}/{len(tests)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
