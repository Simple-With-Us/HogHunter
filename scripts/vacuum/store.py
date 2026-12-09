from __future__ import annotations

import json
import os
import re
import stat
import sys
import time
import uuid
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Callable, Iterator, Optional

from .config import DEFAULT_HISTORY_MAX_RUNS, expand_path, load_config
from .models import RunRecord, TriggerKind

try:
    import fcntl
except ImportError:  # pragma: no cover — non-Unix test hosts
    fcntl = None  # type: ignore[assignment]


# The files the store keeps in its data folder.  Every one is written
# through `_atomic_write`, so these are also the only names a temporary file
# of the store can carry: `<name>.<32 hex>.tmp`.
HISTORY_FILE = "history.json"
SCHEDULER_STATE_FILE = "scheduler-state.json"
STATUS_FILE = "status.json"
ALERT_STATE_FILE = "alert-state.json"
PARTIAL_RUN_FILE = "partial-run.json"
CONFIG_FILE = "config.json"
STORE_FILES = (
    HISTORY_FILE,
    SCHEDULER_STATE_FILE,
    STATUS_FILE,
    ALERT_STATE_FILE,
    PARTIAL_RUN_FILE,
    CONFIG_FILE,
)

# A temporary file `_atomic_write` left behind: one of the store's own names,
# a dot, the 32 lowercase hex digits of `uuid4().hex`, and `.tmp`.  Matched
# whole (`fullmatch`), so nothing before or after the name can slip through.
_STORE_TEMP_NAME = re.compile(
    "(?:" + "|".join(re.escape(name) for name in STORE_FILES) + r")\.[0-9a-f]{32}\.tmp"
)

# A store write takes milliseconds, so a temporary file this old belongs to no
# live write: a process that died between the write and the rename left it.
STALE_TEMP_SECONDS = 3600.0


