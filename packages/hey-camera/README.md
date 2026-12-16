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

Space freezes/resumes; ⌘R records/saves; ⌘O opens a video. Dropping a movie onto the
panel also plays it. Recordings go to `~/Movies/Hey Camera`. Stopping or quitting
finishes the recording. Video keeps its aspect ratio, with black bars when needed.

## Camera extension

Builds use the same pinned **Hey Talk Local Code Signing** identity as the other
Hey apps. This keeps camera permissions stable across rebuilds. Preview, playback,
blur, and recording work with that identity.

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
    Camera[Live camera] --> Frame[720p output / frozen frame]
    File[Video file] --> Frame
    Frame --> Blur[Optional background blur]
    Blur --> Preview[Native output preview]
    Blur --> Record[H.264 recording]
    Record -->|Finish & loop| File
    Blur --> Sink[Camera extension input]
    Sink --> Calls[Hey Camera in calling apps]
```

The app and extension each use a serial video queue. The extension has source and
sink streams; it replaces missing producer frames with a camera-off slate after
half a second. Capture buffers, decoding, and the output buffer pool are bounded.
Frozen frames receive fresh timestamps. Recordings write to disk, not a RAM loop.
The app never opens a physical camera until **Go live** is pressed.

## Development

```sh
swift test --package-path packages/hey-camera
packages/hey-camera/build.sh
```

Tests exercise real H.264 encoding/decoding, repeated loops, rewind, end-of-file,
freeze timing, aspect ratio, unchanged colors, buffer limits, stale-frame privacy,
bad files, empty recordings, blur levels, recording finalization on quit, and the
extension's stream formats. `verify-camera` sends red and blue frames through the
installed extension, captures them through AVFoundation, checks dimensions and
timestamps, then verifies the off slate after the producer stops. An activated,
signed extension is required to test delivery into another application's capture
session; unit tests do not establish that compatibility.

Design references: [OBS Studio's current Camera Extension](https://github.com/obsproject/obs-studio/tree/master/plugins/mac-virtualcam/src/camera-extension)
for the source/sink architecture; [obs-mac-virtualcam](https://github.com/johnboiles/obs-mac-virtualcam)
and [CoreMediaIO-DAL-Example](https://github.com/lvsti/CoreMediaIO-DAL-Example) for
the legacy plug-in approach and its compatibility limitations. Implementation uses
Apple's public APIs; no third-party source or runtime dependencies are included.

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

Infinite repeat is implemented. Seamless-loop synthesis is a separate step:
[Video Textures](https://www.microsoft.com/en-us/research/publication/video-textures/)
finds transitions between similar frames to produce indefinite motion. For webcam
clips, a practical next step is to match beginning/end frames using appearance
and motion, then crossfade a few frames at the join. Optical-flow interpolation
can hide larger jumps but adds cost and can distort faces/hands. Current looping
preserves every recorded frame and does not claim to hide the join.
