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

An ad-hoc build can preview, play, and record. macOS requires an Apple Developer
signature to activate a camera extension. It cannot be activated with a local
self-signed identity. With a suitable signing identity in the login keychain:

```sh
CAMERA_SIGN_IDENTITY='Developer ID Application: …' packages/hey-camera/install.sh
hey-camera install-extension
hey-camera status
```

The signed app belongs in `/Applications`. Approve Hey Camera under System
Settings → General → Login Items & Extensions → Camera Extensions when macOS asks.
Choose **Hey Camera** in the calling app. `hey-camera remove-extension` removes
the camera registration. Distribution to other Macs also requires Apple's
notarization; the build script does not submit anything to Apple.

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
bad files, empty recordings, and the extension's stream formats. An activated,
signed extension is required to test delivery into another application's capture
session; unit tests do not establish that compatibility.

Design references: [OBS Studio's current Camera Extension](https://github.com/obsproject/obs-studio/tree/master/plugins/mac-virtualcam/src/camera-extension)
for the source/sink architecture; [obs-mac-virtualcam](https://github.com/johnboiles/obs-mac-virtualcam)
and [CoreMediaIO-DAL-Example](https://github.com/lvsti/CoreMediaIO-DAL-Example) for
the legacy plug-in approach and its compatibility limitations. Implementation uses
Apple's public APIs; no third-party source or runtime dependencies are included.
