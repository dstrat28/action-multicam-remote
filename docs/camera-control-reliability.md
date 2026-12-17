# Camera connection and command reliability

## Work during recording

Discovery pauses while a camera is recording, all paired cameras are connected,
and pairing and pending Start/Stop recovery are idle. Manage Cameras, a dropped
camera, or a pending command permits discovery again. Connected Nano cameras
retain discovery because their sleep advertisements can invalidate an apparently
live link. Pausing preserves explicit scan intent and every camera connection;
advertisements queued before the pause are ignored.

Battery and storage remain available to the iPhone, Apple Watch and CarPlay.
Insta360 SDK elapsed time is published only while that camera's details are
visible in an active iPhone/iPad scene. Each detail view owns its visibility
request, so hiding one window cannot suppress another. Health and recording
confirmation continue regardless of display visibility.

## GoPro

The transport queues one logical request at a time. Bluetooth write completion
and the corresponding camera response must both arrive before the next request
starts. Command, settings, query, and network-management replies are separated;
unsolicited status and preset notifications cannot complete a request. Outgoing
messages are fragmented for CoreBluetooth's negotiated write length, including
GoPro continuation counters.

A missing ATT completion invalidates the connection. Capture requests also fail
and close the session if their camera acknowledgement times out, preventing a
late shutter response from being assigned to another capture request. Unsent
Start commands retain their existing expiration and Stop replacement behavior.
Read-only startup/status requests may recover after a response timeout. Mutating
commands are not automatically replayed by the transport.

Startup polls hardware information until success and retries read-only status
setup within the connection deadline. The app waits for successful hardware-info
and busy/encoding status before declaring readiness. First-time GoPro pairing
gets 90 seconds for system approval; ordinary reconnect deadlines stay bounded.