class VacuumStore:
    def __init__(self, cfg: dict[str, Any], home: Path | None = None) -> None:
        self.home = home or Path.home()
        self.cfg = cfg
        self.data_dir = expand_path(str(cfg.get("data_dir", "")), self.home)
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.history_path = self.data_dir / HISTORY_FILE
        self.state_path = self.data_dir / SCHEDULER_STATE_FILE
        self.status_path = self.data_dir / STATUS_FILE
        self.alert_state_path = self.data_dir / ALERT_STATE_FILE
        self.partial_run_path = self.data_dir / PARTIAL_RUN_FILE
        self.config_path = self.data_dir / CONFIG_FILE
        self._lock_path = self.data_dir / ".store.lock"

    @classmethod
    def open(cls, home: Path | None = None) -> "VacuumStore":
        return cls(load_config(home=home), home=home)

    def new_run(self, trigger: TriggerKind, band: str = "cheap", pressure: bool = False) -> RunRecord:
        return RunRecord(
            run_id=uuid.uuid4().hex[:12],
            trigger=trigger,
            started_at=time.time(),
            band=band,
            pressure=pressure,
        )

    def append_run(self, record: RunRecord) -> None:
        def updater(history: list[dict[str, Any]]) -> list[dict[str, Any]]:
            history.append(record.as_dict())
            max_runs = int(self.cfg.get("history_max_runs", DEFAULT_HISTORY_MAX_RUNS))
            if len(history) > max_runs:
                history = history[-max_runs:]
            return history

        self._locked_json_update(self.history_path, [], updater)

    def load_history(self) -> list[dict[str, Any]]:
        if not self.history_path.is_file():
            return []
        try:
            return json.loads(self.history_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return []

    def write_partial_run(self, record: RunRecord) -> None:
        """Record what a run has reclaimed so far, before the run finishes.

        A tick the watchdog kills still has to report what it reclaimed.  The
        finished run is appended to the history when it completes, so this is
        the in-progress copy: one file, overwritten as the run advances.  Once
        the run finishes, `clear_partial_run` rewrites it to an empty object
        (`{}`); the file itself stays, and the status reads `{}` as no run in
        progress.
        """
        self._locked_json_update(self.partial_run_path, {}, lambda _: record.as_dict())

    def load_partial_run(self) -> dict[str, Any]:
        if not self.partial_run_path.is_file():
            return {}
        try:
            return json.loads(self.partial_run_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return {}

    def clear_partial_run(self, run_id: str | None = None) -> None:
        """Mark that no run is in progress, by rewriting the file to `{}`.

        The file is never removed.  With a `run_id`, only that run's own
        checkpoint is cleared, and another run's is left as it is.
        """
        # A peer that merely skipped the housekeeper lock must not erase the
        # holder's live checkpoint.  Compare and clear under the store lock.
        self._locked_json_update(
            self.partial_run_path, {},
            lambda current: {} if run_id is None or current.get("run_id") == run_id else current,
        )

    def last_run_for(self, trigger: str) -> Optional[dict[str, Any]]:
        for raw in reversed(self.load_history()):
            if raw.get("trigger") == trigger and not self.is_lock_skip(raw):
                return raw
        return None

    @staticmethod
    def is_lock_skip(raw: dict[str, Any]) -> bool:
        steps = raw.get("steps") or []
        if any(s.get("status") == "failed" for s in steps) or int(raw.get("exit_code") or 0) != 0:
            return False
        return raw.get("outcome") == "skipped" or (
            any(s.get("step_id") == "housekeeper_lock" and s.get("status") == "skipped" for s in steps)
            and not any(s.get("status") == "ran" for s in steps)
        )

    def scheduler_state(self) -> dict[str, Any]:
        if not self.state_path.is_file():
            return {}
        try:
            return json.loads(self.state_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return {}

    def touch_scheduler(self, key: str, when: float | None = None) -> None:
        def updater(state: dict[str, Any]) -> dict[str, Any]:
            state[key] = when or time.time()
            return state

        self._locked_json_update(self.state_path, {}, updater)

    def merge_scheduler_state(self, updates: dict[str, Any]) -> None:
        if not updates:
            return

        def updater(state: dict[str, Any]) -> dict[str, Any]:
            state.update(updates)
            return state

        self._locked_json_update(self.state_path, {}, updater)

    def publish_status(self, payload: dict[str, Any]) -> None:
        payload["updated_at"] = time.time()
        # Under the store lock, like every other write, so the stale-temp
        # sweep (which holds the lock) can never remove this write's
        # temporary file between its write and its rename.
        with self._store_lock():
            self._atomic_write(self.status_path, payload)

    def load_status(self) -> dict[str, Any]:
        if not self.status_path.is_file():
            return {}
        try:
            return json.loads(self.status_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return {}

    def load_alert_state(self) -> dict[str, Any]:
        if not self.alert_state_path.is_file():
            return {}
        try:
            return json.loads(self.alert_state_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return {}

    def save_alert_state(self, state: dict[str, Any]) -> None:
        # Under the store lock, for the same reason as `publish_status`:
        # the alert thread writes this concurrently with a tick's sweep.
        with self._store_lock():
            self._atomic_write(self.alert_state_path, state)

    def save_step_toggles(self, steps: dict[str, bool]) -> None:
        cfg_path = self.config_path

        def updater(user_cfg: dict[str, Any]) -> dict[str, Any]:
            step_cfg = user_cfg.setdefault("steps", {})
            for step_id, enabled in steps.items():
                step_cfg.setdefault(step_id, {})["enabled"] = bool(enabled)
            return user_cfg

        self._locked_json_update(cfg_path, {}, updater)
        self.cfg = load_config(cfg_path, self.home)

    def save_config_value(self, key_path: str, value: Any) -> None:
        cfg_path = self.config_path

        def updater(user_cfg: dict[str, Any]) -> dict[str, Any]:
            keys = key_path.split(".")
            d = user_cfg
            for k in keys[:-1]:
                d = d.setdefault(k, {})
            d[keys[-1]] = value
            return user_cfg

        self._locked_json_update(cfg_path, {}, updater)
        self.cfg = load_config(cfg_path, self.home)

    def save_coolify_host(self, host: str) -> None:
        cfg_path = self.config_path

        def updater(user_cfg: dict[str, Any]) -> dict[str, Any]:
            user_cfg["coolify_ssh_host"] = host
            return user_cfg

        self._locked_json_update(cfg_path, {}, updater)
        self.cfg = load_config(cfg_path, self.home)

    def prune_stale_temps(
        self,
        max_age_seconds: float = STALE_TEMP_SECONDS,
        now: Callable[[], float] = time.time,
    ) -> int:
        """Remove temporary files the store's own writes left behind, and
        return how many were removed.

        `_atomic_write` writes `<file>.<32 hex>.tmp` and renames it into
        place.  A process that dies between the two (the tick watchdog's
        `os._exit`, a launchd SIGKILL) runs no cleanup and strands the
        temporary file, and each write picks a new name, so they pile up.

        Only names `_STORE_TEMP_NAME` matches in the data folder are touched,
        only plain files, by an `lstat` that follows no link (a link, a
        folder or anything else is left alone), and only those untouched for
        `max_age_seconds`.  The age is read from `now`, the real clock by
        default, since it is compared with the files' own times.

        It holds the store lock while it looks and removes, and every write
        of the store — `publish_status` and `save_alert_state` included —
        takes the same lock, so no write can be between its temporary file
        and its rename while the sweep looks.  A lock that stays busy means
        no sweep this time, and the next tick tries again.  It never raises,
        because housekeeping must never stop a tick, but a failure is not
        silent: the first failure reason goes to stderr, the way
        `maintain._wedge_banner` records its outcome, so a sweep that has
        stopped working is diagnosable instead of invisible.  The caller
        logs how many were removed.
        """
        removed = 0
        failure: str | None = None
        try:
            cutoff = now() - float(max_age_seconds)
            with self._store_lock():
                with os.scandir(self.data_dir) as entries:
                    names = [entry.name for entry in entries if _STORE_TEMP_NAME.fullmatch(entry.name)]
                for name in names:
                    path = self.data_dir / name
                    try:
                        st = os.lstat(path)
                        if stat.S_ISREG(st.st_mode) and st.st_mtime < cutoff:
                            os.unlink(path)
                            removed += 1
                    except OSError as exc:
                        if failure is None:
                            failure = f"{type(exc).__name__}: {exc}"
                        continue
        except Exception as exc:  # noqa: BLE001 -- a failed sweep must never stop the tick
            failure = f"{type(exc).__name__}: {exc}"
        if failure is not None:
            try:
                sys.stderr.write(
                    f"[hoghunter] stale-temp sweep removed {removed} file(s) before failing: {failure}\n"
                )
                sys.stderr.flush()
            except Exception:  # noqa: BLE001 -- reporting must never stop the tick either
                pass
        return removed

    @contextmanager
    def _store_lock(self) -> Iterator[None]:
        """Hold the store's own lock, `.store.lock` in the data folder."""
        self._lock_path.parent.mkdir(parents=True, exist_ok=True)
        with open(self._lock_path, "a+", encoding="utf-8") as lockf:
            if fcntl is not None:
                # Bounded wait: a wedged peer must surface as an error,
                # never as a silent hang (2026-10-20 reclaim livelock).
                deadline = time.monotonic() + 5.0
                while True:
                    try:
                        fcntl.flock(lockf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        if time.monotonic() >= deadline:
                            raise TimeoutError(
                                "vacuum store lock busy for over 5s; refusing to hang"
                            ) from None
                        time.sleep(0.05)
            try:
                yield
            finally:
                if fcntl is not None:
                    fcntl.flock(lockf.fileno(), fcntl.LOCK_UN)

    def _locked_json_update(
        self,
        path: Path,
        default: Any,
        updater: Callable[[Any], Any],
    ) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        with self._store_lock():
            current = default
            if path.is_file():
                try:
                    current = json.loads(path.read_text(encoding="utf-8"))
                except (OSError, json.JSONDecodeError):
                    current = default
            new_data = updater(current)
            self._atomic_write(path, new_data)

    @staticmethod
    def _atomic_write(path: Path, data: Any) -> None:
        """Write `data` as JSON to a new temporary file beside `path`, then
        rename it into place, so a reader sees the old file or the new one and
        never half of one.

        When the write or the rename fails, or is interrupted (a
        KeyboardInterrupt included), the temporary file is removed and the
        error goes on up.  `os._exit` and SIGKILL run no cleanup at all, so
        `prune_stale_temps` sweeps what they strand.
        """
        path.parent.mkdir(parents=True, exist_ok=True)
        payload = json.dumps(data, indent=2) + "\n"
        tmp = path.with_name(f"{path.name}.{uuid.uuid4().hex}.tmp")
        try:
            tmp.write_text(payload, encoding="utf-8")
            tmp.replace(path)
        except BaseException:
            try:
                tmp.unlink()
            except OSError:
                # Already gone (the open never created it, or the rename
                # moved it), or it cannot be removed: either way the error
                # that matters is the one being raised.
                pass
            raise
