"""Cooperative monotonic run deadlines and owned child process groups.

Checks bound work between filesystem calls; they cannot interrupt a stuck kernel syscall.
The outer watchdog remains responsible for that final containment boundary.
"""
from __future__ import annotations

import contextvars
import functools
import os
import signal
import subprocess
import time
import threading
from contextlib import contextmanager
from typing import Callable, Optional


class BudgetExceeded(Exception):
    pass


class WorkBudget:
    def __init__(self, seconds: float, monotonic: Callable[[], float] = time.monotonic):
        self.monotonic = monotonic
        self.deadline = monotonic() + max(0.0, seconds)

    def remaining(self) -> float:
        return max(0.0, self.deadline - self.monotonic())

    def check(self) -> None:
        if self.remaining() <= 0:
            raise BudgetExceeded("maintenance work budget exhausted")

    def timeout(self, seconds: float) -> float:
        self.check()
        return min(seconds, self.remaining())


_current = contextvars.ContextVar("vacuum_work_budget", default=None)
_children: dict[int, subprocess.Popen] = {}
_children_lock = threading.RLock()
_shutdown = False


def current():
    return _current.get()


def check() -> None:
    if current() is not None:
        current().check()


def timeout(seconds: float) -> float:
    return current().timeout(seconds) if current() is not None else seconds


@contextmanager
def scope(work_budget):
    token = _current.set(work_budget)
    try:
        yield work_budget
    finally:
        _current.reset(token)


def bounded_run(method):
    """Nested watch/pressure runs share one deadline; independent calls start afresh."""
    @functools.wraps(method)
    def wrapped(self, *args, **kwargs):
        previous = getattr(self, "_active_record", None)
        work_budget = current()
        if work_budget is None:
            work_budget = WorkBudget(self._work_budget_seconds, self._monotonic)
            deadline = getattr(self, "_work_deadline", None)
            if deadline is not None:
                work_budget.deadline = min(work_budget.deadline, deadline)
        try:
            with scope(work_budget):
                return method(self, *args, **kwargs)
        finally:
            self._active_record = previous
    return wrapped


def spawn(argv, **kwargs):
    # Spawning and registering are atomic against watchdog shutdown.
    with _children_lock:
        if _shutdown:
            raise BudgetExceeded("maintenance watchdog is shutting down child work")
        proc = subprocess.Popen(argv, start_new_session=True, **kwargs)
        _children[proc.pid] = proc
        return proc


def close_output_pipes(proc) -> None:
    for stream in (proc.stdout, proc.stderr):
        if stream is not None:
            try:
                stream.close()
            except (OSError, ValueError):
                pass


def kill_group(proc) -> bool:
    """Stop/reap the owned group without waiting for inherited pipe EOF.

    A descendant that starts another session is outside this group's scope.
    It may keep stdout open after the owned group stopped; that is not evidence
    that this group is still alive, and must not wedge the lock barrier.
    """
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except OSError:
        try:
            proc.kill()
        except OSError:
            pass
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        # SIGKILL did not end the leader: it is stuck in the kernel.  That is
        # only safe to walk away from when nothing in the group can change
        # the disk, and group_stopped decides that from the members' states
        # and executables (an lsof leader on a dead mount, HH-258).
        pass
    except (OSError, ValueError):
        return False
    if group_stopped(proc.pid):
        close_output_pipes(proc)
        with _children_lock:
            _children.pop(proc.pid, None)
        return True
    return False


# Executables that may outlive their group's shutdown without holding the
# housekeeper lock.  lsof only reads the open-file tables: it cannot unlink,
# truncate or write anything, so a cleaner that overlaps it cannot race it.
# It is also the one tool that gets stuck where SIGKILL cannot reach it: on a
# filesystem that stops answering it sits in uninterruptible wait for good.
# 2026-12-03 one such lsof kept a group "alive", and the tick's watchdog held
# the lock for 13 hours waiting on it.  Any other live member still holds the
# lock, exactly as before: a deleting child must never overlap a peer.
HARMLESS_LINGERING_EXECUTABLES = frozenset({"lsof"})


def _group_rows(stdout: str, pgid) -> list[tuple[str, str]]:
    """(state, executable name) for every process in the group, from `ps -axo pgid=,stat=,ucomm=`.

    On macOS ucomm is the name the kernel took from the executed file at exec,
    at most 16 characters and never argument text.  comm is not used: on macOS
    it is argv[0] as the process left it, which any process can set, and a
    node process's title.  On Linux procps reads ucomm from the task's comm,
    which a process can rewrite itself (prctl PR_SET_NAME, /proc/self/comm, a
    node process.title), so there a running process can name itself lsof and
    have its group counted stopped.  That is not reached in production: the
    engine runs no step but resource_sample off macOS (engine._dispatch), and
    the server's own maintenance does not use this module.  A name can hold
    spaces, so a row is split at most twice."""
    rows = []
    for row in stdout.splitlines():
        parts = row.split(None, 2)
        if len(parts) >= 2 and parts[0] == str(pgid):
            rows.append((parts[1], parts[2].strip() if len(parts) == 3 else ""))
    return rows


def group_stopped(pgid) -> bool:
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    # Reparented zombies cannot execute or touch the filesystem, but kill(0)
    # continues to see them until init reaps them.  Inspect states and
    # executable names, never argv.
    try:
        states = subprocess.run(["ps", "-axo", "pgid=,stat=,ucomm="], capture_output=True,
                                text=True, timeout=2, start_new_session=True)
        if states.returncode != 0:
            return False
        matches = _group_rows(states.stdout, pgid)
        if matches:
            return all(state.startswith("Z") or executable in HARMLESS_LINGERING_EXECUTABLES
                       for state, executable in matches)
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            return True
        return False
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return False