References: [Open GoPro BLE setup](https://gopro.github.io/OpenGoPro/docs/ble/protocol/ble_setup/)
and [GoEasyPro's response sequencing](https://github.com/sepp89117/GoEasyPro_Android/blob/eaec96b2c72e871ee32928a310325cfcebe410c9/app/src/main/java/com/sepp89117/goeasypro_android/gopro/GoProDevice.java).
The implementation is original Swift; GPL GoEasyPro code is not incorporated.

## DJI R SDK

Record, photo, and mode requests have a five-second maximum queued lifetime.
These requests set R SDK's response-required flag. Their three-second camera-ACK deadline starts when handed to CoreBluetooth,
not when first queued. A response must match both the sequence and command type.
Expired writes are discarded, late replies cannot revive expired intents, and
Stop cancels an unsent Start/photo request. A late Start acknowledgement cannot restore Starting after a newer Stop. Failures reach saved command history.

If the latest explicit GoPro or DJI Stop times out, is rejected, or loses its
connection before stopped status arrives, the store retains that Stop and issues
a new Stop after the camera's protocol is ready again. This includes loss after
command acknowledgement and loss after the advisory confirmation deadline, as
well as Bluetooth power-off and protocol-staleness disconnects. Reconnect Stop
gets a fresh confirmation window and repeated readiness does not dispatch it
twice. Trusted stopped status ends confirmation. A newer capture request
(including Start still preparing Video mode), Disconnect, or Remove supersedes
recovery. Uncertain Start, photo, mode-change, and Insta360 capture commands are
never automatically repeated by this recovery path.
Trusted stopped status also clears a retained Stop before protocol readiness,
so a later readiness callback cannot replay a request already settled by the camera.
Once trusted stopped status settles Stop, a late transport failure cannot reopen
recovery. A rejected duplicate Stop cannot supersede the request already in flight.
Stop feedback and queued recovery have one owner, `CameraStopState`. Confirmation,
new capture, manual Disconnect and Remove use one settlement operation; ending
connection-specific feedback explicitly preserves a queued reconnect Stop.

Every GoPro, DJI, direct Insta360 and SDK client has a connection-scoped callback
session. Replacement, Disconnect, Remove and terminal connection status invalidate
even callbacks already queued on the main actor. Discarded command outcomes still
reach command history without changing the new connection's state or controls.
For GoPro and direct Insta360 failures, applying terminal status and requesting
the required Bluetooth disconnect run in one guarded actor turn. Retiring that
session cannot discard its own teardown, and a replaced session cannot close its successor.
DJI pairing rejection is one terminal event: it pauses automatic pairing,
applies the rejection reason and completes teardown in the same guarded actor turn.
An explicitly disconnected camera stays Not Connected even when its last report
was Recording; the camera's recording state does not override the user's pause.

The scanner reports physical link state; opening that link keeps the app in
Connecting until the client reports protocol-ready Connected. Pending Start/Stop
and passive DJI setup use those typed states, never diagnostic-message text.
Nano's deferred awake/readiness marker is cleared with its connection session.

First-time pairing requests camera confirmation and allows 90 seconds for it.
An explicit camera rejection pauses automatic pairing attempts until a user
connects again. Stop delivery or acknowledgement does not establish stopped
recording; an R SDK status push supplies that state. Nano's separate DUML
pairing/control protocol is unchanged.

Nano's DUML Stop acknowledgement also means acceptance, not completed Stop.
Only camera status confirms that recording stopped. An explicit Stop releases
the prior Start's stale-stopped guard, so even a short recording can confirm
promptly. Nano keeps its existing 15-second confirmation window, ending as soon
as trusted stopped status arrives. If that deadline expires, the app shows
“Stop not confirmed” and permits another explicit action.

Nano's recurring metadata query runs at most once every 30 seconds after protocol
readiness; startup retains its 2.5-second retries when a probe is lost. It no
longer asks for the work-mode field that Nano ignores. Capture
discards queued metadata and defers new polls for the 15-second recording
confirmation window (five seconds for photo/mode commands). Polling resumes
after the bounded window even without confirmation. Overlapping commands retain
the longer active metadata pause. One-second keepalives,
incoming protocol-health notifications, live capture status and sleep discovery
remain independent. Metadata replies cannot confirm recording or mode.

Nano's successful DUML status-poll replies update battery/storage only on the
camera-to-app route. They cannot confirm capture state/mode or advance the
recording timer used as capture evidence. Live status pushes keep that role.
See [battery and storage behavior](camera-telemetry.md).

Reference: [Osmo Action Remote's verified Action 5 Pro notes](https://github.com/retweakeverything/osmo-action-remote/blob/cc3395455557677333a6acae5eb4a7e380a01eb6/docs/PROTOCOL.md).

## Insta360

[X5/X6 direct control](insta360-direct-control.md) uses model-specific frames and
explicit capture commands verified against published examples. Other models use
GPS Remote emulation. GPS Remote button sequences start at zero per connection,
advance by two, wrap at 256, and advance only after CoreBluetooth accepts a
notification. A backpressured command therefore retains the correct sequence.
Each Bluetooth peer keeps its own counter and shutter cooldown until its
physical subscription ends. A recording timer received before identification
or before the command channel opens still counts for that peer.
Repeated subscription callbacks preserve pending commands and cooldowns.
A Start waiting for the multicam delay belongs to its original remote session.
A recording timer satisfies it immediately. Losing or replacing that session
cancels the delayed shutter, even if the next peer connects immediately.
Disconnect stops idle traffic, discards queued buttons and keeps the camera
disconnected when Multicam returns to the foreground. If the physical link
is still open, Connect reuses it and preserves the counter and cooldown.
Removing a saved camera cancels its outstanding remote request even when offline.
After a shutter press, further shutter commands wait for feedback. A trailing recording timer does not reopen Stop during that window: a second Stop toggle could restart recording. Silence returns the state to unknown rather than claiming the camera stopped.

The Stop feedback cooldown lasts five seconds. Trailing timers do not extend it
or block a new explicit Record/photo/toggle afterward; no stopped-state confirmation
is required for that next action. A fresh timer after the cooldown can establish
Recording again and permit another Stop. No shutter action is repeated automatically.
Five seconds does not confirm Stop: a new shutter press can stop an ongoing
recording if the previous Stop failed.
Expiry runs in common run-loop modes so scrolling does not suspend the deadline.
When Bluetooth queues Stop, the UI's cooldown starts when the queued command is
actually transmitted. It uses the same duration as the transport; duplicate or
superseded delivery callbacks cannot extend the wait. Recording timers while
Stop is still queued keep Recording visible and cannot cancel its pending UI.

The app's Stop spinner ends after five seconds for GPS Remote. SDK cameras wait
up to 25 seconds, matching their command confirmation deadline; GoPro/DJI and
legacy direct cameras wait up to 15 seconds. Missing stopped status becomes an
advisory “Stop not confirmed”; a late trusted stopped status clears it. GPS Remote returns
to the green connection display because it cannot explicitly confirm Stop, while
its underlying recording state remains unknown. Missing confirmation adds no new
recording lockout.

The sequence behavior comes from [physical X4 remote observations](https://github.com/TheAngryRaven/insta360-ble-gps-spec/blob/7964f1133e5d0f2c7eb73aaaaf5d6ebdd2127199/README.md).
GO Ultra uses an experimental part of that X4 protocol. While subscribed with
enough space for the packet, it receives 10 Hz CE82 RMC messages marked void
with blank position and motion fields. No phone location is read. The stream
pauses when Bluetooth is busy and yields to queued buttons. Its effect on
GO Ultra firmware and battery life still needs hardware testing. A Start with
no timer shows **Start unconfirmed** after the feedback window. Check the
physical camera before another press because a second toggle could stop it.

The remote service checks incoming peer IDs against discovered cameras
during subscription, restoration and serial identification. SDK and
direct-control cameras are excluded from GPS Remote assignment. A conflicting
model, serial or route releases the assignment and discards queued commands.
If several cameras could match and one is a GO Ultra, the app waits for
the peer to identify itself. For both live and restored connections, one
eligible peer for one GO Ultra can receive a provisional assignment. A new
subscriber or a later advertisement can change that match. A unique matching
camera name and serial take priority. If the choice is ambiguous, the app
stops idle traffic and waits for identification. It discards queued commands
when the match changes. A successful BLE write alone cannot identify
the camera or confirm recording.

Multicam has not been tested on Insta360 hardware. Host checks replay documented
packets and exercise parser boundaries, command correlation, timeouts, fallback
eligibility, independent camera state, and superseded capture intents. These
checks do not establish radio behavior or compatibility with every firmware.

## Insta360 SDK

SDK Start needs stopped status no older than five seconds in a confirmed active
video family. Start preserves the camera-selected video submode; normal Video
or Photo is written only when explicitly selected in the mode menu. Other active
video submodes are displayed as `Camera Video` without guessing a vendor name.
Only defined SDK video submodes (0 through 15) qualify. Photo, undefined,
inactive, and incomplete mode reports block video Start. Mode readback normally
follows the vendor's Photo-first priority. Both SDK fields must succeed.
For the ONE R exception see [mode confirmation](insta360-sdk-prototype.md#one-r-mode-confirmation).
While an SDK mode change is pending the shutter cannot initiate a capture.
Mode replies that arrive more than five seconds after the capture status
are discarded. The next poll requests fresh status without resending the command.
When active video status conflicts with Photo readback, the app clears the
mode and retains recording status so Stop remains available. The app waits
up to 25 seconds for command confirmation and closes the session after 30
seconds without valid status. An acknowledgment alone cannot confirm recording.
SDK-enabled builds select the SDK automatically for compatible models. Active
links retain their backend until reconnect. Failures never trigger a legacy
shutter action.

Established SDK recording continues capture-status polling without rereading
Photo/Video mode on every cycle. Transitions, stale/unknown state and pending
commands refresh mode. Identical display values do not republish store updates;
internal freshness and command deadlines continue advancing. Command completion
and rejected requests permit an unchanged status to republish so temporary
progress can settle. Confirmed SDK capture states release the store's temporal
transition guards, allowing a subsequent quick camera-side change to apply
without waiting for a duplicate status publication.
