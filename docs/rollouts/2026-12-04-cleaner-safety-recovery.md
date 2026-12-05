# Mac Cleaner Safety and Live Pressure

HH-264 completes the Mac safety portion of HH-263.  Directory discovery keeps its depth and entry limits.  Before removal, the cleaner checks each selected directory for a keep marker with a deadline.  A marker, cancellation, timeout, or unreadable subtree leaves the directory in place.

The local cleanup regimen uses recent CPU idle ticks to shape its work.  It shares the live sampler’s kernel tick reader and takes its compiler check off the main actor.  The housekeeper’s existing fail-closed guard is covered by a stale-lock takeover fixture.

The recovered deep-marker regression failed on the previous cleaner check.  The guard-open regression already passed on main.
