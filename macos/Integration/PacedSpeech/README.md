# Paced local speech experiment (CHA-20)

The opt-in probe streams already synthesized mono samples to on-device dictation.
A word match can activate only a detached test button in this process. The fixture
never requests microphone access, synthesizes desktop input or sends a message.
Keep it out of live dispatch. Even an exact label can be a transcription error.

## Run

From this directory, with Swift 6.2 or later on macOS 26 and the en-US dictation
model, Samantha and Eddy voices already installed locally:

```sh
bash build.sh check
python3 -B test_evaluate.py
python3 evaluate.py --output /tmp/paced.tsv
python3 evaluate.py --replay /tmp/paced.tsv
```

Use a new output path. The first two commands use no speech assets. The full
run takes several minutes. A missing command, a wrong click or any negative
activation returns nonzero after printing the report. Invalid traces fail
before scoring. A nonzero score is expected on the machine measured below.
An unavailable recognizer or a failed trial interrupts the run.

## Timing and scope

Each pair uses identical synthetic speech. Both arms stream samples every
20 ms, starting with 200 ms of silence. The runner supplies all 18 control
names as hints. The answer key lives in the separate Python scorer. Alternating
order helps spread warm-up effects across arms. The first case in each arm
uses the same process. This is a single action per independent utterance.

Time starts at the scheduled end of the last sample over magnitude 330,
includes padding to the next packet, and ends after the button callback or
abstention. The silence arm adds 1 s of quiet. The release arm simulates
push-to-talk release by adding 140 ms of quiet. These are known fixture
boundaries, **not** an automatic end-of-speech detector. The trial excludes
synthesis, file preparation, human release time and cross-process dispatch.
The callback records the actual button title. Raw columns are case, mode,
wait through release (ms), finalization (ms), total (ms) and hit or dash.

On arm64 macOS 26.4.1, one development run with 36 positives and 40 negatives
per arm gave:

| Mode | Correct | False activations | First hit | Later hit median | Hit p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Silence | 32/36 | 3/40 | 1031 ms | 1027 ms | 1048 ms |
| Release | 33/36 | 3/40 | 181 ms | 179 ms | 235 ms |

Paired median saving was 847 ms over 32 common successes. Both modes confused
“aisle” with “Isle” twice and “cloudless” with “Cloud” once. For this reason,
the benchmark reports failures independently of timing and never promotes
a configuration. Results vary with speech assets and system load.

## Host boundary

SpeechPackets is a single-use consumer of complete 320-sample Int16 packets
in listening-worker order. It rejects discontinuities and limits queued audio
to 640 ms and total audio to 20 s. The producer must drain the final partial
packet with padding before explicit release. Missing *trailing* audio cannot
be detected from packet timestamps alone. Cancel on an uncertain boundary,
capture failure, privacy change, takeover or session end. The host must keep
its own turn token and revalidate it before using any returned text. This
experiment has no authority to approve an action or select a live target.

The release count comes from the source buffer including padding, independently
of the delivery loop. The trial drops the second half of a correction and
requires rejection before scoring. A producer that ends capture too early and
supplies the smaller count can still lose a correction. ListeningDelivery has
no partial-packet flush yet, so its output alone cannot certify a release.
The timestamp guard allows the accumulated slew at a 4096-sample callback
boundary. It cannot establish that a speaker has finished.

Start recognition before feeding audio. If startup or a slow consumer fills
the queue, discard the turn and retry. The released flag is transient during
finalization and clears when the consumer cleans up. An interrupted run with
--output leaves partial evidence, which the scorer refuses as incomplete.

## Immediate padding after explicit release

Use `python3 evaluate.py --flush --output /tmp/flush.tsv` and replay with
`python3 evaluate.py --flush --replay /tmp/flush.tsv`. Both arms pace the
same speech to the end of its last 20 ms packet. Both supply seven additional
zero packets with the same sample timestamps. Only the flush arm delivers
those zeros immediately. This requires an external end signal and a drained
source. Never accelerate recorded speech or infer a release from a pause.

In one alternating run with two synthetic voices, first hit latency fell
from 186 to 70 ms and later correct-hit median from 174 to 38 ms. The paired
median saving was 134 ms on 32 common successes. Correct hits were 32/36
and 33/36 respectively. Both arms activated on 3/40 negative commands
(aisle twice and cloudless once), so both still fail the acceptance check.
Removing the padding entirely in a separate experiment dropped coverage
to 25/36. The result measures local dispatch in a fixture only.
