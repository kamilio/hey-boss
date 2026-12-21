# Hey Camera

Native macOS 26 liquid-glass controls for a 720p/30 fps virtual camera. Live input,
freeze/resume, video playback, recording, and **Finish & loop**. Two previews show
the output and the live camera. Optional background blur has Soft, Medium, and
Strong levels, using on-device person segmentation. No color or lighting effects.
No microphone.

```sh
packages/hey-camera/install.sh
hey-camera
hey-camera play ~/Movies/clip.mov
```

The installer registers login startup, like the other Hey apps. For an existing
installation, run `packages/hey-camera/install-login.sh` without rebuilding.
Closing the expanded panel returns to the camera pill. The pill stays visible
while Hey Camera runs, including when the expanded window is open. Camera output,
frozen frames, loops, and recordings continue. Only explicit Quit removes the pill
and exits, until you reopen the app or log in again.

Use **Compact** (Hyper+B) for a separate floating glass strip matching Hey Talk.
With no observed viewer, it is just a **56 × 36** camera icon; click it for the full
panel. While an app uses the stream, it expands to **228 × 36**, with status and
icon-only Freeze/Resume, Disable/Stop loop, Saved loops, and Expand. While frozen,
the status shows time elapsed since freezing; resuming or changing the source
resets it. Right-click the pill (including its idle icon) for saved loops, or use
the stack icon while active. The menu lists the latest takes first, checks the
current video, and plays the selected take on repeat.
Loopified files carry a native badge in this menu. **Preview loops** opens a
separate player; **Open saved loops…** expands the library. In the library, click
**Preview** or a thumbnail to watch a take repeat automatically with native pause,
scrub, and fullscreen controls. Closing the player stops its playback and leaves
the camera alone. The separate camera button explicitly sends a take to your call.
Tooltips name every action; there is no close button on the strip. It sits eight points beside Hey Talk's
recording pill using the exact visible glass rectangle, falls back to the left or
above when space is tight, and follows its placement. Hey Talk publishes geometry
through local macOS notifications; controls and camera/audio state stay separate.
Dragging Camera away detaches it for that run. Without Hey Talk it sits near the
bottom center. It never combines the two apps or takes keyboard focus on a click.
Recording and preparation reveal a second row only while needed.

**Expand** restores the full panel in its previous position. Compact mode persists
across restarts. Hyper+P and Hyper+B open or close the expanded window;
the pill remains visible. Clicking the pill, the menu-bar Open action, or `hey-camera`
opens the full window. The red close button, ⌘W, ⌘H, and minimizing return to the
pill. Installing an update while Camera is running stages
it for the next launch, preserving the current output and recording.

Global shortcuts work from any app, including when the panel is closed:

| Shortcut | Action |
| --- | --- |
| **Hyper+P** | Open/close the expanded panel; keep the pill visible |
| **Hyper+B** | Switch between compact and full panel |
| **Hyper+F** | Freeze/resume without switching apps |
| **Hyper+D** | Disable output (black screen) |

Hyper means Control + Command + Option + Shift, using the same Caps Lock mapping
as the other Hey apps. Holding a key triggers once. A registration conflict shows
an error rather than silently claiming a shortcut works. The panel's Settings lists
the shortcuts. No extra Accessibility permission is needed for global hotkeys.

Space freezes/resumes; ⌘R records/saves; ⌘O opens a video. **Record live camera** becomes
**Finish & loop** while recording; **Save without looping** keeps a normal movie.
New takes require live camera input: playback cannot be recorded again.
**Back to live to record** switches the call output to the selected camera.
**Saved loops** keeps all completed takes available across restarts, with previews,
durations, playback, and Finder access. **Stop loop** and **Disable** send black;
Go live becomes Disable while active. Background blur lives in Settings and
saved takes keep their recorded appearance. Dropping a movie onto the
panel also plays it. Recordings go to `~/Movies/Hey Camera`. Stopping or quitting
finishes the recording. Switching sources also saves the current take before
replacing it. In-progress files stay hidden until finalized. Video keeps its aspect ratio, with black bars when needed.
Freeze holds the exact output while the live-input preview keeps moving. Resuming
live input dissolves into the current frame over 250 ms, with a smooth start and
finish. Video files resume from their paused playhead. No motion interpolation;
large movements can briefly appear doubled during the dissolve.

