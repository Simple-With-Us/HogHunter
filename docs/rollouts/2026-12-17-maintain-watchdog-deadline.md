# Keep Maintenance Within the Watchdog Deadline

On December 17 a Mac watch tick entered pressure cleanup at 8:14 PM.  Its 900-second watchdog fired at 8:27 PM with the checkpoint still on reclaim.  The job exited with code 3.  The machine was heavily loaded, with about 36 GiB of swap in use.

HH-288 carries the first monotonic watchdog deadline through scheduler setup into the engine.  Time spent loading modules, opening the store and selecting a cadence now counts against the same deadline.  The engine leaves 120 seconds for finishing the tick.  A nested watch and pressure run share the same clock, and a delayed checkpoint can no longer extend a step beyond its parent deadline.

When a busy Mac reports lean or hard pressure and other steps follow, reclaim takes half the remaining work window, allowing at least 30 seconds of cleaning plus the existing 180-second shutdown grace when they fit.  With less time available, the parent deadline still binds.  A normal-load run or a single manual reclaim keeps its existing budget.  Pressure still selects the same cleaning rules, with the same open-file, keep and identity checks.

The managed launcher stages this change from main on its next successful update.  Check the active revision receipt, the next scheduled exit and the recorded pressure step durations separately.  An earlier hung tick can leave a partial receipt until another run replaces it.
