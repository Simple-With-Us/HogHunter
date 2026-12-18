# Protect Earlier Checkout Work

HH-291 follows a cleanup where an older commit was reachable only through the checkout’s HEAD reflog.  A clean checkout and a merged pull request covered its current tip.  Removing the checkout would have deleted the log that still named the earlier work.

The Mac maintenance runner checks the linked checkout’s own HEAD log during planning and again after the live process checks before removal.  It checks both sides of each transition against local branches, remote-tracking refs and tags.  Another temporary checkout’s detached HEAD cannot cover the commit.  Commit replacements and grafts do not supply coverage.

An unreadable, missing, redirected, oversized or changing log holds the checkout for review.  The same applies to an unknown commit or a failed Git query.  The limits are 1 MiB and 512 distinct object IDs, including the null sentinel.  Maintenance reports the reason without printing log messages or author information.

For a held checkout, inspect its local HEAD history privately.  Preserve and verify any unique revisions before reviewing them against current main.  A new branch or tag can keep a revision reachable, but says nothing about whether the change has shipped.  The check never creates a reference, publishes code or authorizes a deletion on its own.

Run `python3 -B scripts/test-vacuum-lanes.py TestRecheck TestRetire` for the targeted Git fixtures.