## Use in calling apps

Install [OBS Studio](https://obsproject.com/download) in `/Applications`, open it
once, and click **Start Virtual Camera** to request its camera extension. Enable
**OBS Virtual Camera** in System Settings → General → Login Items & Extensions →
Camera Extensions if macOS asks. Then quit OBS.

Hey Camera sends frames directly to OBS's signed driver; OBS's editor does not
need to run and no OBS scene setup is needed. Keep OBS installed, and leave its
own virtual-camera output stopped while using Hey Camera. Choose **OBS Virtual
Camera** in your calling app to start live input, or play a file in Hey Camera. The footer
shows the camera name to select. Standby and Stop send plain black. Closing the
panel leaves the pill, current output, and recording running; click the pill to
open the window again. **Quit Hey Camera** fully exits and
returns OBS's built-in off graphic. The signed OBS driver has no configurable
placeholder. OBS Virtual Camera is excluded from Hey Camera's input menu
to prevent a feedback loop.

**Automatic start is enabled by default.** When a calling app opens OBS Virtual
Camera, Hey Camera starts the selected physical camera without a second Go live
click. At launch and when cameras change, Hey Camera prefers an external webcam, then the
built-in MacBook camera. You can switch manually until the next camera change. Existing live output, frozen
frames, loops, and video preparation stay untouched. Disable sends black and
blocks older queued events; only a new source-stream start can activate it again.
After the final viewer stops, Hey Camera disables output, releases the physical
camera, saves any recording, and collapses the pill. A 750 ms grace period cancels
shutdown if another viewer opens immediately. Turn following off under Settings →
Follow OBS camera use. Manual controls remain available.

This watches narrowly filtered macOS CoreMediaIO source-stream start events using
`/usr/bin/log stream`; it requires no extra Accessibility permission, administrator
access, driver changes, or saved logs. Two independent OBS capture sessions verified
live delivery on macOS 26.4.1. This is an OS-log workaround, not an OBS API contract:
Apple may change the event format. If the monitor exits, the panel reports the
failure and manual Go live remains available. Hey Camera must already be running;
a camera session opened before the monitor starts needs Go live or a camera toggle.
Stops match the source removal to CoreMediaIO's final `stopStreamForClientID`
confirmation on its serial client queue. Unlike per-client cleanup removals, this
confirmation occurs only when the final reader stops; two overlapping independent
readers verified this behavior. It needs no estimated client count. An app crash
that bypasses normal stream shutdown may need manual Disable. An app that keeps
capturing after its meeting camera button goes off still counts as a viewer.

The usual device-running property counts Hey Camera's black standby writer too;
AVFoundation's in-use observation did not reflect independent readers. Unlike those
signals, the logged source-stream UUID distinguishes a reader from our writer.
[OverSight](https://github.com/objective-see/OverSight/blob/main/Application/Application/AVMonitor.m)
also uses macOS media logs for camera attribution; no code is copied from it.

```sh
hey-camera status
# Quit the panel before this test:
hey-camera verify-camera
```

Verified on macOS 26.4.1 with OBS 33.0.3: direct 1280×720/30 fps delivery through
AVFoundation with OBS closed, held frames, a smooth resume transition, increasing
timestamps, and return to the driver's original off screen.
Independent capture checks also verified 90 identical full-frame hashes while
frozen, moving video after resume, Strong blur near 30 fps, and 90 completely
black frames at 30 fps in standby. QuickTime Player received the same
output. The unit suite includes slow-consumer buffer exhaustion and recovery.

## Independent camera extension

Builds use the same pinned **Hey Talk Local Code Signing** identity as the other
Hey apps. This keeps camera permissions stable across rebuilds. The panel and OBS
integration work with that identity.

Camera extensions require Apple's additional system-extension authorization. The
local identity cannot grant `com.apple.developer.system-extension.install`:
macOS rejects that entitlement with “no eligible provisioning profiles found.”
[Apple's capability table](https://developer.apple.com/help/account/reference/supported-capabilities-macos)
supports System Extensions for Developer Program/Developer ID signing, not free
accounts. The app can stay private; an App Store release is not required.
With an Apple-issued signing identity and matching provisioning authorization,
place the app and extension profiles in `Resources/App.provisionprofile` and
`Resources/Extension.provisionprofile` (gitignored), then build:

```sh
CAMERA_SIGN_IDENTITY='Developer ID Application: …' packages/hey-camera/install.sh
hey-camera install-extension
hey-camera status
hey-camera verify-camera
```

The app belongs in `/Applications`. Approve Hey Camera under System
Settings → General → Login Items & Extensions → Camera Extensions when macOS asks.
Choose **Hey Camera** in the calling app. `hey-camera remove-extension` removes
the camera registration. Distribution to other Macs also requires Apple's
notarization; the build script does not submit anything to Apple. Default local
builds omit the restricted installation entitlement so macOS can launch the app;
`install-extension` reports the actual macOS error rather than claiming success.

Apple also documents [restoring legacy camera plug-ins](https://support.apple.com/108387)
from macOS Recovery. This would require a separate DAL driver, which Hey Camera
does not implement; it is not a switch that activates the existing extension.
Legacy support is off on the development Mac. Enabling it removes the camera-use
indicator for legacy plug-ins, and compatibility would need testing in each
calling app. Apple's other [development workaround](https://developer.apple.com/documentation/driverkit/debugging-and-testing-system-extensions)
disables SIP to relax signing checks. Neither workaround has been enabled or
verified here. Ordinary camera permission prompts do not authorize either change.

```mermaid
flowchart LR
    Camera[Live camera] --> Frame[720p source]
    File[Video file] --> Frame
    Frame --> Blur[Optional background blur]
    Resume --> Preview[Native output preview]
    Resume -->|Live recording only| Record[H.264 recording]
    Record -->|Finish & loop| File
    Blur --> Resume[Freeze / smooth live resume]
    Resume --> Sink[OBS Virtual Camera input]
    Sink --> Calls[Calling apps]
```

The app and extension each use a serial video queue. Camera extensions have source
and sink streams. The independent Hey Camera extension replaces missing producer
frames with a camera-off slate after half a second; OBS supplies its own off
screen when the producer disconnects. Capture buffers, decoding, and the output buffer pool are bounded.
Only one preview update may wait on the main thread. Temporary buffer pressure
holds the last output instead of stopping the camera; rendering resumes when
consumers release their buffers.
Frozen frames receive fresh timestamps. Recordings write to disk, not a RAM loop.
The app opens a physical camera on **Go live** or an observed new OBS camera session when automatic start is enabled. Standby reuses
one black buffer; it does not run capture, decoding, or person segmentation.

## Development

```sh
swift test --package-path packages/hey-camera
packages/hey-camera/build.sh
```

Tests exercise real H.264 encoding/decoding, repeated loops, rewind, end-of-file,
freeze timing, aspect ratio, unchanged colors, buffer limits, stale-frame privacy,
bad files, empty recordings, blur levels, recording finalization on quit, the
extension's stream formats, and smooth resume including pausing mid-transition.
`verify-camera` captures the driver's off screen, sends a held red frame followed
by a 250 ms dissolve to blue, captures through AVFoundation, checks dimensions,
frame rate, transition frames, and timestamps, then verifies the original off
screen returns. An activated OBS or independently signed Hey Camera extension is
required; unit tests alone do not establish capture compatibility.

Design references: [OBS Studio's current Camera Extension](https://github.com/obsproject/obs-studio/tree/master/plugins/mac-virtualcam/src/camera-extension)
for the source/sink architecture; [obs-mac-virtualcam](https://github.com/johnboiles/obs-mac-virtualcam)
and [CoreMediaIO-DAL-Example](https://github.com/lvsti/CoreMediaIO-DAL-Example) for
the legacy plug-in approach and its compatibility limitations. Implementation uses
Apple's public APIs; no third-party source is copied or bundled. The OBS route
uses its separately installed, unmodified camera extension. An activated Hey
Camera extension takes priority if both are available.

## Blur and looping research

[MediaPipe Selfie Segmentation](https://github.com/google-ai-edge/mediapipe/blob/v0.8.11/docs/solutions/selfie_segmentation.md)
uses small MobileNetV3 models (256×256 general, 256×144 landscape) for real-time
calls. [Robust Video Matting](https://github.com/PeterL1n/RobustVideoMatting) uses
recurrent temporal state and offers Core ML models; its published desktop GPU
numbers do not establish performance on a Mac. Apple's
[Vision person segmentation](https://developer.apple.com/documentation/vision/vngeneratepersonsegmentationrequest)
already provides temporal stability and hardware acceleration without bundling a
model or another inference runtime. Hey Camera uses its balanced mode, a 640-pixel
input, a mask refreshed at 15 fps, and a GPU Gaussian blur/composite at 30 fps.
Changing strength changes the blur radius, not segmentation quality. Off skips
segmentation entirely. Frozen frames preserve their exact appearance until resume.

Run `packages/hey-camera/tools/benchmark.sh /absolute/path/to/portrait.jpg` to
compare Vision modes and time the actual 720p output pipeline. On an M5 Pro,
macOS 26.4.1, 60 warmed samples: fast/balanced/accurate segmentation medians were
2.4/9.7/30.3 ms. Actual Soft/Medium/Strong output medians were 11.5/12.2/11.9 ms,
with p95 14.6/22.6/15.4 ms. This is a single-image motion simulation, not a
guarantee for every camera or system load. The 30 fps frame budget is 33.3 ms.

[Video Textures](https://www.microsoft.com/en-us/research/publication/video-textures/)
inspires the bounded join search: compare small grayscale images and signed motion
near both ends, favor the center, and penalize trimming. The search considers the
first/last 10%, capped at three seconds, then refines near the best match. A 200 ms
eased overlap blends moving frames; short takes use a shorter overlap. A new lap
begins after the already-blended head. Record 15–30 seconds of relaxed movement
for more variety. Large pose differences can still briefly double during the join;
this does not synthesize new motion or guarantee an invisible seam.

Analysis runs away from the delivery queue and caches boundaries by file path,
size, and modification time. Cancel or Disable supersedes pending work. If image
analysis fails, playable footage falls back to a short dissolve. Two bounded
readers overlap; the outgoing reader prepares the next lap on a separate queue.
Both source frames blend into one output buffer. Freeze holds the playback clock
and dissolve progress; turning repeat off finishes the current lap.

On the same M5 Pro, two existing 7 s and 28 s recordings prepared in 1.4–2.4 s;
cached opening took 61–90 ms. Decoding plus 720p rendering over three accelerated
laps had p95 below 2.1 ms, with observed seam frames below 1.8 ms. The 28 s take
retained a 27.73 s repeat period. These measurements exclude capture and OBS
transport and vary with footage and system load.

## Loopify

In **Saved loops**, **Loopify** creates a short motion bridge from the final frame
back to the first. RIFE 4.6 interpolates seven frames (233 ms) locally on the Mac's
GPU. No upload, account, or cloud service is needed. The original stays intact;
a separate **— Loopified.mov** is saved beside it. Generation never changes the
camera output. Preview the result, then use the camera button when ready.

The bridge contains only the intermediate frames, with no held endpoints or
crossfades. Finished loops play without additional seam matching. Repeating the
action reuses the current result. **Update loop** regenerates an older LTX result
from its original recording and replaces it only after the new export succeeds.
Cancellation or failure preserves the previous result and original.

Keep the start and end poses similar. Interpolation preserves recorded appearance
better than synthesizing a scene, but large movements, occlusions, or different
expressions can still warp or change speed at the join. This is not a guarantee
of an invisible transition for arbitrary takes.

The build downloads a checksum-pinned [rife-ncnn-vulkan 20221029 release](https://github.com/nihui/rife-ncnn-vulkan/releases/tag/20221029)
and bundles only its universal Mac executable, RIFE 4.6 weights, and licenses.
The download is cached under `.build/loopify`; runtime has no external tools or
network dependencies. `hey-camera loopify PATH` uses the installed app's model
without opening or changing the camera.

Validated on the existing 13 s and 28 s takes on an M5 Pro: complete local
processing took 2.6–4.1 s. Frame-by-frame inspection retained face detail and room
geometry; mean background deviation in a fixed right-side crop fell about 94%
versus the previous LTX results. That measures these two takes, not general
perceptual quality. Tests cover color continuity through the final join, all seven
intermediate frames, legacy-result migration guards, cancellation, and reuse.
