# Eyes (`SecondHandCapture`)

`CaptureFrameSource` implements the `FrameSource` contract (docs/agent-loop.md,
`Sources/SecondHandCore/Frames.swift`). No contract changes were needed.

```
SCStream (one display) ──► ScreenCaptureKitProducer ──► CaptureFrameSource.ingest
                                                         ├─ ChangeDetector (luma thumbnail, < 1 ms)
                                                         ├─ FrameRing (last N frames)
                                                         ├─ frames stream (multicast)
                                                         └─ wakes waitForSettle waiters
```

`ScreenCaptureKitProducer.swift` is the only file that touches ScreenCaptureKit. It
sits behind the internal `FrameProducer` protocol; every other piece is tested with
synthetic NV12 buffers (`Tests/SecondHandCaptureTests/Synthetic.swift`).

## Stream

- Persistent `SCStream` on one display (default: the main display). The content
  filter excludes this process (all Second Hand windows, including the overlay) and
  any `excludedBundleIDs`. The on-screen shareable content lists only apps that
  have a window on screen, so when this process has none yet (the overlay is made
  lazily) the producer looks itself up in the full list, then in
  `SCShareableContent.currentProcess`. Without that, windows opened after the
  stream started were captured (found by the live test in the VM).
- Output size from `TileBudgetSizer` (below), pixel format NV12 full range (420f),
  `minimumFrameInterval` = 1/(2 x targetFps) (target 30), `queueDepth` 6 (6-8),
  `showsCursor` off by default so our own pointer moves are not screen changes.
- Only `SCFrameStatus.complete` frames are kept. IDs come from `FrameIDGenerator`
  (monotonic across display switches). `capturedAt` is the frame's `displayTime`
  converted to CLOCK_UPTIME_RAW ns (same clock as `MonotonicInstant.now()`).
- `DisplayGeometry`: `CGDisplayBounds` (global points, top-left origin),
  `filter.pointPixelScale`; `FrameInfo.pictureSize` is the buffer size.
- Multiple displays: v1 captures one. `switchDisplay(to:)` restarts the stream on
  another display (the coordinator decides which, for example the one under the
  pointer); `CaptureFrameSource.availableDisplays()` lists them. The first frame
  after a switch counts as a full change.

## Tile-budget sizer

`TileBudget(tileSize: 32, maxTiles: 768, maxLongSide: nil)` is the default
(about 0.79 MP). `TileBudgetSizer.outputSize(for:budget:)` returns the largest size
that keeps the aspect ratio, has even dimensions, never exceeds the source, and fits
`ceil(w/t) x ceil(h/t) <= maxTiles` and the long-side cap. Examples: 2880x1800 ->
1088x680 (748 tiles); 2560x1664 -> 1084x704; 3840x2160 -> 1152x648; `maxLongSide: 1280` with a large budget -> 1280x800.
Property-tested over 4,200 display/budget combinations: budget never exceeded,
aspect error < 1%, at least 85% of the budget used when the budget is the limit.

## Ring

`ringCapacity` frames (default 90, 3 s at 30 fps) keep metadata, a 128-px luma
thumbnail and change flags. Only the newest `pixelRetention` (default 3, always below
`queueDepth`) keep their IOSurface pixel buffers: holding more starves the SCK surface
pool and stalls the stream. `encode` of an older frame throws `frameUnavailable`.

## Change detection

Per frame (`ChangeDetector`):

1. vImage area-downscales the luma plane to about 128 px wide (128x80 for 16:10).
2. Absolute difference against a *reference* thumbnail; per-pixel differences under
   `noiseFloor` (6 of 255) are dropped.
3. The sum is converted to **changed mass in pt²**: the screen area that would have
   to flip fully black-to-white to produce it. Using points makes thresholds
   independent of capture resolution.
4. The frame counts as a change if mass >= `minChangedArea` (**64 pt²**). Then the
   reference becomes this frame. Otherwise the reference stays, so slow fades build
   up until they count (a 2-level-per-frame fade counts every 3rd frame).
5. `changeScore` = mass / screen area (0...1), and 0 when the frame did not count.
   The first frame scores 1.
6. Locality: 16-column grid of 8x8-thumbnail-pixel cells (about 90x90 pt). In a
   counted frame, cells with mass >= `minCellArea` (**32 pt²**) are marked; the
   strongest cell is always marked.

Why these numbers: a text caret is 1-2 pt x ~20 pt, 20-40 pt² (up to ~55 with
resampling), and blinks between the same two states, so it never reaches 64 and
never moves the reference. A button highlight, checkbox toggle, menu, or a typed word
is well above. A single typed character (~30-60 pt² with the caret move) may not
count on its own; the next one does, because the reference has not moved.

