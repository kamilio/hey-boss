# ConversationDiagrams for Swift

Render Mermaid and Graphviz to SVG locally on arm64 macOS 15+, iOS 18+, and iOS Simulator. The SDK contains the native static library, its C module, a Swift source wrapper, and a runnable example.

```text
Swift String + DrawingStyle → Rust renderer → SVG Data → your SVG viewer
                                                └─ Data releases the Rust buffer
```

## Use in Xcode

Add `ConversationDiagrams.xcframework` to your target's linked libraries (Do Not Embed), and add `ConversationDiagrams.swift` to the target's sources. Add `-liconv` to Other Linker Flags. Xcode selects the platform slice and exposes its `CConversationDiagrams` module.

```swift
let svg = try ConversationDiagrams.mermaid("flowchart LR; A --> B")
let graph = try ConversationDiagrams.graphviz("digraph { A -> B }")
let sketch = try ConversationDiagrams.mermaid("flowchart LR; A --> B", drawingStyle: .sketch)
let custom = try ConversationDiagrams.graphviz(
    "digraph { A -> B }", drawingStyle: .init(ink: "#284060", fill: "#e2edff", strokeWidth: 2)
)
```

`drawingStyle` defaults to `.classic`, preserving the existing rendering. The immutable `ConversationDiagrams.DrawingStyle` accepts optional `fontFamily`, `ink`, `fill`, `paper`, `strokeWidth`, `roughness`, and `seed` fields; omitted fields keep renderer defaults. `.sketch` uses a handwritten font stack, dark ink, blue fill, warm paper, 2-point strokes, roughness 1.2, and seed 7. Reuse a style across both renderers. Author-specified diagram styles take precedence.

Both functions return SVG `Data` or throw `ConversationDiagrams.RenderError`, whose `message` and `localizedDescription` contain the renderer's error. Rendering is synchronous; call it away from the main thread for large diagrams. The returned data owns the native buffer and releases it exactly once. SVG requires an SVG-capable viewer, such as `WKWebView`.

`Examples/Render.swift` writes both diagrams to the current directory. From the extracted SDK directory, compile and run it on an Apple Silicon Mac:

```sh
xcrun --sdk macosx swiftc -target arm64-apple-macosx15.0 \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -I ConversationDiagrams.xcframework/macos-arm64/Headers \
  ConversationDiagrams.swift Examples/Render.swift \
  ConversationDiagrams.xcframework/macos-arm64/libconversation_diagrams.a \
  -liconv -o render-example
./render-example
```

## Build from this repository

Requires Xcode and Rust targets `aarch64-apple-darwin`, `aarch64-apple-ios`, and `aarch64-apple-ios-sim`.

```sh
assets/conversation-native/diagrams/apple/build.sh
```

The build uses rustup's Cargo, the standalone `../Cargo.toml` with `--locked`, and `CARGO_TARGET_DIR` (default: the checkout's `.apple-target`). It creates `.build/ConversationDiagrams.zip` only after Swift smoke tests run on macOS and compile/link for iPhone and Simulator. The tests render real diagrams, validate SVG XML, and exercise rendering errors. The runnable example is also compiled and executed on macOS. Mobile checks do not run on a device or Simulator. Run `check.sh` to repeat these checks against the existing XCFramework.

The C header documents buffer ownership. The existing `hc_render_diagram` ABI retains classic rendering; `hc_render_diagram_with_style` accepts UTF-8 JSON (`"classic"`, `"sketch"`, or a partial object with camelCase fields). Swift encodes the typed style and uses `Data(bytesNoCopy:deallocator:)` to pass the Rust allocation directly to the caller; it does not keep input pointers beyond the render call. Style and source inputs are each limited to 1 MB. Smoke tests cover default compatibility, deterministic sketch rendering, partial overrides, escaping, and errors.
