# Touch

How previewd operates the app on the picture, what was measured on the way, and what was found not to work. Everything here was tried on a Mac with Xcode 27.1 (macOS 27.2 beta), idb 1.7.2 and iOS 26.5 and 27.0 simulators.

## The road

`simctl` has no touch command and no keyboard command. The input call that works is the `hid` method of `idb_companion`, the gRPC server in the idb release that previewd already installs for `sim-video`. idb 1.7 sends touches and keys through `dtuhidd`, a daemon inside the simulator, which is the transport that survives Xcode 27 dropping the Indigo events. A device session now takes the faster road in "The device session's fast road" below; the companion remains the road for app previews and for the buttons simhost could not prove.

    idb_companion --udid UDID --device-set-path SET --grpc-domain-sock SOCKET --log-file-path LOG --idle-shutdown-time 900

One companion per session, started by the first touch (`Companion` in `Sources/PreviewDaemon/Touch`), never by the daemon at start, and ended with the session. gRPC over a unix socket is spoken by `curl --http2-prior-knowledge --unix-socket`, with the request body written by hand (`ProtoWire.swift`) and the verdict read from the `grpc-status` trailer that `curl -D` dumps. A call is a process spawn and about a hundred milliseconds of work.

## The messages

There is no `.proto` in the release, so the layout was found by sending messages and reading the companion's own log (`Sending Touch down at (x,y)` with `--log-hid-details true`). Verified:

    CompanionService.hid(stream HIDEvent) returns (HIDResponse)       /idb.CompanionService/hid
    HIDEvent        { oneof event { HIDPress press = 1; HIDSwipe swipe = 2; HIDDelay delay = 3; } }
    HIDPress        { HIDPressAction action = 1; HIDDirection direction = 2; }     DOWN = 0 (omitted), UP = 1
    HIDPressAction  { oneof action { HIDTouch touch = 1; HIDButton button = 2; HIDKey key = 3; } }
    HIDTouch        { Point point = 1; }       Point { double x = 1; double y = 2; }     points, origin top-left
    HIDButton       { button = 1; }            HOME = 1, LOCK = 2, SIDE_BUTTON = 3, SIRI = 4 (only HOME was exercised)
    HIDKey          { uint64 keycode = 1; }    USB HID keyboard usage numbers
    HIDDelay        { double duration = 1; }   seconds
    describe        TargetDescriptionResponse.target_description(1).screen_dimensions(3) = { width 1, height 2, density 3, width_points 4, height_points 5 }

The call is client-streaming: the frames of one request body are delivered in order, in real time, which is how a pause between two presses is made. The response arrives when the body ends.

## What was found

- A tap is a touch down, a pause and a touch up. Down and up with nothing between them were delivered ("hid succeeded") and ignored by the app; with a 0.05 to 0.1 s pause they register every time. `TouchPlan.tapHold` is 0.06 s.
- The companion's own `HIDSwipe` is useless here: it draws the moves but treats `duration` as zero (it was tried as a double and as a `google.protobuf.Duration`), so every step lands in the same millisecond and no scroll view treats that as a drag. A drag is drawn by previewd instead, as a touch down, steps of (touch at the next point, pause) at about 60 per second, and a touch up (`TouchPlan.drag`). It scrolled the iOS Settings list (with the fling a real drag has) and popped a navigation controller from the left edge.
- Text is typed as key presses with shift held where the US layout needs it. Letters, digits, the symbols on a US keyboard, space, return and tab were all typed into a text field and read back through the inspector (`Hello, World! 42`). Delete removes a character.
- Home takes the app to the home screen.
- Timings, on a Mac under heavy load (load average in the hundreds): a tap request to a 204 is 180 to 190 ms warm, of which 60 is the hold, and the picture has started to change by the time the 204 arrives; the first touch of a session also starts the companion and takes 1.1 to 1.6 s. A swipe adds its own duration. Typing 16 characters took 0.7 s.
- Once, on a freshly created iPhone, text typed straight after tapping the field did not appear although the same sequence passed on the next run and on an iPad; the keyboard events were delivered, so the likely cause is the field not yet being first responder. `scripts/live-touch.py` is the check to repeat.
- The first call to a fresh companion negotiates the input transport with the simulator: 3.4 s on a quiet Mac, 130 s on a saturated one. previewd pays that once with an empty call right after the companion starts, and a companion that is slow to answer is never restarted for being slow (a restart negotiates again).
- `idb_companion --log-hid-details` is left off: it writes every key code to the log.

## The device session's fast road

A device session sends its input to `simhost` instead of the companion: one host process per simulator, one Unix socket, and a tap is a write down a connection rather than a process for every call (`Sources/PreviewDaemon/Touch/SimHostInput.swift`). The host is started and greeted before the session says it is live, so the first touch pays no warm-up. App previews, and the buttons simhost could not prove on this Xcode (home, the switcher, Siri and play/pause), stay on the companion.

Measured on this Mac with Xcode 27.1 and an iPhone Duo on iOS 27.3, with the load average around 175:

- A fold answered 204 in 0.5 to 0.6 ms and the picture went from the cover to the inner screen and back.
- A tap answered 204 in 127 ms, of which 45 ms is the hold the tap is defined to have; the host saw down and up 126 ms apart.
- A beginning or an ending answered 204 in 0.5 to 1.1 ms; the probe app's screen turned white for the finger and black when it lifted.
- Eight characters of text answered 204 in 0.6 ms and read back as `Hello 42` from the probe's own container.
- The same Mac's idb companion took 843 ms for a warm beginning.

The streamer turns a picture to the interface orientation, while simhost takes points in the panel's own frame. Positions are passed straight through, as the routes describe, so a tap on an inner screen held landscape lands on the point that raw fraction names in the panel, not at that fraction of the picture; the two agree when the panel is portrait and at the centre either way. A tap on the cover, which is portrait, lands where the picture says.

## Checked live

`scripts/live-touch.py` drives a session through the route and proves each touch from the running app's own tree and the picture: Settings opens, an edge swipe goes back, the keyboard rises, `Hello, World! 42` is typed and read back, delete and return, home, and the refusals (400 for a position outside the picture, non-ASCII text and an unknown key, 404 for an unknown session). It passed on an iPhone 17 Pro (402 x 874 points at 3x) and an iPad Pro 13-inch M5 (1032 x 1376 points at 2x), both on iOS 27.0, and `previewd mcp` tapped by text, swiped and typed against the same session.

## Not verified

- A rotated device. Positions are fractions of the picture, and the picture's orientation is the simulator's, so a rotated screen is expected to follow the picture, but no rotation was tried.
- Long press, multi-finger gestures and pinch: not offered. The companion has no pinch on this path.
- Non-ASCII text: refused whole. The simulator's keyboard is a US layout.
