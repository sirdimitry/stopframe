# Local automatic frame selection (macOS, Apple Silicon)

The native GUI stays Swift/AVFoundation. The auto-pick engine starts one local, sandbox-inheriting Python helper and communicates only with ephemeral JPEG frames through a bounded newline-JSON protocol. No user video is passed to the subprocess, no network/credential access is required, and cancellation stops the helper. Models are bundled for a one-click offline workflow. If the helper fails, the UI explicitly reports a fallback to the previous Vision algorithm. It never labels fallback as the advanced mode.

Models (pinned, local safetensors only; `trust_remote_code=False`):
- [MediaPipe Face Landmarker](https://ai.google.dev/edge/mediapipe/solutions/vision/face_landmarker) float16 v1, Apache-2.0; eye blink blendshape/EAR, inner-lip gap, face-region sharpness.
- [LAION CLIP ViT-B/32](https://huggingface.co/laion/CLIP-ViT-B-32-laion2B-s34B-b79K/tree/1a25a446712ba5ee05982a381eed697ef9b435cf), MIT; 512-d embeddings for diversity.
- [Google SigLIP 2 B/16 384](https://huggingface.co/google/siglip2-base-patch16-384/tree/f775b65a79762255128c981547af89addcfe0f88), Apache-2.0; shortlist blur check.
- [MLX Qwen3-VL-4B-Instruct 4-bit](https://huggingface.co/mlx-community/Qwen3-VL-4B-Instruct-4bit/tree/2fd8dacbdb8f1e54b8c005f081ec5bf79c56376b), Apache-2.0; only prominent cropped faces of finalists; reject unknown output.

Run `uv python install 3.12.9` (standalone ARM Python); `python3 macos/AI/build_runtime.py --output /path/to/AI` builds independent runtime and verifies the pinned model manifest. `STOPFRAME_AI_DIR=/path/to/AI python3 macos/scripts/build_native.py` builds, embeds, and signs the existing native app. The packaging script can also be used on a fresh unsigned staging build. No model binaries, footage, or personal data belong in Git. For a CLI-only test set `STOPFRAME_AI_ROOT` to a built AI directory (ignored by the shipping app). The existing native app's sandbox and bundle identifier are preserved.

## Regression checks

`macos/scripts/verify.py` runs the native regression harness without models (48 checks, including embedding distance and dissolve detection). `macos/Verification/CascadeQA.swift` is the isolated app-sandbox one-button harness: compile the same Models/Engine/Persistence/ViewModels/AppState files and the harness, put its executable in a fresh signed test app with a distinct bundle ID `SD.StopFrame.CascadeQA`, and provide four silent local fixture videos in `Contents/Resources/QAClips/`. It exercises actual AppState.startAnalysis, all models, precise export of each selected frame, manual candidate preservation, and cancellation; no user settings are required.