@contextmanager
def child_barrier(on_wait=None, monotonic=time.monotonic, sleep=time.sleep):
    """Retain the lock for live/unknown children; report each 30s of drain."""
    try:
        yield
    finally:
        started = monotonic()
        last_notice = started
        while True:
            with _children_lock:
                children = list(_children.values())
            stopped = True
            for index, proc in enumerate(children):
                stopped = kill_group(proc) and stopped
                now = monotonic()
                pending = not stopped or index + 1 < len(children)
                if pending and on_wait is not None and now - last_notice >= 30:
                    last_notice = now
                    try:
                        on_wait(max(0.0, now - started))
                    except Exception:
                        pass  # observability failure must never release a live group
            if stopped:
                break
            sleep(.1)


def unregister(proc):
    # Closing its pipes and exiting does not prove a leader's children stopped.
    if group_stopped(proc.pid):
        with _children_lock:
            _children.pop(proc.pid, None)
        return
    if not kill_group(proc):
        raise ChildProcessError("owned child process group could not be proven stopped")


def terminate_all() -> bool:
    """Kill/reap every owned group; False means lock release is not proven safe."""
    global _shutdown
    with _children_lock:
        _shutdown = True
        children = list(_children.values())
    return all([kill_group(proc) for proc in children])


# Executables this process saw survive SIGKILL: stuck in the kernel, where
# every later copy would get stuck beside them.  Per process, and a tick is
# one process.  HH-258: each lane check used to start a fresh lsof after the
# last one stuck, and they piled up.
_stuck_executables: set[str] = set()

# The line hoghunter-clean draws too: a process in uninterruptible wait this
# long is stuck, not slow, and with this many of one executable already stuck
# on the host, another copy would only join them.  That catches the copies
# earlier ticks left behind, which the per-process set above cannot see.
STUCK_MIN_AGE_SEC = 600
STUCK_PILE_LIMIT = 3
# What the host probe found, per executable.  Asked once per process, and
# only a probe that answered is remembered.
_stuck_on_host: dict[str, int] = {}


def _etime_seconds(text: str) -> Optional[int]:
    """ps etime ([[dd-]hh:]mm:ss) in seconds, or None when it does not parse."""
    rest = text.strip()
    days = 0
    if "-" in rest:
        day_text, rest = rest.split("-", 1)
        if not day_text.isdigit():
            return None
        days = int(day_text)
    parts = rest.split(":")
    if not 2 <= len(parts) <= 3 or not all(p.isdigit() for p in parts):
        return None
    hours, minutes, seconds = [0] * (3 - len(parts)) + [int(p) for p in parts]
    return ((days * 24 + hours) * 60 + minutes) * 60 + seconds


def stuck_on_host(executable: str) -> int:
    """How many processes of this executable have sat in uninterruptible wait for STUCK_MIN_AGE_SEC or more.

    Names and states only, never argv.  macOS marks uninterruptible wait U and
    Linux marks it D.  A probe that fails answers 0, so the caller goes on to
    its own bounded run rather than skip on a guess, and the failure is not
    remembered: the next call asks ps again, so one ps that failed cannot
    stand for "no pile" for the rest of the tick.  The callers ask at most
    once per lane report and once per LSOF_CACHE_SECONDS, so a ps that keeps
    failing costs a few bounded probes, not one per lane."""
    with _children_lock:
        if executable in _stuck_on_host:
            return _stuck_on_host[executable]
    count = 0
    try:
        rows = subprocess.run(["ps", "-axo", "pid=,stat=,etime=,ucomm="], capture_output=True,
                              text=True, timeout=2, start_new_session=True)
        if rows.returncode != 0:
            return 0
        for row in rows.stdout.splitlines():
            # ucomm is the executed file's name on macOS, never argv;
            # on Linux a process can set it (see _group_rows), which
            # here can only make the lane check fail closed.  It can hold
            # spaces, so it is split off last.
            parts = row.split(None, 3)
            if len(parts) != 4 or parts[1][:1] not in ("U", "D"):
                continue
            if parts[3].strip() != executable:
                continue
            age = _etime_seconds(parts[2])
            if age is not None and age >= STUCK_MIN_AGE_SEC:
                count += 1
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return 0
    with _children_lock:
        _stuck_on_host[executable] = count
    return count


def stuck(executable: str) -> bool:
    """True when another child running this executable would only get stuck.

    That is once a child running it could not be stopped in this process, or
    when the host already has STUCK_PILE_LIMIT of them stuck in the kernel."""
    with _children_lock:
        if executable in _stuck_executables:
            return True
    return stuck_on_host(executable) >= STUCK_PILE_LIMIT


def run_process(argv, **kwargs):
    """subprocess.run subset used by lane probes, with descendant containment.

    Bounded: a child that overruns is killed and given 5 s to go, and then the
    caller gets its TimeoutExpired whether or not the child went."""
    seconds = timeout(float(kwargs.pop("timeout", 60)))
    capture = kwargs.pop("capture_output", False)
    if capture:
        kwargs["stdout"] = subprocess.PIPE
        kwargs["stderr"] = subprocess.PIPE
    proc = spawn(argv, **kwargs)
    try:
        out, err = proc.communicate(timeout=seconds)
    except BaseException:
        kill_group(proc)
        if isinstance(proc, subprocess.Popen) and proc.poll() is None:
            with _children_lock:
                _stuck_executables.add(os.path.basename(str(argv[0])))
        raise
    unregister(proc)
    return subprocess.CompletedProcess(argv, proc.returncode, out, err)