Measured on Apple M4 (debug build, `swift test`): 0.31 ms per 1120x700 frame,
0.40 ms at 1280x800, 0.56 ms at 1568x980; full ingest 0.32 ms.

## `hasChanged(since:near:radius:)`

True if either (1) a counted frame after `since` marked a cell inside the region, or
(2) the newest thumbnail differs from `since`'s by >= 64 pt² inside the region. The
region is the square of half-side `radius` points around `near` (whole display when
nil); a region off this display reports false. (1) sees changes that came and went
(a tooltip); (2) sees changes the reference missed. If `since` has left the ring the
answer is conservative: true if anything changed anywhere since.

## `waitForSettle`

The rule is a pure function (`SettleEvaluator`), re-run on every frame and at every
deadline it returns; tests drive it with a discrete-event simulation and a
`ManualCaptureClock`.

- `after: F`: returns `settled` (changed, not timed out) once a frame newer than F
  counted as a change **and** no counted change has been captured for `minQuietMs`.
  The quiet period is measured from the last change's capture time, on the clock, so
  an idle stream (SCK sends no frames when nothing moves) still settles. Continuous
  animation returns `changed, timedOut` at `timeoutMs`; no change returns
  `!changed, timedOut` at `timeoutMs`.
- `after: F, changeTimeoutMs: C` (extra overload): if no change has started within C,
  return then instead of at `timeoutMs`.
- `after: nil`: only waits for quiet. Returns immediately if the screen is already
  quiet; `changed` means "changed since the newest frame at the call".
- Cancellation returns at once with `timedOut == true`.
- Still refresh: with `after` set, every `stillRefreshMs` (default 150) without a
  new frame the source asks the producer for one still frame of the same filter,
  size and format (`SCScreenshotManager.captureSampleBuffer`) and ingests it like a
  stream frame. In the macOS 15 VM the stream did not deliver about one in three
  isolated updates (it sent an `idle` status instead) until something else changed,
  while a screenshot showed the update at once; without the refresh a settle wait
  after a single UI change timed out with `changed == false` in 3 of 4 runs. Not
  yet measured on hardware. `stillRefreshes` counts them; nil turns it off.

## Encoding

`FrameEncoder` (Core Image): `CIImage(cvPixelBuffer:)` reads the IOSurface directly,
`transformed(by:highQualityDownsample:)` scales to `maxLongSide` (rounded, never up),
and `jpegRepresentation` / `pngRepresentation` writes sRGB in one pass; the output is
the only full-size allocation. Measured JPEG q0.8 on Apple M4: 1022x664 1.7-2.1 ms,
1280x800 2.2-2.3 ms, 2880x1800 -> 1280x800 2.5 ms.

## Latency utilities (`LatencyRecorder`, in SecondHandCore)

Named stages (strings), a rolling window of 512 samples per stage, nearest-rank
p50/p90/p99 plus min/mean/max, `time { }` helpers and `exportJSON()`. Synchronous and
lock-based, safe on hot paths. It lives in SecondHandCore (SecondHandBench keeps a
typealias) so the agent records its `LatencyStage`s into the same type, keyed by
`stage.rawValue`.

## Tests

```sh
swift test --filter SecondHandCaptureTests                       # all synthetic
scripts/vm/run-e2e.sh --live-tests --suite capture               # real SCStream, in the test VM
```

The live tests need Screen Recording permission for the process running the tests
and an awake, unlocked display; run them in the test VM (`scripts/vm/README.md`).
`streamsCompleteFramesWithCorrectGeometry` animates a 240x240 window every 16 ms
(own-process exclusion off) and asserts the frame rate, exact geometry, the sized
picture, a decodable JPEG, no settle while animating, settle soon after it stops,
and one isolated change seen near the window and not far from it.
`excludesEveryWindowOfThisProcess` puts magenta windows of the test process (normal
and screen-saver level, `sharingType` left on) on screen and checks frames never
show them, whether they opened before or after capture started, with a
non-excluding capture as the control.

Measured in the VM (macOS 15.7.7, 1440x900 at scale 1, M1 host): 42-52 fps while
animating at `targetFps` 30 (the stream interval is 1/(2 x target)), picture
1088x680, JPEG q0.8 at 1022x639 about 203 KB, settle 98-131 ms after the animation
stops (`minQuietMs` 100), one isolated change settled in 180-220 ms with one still
refresh. Idle frames (0-28 per second, change score 0) do not count as changes. Performance budgets are
asserted at 1x locally and 6x when `CI` is set (GitHub macOS runners have a
paravirtual GPU: JPEG encode there measured 41-71 ms, change detection 0.5-1.0 ms).
