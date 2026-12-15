# Local vision models, 2026-12-14

`local-models-2026-12-14.json` holds the raw results (every sample, latency
percentiles, VRAM, accuracy under each coordinate convention).

How it was run:

- Ollama 0.40.15 on Windows, RTX 3080 (10 GB), models at Q4_K_M (MiniCPM-V Q4_0),
  default 4096 context, every model fully on the GPU. Server bound to localhost.
- Streaming `/v1/chat/completions`, temperature 0, PNG sent inline as a data URI.
  One warm-up request per model, then n = 40 per cell.
- Actor: 40 synthetic macOS-style windows (drawn with Pillow, seed 1234) at 1280x800
  and downscaled to 768x480; the model is asked for one `click X,Y` line. Timing is
  request to the first complete line. A prediction is scored under four conventions
  (pixels or 0-1000, x/y or y/x); the model's convention is the one with most hits at
  1280.
- Watcher: 40 yes/no questions at 768x480.
- VRAM is the nvidia-smi delta (weights, KV cache, CUDA context).

Caveats: synthetic UIs are cleaner than real apps, so treat accuracy as a ranking.
With 40 items one miss is 2.5 points. The catalog entries built from this run are
marked `verified: true`; see docs/model-setups.md.

Re-scoring the pixel-coordinate models (Qwen2.5-VL, UI-TARS-1.5, Holo1.5) against
Ollama's resized picture (the Qwen2.5-VL smart resize: 1280x800 becomes 1288x812,
768x480 is upscaled to 1148x728) recovers the 768 px results that the raw
"pixels of the sent image" scoring counts as misses (Qwen2.5-VL: 2/40 raw, 39/40
re-scored). Second Hand maps these models with `coordinateSpace: resizedPixels`.
