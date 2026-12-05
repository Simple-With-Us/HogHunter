# Hog Hunter Cross-Platform Reliability

HH-265 addresses verified Mac, iPhone, widget, and collector findings from HH-263.

- Mac alerts keep the last server failure visible during a retry.  Historical Activity is keyed to the selected window, grouping, and sort, including when a paired iPhone fetches history with no Mac window open.  Activity sort help describes the top-25 scope, and VoiceOver identifies the alert and the associated action.
- Bonjour code and approval pairing share one cancellable attempt.  Forget Mac and a definitive credential rejection clear widget data, and delayed cleanup results apply only to their original connection.  Discovery preserves Sample Data, onboarding scrolls at larger text sizes, and compact widgets show the sample age.
- Scheduled server reads follow the timer while the on-demand freshness check and coalesced refresh remain in place.  The collector caps directory measurement, reuses a single Docker inventory for three snapshot sections, and reads fallback RSS only when it needs it.

The Mac’s existing approval prompt can remain visible after the phone cancels.  Native iPad support, SSH process-lifecycle improvements, and Linux companion integration need separate design and verification.
