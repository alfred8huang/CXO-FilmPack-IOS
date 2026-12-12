# CXO backend contract for Antigravity

Use this CXO-Metal-Grain project and its rebuilt CxoShared framework. The incremental patch targets the previous CXO-Metal-Grain source tree. Rebuild CxoShared and regenerate the Xcode project after applying the patch. UI, camera profiles, RAW decoders and film kernels are unchanged. The old IPA predates this API.

## Swift entry points

Use the existing serial RenderQueue instance. Both calls below return `Result<PixelBuffer?, Error>`. Pass the output to the existing encoder for export. Respect the returned width and height.

```swift
var o = PhotoOptions()
o.denoise = DenoiseConfig(enabled: true)
o.perspective = PerspectiveConfig(mode: .auto, aspect: 1.5)
o.models = modelDirectory
o.progress = { stage, fraction in /* dispatch UI updates to MainActor */ }
o.analyzed = { pose in /* dispatch pose to MainActor */ }
let available = try ModelSpec.inventory(o.models)
let preview = await queue.photo(source: source, runtime: runtime, film: film,
    look: look, options: o, previewEdge: 1024, key: "photo-preview")
let output = await queue.photo(source: source, runtime: runtime, film: film,
    look: look, options: o, previewEdge: nil, key: nil)
```

- Auto analysis runs in a nonzero-strength preview with mode .auto. Read o.analyzed. For an existing post-film linear buffer call `try PhotoBackend.analyze(frame, mm: 35, fallback: nil)`. Pose contains Double pitch_deg, roll_deg, yaw_deg, focal_length_px and confidence (0…1). Focal length is in current render pixels. Confidence zero means no usable direction. Manual edits remain available. `try Warp(frame, pose, config).H` gives the forward 3×3 matrix before crop.
- Interactive previews cap the long edge at 1024 and skip neural inference. Full export uses the source dimensions before cropping. It re-estimates pose. To lock a preview, copy the three angles to manual overrides. Use distinct preview keys per editor and reuse each key while dragging.
- Only standard camera RAW with cameraRaw metadata is eligible for denoise. The Apple linear route including ProRAW and Indigo skips model loading entirely. Both RAW routes support geometry. Ordinary images keep the existing renderer. With both hooks off the queue follows its original input and render path. No model or additional frame is allocated.
- Active RAW jobs use the existing calibrated working Q15 capture and film renderers. The denoiser accepts extended Float32 values but the current calibration boundary already limits values to 0…1. The original film input remains Q15. No upstream clipped detail can be recovered. For geometry the backend inverts the film transfer, performs one bicubic warp including crop, restores the transfer and applies grain, ICC and edge effects. There is no existing single-photo aspect stage. SheetCrop remains contact-sheet artwork only. Do not add another photo warp.

## Codable configuration

These are complete JSON defaults for the two independent Swift structs. Supply all nonoptional keys when decoding. Optional numbers accept null or omission. PhotoOptions wraps these structs and runtime callbacks.

```json
{
  "enabled": false, "model": "nafnet_rgb_512", "sigma": null,
  "k": 10.0, "luma_strength": 0.35, "chroma_strength": 0.85
}
```

DenoiseConfig uses Bool enabled, String model (nafnet_rgb_512 or drunet_rgb_512), Float? sigma, positive finite Float k and Float strengths in 0…1. Sigma is normalized 0…1 for DRUNet only. The default is min(1, 0.01 × sqrt(max(1, ISO)/100)), a heuristic with ISO fallback 100. Zero strengths bypass inference. Each model gets clamp-padded 512² tiles with 64 pixels of overlap, per-image log encoding and normalized separable Hann blending. Channel means are corrected before mixing and before the Q15 handoff.

```json
{
  "mode": "off", "strength": 0.85,
  "manual_pitch": null, "manual_roll": null, "manual_yaw": null,
  "rotation_deg": 0.0, "auto_crop": true,
  "aspect": null, "zoom": 1.0, "pan_x": 0.0, "pan_y": 0.0
}
```

PerspectiveConfig.mode is a String-backed enum (off, vertical, horizontal, full, auto). Vertical uses pitch and roll, horizontal uses yaw and roll, full and auto use available directions. Manual Double? angles replace estimates. Angles and additional rotation_deg are −45…45 degrees. Positive roll is clockwise in image coordinates, positive rotation_deg rotates the output clockwise. Double strength 0…1 scales rotations continuously. Zero or off skips all geometry including the crop. Use 1 for complete rectification. Intrinsics use EXIF equivalent focal length or 35 mm. Bool auto_crop fits the largest valid aspect-locked rectangle. With it disabled, the canvas uses clamped edges. Double? aspect is width/height in 0.05…20 or original ratio. Double zoom is 1…50. Double pan_x and pan_y are −1…1 within zoom slack.

## Weights and errors

- The bundled Assets/models_manifest.json declares filenames. ModelSpec.inventory(directory) checks presence by ID. Default directory is the app's Assets folder. A missing package returns false. Load and prediction validate compatibility. Disable unavailable choices. No pretrained model ships in this build.
- On macOS install PyTorch, NumPy, coremltools and dependencies of the trusted upstream checkout. Run `python3 scripts/export_denoise_models.py nafnet_rgb_512 WEIGHTS --repo NAFNet --out MODELS` or `python3 scripts/export_denoise_models.py drunet_rgb_512 WEIGHTS --repo KAIR --out MODELS`. The default NAFNet configuration is SIDD style. Use --naf-config for other constructor settings. The exporter checks two probes against PyTorch before publishing. Verify model licensing and suitability for log-encoded linear RGB separately. Generic photographic checkpoints can have a different training domain.
- Core ML uses .all, Float32 input named input [1,3 or 4,512,512] and output named output [1,3,512,512]. DRUNet's fourth plane is sigma. Optional fallback is `o.fallback = GeoCalib(model: convertedModel)` with an adapted Float32 input [1,3,512,512] of replicated luminance and a pose output [pitch, roll, yaw, confidence] in the conventions above. No stock GeoCalib package or converter is bundled.
- Callbacks run on the render worker. Stages are capture, denoise, film, analysis and output with local fractions 0…1. Some stages are absent. Treat the final result as authoritative. Active jobs occupy the serial worker and check cancellation between tiles and bands. Cancellation can return success(nil) or HookError.cancelled. Ignore both for superseded previews.
- HookError.missing(id) requests installation. shape indicates incompatible or nonfinite output, invalid indicates invalid config or buffer, unsafeWarp indicates an unstable projection, storage indicates mapping or GPU failure. Core ML and file errors can propagate. Surface failures without silently substituting a different model. Retry with the relevant module disabled.

## Verification

Run `bash tests/run.sh` on macOS. With Kotlin/Native 2.4.10 on PATH and the original DSC01791 fixture directory, run `bash tests/replay.sh /path/to/fixtures` from the project root. The latter creates disposable work/test files. The deterministic tile test checks stitching and calibration math only. Real inference, GeoCalib and on-device GPU performance need separate validation.
