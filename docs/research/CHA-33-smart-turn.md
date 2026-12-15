# CHA-33: Smart Turn v3 feasibility spike (research only)

Question: can Pipecat's open-source end-of-turn model, Smart Turn v3, tell a finished spoken command from one that trails off, well enough to decide after a short silence whether to stop recording (within about 0.5 s) or keep listening (up to about 3 s)?

The case that prompted CHA-33: dictating "email sam plus seven nine… zero seven" with a pause. The energy endpointer `SpeechEndpointer` (PR #27, merged 2026-12-15) ends the command after 1 s of silence, so the digits after the pause are lost.

Everything below was run offline on 2026-12-15. No repo code was changed. Every number comes from the scripts listed under [Reproduction](#reproduction), except the load average, which was read with `uptime` and not saved.

## Recommendation: no-go for now

Do not integrate Smart Turn yet. Licence, size and speed are all fine. Accuracy on our case is the problem.

- **On the CHA-33 case, the model gives the wrong answer.** It scores "Email Sam plus seven nine" as complete, with P(complete) between 0.969 and 0.990 for all 4 voices, in both incomplete renderings, with both the int8 and fp32 weights.
- **Overall, it separates the classes weakly on synthetic commands.**
  - At the intended operating point (200 ms of trailing silence, threshold 0.5), the int8 model gets 56.3% of 240 clips right. That is below the 66.7% from always answering "incomplete".
  - It calls 88 of 160 incomplete clips complete, and 17 of 80 complete commands incomplete.
  - ROC AUC is 0.654 (fp32: 0.678). Balanced accuracy is 61.9% at 0.5 and at most 62.2% at any threshold, so no threshold fixes it.
- **Feature extraction and inference are not the problem.** The same feature and inference code scores 95.2% on 789 English rows of the upstream labelled test set; upstream publishes 94.3% for English. The weak result comes from the synthetic clips (the voices, or how we trimmed and padded them), from the model, or from both.

  **`say` voices are not real speech**, so this spike cannot tell which.
- **Upstream treats our case as future work.**
  - The upstream README names "text conditioning of the model, to support 'modes' like credit card, telephone number, and address entry" as a medium-term goal.
  - Its "Architecture experiments" section gives the example of the model knowing "that the user is currently reciting a credit card number, or a phone number, or an email address".
  - Digit dictation, as in CHA-33, is exactly that kind of mode.

**What would change the verdict:** a small eval with real voices. For example, 5 or more people, each recording the 20 complete and 20 paused commands below through the app's own microphone path. Integrate only if, at 200 ms of silence and one fixed threshold, at most 10% of paused commands are called complete, at least 90% of complete commands are, and the "seven nine…" digit pause is held for most speakers. If real voices fail too, CHA-33 needs another approach. Options: a longer silence timeout while dictating, or a completeness check on the transcript (STT text such as "plus seven nine" is plainly unfinished). Both are out of scope here.

## Hardware and software

- Apple M5 Pro, 18 cores (`sysctl`: 6 "Super" + 12 "Performance"), 24 GiB RAM. macOS 27.2.1 (build 26B131).
- Python 3.12.16 in an isolated venv under `$TMPDIR/cha33`. onnxruntime 1.32.0 (CPU execution provider only), numpy 2.5.5. transformers 5.27.1 was used only for the feature-parity check.
- Model: `pipecat-ai/smart-turn-v3` at Hugging Face revision `f766f81d3cfdf7737ac64aad813d91bbfd56bf93`, Smart Turn **v3.2**. Code: `pipecat-ai/smart-turn` at `4e12f2bbef04e47c348836f57100885f6973a5ae`.
- Other processes were running during the benchmarks: `uptime` showed a load average of 3.63 before the benchmark loop and 6.17 after it, on 18 cores. This was not logged to a file.

## 1. Licence and terms

| Component | Licence | Source |
| --- | --- | --- |
| smart-turn code | BSD 2-Clause, "Copyright (c) 2024–2025, Daily" | `LICENSE` in the GitHub repo |
| Smart Turn v3.x weights (ONNX) | `bsd-2-clause`, not gated | Hugging Face model card metadata. The model repo has no separate LICENSE file. |
| Base model `openai/whisper-tiny` (the weights are fine-tuned from it) | Apache-2.0 on its Hugging Face card; MIT for OpenAI's whisper GitHub repo (code and weights) | HF API; `openai/whisper` `LICENSE` |
| Training and test data `pipecat-ai/smart-turn-data-v3.x` | CC-BY-4.0 | HF dataset cards |
| ONNX Runtime | MIT, "Copyright (c) Microsoft Corporation" | `LICENSE` in the onnxruntime 1.32.0 wheel |
| `ort` Rust crate | MIT OR Apache-2.0 | crates.io |

**Verdict: OK to ship in this repo's open-source Mac app**, which is MIT OR Apache-2.0, as long as the notices go with it:
- BSD-2 clause 2 requires the copyright notice and licence text to be reproduced in the documentation or other materials that ship with a binary. An acknowledgements file or About panel covers this.
- Include Whisper's notice too, because the weights derive from it.
- If ONNX Runtime ships (options A and C below), include its MIT licence and the `ThirdPartyNotices.txt` that ships with it.
- We would not redistribute the CC-BY data. Whether CC-BY attribution reaches weights trained on that data is legally unsettled. Crediting the datasets in the acknowledgements costs nothing.

This is not legal advice.

## 2. Model format and size; how to run it on-device

| | int8 ("cpu") | fp32 ("gpu") |
| --- | --- | --- |
| File | `smart-turn-v3.2-cpu.onnx` | `smart-turn-v3.2-gpu.onnx` |
| Size | 8,679,182 bytes | 32,411,198 bytes |
| sha256 | `2bb02631…967e4f` | `ab8dc64b…dc539be` |
| Graph | ONNX IR 10, opset 18; static QDQ quantisation (114 DequantizeLinear, 78 QuantizeLinear); 406 nodes | opset 18; 210 nodes (exported from PyTorch 2.9.0) |
| Upstream benchmark (31,527 samples, 23 languages) | 92.63% accuracy; English 94.26% (n = 7,820) | 93.71%; English 94.71% |

- **Architecture.** The model is the Whisper Tiny encoder with `max_source_positions = 400`, followed by attention pooling and a small MLP head, about 8M parameters (`SmartTurnV3Model` in `train.py`).
- **Input** is `input_features`, float32 `[batch, 80, 800]`: an 80-bin log-mel spectrogram of exactly 8 s of 16 kHz audio.
- **Output.** The output is named `logits` but holds the sigmoid probability `[batch, 1]`, because the graph ends in `Sigmoid`. 1 means complete.
- **Ops** are all standard: MatMul, Gemm, Conv, LayerNormalization, Softmax, Erf, Tanh, Q/DQ. There are no custom ops.
- **Upstream's FPR/FNR columns** are false positives and false negatives as a share of *all* samples (`benchmark.py`), not rates.

**Preprocessing that every port must reproduce exactly.** This is what upstream `inference.py` does through `WhisperFeatureExtractor(chunk_length=8)`:
1. Input must be 16 kHz mono. `inference.py` assumes this rather than resampling, so a port must resample.
2. Keep the last 8 s, or left-pad with zeros so the speech sits at the end.
3. Normalise to zero mean and unit variance over the **whole 8 s, including the zero padding**.
4. Compute a 400-point periodic-Hann STFT with hop 160, reflect-padded (`center=True`), as a power spectrum.
5. Apply 80 Slaney mel filters over 0–8 kHz, take log10 with a floor of 1e-10, and drop the last frame.
6. Clamp to (max − 8), then scale as (x + 4) / 4.

The numpy version in the eval script matches transformers to a maximum absolute difference of 1.2e-7, giving probabilities identical to 6 decimal places on the 5 clips in the reproduction's `parity` command. That makes it a usable reference for a Swift or Rust port.

Options (effort figures are estimates; nothing was built):

| Option | Effort | Risks / costs |
| --- | --- | --- |
| **A. Swift + ONNX Runtime** (Microsoft's Swift package) | About 1–2 days. Port the features to Swift with Accelerate, resample with `AVAudioConverter`, add a parity test against the numpy reference features, wire it into the endpointer. | Adds a third-party native runtime. The Python wheel's full arm64 `libonnxruntime.1.32.0.dylib` is **35.3 MB** (35,272,344 bytes); the Swift package's size was not measured, and a reduced-operator ORT build could cut it at the cost of build complexity. The extra binary must be codesigned and notarised. ORT intra-op threads spin by default, so set `session.intra_op.allow_spinning = 0` in an app (effect not measured). |
| **B. Swift + CoreML** | About 3–5 days. | Current coremltools converts only PyTorch and TensorFlow. Its ONNX converter was deprecated and `onnx-coreml` is frozen, and the weights are published only as ONNX. So we would rebuild `SmartTurnV3Model` from `train.py`, map the fp32 ONNX initialisers onto it, prove parity, then run `ct.convert` and re-quantise. Weight mapping and accuracy drift are the risks, and the work repeats for every upstream release. In return there is no third-party runtime, and the model could use the ANE or GPU (not measured). |
| **C. Rust + `ort`** | About 2–3 days, plus an FFI bridge. | Latest `ort` is **2.0.0-rc.15**; there is no stable 2.0. Its default `download-binaries` feature fetches prebuilt ORT from pyke's CDN at build time, a supply-chain and reproducibility concern. The alternatives are building ORT ourselves and linking it statically via `ORT_LIB_PATH`, or `load-dynamic`. `fd-audio` has no direct third-party dependencies and has a fixed 512-point radix-2 FFT, but Whisper needs 400 points, so we would add `realfft` or a 201×400 DFT matrix. This option only makes sense if command capture moves into Rust; today capture and `SpeechEndpointer` are Swift. |

The Swift port's FFT has two routes. Accelerate's classic `vDSP_DFT_zrop_CreateSetup` cannot do 400 points; it accepts 2ⁿ, or f·2ⁿ with f ∈ {3, 5, 15} and n ≥ 4, and 400 = 25·2⁴. `vDSP_DFT_Interleaved_CreateSetup` in real-to-complex mode takes half-length 200 = 25·2³, which the SDK header lists as supported. A 201×400 DFT done as a matrix multiply also works.

**If the accuracy gate passes, prefer A.** Move to B only if the 35 MB-class runtime is unacceptable.

## 3. Latency and memory (CPU only, this Mac)

Every run is a fresh Python process: create the session, run inference once ("first"), do 20 warm-up runs, then time 300 runs. The figures are medians across processes. Five processes were run per configuration for threads = 1 and the ORT default; one process each for 2, 4 and 8 threads. The input is always a full 8 s window, because the model's cost does not depend on how much speech it contains. "Cold" means a new process with the model file already in the OS page cache. A first launch after reboot was not measured.

| Model | Intra-op threads | Session create | First inference | Warm p50 | Warm p90 | Worst p99 |
| --- | --- | --- | --- | --- | --- | --- |
| int8 | 1 | 15.3 ms | 33.2 ms | **32.1 ms** | 32.9 ms | 43.2 ms |
| int8 | 2 | 18.8 ms | 19.1 ms | 16.9 ms | 17.0 ms | 17.8 ms |
| int8 | 4 | 15.2 ms | 10.4 ms | **9.7 ms** | 10.0 ms | 10.3 ms |
| int8 | 8 | 15.8 ms | 7.8 ms | 6.8 ms | 7.4 ms | 8.5 ms |
| int8 | ORT default | 15.5 ms | 7.9 ms | **6.9 ms** | 7.4 ms | 8.7 ms |
| fp32 | 1 | 14.9 ms | 20.9 ms | 18.9 ms | 19.3 ms | 27.5 ms |
| fp32 | ORT default | 15.6 ms | 9.1 ms | 7.1 ms | 7.6 ms | 15.0 ms |

- **Feature extraction** (numpy log-mel on 8 s) takes a further 1.3–1.5 ms p50.
- **One thread is slower on int8 than on fp32** (32 ms vs 19 ms) on this CPU. At the ORT default thread count they are about equal (6.9 vs 7.1 ms). fp32 was not measured at 2, 4 or 8 threads, and each of those int8 rows comes from a single process.
- **Memory (peak RSS from `ru_maxrss`, median).**
  - The Python process with numpy and onnxruntime loaded peaks at 62 MB.
  - Creating the int8 session raises that to 85 MB (+23 MB).
  - After the timed runs it is 123–129 MB at 1 thread and the ORT default (+61–67 MB), and 115 MB at 4 threads. This growth mixes ORT allocations with numpy's feature-extraction temporaries; the split was not measured.
  - fp32: 101–102 MB after creating the session and 156–163 MB after the runs.
  - Native-app memory was not measured.

**Conclusion: latency and memory are not obstacles.**
- One probe after 200 ms of silence finishes at about 0.21–0.24 s, inside the 0.5 s budget, even at one thread.
- Session creation plus first inference takes 23–48 ms (per-configuration medians; the worst single process took 59 ms). That excludes loading the ORT library itself.
- Load the session when the microphone session starts anyway, to avoid first-run jitter.

## 4. Accuracy on synthetic audio

### Pipeline check against upstream labelled data

Before trusting a bad synthetic result, the same feature and inference code was run on the 789 English rows of shard 0 of 10 of `pipecat-ai/smart-turn-data-v3.2-test`, with the int8 model:
- **95.18% accuracy** (TP 378, FN 10, FP 28, TN 373).
- Using upstream's definition, FP/total is 3.55% and FN/total is 1.27%. Upstream reports 94.26%, 3.75% and 1.99% for all 7,820 English rows.
- Non-synthetic rows: 95.9% (n = 538). Synthetic (neural TTS) rows: 93.6% (n = 251).

So feature extraction and inference reproduce upstream. This check does not cover the steps unique to the synthetic run: `say` → `afconvert`, trimming, cutting, and the appended silence.

### Corpus and method

- **4 macOS `say` voices**: Samantha (en_US), Daniel (en_GB), Karen (en_AU) and Rishi (en_IN). Each was converted with `afconvert` to 16 kHz mono 16-bit, giving 240 clips.
- **20 complete commands**, for example "Click Harbor.", "Order the blue backpack from Trail Goods for 98.80 dollars.", "Email Sam plus seven nine zero seven." and "Permanently delete sample dash notes."
- **20 incomplete commands, each rendered two ways:**
  - **trail**: the fragment spoken alone with "…", for example "Email Sam plus seven nine…". This models a speaker trailing off.
  - **cut**: the full sentence spoken with an embedded `[[slnc 1000]]` where the fragment ends, then truncated at the start of that pause. For example, "Send to Sam, actually, ‖ send it to Alex." keeps only "Send to Sam, actually,". This models a speaker pausing mid-sentence. The cut lengths match the trail lengths (ratio p50 1.01, range 0.89–1.11), so the cuts landed in the right place.
- Each clip is trimmed of leading and trailing silence (−45 dB relative to the loudest 10 ms frame). Digital silence of **0, 200, 500 or 1000 ms** is then appended before inference. **200 ms is the main condition.** Pipecat recommends VAD `stop_secs = 0.2` with Smart Turn and says that value "mimics the training data".
  - Measured against that: in the upstream English test rows, the quiet tail (frames below −40 dB relative to the clip's loudest) is 0 ms at the median, for both classes. At p90 it is 326 ms for complete rows and 80 ms for incomplete ones.
  - Many of those rows are noise-augmented, which hides a quiet tail, so this is only a rough reading.
  - The 0 ms condition is the closer match, and it scores somewhat better (see the trailing-silence table below).

### Confusion matrices (threshold 0.5, 200 ms trailing silence)

Truth in rows. "Incomplete" pools trail and cut, 80 clips each.

int8 (`smart-turn-v3.2-cpu.onnx`), **accuracy 56.3%**:

| truth \ predicted | complete | incomplete |
| --- | --- | --- |
| complete (80) | 63 | 17 |
| incomplete (160) | **88** (cut 43, trail 45) | 72 |

fp32 (`smart-turn-v3.2-gpu.onnx`), **accuracy 60.0%**:

| truth \ predicted | complete | incomplete |
| --- | --- | --- |
| complete (80) | 60 | 20 |
| incomplete (160) | **76** (cut 37, trail 39) | 84 |

### Probability distribution (int8, 200 ms)

| Class | n | min | p10 | p50 | p90 | max |
| --- | --- | --- | --- | --- | --- | --- |
| complete | 80 | 0.008 | 0.107 | 0.940 | 0.988 | 0.990 |
| incomplete, cut | 80 | 0.006 | 0.007 | 0.661 | 0.984 | 0.990 |
| incomplete, trail | 80 | 0.006 | 0.007 | 0.732 | 0.984 | 0.989 |

Most scores pile up near 0.01 or near 0.98, but 71 of 240 (30%) lie between 0.1 and 0.9. **Both classes appear at both ends.** No threshold fixes this: the best balanced accuracy at any threshold is 62.2%.

Threshold sweep (int8, 200 ms):

| Threshold | Complete called complete | Cut called complete | Trail called complete |
| --- | --- | --- | --- |
| 0.30 | 86.3% | 61.3% | 66.3% |
| 0.50 | 78.8% | 53.8% | 56.3% |
| 0.70 | 71.3% | 47.5% | 52.5% |
| 0.90 | 62.5% | 41.3% | 41.3% |
| 0.95 | 46.3% | 32.5% | 32.5% |

### More trailing silence means more clips called "complete" (int8, threshold 0.5)

| Trailing silence | Complete recall | Cut called complete | Trail called complete | Accuracy | ROC AUC |
| --- | --- | --- | --- | --- | --- |
| 0 ms | 64/80 | 38/80 | 42/80 | 60.0% | 0.709 |
| 200 ms | 63/80 | 43/80 | 45/80 | 56.3% | 0.654 |
| 500 ms | 65/80 | 49/80 | 51/80 | 52.1% | |
| 1000 ms | 73/80 | 55/80 | 58/80 | 50.0% | |

- The trend is in aggregate: incomplete clips called complete go from 80 to 88, 100 and 113 of 160.
- Individual clips move both ways. Only 67 of 240 never decrease across the four conditions, and 89 score lower at 200 ms than at 0 ms.
- fp32 at 0 ms: 64.2% accuracy, AUC 0.726.

So run the model once, early in the silence, and do not re-run it as the silence grows.

### Patterns

- **Fillers are caught every time, though only 4 items test this.** The incomplete items that end in "um" or "uh" are "Open the, um,", "Call, um,", "Mute the, uh," and "Pay the electricity bill with my, uh,".
  - At 200 ms they give P ≤ 0.099 in all 32 clips (4 items × 4 voices × 2 renderings).
  - Across all silence conditions the maximum is 0.150 for int8 and 0.270 for fp32.
- **Syntactic incompleteness without a filler is mostly missed.** Of the other 128 incomplete clips, 88 (68.8%) are called complete by int8 and 76 (59.4%) by fp32. Examples called complete in all 4 voices and both renderings: "Email Sam plus seven nine", "Permanently delete sample dash", "Close this", "Text Alex that I'm".
- **Short complete commands are often called incomplete.** Complete recall is 18/32 for commands with under 1.2 s of speech, against 45/48 for longer ones. The 1.2 s split was chosen after looking at the data. "Send it to Sam." scores 0.451, 0.145, 0.051 and 0.015 across the 4 voices; "Scroll down." scores between 0.110 and 0.422. Each such miss would cost the user the full 3 s fallback.
- **Errors are spread across voices.** At 200 ms, complete commands missed / cut called complete / trail called complete, out of 20 each: Samantha 4/11/11, Daniel 2/11/12, Karen 5/11/13, Rishi 6/10/9.

The full per-clip table is in the appendix.

### Why this may understate real-world accuracy, and why it may not

- **`say` voices are not real speech.** Cut and trail score almost the same (43 vs 45 called complete). One explanation is that `say` gives a fragment phrase-final prosody whether or not more speech follows. A person pausing mid-number may keep a level or rising pitch instead, and prosody is one cue an audio-native model can use.
- **Against that,** the words are identical in both renderings, so cut ≈ trail also fits a model that keys on the words. The same model also handles the neural-TTS rows in upstream's test set well (93.6%), and upstream lists conditioning for number and address entry as a medium-term goal. Command-style and digit-dictation phrasing may simply be outside its training distribution.

## Proposed integration design (only if the real-voice gate passes)

**Placement.**
- The design builds on `SpeechEndpointer` as merged in PR #27 (`macos/Sources/FreeDiveMacCore`). It keeps doing what it does well: onset detection, the noise floor and `speechEndNs`.
- Smart Turn replaces only its single "1 s of silence ⇒ stop" rule, inside the Swift command-recording path. Today that path is `commandAudio` / `Samples` in `macos/Sources/FreeDiveBench/SessionAudio.swift`.
- It is a host-side decision on audio the host already buffers. Nothing changes in `fd-audio`.

```
mic tap (device rate) ──► Samples buffer ──► SpeechEndpointer (RMS → speechEndNs)
                                 │
          silence since speechEndNs ≥ 200 ms, once per pause
                                 ▼
          last ≤ 8 s → resample to 16 kHz → log-mel → Smart Turn (worker queue)
                                 │
          P(complete) > θ ─► stop now (≈ 0.2 s after speech end)
          otherwise       ─► keep listening; stop at 3.0 s of silence
          speech resumes  ─► cancel the timer; probe again at the next 200 ms pause,
                              on the whole command so far (upstream's guidance)
```

| Timer | Today (main) | Proposed |
| --- | --- | --- |
| Probe point | none | 200 ms of silence after `speechEndNs` |
| Stop when the model says complete | n/a | right after the probe: about 0.2 s plus about 10–35 ms for features and inference |
| Stop when the model says incomplete | 1 s of silence | 3.0 s of silence (Pipecat's `SmartTurnParams.stop_secs` default) |
| No speech | 8 s | 8 s (unchanged) |
| Hard cap | 20 s | 20 s (unchanged) |
| Model fails to load, errors, or takes over 100 ms | n/a | fall back to today's 1 s rule and log it |

- **θ starts at 0.5** and is tuned on the real-voice set.
- **Never probe twice in the same pause.** In aggregate, more silence makes more clips be called complete (see the trailing-silence table above).
- **Trailing silence in the model input is open.** Compare, on the real-voice set, feeding audio up to the probe point against feeding audio only up to `speechEndNs`. On `say` clips, 0 ms of trailing silence scored somewhat better than 200 ms.
- **Session settings.** Load the session when the microphone session starts. Use 4 intra-op threads (9.7 ms p50, from a single process) and disable spinning. Run inference on a worker queue so the audio tap never blocks.

**Barge-in stays on the fast path.**
- `fd-audio`'s `SpeechTimeline` raises `Onset` after 4 gated 20 ms frames and sets the shared cancel flag synchronously inside `push_pcm_frame`. Smart Turn is not in that path, so interruption latency does not change.
- `Ended` (the 300 ms hangover) keeps its current meaning for `clear_interruption` and `ensure_fresh`.
- Smart Turn's verdict can only end, or extend, *command recording*. It never clears the cancel flag and never confirms an approval, which keeps the crate's rule that voice may interrupt but has no way to approve.
- If the model ever moves to Rust (option C), it runs on its own thread over a copy of the PCM ring. Inference takes 7–32 ms p50 (43 ms p99 at one thread), which can exceed a 20 ms frame, so `push_pcm_frame` must never wait on it.

## Unverified

- **Real voices.** This is the decision-relevant gap: all accuracy numbers above come from `say` voices.
- **Real rooms.** No noisy rooms, far-field microphones, Bluetooth headsets or echo. The synthetic clips have digital-zero silence; real microphones never do.
- **Accents and speech.** Only the 4 `say` accents were covered; no disfluent or non-native speech, children, or speech impairments.
- **The production path.** The device-rate → 16 kHz resampling in the real capture path, and its effect on features. Swift or Rust port parity: only the numpy reference was tested.
- **Not measured.** Battery and CPU cost of keeping a session loaded, the effect of ORT thread spinning, first launch after reboot, the CoreML execution provider or ANE, and the binary size of the ORT Swift package.
- **Other model versions.** Older Smart Turn releases (v3.0, v3.1) were not tested.
- **Statistical power.** The sample is small (240 clips, 20 sentence pairs), so these are directional numbers, not tight estimates.

## Reproduction

Everything runs outside the repo. Downloads go in their own directory. The scripts below are the only code executed. Nothing from the downloaded repo was run; it was only read, to replicate `inference.py` and `audio_utils.py`.

```sh
C="$TMPDIR/cha33"; mkdir -p "$C/dl/hf" "$C/dl/ds" "$C/scripts"
# Code (read only) and the model at a pinned revision
git clone --depth 1 https://github.com/pipecat-ai/smart-turn.git "$C/dl/smart-turn"
R=https://huggingface.co/pipecat-ai/smart-turn-v3/resolve/f766f81d3cfdf7737ac64aad813d91bbfd56bf93
for f in smart-turn-v3.2-cpu.onnx smart-turn-v3.2-gpu.onnx; do curl -fL -o "$C/dl/hf/$f" "$R/$f"; done
shasum -a 256 "$C"/dl/hf/*.onnx   # 2bb02631...967e4f (cpu), ab8dc64b...dc539be (gpu)
# One upstream test shard (CC-BY-4.0, 487 MB) for the pipeline check
curl -fL -o "$C/dl/ds/test-00000.parquet" \
  https://huggingface.co/datasets/pipecat-ai/smart-turn-data-v3.2-test/resolve/main/data/train-00000-of-00010.parquet
# Isolated venv; save the scripts below into $C/scripts
uv venv --python 3.12 "$C/venv"
VIRTUAL_ENV="$C/venv" uv pip install numpy onnxruntime transformers pyarrow soundfile onnx
P="$C/venv/bin/python -I"; S="$C/scripts"; M="$C/dl/hf"; A="$C/audio"
cd /tmp   # never run from a directory holding downloaded code
$P $S/inspect_model.py $M/smart-turn-v3.2-cpu.onnx $M/smart-turn-v3.2-gpu.onnx   # graph facts in section 2
$P $S/smart_turn_eval.py gen "$A"                                         # 240 clips, ~2.5 min
$P $S/smart_turn_eval.py parity $M/smart-turn-v3.2-cpu.onnx $A/Samantha-c00.wav $A/Samantha-c01.wav \
  $A/Daniel-t02.wav $A/Karen-x03.wav $A/Rishi-c18.wav
$P $S/smart_turn_eval.py eval "$A" "$C/results.jsonl" $M/smart-turn-v3.2-cpu.onnx $M/smart-turn-v3.2-gpu.onnx
$P $S/summarize.py "$C/results.jsonl"     # matrices, distributions, sweeps, per-clip table
$P $S/derived.py "$C/results.jsonl"       # AUC, balanced accuracy, fillers, short commands, per-clip trend
$P $S/upstream_check.py "$C/dl/ds/test-00000.parquet" $M/smart-turn-v3.2-cpu.onnx
$P $S/upstream_silence.py "$C/dl/ds/test-00000.parquet"
uptime
for m in smart-turn-v3.2-cpu.onnx smart-turn-v3.2-gpu.onnx; do for th in 1 0; do for i in 1 2 3 4 5; do
  $P $S/smart_turn_eval.py bench $M/$m $th 300; done; done; done > "$C/bench.jsonl"
for th in 2 4 8; do $P $S/smart_turn_eval.py bench $M/smart-turn-v3.2-cpu.onnx $th 300; done >> "$C/bench.jsonl"
uptime
$P $S/bench_summary.py "$C/bench.jsonl"
```

<details><summary><code>smart_turn_eval.py</code></summary>

```python
"""CHA-33 Smart Turn v3.2 spike: synthetic-audio accuracy, CPU latency and memory.

Needs only numpy + onnxruntime (transformers only for `parity`). Run with `python -I`.
  gen    OUT_DIR                     synthesise clips with macOS `say` + `afconvert`
  parity MODEL WAV...                compare our log-mel with transformers' WhisperFeatureExtractor
  eval   AUDIO_DIR OUT.jsonl MODEL...  P(complete) per clip, per trailing-silence condition
  bench  MODEL THREADS [WARM_RUNS]     one fresh process: cold + warm latency, peak RSS
"""
import json, os, resource, subprocess, sys, time, wave
import numpy as np

SR, N_FFT, HOP, N_MELS, WIN_S = 16000, 400, 160, 80, 8

# --- Feature extraction: replicates smart-turn inference.py, i.e. WhisperFeatureExtractor(chunk_length=8)
# with padding="max_length", do_normalize=True, after left-padding/truncating to the last 8 s.
def _hz_to_mel(f):  # Slaney mel scale (librosa / transformers default for Whisper)
    f = np.asarray(f, dtype=np.float64)
    return np.where(f < 1000.0, 3.0 * f / 200.0, 15.0 + 27.0 * np.log(np.maximum(f, 1e-10) / 1000.0) / np.log(6.4))

def _mel_to_hz(m):
    m = np.asarray(m, dtype=np.float64)
    return np.where(m < 15.0, 200.0 * m / 3.0, 1000.0 * np.exp(np.log(6.4) * (m - 15.0) / 27.0))

def _mel_filters():
    fft_freqs = np.linspace(0, SR / 2, N_FFT // 2 + 1)
    pts = _mel_to_hz(np.linspace(_hz_to_mel(0.0), _hz_to_mel(SR / 2), N_MELS + 2))
    slopes = pts[None, :] - fft_freqs[:, None]
    fb = np.maximum(0.0, np.minimum(-slopes[:, :-2] / np.diff(pts)[:-1], slopes[:, 2:] / np.diff(pts)[1:]))
    return fb * (2.0 / (pts[2:] - pts[:-2]))  # (201, 80), Slaney area normalisation

FILTERS = _mel_filters()
WINDOW = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(N_FFT) / N_FFT)  # periodic Hann

def log_mel(audio):
    n = SR * WIN_S
    x = np.asarray(audio, dtype=np.float32)[-n:]
    x = np.pad(x, (n - len(x), 0))                       # zeros at the start, speech at the end
    x = (x - x.mean()) / np.sqrt(x.var() + 1e-7)         # do_normalize over the whole 8 s
    x = np.pad(x, N_FFT // 2, mode="reflect")            # center=True
    frames = 1 + (len(x) - N_FFT) // HOP                 # 801
    idx = np.arange(N_FFT)[None, :] + HOP * np.arange(frames)[:, None]
    power = np.abs(np.fft.rfft(x[idx] * WINDOW, axis=1)) ** 2
    m = np.log10(np.maximum(power @ FILTERS, 1e-10)).T[:, :-1]  # (80, 800), last frame dropped
    m = np.maximum(m, m.max() - 8.0)
    return ((m + 4.0) / 4.0).astype(np.float32)

def session(model, threads=0):
    import onnxruntime as ort
    so = ort.SessionOptions()
    so.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL  # as smart-turn inference.py
    so.inter_op_num_threads = 1
    so.intra_op_num_threads = threads                     # 0 = ORT default
    so.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
    return ort.InferenceSession(model, sess_options=so, providers=["CPUExecutionProvider"])

def p_complete(sess, feats):  # the graph ends in Sigmoid, so output "logits" is already P(complete)
    return float(sess.run(None, {"input_features": feats[None]})[0][0, 0])

def read_wav(path):
    with wave.open(path) as w:
        assert w.getframerate() == SR and w.getnchannels() == 1 and w.getsampwidth() == 2, path
        return np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype(np.float32) / 32768.0

def frame_rms(x, ms=10):
    k = SR * ms // 1000
    return np.sqrt(np.mean(x[: len(x) // k * k].reshape(-1, k) ** 2, axis=1) + 1e-12), k

def trim(x, rel_db=-45):  # drop leading/trailing silence, 10 ms frames relative to the loudest frame
    r, k = frame_rms(x)
    on = np.nonzero(r > r.max() * 10 ** (rel_db / 20))[0]
    return x[on[0] * k : (on[-1] + 1) * k]

def cut_at_pause(x, rel_db=-45, min_ms=700):  # keep the audio before the longest internal pause
    r, k = frame_rms(trim(x))
    quiet = r < r.max() * 10 ** (rel_db / 20)
    best, run_start, best_start = 0, None, None
    for i, q in enumerate(np.append(quiet, False)):
        if q and run_start is None:
            run_start = i
        elif not q and run_start is not None:
            if i - run_start > best:
                best, best_start = i - run_start, run_start
            run_start = None
    assert best * 10 >= min_ms, f"no {min_ms} ms pause found (longest {best * 10} ms)"
    return trim(x)[: best_start * k]

# --- Corpus. COMPLETE: full commands. INCOMPLETE: (said so far, what would have followed).
COMPLETE = [
    "Click Harbor.", "Order the blue backpack from Trail Goods for 98.80 dollars.",
    "Email Sam plus seven nine zero seven.", "Send it to Sam.", "Permanently delete sample dash notes.",
    "Open Safari.", "Scroll down.", "Reply to Priya and say I'll be there at noon.", "Close this window.",
    "Search for flights to Denver on Friday.", "Call Mom.", "Set a timer for ten minutes.",
    "Type my address, 42 Elm Street.", "Move the file to the Downloads folder.",
    "Save the document as quarterly report.", "Text Alex that I'm running late.", "Mute the call.",
    "Go back.", "Add milk, eggs and bread to the shopping list.", "Pay the electricity bill.",
]
INCOMPLETE = [
    ("Click on the", "blue button."), ("Order the blue backpack from Trail Goods for", "98.80 dollars."),
    ("Email Sam plus seven nine", "zero seven."), ("Send to Sam, actually,", "send it to Alex."),
    ("Permanently delete sample dash", "notes."), ("Open the, um,", "calendar."),
    ("Scroll down to the", "comments."), ("Reply to Priya and say I'll be there at", "noon."),
    ("Close this", "tab."), ("Search for flights to Denver on", "Friday."), ("Call, um,", "Mom."),
    ("Set a timer for", "ten minutes."), ("Type my address, 42 Elm", "Street."),
    ("Move the file to the", "Downloads folder."), ("Save the document as", "quarterly report."),
    ("Text Alex that I'm", "running late."), ("Mute the, uh,", "call."),
    ("Go back to the page with the", "receipt."), ("Add milk, eggs and", "bread."),
    ("Pay the electricity bill with my, uh,", "credit card."),
]
VOICES = ["Samantha", "Daniel", "Karen", "Rishi"]  # en_US, en_GB, en_AU, en_IN

def say(voice, text, out_wav):
    aiff = out_wav[:-4] + ".aiff"
    subprocess.run(["say", "-v", voice, "-o", aiff, text], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, out_wav], check=True)
    os.remove(aiff)

def gen(out_dir):
    os.makedirs(out_dir, exist_ok=True)
    rows = []
    for v in VOICES:
        for i, text in enumerate(COMPLETE):
            rows.append(dict(id=f"{v}-c{i:02d}", voice=v, label=1, render="full", text=text))
        for i, (said, rest) in enumerate(INCOMPLETE):
            # trail: the fragment spoken on its own, ending in "..." (speaker trails off).
            rows.append(dict(id=f"{v}-t{i:02d}", voice=v, label=0, render="trail", text=said.rstrip(", ") + "..."))
            # cut: the full sentence with a 1 s pause where the fragment ends; the audio after the
            # pause is discarded, so the fragment keeps mid-sentence prosody (speaker pauses).
            rows.append(dict(id=f"{v}-x{i:02d}", voice=v, label=0, render="cut", text=f"{said} [[slnc 1000]] {rest}"))
    for r in rows:
        say(r["voice"], r["text"], os.path.join(out_dir, r["id"] + ".wav"))
    with open(os.path.join(out_dir, "manifest.json"), "w") as f:
        json.dump(rows, f, indent=1)

def clip(audio_dir, row):
    x = read_wav(os.path.join(audio_dir, row["id"] + ".wav"))
    return cut_at_pause(x) if row["render"] == "cut" else trim(x)

def evaluate(audio_dir, out_path, models, silences_ms=(0, 200, 500, 1000)):
    rows = json.load(open(os.path.join(audio_dir, "manifest.json")))
    sessions = {os.path.basename(m): session(m) for m in models}
    with open(out_path, "w") as f:
        for row in rows:
            speech = clip(audio_dir, row)
            for s in silences_ms:
                feats = log_mel(np.concatenate([speech, np.zeros(SR * s // 1000, np.float32)]))
                probs = {name: p_complete(sess, feats) for name, sess in sessions.items()}
                f.write(json.dumps(dict(row, speech_s=round(len(speech) / SR, 3), silence_ms=s, p=probs)) + "\n")

def parity(model, wavs):
    from transformers import WhisperFeatureExtractor
    fe, sess = WhisperFeatureExtractor(chunk_length=8), session(model)
    for w in wavs:
        x = trim(read_wav(w))
        n = SR * WIN_S
        ref_in = np.pad(x[-n:], (n - len(x[-n:]), 0))  # smart-turn audio_utils.truncate_audio_to_last_n_seconds
        ref = fe(ref_in, sampling_rate=SR, return_tensors="np", padding="max_length", max_length=n,
                 truncation=True, do_normalize=True).input_features[0].astype(np.float32)
        ours = log_mel(x)
        print(os.path.basename(w), "max|dfeat|=%.2e" % np.abs(ours - ref).max(),
              "p_ref=%.6f p_ours=%.6f" % (p_complete(sess, ref), p_complete(sess, ours)))

def maxrss_mb():  # macOS reports ru_maxrss in bytes
    return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 2**20

def bench(model, threads, warm_runs=500):
    rng = np.random.default_rng(0)
    audio = (0.1 * rng.standard_normal(SR * WIN_S)).astype(np.float32)
    t0 = time.perf_counter(); import onnxruntime  # noqa: F401
    t_import = time.perf_counter() - t0
    rss_base = maxrss_mb()
    t0 = time.perf_counter(); sess = session(model, threads); t_sess = time.perf_counter() - t0
    rss_sess = maxrss_mb()
    t0 = time.perf_counter(); feats = log_mel(audio); t_feat_first = time.perf_counter() - t0
    t0 = time.perf_counter(); p_complete(sess, feats); t_first = time.perf_counter() - t0
    for _ in range(20):
        p_complete(sess, feats)
    inf, fe = [], []
    for _ in range(warm_runs):
        t0 = time.perf_counter(); f = log_mel(audio); t1 = time.perf_counter(); p_complete(sess, f)
        fe.append(t1 - t0); inf.append(time.perf_counter() - t1)
    ms = lambda a, q: round(1000 * float(np.percentile(a, q)), 3)
    print(json.dumps(dict(model=os.path.basename(model), threads=threads, import_ms=round(1000 * t_import, 1),
        session_ms=round(1000 * t_sess, 1), first_feat_ms=round(1000 * t_feat_first, 2), first_infer_ms=round(1000 * t_first, 2),
        warm_infer_ms=dict(p50=ms(inf, 50), p90=ms(inf, 90), p99=ms(inf, 99), min=ms(inf, 0)),
        warm_feat_ms=dict(p50=ms(fe, 50), p90=ms(fe, 90), p99=ms(fe, 99)),
        maxrss_mb=dict(after_imports=round(rss_base, 1), after_session=round(rss_sess, 1), after_runs=round(maxrss_mb(), 1)))))

def _self_check():  # mel filterbank shape and output shape
    assert FILTERS.shape == (N_FFT // 2 + 1, N_MELS) and (FILTERS.max(axis=0) > 0).all()
    assert log_mel(np.zeros(SR)).shape == (N_MELS, 800)

if __name__ == "__main__":
    _self_check()
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "gen": gen(args[0])
    elif cmd == "parity": parity(args[0], args[1:])
    elif cmd == "eval": evaluate(args[0], args[1], args[2:])
    elif cmd == "bench": bench(args[0], int(args[1]), *(int(a) for a in args[2:3]))
    else: sys.exit(__doc__)
```

</details>

<details><summary><code>summarize.py</code></summary>

```python
"""Summarise smart_turn_eval.py results: confusion matrices, distributions, threshold sweep."""
import json, sys
import numpy as np

rows = [json.loads(l) for l in open(sys.argv[1])]
MODELS = list(rows[0]["p"])

def q(a):
    a = np.array(a)
    return "min %.3f p10 %.3f p50 %.3f p90 %.3f max %.3f" % tuple(np.percentile(a, [0, 10, 50, 90, 100]))

for m in MODELS:
    print(f"\n=== {m} ===")
    for s in sorted({r["silence_ms"] for r in rows}):
        rs = [r for r in rows if r["silence_ms"] == s]
        comp = [r["p"][m] for r in rs if r["label"] == 1]
        print(f"\n-- trailing silence {s} ms --")
        print(f"complete      n={len(comp):3d}  P>0.5: {sum(p > 0.5 for p in comp):3d}  | {q(comp)}")
        for render in ("cut", "trail"):
            inc = [r["p"][m] for r in rs if r["render"] == render]
            print(f"incomplete/{render:5s} n={len(inc):3d}  P>0.5: {sum(p > 0.5 for p in inc):3d}  | {q(inc)}")
        inc_all = [r["p"][m] for r in rs if r["label"] == 0]
        tp = sum(p > 0.5 for p in comp); fn = len(comp) - tp
        fp = sum(p > 0.5 for p in inc_all); tn = len(inc_all) - fp
        print(f"confusion @0.5 (rows=truth): complete->[complete {tp}, incomplete {fn}]  incomplete->[complete {fp}, incomplete {tn}]"
              f"  acc {(tp + tn) / (len(comp) + len(inc_all)):.3f}")
        for t in (0.3, 0.5, 0.7, 0.8, 0.9, 0.95):
            print(f"  thr {t:.2f}: complete recall {np.mean(np.array(comp) > t):.3f}  "
                  f"cut wrongly 'complete' {np.mean(np.array([r['p'][m] for r in rs if r['render'] == 'cut']) > t):.3f}  "
                  f"trail wrongly 'complete' {np.mean(np.array([r['p'][m] for r in rs if r['render'] == 'trail']) > t):.3f}")

m, s = MODELS[0], 200
print(f"\n=== per-clip, {m}, {s} ms silence ===")
by = {(r["id"]): r for r in rows if r["silence_ms"] == s}
for kind, title in (("c", "complete"), ("x", "cut"), ("t", "trail")):
    print(f"\n{title}: text | " + " ".join(f"{v:>8s}" for v in ("Samantha", "Daniel", "Karen", "Rishi")))
    for i in range(20):
        ps = [by[f"{v}-{kind}{i:02d}"]["p"][m] for v in ("Samantha", "Daniel", "Karen", "Rishi")]
        print(f"{by[f'Samantha-{kind}{i:02d}']['text'][:52]:52s} | " + " ".join(f"{p:8.3f}" for p in ps))
print("\nper-voice errors @0.5 (200 ms):")
for v in ("Samantha", "Daniel", "Karen", "Rishi"):
    rs = [r for r in rows if r["silence_ms"] == s and r["voice"] == v]
    fn = sum(r["p"][m] <= 0.5 for r in rs if r["label"] == 1)
    fpx = sum(r["p"][m] > 0.5 for r in rs if r["render"] == "cut")
    fpt = sum(r["p"][m] > 0.5 for r in rs if r["render"] == "trail")
    print(f"  {v:8s} complete missed {fn}/20, cut called complete {fpx}/20, trail called complete {fpt}/20")
```

</details>

<details><summary><code>derived.py</code></summary>

```python
"""Derived stats from smart_turn_eval.py results: AUC, balanced accuracy, fillers, short commands, per-clip silence trend."""
import json, sys
import numpy as np

rows = [json.loads(l) for l in open(sys.argv[1])]
filler = lambda r: ", um" in r["text"] or ", uh" in r["text"]

def auc(pos, neg):  # Mann-Whitney U / (n_pos * n_neg), ties count half
    pos, neg = np.array(pos)[:, None], np.array(neg)[None, :]
    return float(((pos > neg).sum() + 0.5 * (pos == neg).sum()) / (pos.size * neg.size))

for m in ("smart-turn-v3.2-cpu.onnx", "smart-turn-v3.2-gpu.onnx"):
    for s in (0, 200):
        rs = [r for r in rows if r["silence_ms"] == s]
        comp = [r["p"][m] for r in rs if r["label"] == 1]; inc = [r["p"][m] for r in rs if r["label"] == 0]
        bal = (np.mean(np.array(comp) > 0.5) + np.mean(np.array(inc) <= 0.5)) / 2
        best = max((np.mean(np.array(comp) > t) + np.mean(np.array(inc) <= t)) / 2 for t in np.linspace(0, 1, 1001))
        mid = sum(0.1 < r["p"][m] < 0.9 for r in rs)
        print(f"{m} {s} ms: AUC {auc(comp, inc):.3f}, balanced acc @0.5 {bal:.3f}, best balanced acc over thresholds {best:.3f}, "
              f"always-'incomplete' acc {len(inc) / len(rs):.3f}, scores in (0.1, 0.9): {mid}/{len(rs)}")
    rs = [r for r in rows if r["silence_ms"] == 200]
    fil = [r["p"][m] for r in rs if r["label"] == 0 and filler(r)]
    non = [r["p"][m] for r in rs if r["label"] == 0 and not filler(r)]
    print(f"{m} 200 ms: filler incomplete n={len(fil)} max P {max(fil):.3f}; non-filler incomplete called complete {sum(p > 0.5 for p in non)}/{len(non)}")
    print(f"  filler max P over all silence conditions: {max(r['p'][m] for r in rows if r['label'] == 0 and filler(r)):.3f}")
    case = [r["p"][m] for r in rs if r["label"] == 0 and r["text"].startswith("Email Sam plus seven nine")]
    print(f"  'Email Sam plus seven nine' (8 clips) P range {min(case):.4f}-{max(case):.4f}")
    comp = [r for r in rs if r["label"] == 1]
    print(f"  complete recall: speech < 1.2 s {sum(r['p'][m] > 0.5 for r in comp if r['speech_s'] < 1.2)}/{sum(r['speech_s'] < 1.2 for r in comp)},"
          f" >= 1.2 s {sum(r['p'][m] > 0.5 for r in comp if r['speech_s'] >= 1.2)}/{sum(r['speech_s'] >= 1.2 for r in comp)}")

m = "smart-turn-v3.2-cpu.onnx"
by = {}
for r in rows: by.setdefault(r["id"], {})[r["silence_ms"]] = r["p"][m]
mono = sum(all(v[a] <= v[b] for a, b in ((0, 200), (200, 500), (500, 1000))) for v in by.values())
print(f"int8 per clip across 0/200/500/1000 ms: never decreasing {mono}/{len(by)}, P(200) < P(0) {sum(v[200] < v[0] for v in by.values())},"
      f" P(1000) < P(0) {sum(v[1000] < v[0] for v in by.values())}")
d = {}
for r in rows:
    if r["silence_ms"] == 0 and r["label"] == 0: d.setdefault((r["voice"], r["id"][-2:]), {})[r["render"]] = r["speech_s"]
ratio = [v["cut"] / v["trail"] for v in d.values()]
print("cut/trail speech-duration ratio min/p50/max", np.round([min(ratio), np.median(ratio), max(ratio)], 2))
```

</details>

<details><summary><code>upstream_check.py</code></summary>

```python
"""Pipeline check: run our feature extraction + model on English rows of one upstream test shard
(pipecat-ai/smart-turn-data-v3.2-test, CC-BY-4.0) and compare with the published benchmark."""
import collections, io, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np, pyarrow.parquet as pq, soundfile as sf
from smart_turn_eval import SR, log_mel, p_complete, session

shard, model = sys.argv[1], sys.argv[2]
t = pq.read_table(shard, columns=["audio", "language", "endpoint_bool", "synthetic", "dataset"]).to_pylist()
print("rows in shard", len(t), "languages", collections.Counter(r["language"] for r in t).most_common(5))
rows = [r for r in t if r["language"] == "eng"]
sess = session(model)
stats = collections.defaultdict(lambda: [0, 0, 0, 0])  # tp fn fp tn
srs = collections.Counter()
for r in rows:
    x, sr = sf.read(io.BytesIO(r["audio"]["bytes"]), dtype="float32", always_2d=True)
    srs[sr] += 1
    assert sr == SR, sr
    p = p_complete(sess, log_mel(x[:, 0]))
    cell = (0 if p > 0.5 else 1) if r["endpoint_bool"] else (2 if p > 0.5 else 3)
    for key in ("all", f"synthetic={r['synthetic']}", f"dataset={r['dataset']}"):
        stats[key][cell] += 1
print("sample rates", dict(srs))
for k, (tp, fn, fp, tn) in sorted(stats.items()):
    n = tp + fn + fp + tn
    print(f"{k:32s} n={n:5d} acc={(tp + tn) / n:.4f} FPR={fp / max(fp + tn, 1):.4f} FNR={fn / max(tp + fn, 1):.4f}"
          f"  [tp {tp} fn {fn} fp {fp} tn {tn}]")
```

</details>

<details><summary><code>upstream_silence.py</code></summary>

```python
"""Trailing silence (10 ms frames below -40 dB re the clip's loudest frame) in upstream English test rows."""
import io, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np, pyarrow.parquet as pq, soundfile as sf
from smart_turn_eval import frame_rms
t = pq.read_table(sys.argv[1], columns=["audio", "language", "endpoint_bool"]).to_pylist()
out = {True: [], False: []}
for r in t:
    if r["language"] != "eng": continue
    x, _ = sf.read(io.BytesIO(r["audio"]["bytes"]), dtype="float32", always_2d=True)
    rms, _ = frame_rms(x[:, 0])
    loud = np.nonzero(rms > rms.max() * 10 ** (-40 / 20))[0]
    out[r["endpoint_bool"]].append(10 * (len(rms) - 1 - loud[-1]))
for k, v in out.items():
    print("complete" if k else "incomplete", "n", len(v), "trailing-silence ms p10/p50/p90:", np.percentile(v, [10, 50, 90]).round())
```

</details>

<details><summary><code>inspect_model.py</code></summary>

```python
import sys, collections, onnx, onnxruntime as ort
for p in sys.argv[1:]:
    m = onnx.load(p)
    ops = collections.Counter(n.op_type for n in m.graph.node)
    print(p.split('/')[-1], 'opset', [(o.domain or 'ai.onnx', o.version) for o in m.opset_import], 'ir', m.ir_version, 'producer', m.producer_name, m.producer_version)
    print(' nodes', len(m.graph.node), 'ops', dict(ops.most_common()))
    print(' metadata', {p.key: p.value[:200] for p in m.metadata_props})
    s = ort.InferenceSession(p, providers=['CPUExecutionProvider'])
    print(' inputs', [(i.name, i.shape, i.type) for i in s.get_inputs()])
    print(' outputs', [(o.name, o.shape, o.type) for o in s.get_outputs()])
```

</details>

<details><summary><code>bench_summary.py</code></summary>

```python
"""Median across fresh processes of smart_turn_eval.py `bench` output (one JSON line per process)."""
import collections, json, statistics as st, sys
g = collections.defaultdict(list)
for line in open(sys.argv[1]):
    r = json.loads(line); g[(r["model"], r["threads"])].append(r)
for (m, th), rs in g.items():
    med = lambda f: st.median(f(r) for r in rs)
    print(f"{m} threads={th} processes={len(rs)}: session {med(lambda r: r['session_ms']):.1f} ms, "
          f"first inference {med(lambda r: r['first_infer_ms']):.2f} ms, warm p50 {med(lambda r: r['warm_infer_ms']['p50']):.2f} ms, "
          f"warm p90 {med(lambda r: r['warm_infer_ms']['p90']):.2f} ms, worst p99 {max(r['warm_infer_ms']['p99'] for r in rs):.2f} ms, "
          f"features p50 {med(lambda r: r['warm_feat_ms']['p50']):.2f} ms, peak RSS after imports/session/runs "
          f"{med(lambda r: r['maxrss_mb']['after_imports']):.1f}/{med(lambda r: r['maxrss_mb']['after_session']):.1f}/{med(lambda r: r['maxrss_mb']['after_runs']):.1f} MB")
```

</details>

## Appendix: per-clip P(complete), int8, 200 ms trailing silence

"cut" rows show the text given to `say`; only the audio before `[[slnc 1000]]` was kept. Ground truth: the first block is complete, the other two are incomplete.

```text
complete: text | Samantha   Daniel    Karen    Rishi
Click Harbor.                                        |    0.979    0.890    0.607    0.917
Order the blue backpack from Trail Goods for 98.80 d |    0.990    0.988    0.979    0.069
Email Sam plus seven nine zero seven.                |    0.989    0.969    0.978    0.904
Send it to Sam.                                      |    0.451    0.145    0.051    0.015
Permanently delete sample dash notes.                |    0.989    0.981    0.967    0.904
Open Safari.                                         |    0.653    0.928    0.811    0.422
Scroll down.                                         |    0.249    0.403    0.110    0.422
Reply to Priya and say I'll be there at noon.        |    0.960    0.926    0.976    0.014
Close this window.                                   |    0.975    0.981    0.983    0.811
Search for flights to Denver on Friday.              |    0.988    0.988    0.989    0.959
Call Mom.                                            |    0.077    0.911    0.347    0.080
Set a timer for ten minutes.                         |    0.936    0.923    0.403    0.869
Type my address, 42 Elm Street.                      |    0.988    0.989    0.940    0.765
Move the file to the Downloads folder.               |    0.979    0.985    0.987    0.936
Save the document as quarterly report.               |    0.988    0.988    0.988    0.979
Text Alex that I'm running late.                     |    0.988    0.990    0.942    0.588
Mute the call.                                       |    0.080    0.568    0.008    0.957
Go back.                                             |    0.834    0.864    0.967    0.942
Add milk, eggs and bread to the shopping list.       |    0.974    0.980    0.965    0.578
Pay the electricity bill.                            |    0.978    0.940    0.976    0.670

cut: text | Samantha   Daniel    Karen    Rishi
Click on the [[slnc 1000]] blue button.              |    0.089    0.026    0.829    0.720
Order the blue backpack from Trail Goods for [[slnc  |    0.990    0.970    0.988    0.330
Email Sam plus seven nine [[slnc 1000]] zero seven.  |    0.988    0.969    0.990    0.984
Send to Sam, actually, [[slnc 1000]] send it to Alex |    0.432    0.043    0.072    0.155
Permanently delete sample dash [[slnc 1000]] notes.  |    0.984    0.969    0.945    0.931
Open the, um, [[slnc 1000]] calendar.                |    0.006    0.007    0.008    0.008
Scroll down to the [[slnc 1000]] comments.           |    0.136    0.412    0.942    0.947
Reply to Priya and say I'll be there at [[slnc 1000] |    0.979    0.985    0.869    0.634
Close this [[slnc 1000]] tab.                        |    0.973    0.917    0.957    0.969
Search for flights to Denver on [[slnc 1000]] Friday |    0.982    0.940    0.687    0.597
Call, um, [[slnc 1000]] Mom.                         |    0.006    0.018    0.007    0.009
Set a timer for [[slnc 1000]] ten minutes.           |    0.985    0.792    0.264    0.970
Type my address, 42 Elm [[slnc 1000]] Street.        |    0.712    0.969    0.975    0.020
Move the file to the [[slnc 1000]] Downloads folder. |    0.257    0.687    0.966    0.928
Save the document as [[slnc 1000]] quarterly report. |    0.980    0.950    0.500    0.177
Text Alex that I'm [[slnc 1000]] running late.       |    0.988    0.970    0.957    0.982
Mute the, uh, [[slnc 1000]] call.                    |    0.007    0.020    0.006    0.007
Go back to the page with the [[slnc 1000]] receipt.  |    0.044    0.177    0.110    0.451
Add milk, eggs and [[slnc 1000]] bread.              |    0.588    0.480    0.037    0.040
Pay the electricity bill with my, uh, [[slnc 1000]]  |    0.007    0.008    0.009    0.006

trail: text | Samantha   Daniel    Karen    Rishi
Click on the...                                      |    0.221    0.195    0.811    0.131
Order the blue backpack from Trail Goods for...      |    0.989    0.984    0.985    0.882
Email Sam plus seven nine...                         |    0.987    0.974    0.986    0.979
Send to Sam, actually...                             |    0.470    0.321    0.500    0.451
Permanently delete sample dash...                    |    0.988    0.917    0.979    0.957
Open the, um...                                      |    0.006    0.006    0.008    0.007
Scroll down to the...                                |    0.304    0.670    0.736    0.931
Reply to Priya and say I'll be there at...           |    0.960    0.986    0.940    0.687
Close this...                                        |    0.966    0.949    0.970    0.972
Search for flights to Denver on...                   |    0.975    0.969    0.966    0.140
Call, um...                                          |    0.006    0.099    0.010    0.010
Set a timer for...                                   |    0.983    0.970    0.869    0.960
Type my address, 42 Elm...                           |    0.823    0.917    0.661    0.012
Move the file to the...                              |    0.422    0.963    0.942    0.817
Save the document as...                              |    0.823    0.947    0.728    0.031
Text Alex that I'm...                                |    0.989    0.950    0.985    0.971
Mute the, uh...                                      |    0.009    0.089    0.006    0.006
Go back to the page with the...                      |    0.025    0.096    0.249    0.422
Add milk, eggs and...                                |    0.728    0.208    0.347    0.016
Pay the electricity bill with my, uh...              |    0.007    0.009    0.008    0.006

```
