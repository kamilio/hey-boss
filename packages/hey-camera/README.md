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
Closing the panel keeps the current camera, frozen frame, loop, and recording
running in the menu bar; explicit Quit exits
until you reopen it or log in again.

Use **Compact** (Hyper+B) to hide both previews and keep Freeze/Resume and Disable
or Stop loop in a small glass panel. **Expand** restores the full panel. The app
remembers compact mode across restarts. The yellow window button or ⌘M minimizes;
the red close button or ⌘W hides the controls while output continues. Reopen from
the menu-bar camera icon or `hey-camera`.

Global shortcuts work from any app, including when the panel is closed:

| Shortcut | Action |
| --- | --- |
| **Hyper+P** | Show/hide the panel |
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
finishes the recording. Switching sources also saves the current take before\nreplacing it. In-progress files stay hidden until finalized. Video keeps its aspect ratio, with black bars when needed.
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
own virtual-camera output stopped while using Hey Camera. In Hey Camera, go live
or play a file, then choose **OBS Virtual Camera** in your calling app. The footer
shows the camera name to select. Standby and Stop send plain black. Closing the
panel leaves the current output and recording running in the menu bar; open it
again from that menu or with `hey-camera`. **Quit Hey Camera** fully exits and
returns OBS's built-in off graphic. The signed OBS driver has no configurable
placeholder. OBS Virtual Camera is excluded from Hey Camera's input menu
to prevent a feedback loop.

Automatic Go live when another app starts using OBS is not implemented. With the
stock extension, `DeviceIsRunningSomewhere` also counts Hey Camera's standby sink,
while `AVCaptureDevice.isInUseByAnotherApplication` stayed false during independent
capture tests, including KVO observation. Device notifications exposed configuration
locks, not source-client start/stop. OBS keeps its source-client counter private;
reliable call-triggered activation needs a driver that exposes consumer activity.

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
The app never opens a physical camera until **Go live** is pressed. Standby reuses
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
