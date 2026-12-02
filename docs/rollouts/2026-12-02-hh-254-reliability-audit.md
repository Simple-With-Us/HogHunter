# Hog Hunter Reliability Audit

HH-254 reviewed the Mac menu bar app and dashboard, the iPhone companion, and the server readings and maintenance they share.  The first pass prioritized misleading status and failures that could stop someone from connecting or finding the right process.

## Changes in HH-254

| Area | Finding | Change |
| --- | --- | --- |
| iPhone connection | Invalid ports could trap during conversion.  A revoked manual connection could end up in a Bonjour-only pairing flow. | Validate ports before converting.  Reopen the saved address with a blank, masked pairing field and stop polling the rejected credential. |
| iPhone status | A cached snapshot could still show an all-clear.  A healthy Mac can sample every 30 seconds in the background. | Mark cached issues as last known, withhold the calm verdict until the reading is current, and use the Mac cadence when evaluating sample age.  Show Mac connection freshness on the Server tab. |
| Mac Activity | The live CPU leader depended on the visible Activity slice.  Historical ascending order could change which rows appeared.  Near-tied live rows could reorder inconsistently. | Read the live leader from the full current sample, keep the same ranked historical rows in both directions, and use consistent tie-breaks. |
| Server charts | A successful connection could make an old collector snapshot look current and repeat its CPU value as a new observation. | Date snapshot points from the collector and preserve the last read error through retries.  Keep the live CPU probe independent. |
| Server maintenance | A scan, a plan, and a completed run could be hard to distinguish.  Missing history could be shown as empty. | Share one summary across Mac and iPhone.  Display operation type, confirmed removal count, and measured available-space change separately when reported. |

## Further Work, in Priority Order

1. Evaluate Mac runaway CPU issues against the complete live sample, independent of the Activity window, sort and row limit.  Verify that Quit still resolves a current authorized process or group before offering it for a flagged row.
2. Make pairing cancellation invalidate late Bonjour approvals and keep discovery from interrupting Sample Data.  Surface local-network permission failures and clear the widget’s last-known cache when forgetting a Mac, including late-response races.
3. Measure historical coverage from observed sample timestamps and gaps across mixed refresh cadences.  Search the full current sample while retaining the short ranked list as the default.
4. Audit the iPhone at large Dynamic Type sizes and with VoiceOver.  Reflow crowded controls, make onboarding scroll on short displays, and clarify what CPU-alert settings change.  Validate iPad layout separately before expanding device support.
5. Continue the separately owned server disk-inventory and reclaim work.  Verify coverage and free-space attribution per volume, and keep scheduled removal policies distinct from scan results.

App and server clocks should be tested independently.  Fixture checks can exercise invalid ports, older snapshots, frozen server data, changing views, and maintenance outcomes without changing a process, deleting files, or running maintenance on a host.  A real iPhone on Wi-Fi and Tailscale is needed to verify the complete approval and reconnection flow.
