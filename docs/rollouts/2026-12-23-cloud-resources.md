# Cloud Resources (HH-293)

Cloud Resources is separate from the existing Windows Resources panel and the
existing Server screens. On a Mac, open Dashboard > Cloud Resources. On iPhone,
use the server icon in the toolbar, including when no Mac is paired or available,
or open Cloud Resources in the Server tab.

A device registration stays on this app install. An existing Windows source
on the Mac is copied once into Cloud Resources, leaving the old configuration
and floating window intact. Register the full HTTPS URL for
an existing, private Tailscale Serve route ending in `/hoghunter/resources.json`.
Do not use Tailscale Funnel. The tailnet administrator controls which peers can
read the route. An HTTPS URL alone does not prove that a route is private.
Hog Hunter does not change the tailnet, copy Mac credentials to iPhone, or enable
access to a management server. Reads use normal TLS, GET only, no redirects, a
64 KiB payload limit. Reads run while Hog Hunter is running on the Mac and
while the iPhone app is in the foreground. A device's
last reading remains visibly labeled with its age if a later read fails.

## Linux snapshot producer

`scripts/server-status/cloud_resources.py` reads aggregate CPU time, memory, and
explicitly selected filesystems. It is not a web server. It writes a separate,
atomic schema-1 file and does not touch the existing server-status file, its timer,
or the management daemon. No privileged input, host paths, process details, or
configuration secrets are emitted. The default filesystem is `Root` (`/`). The
operator can pass multiple `--disk LABEL PATH` options. Use only non-sensitive
labels for the host and filesystems. The output is mode 0600: a host operator must
choose a private output directory and give only the approved serving component
access to the one snapshot. Never serve its entire directory or root status file.

## Widgets (HH-294)

On both platforms, Host is available in small, medium, and large; choose one
host in Edit Widget. Hosts is available in medium and large. Choose all hosts
or a subset: the local or paired Mac, the configured server where already
permitted, and configured cloud devices. Medium shows up to two hosts with
metrics, and large shows up to six. The widget labels the visible count when
hosts are left out. Tap to see the full list in Cloud Resources. Widgets show
the app's last readings, with freshness and age. Opening the iPhone app can
refresh the cache; WidgetKit does not contact cloud devices on its own.
The shared container holds only IDs, short display names, percentages, sample
times, and status. The existing iPhone Mac/Server widget is unchanged.

## Release acceptance

- A fresh AWS Windows reading and a fresh Linux reading from an enrolled iPhone
  while the paired Mac is unavailable. Verify both on the authorized tailnet, not
  by changing access rules or deactivating the Mac's services.
- Two devices, persistence of the selected device IDs, stale and unavailable
  states, malformed/unsupported responses, and the prior Windows and Server UI.
- Compare both app layouts at native size. HH-294 covers native widgets and their
  independent signed extension and cache validation on both platforms.

The existing paired-Mac Server tab remains in place for the existing Linux
server. This first direct client does not introduce a general relay or deploy a
new route; those decisions await authorized endpoint qualification.

## Mac widget App Group (2026-12-31)

The Mac app and its widgets share the cache through
`CC8UTF7ATG.com.simplewithus.hoghunter`. The `group.` identifier needs a
provisioning profile for a sandboxed extension to open it without a prompt, and
the Developer ID build embeds none. iOS still uses
`group.com.simplewithus.hoghunter`. The other Mac preferences stay where they are.
