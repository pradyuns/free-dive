//! Direct mic input to realtime models through OpenRouter's alpha realtime WebSocket, which
//! speaks OpenAI Realtime events for every model. Live runs only via `fd-daemon realtime`.
//! Results and settings: `docs/m0/CHA-6-results.md`.

use crate::bench::{self, BenchEvent, EventKind, FailureCode, action_kind};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use fd_driver_mock::MockOsDriver;
use fd_executor::BurstExecutor;
use fd_models::{decode_ink_tool_call, desktop_tool_declarations};
use fd_protocol::actions::{ActionStep, SpeculativeActionBurst};
use fd_protocol::driver::OsDriver;
use fd_protocol::geometry::{LogicalPoint, LogicalRect};
use fd_protocol::safety::ActionEffect;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::error::Error;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

pub const ENDPOINT: &str = "wss://openrouter.ai/api/alpha/realtime";
const AUTH_SCHEME: &str = "Bearer";
const SAMPLE_RATE: usize = 24_000;
const CHUNK: usize = SAMPLE_RATE / 50; // 20 ms, like a mic callback
const SILENCE_DURATION_MS: u64 = 500;
/// Give up on a trial this long after the final command's speech ends.
const TRIAL_TIMEOUT: Duration = Duration::from_secs(10);

/// Micro-USD per million tokens. `text_cached` etc. apply to the cached share of each input.
#[derive(Debug, Clone, Copy)]
pub struct Price {
    pub text_in: u64,
    pub text_cached: u64,
    pub audio_in: u64,
    pub audio_cached: u64,
    pub image_in: u64,
    pub image_cached: u64,
    pub text_out: u64,
    pub audio_out: u64,
}

#[derive(Debug, Clone, Copy)]
pub struct Model {
    pub slug: &'static str,
    /// Gemini Live via OpenRouter closes the session (1007) when asked for text-only output.
    pub text_output: bool,
    pub price: Price,
}

/// Prices from the OpenRouter model pages on 2026-12-14. Gemini lists no cache rate, so cached
/// tokens are charged at the full input rate.
pub const MODELS: [Model; 2] = [
    Model {
        slug: "openai/gpt-realtime-2.1",
        text_output: true,
        price: Price {
            text_in: 4_000_000,
            text_cached: 400_000,
            audio_in: 32_000_000,
            audio_cached: 400_000,
            image_in: 5_000_000,
            image_cached: 500_000,
            text_out: 24_000_000,
            audio_out: 64_000_000,
        },
    },
    Model {
        slug: "google/gemini-3.8-live",
        text_output: false,
        price: Price {
            text_in: 750_000,
            text_cached: 750_000,
            audio_in: 3_000_000,
            audio_cached: 3_000_000,
            image_in: 1_000_000,
            image_cached: 1_000_000,
            text_out: 4_500_000,
            audio_out: 12_000_000,
        },
    },
];

/// Synthetic 960x540 screen at 1x; rendered by `fixtures/realtime/screen.swift`.
const SCREEN_PNG: &[u8] = include_bytes!("../fixtures/realtime/screen.png");
const SCREEN: LogicalRect = LogicalRect {
    x: 0.,
    y: 0.,
    width: 960.,
    height: 540.,
};
const TARGETS: [(&str, [f64; 4]); 8] = [
    ("Save", [60., 80., 140., 56.]),
    ("Cancel", [240., 80., 140., 56.]),
    ("Delete", [420., 80., 140., 56.]),
    ("Export", [600., 80., 140., 56.]),
    ("Settings", [780., 80., 140., 56.]),
    ("Search", [60., 200., 480., 56.]),
    ("Archive", [60., 420., 140., 56.]),
    ("Share", [780., 420., 140., 56.]),
];

const INSTRUCTIONS: &str = "You operate a desktop through tools. Each attached image is the current \
screen, 960 by 540 logical points, origin at the top left. Click coordinates are logical points: \
x from 0 to 960 and y from 0 to 540, not normalized. When the user asks to click or open \
something, call execute_action_burst with a single click step at the center of that control. \
If the user corrects or cancels a request, follow only the latest one. Do not answer in prose \
when a tool fits.";

/// A spoken benchmark case. `speech` holds one command, or a command and its correction.
#[derive(Debug, Clone, Copy)]
pub struct Case {
    pub task: &'static str,
    pub speech: &'static [&'static str],
    pub target: &'static str,
}

pub const CASES: [Case; 10] = [
    Case {
        task: "click",
        speech: &["Click the Save button."],
        target: "Save",
    },
    Case {
        task: "click",
        speech: &["Click Export."],
        target: "Export",
    },
    Case {
        task: "click",
        speech: &["Open the settings."],
        target: "Settings",
    },
    Case {
        task: "click",
        speech: &["Click in the search field."],
        target: "Search",
    },
    Case {
        task: "click",
        speech: &["Click the Share button."],
        target: "Share",
    },
    // The correction starts streaming as soon as the first response is created.
    Case {
        task: "interrupt",
        speech: &["Click the Save button.", "No, click Cancel instead."],
        target: "Cancel",
    },
    Case {
        task: "interrupt",
        speech: &["Click Export.", "Wait, click Archive instead."],
        target: "Archive",
    },
    Case {
        task: "interrupt",
        speech: &["Open the settings.", "No, click the Share button."],
        target: "Share",
    },
    Case {
        task: "interrupt",
        speech: &["Click the Share button.", "Actually, click Save."],
        target: "Save",
    },
    Case {
        task: "interrupt",
        speech: &["Click Archive.", "No, click in the search field."],
        target: "Search",
    },
];

fn target_rect(label: &str) -> LogicalRect {
    let [x, y, w, h] = TARGETS
        .iter()
        .find(|t| t.0 == label)
        .expect("known target")
        .1;
    LogicalRect::new(x, y, w, h)
}

/// Function tools in the Realtime session shape, from the shared declarations.
pub fn realtime_tools() -> Vec<Value> {
    desktop_tool_declarations()
        .as_array()
        .expect("tool list")
        .iter()
        .map(|t| {
            json!({
                "type": "function",
                "name": t["name"],
                "description": t["description"],
                "parameters": t["parameters"],
            })
        })
        .collect()
}

/// Tools and text out where the model allows it, 24 kHz PCM16 in, server VAD that may interrupt
/// a reply. Response audio, if any, is discarded unplayed.
pub fn session_update(model: &Model) -> Value {
    json!({
        "type": "session.update",
        "session": {
            "type": "realtime",
            "output_modalities": [if model.text_output { "text" } else { "audio" }],
            "instructions": INSTRUCTIONS,
            "audio": {"input": {
                "format": {"type": "audio/pcm", "rate": SAMPLE_RATE},
                "turn_detection": {
                    "type": "server_vad",
                    "silence_duration_ms": SILENCE_DURATION_MS,
                    "create_response": true,
                    "interrupt_response": true,
                },
            }},
            "tools": realtime_tools(),
            "tool_choice": "auto",
        }
    })
}

fn image_item(data_url: &str) -> Value {
    json!({
        "type": "conversation.item.create",
        "item": {"type": "message", "role": "user",
                 "content": [{"type": "input_image", "image_url": data_url}]}
    })
}

fn audio_append(samples: &[i16]) -> Value {
    let bytes: Vec<u8> = samples.iter().flat_map(|s| s.to_le_bytes()).collect();
    json!({"type": "input_audio_buffer.append", "audio": B64.encode(bytes)})
}

/// PCM16 samples from a WAV file's `data` chunk.
pub fn wav_pcm16(wav: &[u8]) -> Option<Vec<i16>> {
    if wav.get(0..4)? != b"RIFF" || wav.get(8..12)? != b"WAVE" {
        return None;
    }
    let mut at = 12;
    while at + 8 <= wav.len() {
        let id = &wav[at..at + 4];
        let len = u32::from_le_bytes(wav[at + 4..at + 8].try_into().ok()?) as usize;
        let body = wav.get(at + 8..at + 8 + len)?;
        if id == b"data" {
            return Some(
                body.as_chunks::<2>()
                    .0
                    .iter()
                    .map(|b| i16::from_le_bytes(*b))
                    .collect(),
            );
        }
        at += 8 + len + len % 2;
    }
    None
}

/// Samples up to and including the last one above the noise floor. That is where speech ends.
pub fn trim_trailing_silence(samples: &[i16]) -> &[i16] {
    let end = samples
        .iter()
        .rposition(|s| s.unsigned_abs() > 300)
        .map_or(0, |i| i + 1);
    &samples[..end]
}

/// Synthesizes the command with `say`, converted to 24 kHz mono PCM16, cached under `dir`.
fn command_audio(dir: &Path, text: &str) -> Result<Vec<i16>, Box<dyn Error>> {
    let stem: String = text
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
        .collect();
    let (aiff, wav) = (
        dir.join(format!("{stem}.aiff")),
        dir.join(format!("{stem}.wav")),
    );
    if !wav.exists() {
        std::fs::create_dir_all(dir)?;
        let ok = std::process::Command::new("say")
            .arg("-o")
            .arg(&aiff)
            .arg(text)
            .status()?
            .success()
            && std::process::Command::new("afconvert")
                .args(["-f", "WAVE", "-d", "LEI16@24000", "-c", "1"])
                .arg(&aiff)
                .arg(&wav)
                .status()?
                .success();
        if !ok {
            return Err("say or afconvert failed".into());
        }
    }
    let samples = wav_pcm16(&std::fs::read(&wav)?).ok_or("unreadable WAV")?;
    Ok(trim_trailing_silence(&samples).to_vec())
}

/// Why a complete tool call was not dispatched.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RejectReason {
    /// Arguments did not decode or validate.
    Invalid,
    /// Valid call that misses the requested control, or the wrong tool.
    WrongTarget,
    /// Misses in logical points but hits when read as thousandths of the screen.
    MilleHit,
    /// Newer speech started while the response was open (client barge-in).
    Superseded,
    /// Call for the first command that completed before the correction began.
    BeforeCorrection,
}

#[derive(Debug, Default)]
struct Response {
    /// Created after the final command began streaming.
    is_final: bool,
    /// A newer speech start arrived while it was open, so its output is not acted on.
    superseded: bool,
    first_token: bool,
    frame_id: Option<u64>,
    audio_bytes: usize,
}

/// Turns server events into benchmark events for one session. Holds no audio, text or pixels.
pub struct Trial {
    run_id: String,
    seed: u64,
    task: String,
    target: &'static str,
    price: Price,
    pub events: Vec<BenchEvent>,
    pub errors: Vec<String>,
    pub ready: bool,
    final_started: bool,
    /// Set when a non-final response is created, which starts the correction.
    pub correction_due: bool,
    last_frame: Option<u64>,
    responses: HashMap<String, Response>,
    decided: bool,
    pub done: bool,
    token_micro_usd: u64,
    reported_micro_usd: Option<u64>,
}

impl Trial {
    pub fn new(run_id: String, seed: u64, case: &Case, model: &Model) -> Self {
        Self {
            run_id,
            seed,
            task: case.task.into(),
            target: case.target,
            price: model.price,
            events: Vec::new(),
            errors: Vec::new(),
            ready: false,
            final_started: false,
            correction_due: false,
            last_frame: None,
            responses: HashMap::new(),
            decided: false,
            done: false,
            token_micro_usd: 0,
            reported_micro_usd: None,
        }
    }

    /// OpenRouter's session cost when it arrived, else the priced token usage.
    pub fn micro_usd(&self) -> u64 {
        self.reported_micro_usd.unwrap_or(self.token_micro_usd)
    }

    fn emit(&mut self, t_ns: u64, frame_id: Option<u64>, event: EventKind) {
        self.events.push(BenchEvent {
            run_id: self.run_id.clone(),
            seed: self.seed,
            task: self.task.clone(),
            step: 0,
            attempt: 0,
            frame_id,
            t_ns,
            event,
        });
    }

    pub fn frame_sent(&mut self, t_ns: u64, frame_id: u64) {
        self.last_frame = Some(frame_id);
        self.emit(t_ns, Some(frame_id), EventKind::Observed {});
    }

    pub fn final_command_started(&mut self) {
        self.final_started = true;
    }

    pub fn speech_ended(&mut self, t_ns: u64) {
        self.emit(t_ns, self.last_frame, EventKind::SpeechEnd {});
    }

    pub fn on_server_event(&mut self, v: &Value, t_ns: u64) {
        let kind = v["type"].as_str().unwrap_or_default();
        let response_id = v["response_id"]
            .as_str()
            .or(v["response"]["id"].as_str())
            .unwrap_or_default()
            .to_owned();
        match kind {
            "session.updated" if !self.ready => {
                self.ready = true;
                self.emit(t_ns, None, EventKind::SessionReady {});
            }
            "error" => self
                .errors
                .push(v["error"]["message"].as_str().unwrap_or(kind).into()),
            "input_audio_buffer.speech_started" => {
                for r in self.responses.values_mut() {
                    r.superseded = true;
                }
            }
            "input_audio_buffer.speech_stopped" if self.final_started => {
                self.emit(t_ns, self.last_frame, EventKind::Recognized {});
            }
            "response.created" => {
                self.correction_due |= !self.final_started;
                let r = Response {
                    is_final: self.final_started,
                    frame_id: self.last_frame,
                    ..Default::default()
                };
                self.responses.insert(response_id, r);
            }
            // Gemini via OpenRouter sends no deltas, so the first output item counts too.
            "response.output_item.added"
            | "response.output_text.delta"
            | "response.output_audio.delta"
            | "response.output_audio_transcript.delta"
            | "response.function_call_arguments.delta" => {
                let Some(r) = self.responses.get_mut(&response_id) else {
                    return;
                };
                if kind == "response.output_audio.delta" {
                    // Discarded unplayed; only its length is kept.
                    r.audio_bytes += v["delta"].as_str().map_or(0, |d| d.len() * 3 / 4);
                }
                if r.is_final && !r.superseded && !r.first_token {
                    r.first_token = true;
                    let frame = r.frame_id;
                    self.emit(t_ns, frame, EventKind::FirstToken {});
                }
            }
            "response.function_call_arguments.done" => {
                let name = v["name"].as_str().unwrap_or_default();
                let args = v["arguments"].as_str().unwrap_or_default();
                self.on_tool_call(&response_id, name, args, t_ns);
            }
            "response.done" => self.on_response_done(&v["response"], &response_id, t_ns),
            "openrouter.session.cost" => {
                // A missing cost leaves the token-priced fallback in place instead of recording $0.
                let Some(micro_usd) = v["cost_dollars"]
                    .as_number()
                    .and_then(|n| usd_to_micros(&n.to_string()))
                else {
                    return;
                };
                let duration_ms = v["duration_ms"].as_u64().unwrap_or(0);
                self.reported_micro_usd = Some(micro_usd);
                self.emit(
                    t_ns,
                    None,
                    EventKind::SessionCost {
                        micro_usd,
                        duration_ms,
                    },
                );
            }
            _ => {}
        }
    }

    fn on_tool_call(&mut self, response_id: &str, name: &str, args: &str, t_ns: u64) {
        let Some(r) = self.responses.get(response_id) else {
            return;
        };
        let frame = r.frame_id;
        let reject = |reason| EventKind::ToolRejected { reason };
        if !r.is_final || r.superseded {
            let reason = if r.superseded {
                RejectReason::Superseded
            } else {
                RejectReason::BeforeCorrection
            };
            return self.emit(t_ns, frame, reject(reason));
        }
        if self.decided {
            return;
        }
        self.decided = true;
        let args: Value = serde_json::from_str(args).unwrap_or(Value::Null);
        if name != "execute_action_burst" {
            let valid = decode_ink_tool_call(name, args, target_rect("Search")).is_ok();
            let reason = if valid {
                RejectReason::WrongTarget
            } else {
                RejectReason::Invalid
            };
            return self.emit(t_ns, frame, reject(reason));
        }
        let burst = match serde_json::from_value::<SpeculativeActionBurst>(args) {
            Ok(b) if (1..=8).contains(&b.steps.len()) => b,
            _ => return self.emit(t_ns, frame, reject(RejectReason::Invalid)),
        };
        let action = action_kind(&burst.steps[0]);
        self.emit(t_ns, frame, EventKind::ToolValidated { action });
        let rect = target_rect(self.target);
        let Some(at) = burst.steps.iter().find_map(|s| match s {
            ActionStep::Click { at, .. } => Some(*at),
            _ => None,
        }) else {
            return self.emit(t_ns, frame, reject(RejectReason::WrongTarget));
        };
        if !rect.contains_half_open(at) {
            let [w, h] = [SCREEN.width, SCREEN.height].map(|d| d / 1000.);
            let mille = LogicalPoint::new(at.x * w, at.y * h);
            let reason = if rect.contains_half_open(mille) {
                RejectReason::MilleHit
            } else {
                RejectReason::WrongTarget
            };
            return self.emit(t_ns, frame, reject(reason));
        }
        // No real desktop here: authorize and dispatch through the executor and mock driver.
        let driver = MockOsDriver::default();
        *driver.next_hit_label.lock().unwrap() = Some(self.target.into());
        // The synthetic controls have no real effect to classify; the hit test above scored them.
        *driver.effect_override.lock().unwrap() = Some(ActionEffect::Reversible);
        let barge_in = AtomicBool::new(false);
        let report = BurstExecutor::new(&driver, &barge_in).execute_burst(&burst, &self.task);
        let now = t_ns + 1; // mock dispatch is synchronous; keep events ordered
        match report.aborted {
            Some(reason) => {
                let reason = FailureCode::from(&reason);
                self.emit(now, frame, EventKind::StepFailed { reason })
            }
            None => {
                self.emit(now, frame, EventKind::Dispatched {});
                let effect = driver.capture_frame(None, &[]).ok().map(|f| f.frame_id);
                self.emit(now + 1, effect, EventKind::EffectObserved {});
            }
        }
    }

    fn on_response_done(&mut self, response: &Value, response_id: &str, t_ns: u64) {
        if response["status"] == "cancelled" {
            self.emit(t_ns, None, EventKind::ResponseCancelled {});
        }
        if response["usage"].is_object() {
            let usage = usage_event(&response["usage"], &self.price);
            if let EventKind::RealtimeUsage { micro_usd, .. } = usage {
                self.token_micro_usd += micro_usd;
            }
            self.emit(t_ns, None, usage);
        }
        let bytes = self.responses.get(response_id).map_or(0, |r| r.audio_bytes);
        if bytes > 0 {
            let ms = (bytes / (SAMPLE_RATE * 2 / 1000)) as u64;
            self.emit(t_ns, None, EventKind::AudioDiscarded { ms });
        }
        let r = self.responses.get(response_id);
        self.done |= self.decided || r.is_some_and(|r| r.is_final && !r.superseded);
    }
}

/// Converts a decimal USD amount, as JSON prints it, to micro-USD without floats.
// shortcut: same helper as prefill::usd_to_micros in the CHA-7 PR; keep one once both land.
fn usd_to_micros(text: &str) -> Option<u64> {
    let (mantissa, exp) = match text.split_once(['e', 'E']) {
        Some((m, e)) => (m, e.parse::<i32>().ok()?),
        None => (text, 0),
    };
    let (int, frac) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    let digits: u128 = format!("{int}{frac}").parse().ok()?;
    let shift = exp - frac.len() as i32 + 6;
    if shift >= 0 {
        u64::try_from(digits.checked_mul(10u128.checked_pow(shift as u32)?)?).ok()
    } else {
        let Some(div) = 10u128.checked_pow(shift.unsigned_abs()) else {
            return Some(0);
        };
        u64::try_from((digits + div / 2) / div).ok()
    }
}

fn cost(tokens: u64, micro_usd_per_m: u64) -> u64 {
    (tokens * micro_usd_per_m).div_ceil(1_000_000)
}

/// Token counts from a `response.done` usage object, priced with `price`.
pub fn usage_event(usage: &Value, price: &Price) -> EventKind {
    let n = |v: &Value| v.as_u64().unwrap_or(0);
    let input = &usage["input_token_details"];
    let cached = &input["cached_tokens_details"];
    let output = &usage["output_token_details"];
    let (text, audio, image) = (
        n(&input["text_tokens"]),
        n(&input["audio_tokens"]),
        n(&input["image_tokens"]),
    );
    let (c_text, c_audio, c_image) = (
        n(&cached["text_tokens"]),
        n(&cached["audio_tokens"]),
        n(&cached["image_tokens"]),
    );
    let (o_text, o_audio) = (n(&output["text_tokens"]), n(&output["audio_tokens"]));
    let audio_out_micro_usd = cost(o_audio, price.audio_out);
    let micro_usd = cost(text.saturating_sub(c_text), price.text_in)
        + cost(c_text, price.text_cached)
        + cost(audio.saturating_sub(c_audio), price.audio_in)
        + cost(c_audio, price.audio_cached)
        + cost(image.saturating_sub(c_image), price.image_in)
        + cost(c_image, price.image_cached)
        + cost(o_text, price.text_out)
        + audio_out_micro_usd;
    EventKind::RealtimeUsage {
        input_text_tokens: text,
        input_audio_tokens: audio,
        input_image_tokens: image,
        cached_input_tokens: c_text + c_audio + c_image,
        output_text_tokens: o_text,
        output_audio_tokens: o_audio,
        micro_usd,
        audio_out_micro_usd,
    }
}

/// Nearest-rank stats, matching `bench::summarize`.
fn stats(mut samples: Vec<u64>) -> Option<bench::Stats> {
    samples.sort_unstable();
    let n = samples.len();
    let median_ns = match n {
        0 => return None,
        _ if n % 2 == 1 => samples[n / 2],
        _ => (samples[n / 2 - 1] + samples[n / 2]) / 2,
    };
    let p95_ns = samples[(n * 95).div_ceil(100) - 1];
    Some(bench::Stats {
        n,
        median_ns,
        p95_ns,
    })
}

#[derive(Debug, Default)]
pub struct Summary {
    pub bench: bench::Report,
    pub setup: Option<bench::Stats>,
    /// Speech end to the provider's end-of-speech event.
    pub recognition: Option<bench::Stats>,
    /// Speech end to first output and to a complete validated call, right target or not.
    pub first_token: Option<bench::Stats>,
    pub tool_call: Option<bench::Stats>,
    /// Age of the newest frame the model had when its tool call completed.
    pub frame_age: Option<bench::Stats>,
    pub runs: usize,
    pub no_tool_call: usize,
    pub wrong_target: usize,
    pub mille_hit: usize,
    pub invalid: usize,
    pub superseded: usize,
    pub before_correction: usize,
    pub cancelled: usize,
    pub frames: usize,
    /// Per run, OpenRouter's reported session cost, else the priced token usage.
    pub micro_usd: u64,
    pub reported_runs: usize,
    /// Priced from reported token usage, where the provider reports it.
    pub token_micro_usd: u64,
    pub audio_out_micro_usd: u64,
    pub output_audio_tokens: u64,
    pub discarded_audio_ms: u64,
    /// Sum of each run's first-to-last event span.
    pub wall_ns: u64,
}

pub fn summarize(events: &[BenchEvent]) -> Summary {
    let mut runs: HashMap<&str, Vec<&BenchEvent>> = HashMap::new();
    for e in events {
        runs.entry(&e.run_id).or_default().push(e);
    }
    let mut s = Summary {
        bench: bench::summarize(events),
        runs: runs.len(),
        ..Default::default()
    };
    let [
        mut setup,
        mut recognition,
        mut first_token,
        mut tool_call,
        mut frame_age,
    ] = [(); 5].map(|_| vec![]);
    for run in runs.values() {
        let at = |pred: &dyn Fn(&EventKind) -> bool| run.iter().find(|e| pred(&e.event));
        if let Some(e) = at(&|k| *k == EventKind::SessionReady {}) {
            setup.push(e.t_ns);
        }
        if let Some(end) = at(&|k| *k == EventKind::SpeechEnd {}).map(|e| e.t_ns) {
            let since_end = |pred: &dyn Fn(&EventKind) -> bool| {
                run.iter()
                    .find(|e| pred(&e.event) && e.t_ns >= end)
                    .map(|e| e.t_ns - end)
            };
            for (samples, pred) in [
                (
                    &mut recognition,
                    &(|k: &EventKind| *k == EventKind::Recognized {})
                        as &dyn Fn(&EventKind) -> bool,
                ),
                (&mut first_token, &|k| *k == EventKind::FirstToken {}),
                (&mut tool_call, &|k| {
                    matches!(k, EventKind::ToolValidated { .. })
                }),
            ] {
                samples.extend(since_end(pred));
            }
        }
        let tool = at(&|k| matches!(k, EventKind::ToolValidated { .. }));
        if let Some(sent) = tool.and_then(|tool| {
            run.iter()
                .find(|e| e.event == EventKind::Observed {} && e.frame_id == tool.frame_id)
                .map(|f| tool.t_ns - f.t_ns)
        }) {
            frame_age.push(sent);
        }
        let decided = run.iter().any(|e| match &e.event {
            EventKind::ToolValidated { .. } => true,
            EventKind::ToolRejected { reason } => matches!(reason, RejectReason::Invalid),
            _ => false,
        });
        s.no_tool_call += usize::from(!decided);
        let (first, last) = (
            run.iter().map(|e| e.t_ns).min(),
            run.iter().map(|e| e.t_ns).max(),
        );
        s.wall_ns += last.unwrap_or(0) - first.unwrap_or(0);
        let (mut tokens, mut reported) = (0, None);
        for e in run {
            match &e.event {
                EventKind::ToolRejected { reason } => {
                    *match reason {
                        RejectReason::Invalid => &mut s.invalid,
                        RejectReason::WrongTarget => &mut s.wrong_target,
                        RejectReason::MilleHit => &mut s.mille_hit,
                        RejectReason::Superseded => &mut s.superseded,
                        RejectReason::BeforeCorrection => &mut s.before_correction,
                    } += 1
                }
                EventKind::ResponseCancelled {} => s.cancelled += 1,
                EventKind::Observed {} => s.frames += 1,
                EventKind::RealtimeUsage {
                    micro_usd,
                    audio_out_micro_usd,
                    output_audio_tokens,
                    ..
                } => {
                    tokens += micro_usd;
                    s.audio_out_micro_usd += audio_out_micro_usd;
                    s.output_audio_tokens += output_audio_tokens;
                }
                EventKind::SessionCost { micro_usd, .. } => reported = Some(*micro_usd),
                EventKind::AudioDiscarded { ms } => s.discarded_audio_ms += ms,
                _ => {}
            }
        }
        s.token_micro_usd += tokens;
        s.reported_runs += usize::from(reported.is_some());
        s.micro_usd += reported.unwrap_or(tokens);
    }
    (
        s.setup,
        s.recognition,
        s.first_token,
        s.tool_call,
        s.frame_age,
    ) = (
        stats(setup),
        stats(recognition),
        stats(first_token),
        stats(tool_call),
        stats(frame_age),
    );
    s
}

impl fmt::Display for Summary {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let ms = |ns: u64| ns as f64 / 1e6;
        let usd = |micro: u64| micro as f64 / 1e6;
        for (name, stats) in [
            ("session_setup", self.setup),
            ("recognition", self.recognition),
            ("first_token*", self.first_token),
            ("tool_call*", self.tool_call),
            ("frame_age", self.frame_age),
        ] {
            match stats {
                Some(s) => writeln!(
                    f,
                    "{name:<15} n={} median={:.1}ms p95~={:.1}ms",
                    s.n,
                    ms(s.median_ns),
                    ms(s.p95_ns)
                )?,
                None => writeln!(f, "{name:<15} n=0")?,
            }
        }
        writeln!(f, "* all runs with a complete call, right target or not")?;
        write!(f, "{}", self.bench)?;
        let hours = self.wall_ns as f64 / 3.6e12;
        writeln!(
            f,
            "runs={} no_tool_call={} wrong_target={} mille_hit={} invalid={} superseded={} before_correction={} cancelled={} frames={}",
            self.runs,
            self.no_tool_call,
            self.wrong_target,
            self.mille_hit,
            self.invalid,
            self.superseded,
            self.before_correction,
            self.cancelled,
            self.frames
        )?;
        writeln!(
            f,
            "cost=${:.4} per_session=${:.4} per_hour=${:.2} reported_runs={} token_priced=${:.4} \
             audio_out_tokens={} audio_out=${:.4} discarded_audio={}ms",
            usd(self.micro_usd),
            usd(self.micro_usd) / self.runs.max(1) as f64,
            if hours > 0. {
                usd(self.micro_usd) / hours
            } else {
                0.
            },
            self.reported_runs,
            usd(self.token_micro_usd),
            self.output_audio_tokens,
            usd(self.audio_out_micro_usd),
            self.discarded_audio_ms
        )
    }
}

type Ws =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn send(ws: &mut Ws, v: &Value) -> Result<(), Box<dyn Error>> {
    Ok(ws.send(Message::text(v.to_string())).await?)
}

/// One session: connect, configure, stream frames and speech at real-time pace, then score.
async fn run_trial(
    key: &str,
    model: &Model,
    case: &Case,
    seed: u64,
    audio: &[Vec<i16>],
    frame_ms: u64,
    mut raw_log: Option<&mut std::fs::File>,
) -> Result<Trial, Box<dyn Error>> {
    use std::io::Write;
    let origin = Instant::now();
    let now = || origin.elapsed().as_nanos() as u64;
    let mut request =
        format!("{ENDPOINT}?model={}", model.slug.replace('/', "%2F")).into_client_request()?;
    request
        .headers_mut()
        .insert("Authorization", format!("{AUTH_SCHEME} {key}").parse()?);
    let connect = tokio_tungstenite::connect_async(request);
    let (mut ws, _) = tokio::time::timeout(Duration::from_secs(10), connect).await??;
    let run_id = format!("{}-{}-{seed}", model.slug.replace('/', "_"), case.task);
    let mut trial = Trial::new(run_id, seed, case, model);
    if audio.len() == 1 {
        trial.final_command_started();
    }
    send(&mut ws, &session_update(model)).await?;

    let image = image_item(&format!("data:image/png;base64,{}", B64.encode(SCREEN_PNG)));
    let mut frames = tokio::time::interval(Duration::from_millis(frame_ms));
    let mut mic = tokio::time::interval(Duration::from_millis(20));
    let lead_in = SAMPLE_RATE / 5; // 200 ms of silence before the first command
    let (mut command, mut cursor, mut frame_id) = (0, 0, 0);
    let mut deadline = Instant::now() + 3 * TRIAL_TIMEOUT;
    while !trial.done {
        tokio::select! {
            msg = ws.next() => {
                let Some(msg) = msg else { return Err("server closed the socket".into()) };
                let Message::Text(text) = msg? else { continue };
                let v: Value = serde_json::from_str(&text)?;
                if let Some(log) = raw_log.as_mut() {
                    // Raw server events for debugging, minus audio payloads.
                    if v["type"] != "response.output_audio.delta" {
                        writeln!(log, "{}\t{}", now(), text)?;
                    }
                }
                trial.on_server_event(&v, now());
                if trial.correction_due && command == 0 && audio.len() > 1 {
                    (command, cursor) = (1, lead_in); // the correction starts at once
                    trial.final_command_started();
                }
            }
            _ = frames.tick(), if trial.ready => {
                frame_id += 1;
                send(&mut ws, &image).await?;
                trial.frame_sent(now(), frame_id);
            }
            _ = mic.tick(), if trial.ready => {
                let speech = &audio[command];
                let end = lead_in + speech.len();
                let chunk: Vec<i16> = (cursor..cursor + CHUNK)
                    .map(|i| if (lead_in..end).contains(&i) { speech[i - lead_in] } else { 0 })
                    .collect();
                send(&mut ws, &audio_append(&chunk)).await?;
                if command + 1 == audio.len() && cursor < end && cursor + CHUNK >= end {
                    trial.speech_ended(now());
                    deadline = Instant::now() + TRIAL_TIMEOUT;
                }
                cursor += CHUNK;
            }
            _ = tokio::time::sleep_until(deadline.into()) => break,
        }
    }
    // OpenRouter sends its final cumulative session cost as the session closes.
    ws.close(None).await?;
    let drain = async {
        while let Some(Ok(msg)) = ws.next().await {
            if let Message::Text(text) = msg
                && let Ok(v) = serde_json::from_str::<Value>(&text)
            {
                if let Some(log) = raw_log.as_mut() {
                    let _ = writeln!(log, "{}\t{}", now(), text);
                }
                trial.on_server_event(&v, now());
            }
        }
    };
    let _ = tokio::time::timeout(Duration::from_secs(5), drain).await;
    Ok(trial)
}

/// `fd-daemon realtime [--models a,b] [--trials N] [--frame-ms MS] [--max-usd USD] [--out DIR] [--raw]`
pub async fn cli(args: Vec<String>) -> Result<(), Box<dyn Error>> {
    let arg = |name: &str| {
        args.iter()
            .position(|a| a == name)
            .and_then(|i| args.get(i + 1))
            .cloned()
    };
    if args.first().map(String::as_str) == Some("summarize") {
        for path in &args[1..] {
            let events = bench::parse_jsonl(&std::fs::read_to_string(path)?)?;
            for task in ["click", "interrupt"] {
                let subset: Vec<_> = events.iter().filter(|e| e.task == task).cloned().collect();
                if !subset.is_empty() {
                    println!("{path} task={task}\n{}", summarize(&subset));
                }
            }
        }
        return Ok(());
    }
    // tokio-tungstenite enables rustls without choosing a crypto provider. ring lacks only
    // post-quantum key exchange, which this benchmark does not need; aws-lc-rs adds a C build.
    #[allow(deprecated)]
    let _ = rustls::crypto::ring::default_provider().install_default();
    let key = std::env::var("OPENROUTER_API_KEY").map_err(|_| "set OPENROUTER_API_KEY")?;
    let slugs = arg("--models").unwrap_or_else(|| MODELS.map(|m| m.slug).join(","));
    let trials: u64 = arg("--trials").map_or(Ok(2), |v| v.parse())?;
    let frame_ms: u64 = arg("--frame-ms").map_or(Ok(1000), |v| v.parse())?;
    let max_micro_usd = (arg("--max-usd").map_or(Ok(1.0), |v| v.parse::<f64>())? * 1e6) as u64;
    let out = PathBuf::from(arg("--out").unwrap_or_else(|| "target/realtime".into()));
    std::fs::create_dir_all(&out)?;
    let audio_dir = out.join("audio");
    let mut spent = 0u64;
    for slug in slugs.split(',') {
        let model = MODELS
            .iter()
            .find(|m| m.slug == slug)
            .ok_or_else(|| format!("unknown model {slug}"))?;
        let file_stem = slug.replace('/', "_");
        let mut raw = if args.iter().any(|a| a == "--raw") {
            Some(std::fs::File::create(
                out.join(format!("{file_stem}.raw.tsv")),
            )?)
        } else {
            None
        };
        let mut events = Vec::new();
        'cases: for (c, case) in CASES.iter().enumerate() {
            let audio = case
                .speech
                .iter()
                .map(|text| command_audio(&audio_dir, text))
                .collect::<Result<Vec<_>, _>>()?;
            for t in 0..trials {
                if spent >= max_micro_usd {
                    eprintln!("budget reached: ${:.4}", spent as f64 / 1e6);
                    break 'cases;
                }
                let seed = c as u64 * 100 + t;
                match run_trial(&key, model, case, seed, &audio, frame_ms, raw.as_mut()).await {
                    Ok(trial) => {
                        spent += trial.micro_usd();
                        for e in &trial.errors {
                            eprintln!("{slug} seed {seed}: server error: {e}");
                        }
                        events.extend(trial.events);
                    }
                    Err(e) => eprintln!("{slug} seed {seed}: {e}"),
                }
            }
        }
        let jsonl: String = events
            .iter()
            .map(|e| serde_json::to_string(e).expect("event serializes") + "\n")
            .collect();
        let path = out.join(format!("{file_stem}.jsonl"));
        std::fs::write(&path, jsonl)?;
        for task in ["click", "interrupt"] {
            let subset: Vec<_> = events.iter().filter(|e| e.task == task).cloned().collect();
            println!(
                "{slug} task={task} frame_ms={frame_ms}\n{}",
                summarize(&subset)
            );
        }
        println!("wrote {}", path.display());
    }
    println!("total reported spend ${:.4}", spent as f64 / 1e6);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const MS: u64 = 1_000_000;

    fn feed(trial: &mut Trial, script: &[(u64, Value)]) {
        for (t, v) in script {
            trial.on_server_event(v, t * MS);
        }
    }

    fn usage_done(id: &str, status: &str) -> Value {
        json!({"type": "response.done", "response": {"id": id, "status": status, "usage": {
            "input_token_details": {"text_tokens": 1000, "audio_tokens": 50, "image_tokens": 500,
                "cached_tokens_details": {"text_tokens": 800, "audio_tokens": 0, "image_tokens": 0}},
            "output_token_details": {"text_tokens": 20, "audio_tokens": 0}}}})
    }

    fn tool_done(id: &str, x: f64, y: f64) -> Value {
        let args = json!({"burst_id": "b1", "steps": [
            {"kind": "click", "at": {"x": x, "y": y}, "button": "left", "count": 1}]});
        json!({"type": "response.function_call_arguments.done", "response_id": id,
               "name": "execute_action_burst", "arguments": args.to_string()})
    }

    fn click_trial(x: f64, y: f64) -> Trial {
        let mut trial = Trial::new("r".into(), 1, &CASES[0], &MODELS[0]);
        trial.on_server_event(&json!({"type": "session.updated"}), 40 * MS);
        trial.frame_sent(50 * MS, 1);
        trial.final_command_started();
        trial.frame_sent(1050 * MS, 2);
        trial.speech_ended(1500 * MS);
        feed(
            &mut trial,
            &[
                (2010, (json!({"type": "input_audio_buffer.speech_stopped"}))),
                (
                    2020,
                    (json!({"type": "response.created", "response": {"id": "a"}})),
                ),
                (
                    2300,
                    json!({"type": "response.function_call_arguments.delta", "response_id": "a"}),
                ),
                (2500, tool_done("a", x, y)),
                (2510, usage_done("a", "completed")),
            ],
        );
        trial
    }

    #[test]
    fn correct_click_reaches_effect_with_frame_age_recognition_and_cost() {
        let trial = click_trial(130., 108.);
        assert!(trial.done);
        let s = summarize(&trial.events);
        assert_eq!(s.bench.first_try_successes, 1);
        let first = s.bench.first_action;
        assert_eq!(first[0].unwrap().median_ns, 800 * MS); // first token
        assert_eq!(first[1].unwrap().median_ns, 1000 * MS); // complete tool call
        assert!(first[3].is_some(), "effect");
        assert_eq!(s.recognition.unwrap().median_ns, 510 * MS);
        // Frame 2 was the newest when the response started.
        assert_eq!(s.frame_age.unwrap().median_ns, 1450 * MS);
        assert_eq!(s.setup.unwrap().median_ns, 40 * MS);
        // 200 text + 800 cached text + 50 audio + 500 image + 20 text out, at gpt-realtime-2.1 rates.
        assert_eq!(s.micro_usd, 800 + 320 + 1600 + 2500 + 480);
        assert_eq!((s.no_tool_call, s.wrong_target), (0, 0));
    }

    #[test]
    fn click_outside_the_target_is_scored_wrong_and_not_dispatched() {
        let trial = click_trial(310., 108.); // Cancel, not Save
        let s = summarize(&trial.events);
        assert_eq!((s.bench.first_try_successes, s.wrong_target), (0, 1));
        assert!(
            !trial
                .events
                .iter()
                .any(|e| e.event == EventKind::Dispatched {})
        );
    }

    #[test]
    fn thousandths_that_would_hit_are_flagged_but_not_dispatched() {
        let trial = click_trial(135., 200.); // Save's center, read as thousandths
        let s = summarize(&trial.events);
        assert_eq!(
            (s.mille_hit, s.wrong_target, s.bench.first_try_successes),
            (1, 0, 0)
        );
        assert_eq!(s.tool_call.unwrap().median_ns, 1000 * MS);
        assert_eq!(s.first_token.unwrap().median_ns, 800 * MS);
    }

    #[test]
    fn session_cost_parses_without_floats_and_missing_cost_falls_back() {
        let cost = |v: Value| {
            let mut trial = Trial::new("c".into(), 0, &CASES[0], &MODELS[0]);
            feed(&mut trial, &[(1, v)]);
            trial.reported_micro_usd
        };
        let with =
            json!({"type": "openrouter.session.cost", "cost_dollars": 0.005525, "duration_ms": 9});
        assert_eq!(cost(with), Some(5525));
        let without = json!({"type": "openrouter.session.cost", "duration_ms": 9});
        assert_eq!(cost(without), None);
    }

    #[test]
    fn usd_to_micros_handles_decimals_exponents_and_rounding() {
        assert_eq!(usd_to_micros("0.005525"), Some(5525));
        assert_eq!(usd_to_micros("12"), Some(12_000_000));
        assert_eq!(usd_to_micros("2.5e-6"), Some(3));
        assert_eq!(usd_to_micros("1e-9"), Some(0));
        assert_eq!(usd_to_micros("abc"), None);
    }

    #[test]
    fn recorded_gemini_session_scores_thousandths_and_takes_the_reported_cost() {
        // Session 0 of the 1 fps run. The cost line was rebuilt from that run's trace because the
        // raw log did not yet cover events read after close.
        let mut trial = Trial::new("g".into(), 0, &CASES[0], &MODELS[1]);
        trial.final_command_started();
        trial.speech_ended(4_025_237_750);
        for line in include_str!("../fixtures/realtime/gemini_click_session.tsv").lines() {
            let (t, raw) = line.split_once('\t').unwrap();
            trial.on_server_event(&serde_json::from_str(raw).unwrap(), t.parse().unwrap());
        }
        let s = summarize(&trial.events);
        assert!(trial.done);
        assert_eq!(
            (s.mille_hit, s.reported_runs, trial.micro_usd()),
            (1, 1, 5525)
        );
        // Gemini sends no usage and no deltas: everything lands together after end of speech.
        assert!(
            !trial
                .events
                .iter()
                .any(|e| matches!(e.event, EventKind::RealtimeUsage { .. }))
        );
        let (rec, tool) = (
            s.recognition.unwrap().median_ns,
            s.tool_call.unwrap().median_ns,
        );
        assert!(rec / MS == 1897 && tool / MS == 1898, "{rec} {tool}");
    }

    #[test]
    fn committed_live_traces_parse_and_match_the_results_doc() {
        let load = |text: &str| summarize(&bench::parse_jsonl(text).unwrap());
        let gpt = load(include_str!(
            "../fixtures/live/openai_gpt-realtime-2.1-frame1000.jsonl"
        ));
        let gemini = load(include_str!(
            "../fixtures/live/google_gemini-3.8-live-frame1000.jsonl"
        ));
        assert_eq!(
            (gpt.runs, gpt.bench.first_try_successes, gpt.cancelled),
            (20, 18, 10)
        );
        assert_eq!(
            (gemini.runs, gemini.mille_hit, gemini.before_correction),
            (20, 18, 10)
        );
    }

    #[test]
    fn malformed_arguments_are_invalid() {
        let mut trial = Trial::new("r".into(), 1, &CASES[0], &MODELS[0]);
        trial.final_command_started();
        feed(
            &mut trial,
            &[
                (
                    1,
                    json!({"type": "response.created", "response": {"id": "a"}}),
                ),
                (
                    2,
                    json!({"type": "response.function_call_arguments.done", "response_id": "a",
                    "name": "execute_action_burst", "arguments": "{\"steps\":[]}"}),
                ),
            ],
        );
        assert_eq!(summarize(&trial.events).invalid, 1);
    }

    #[test]
    fn correction_supersedes_the_first_response_and_acts_on_the_second() {
        let case = CASES.iter().find(|c| c.task == "interrupt").unwrap();
        let mut trial = Trial::new("i".into(), 2, case, &MODELS[1]);
        trial.frame_sent(0, 1);
        feed(
            &mut trial,
            &[(
                1000,
                json!({"type": "response.created", "response": {"id": "a"}}),
            )],
        );
        assert!(trial.correction_due);
        trial.final_command_started();
        feed(
            &mut trial,
            &[
                (1200, json!({"type": "input_audio_buffer.speech_started"})),
                (1250, tool_done("a", 130., 108.)),
                (1260, usage_done("a", "cancelled")),
            ],
        );
        assert!(!trial.done, "a superseded response does not end the trial");
        trial.speech_ended(2000 * MS);
        feed(
            &mut trial,
            &[
                (2500, json!({"type": "input_audio_buffer.speech_stopped"})),
                (
                    2510,
                    json!({"type": "response.created", "response": {"id": "b"}}),
                ),
                (
                    2600,
                    json!({"type": "response.output_text.delta", "response_id": "b"}),
                ),
                (2700, tool_done("b", 310., 108.)),
                (2710, usage_done("b", "completed")),
            ],
        );
        let s = summarize(&trial.events);
        assert!(trial.done);
        assert_eq!(
            (s.superseded, s.cancelled, s.bench.first_try_successes),
            (1, 1, 1)
        );
        assert_eq!(s.bench.first_action[1].unwrap().median_ns, 700 * MS);
    }

    #[test]
    fn first_tool_call_before_the_correction_is_flagged() {
        let case = CASES.iter().find(|c| c.task == "interrupt").unwrap();
        let mut trial = Trial::new("i".into(), 2, case, &MODELS[0]);
        feed(
            &mut trial,
            &[
                (
                    1,
                    json!({"type": "response.created", "response": {"id": "a"}}),
                ),
                (2, tool_done("a", 130., 108.)),
            ],
        );
        assert_eq!(summarize(&trial.events).before_correction, 1);
    }

    #[test]
    fn audio_output_tokens_are_priced_separately() {
        let usage = json!({"output_token_details": {"text_tokens": 0, "audio_tokens": 1000}});
        let EventKind::RealtimeUsage {
            micro_usd,
            audio_out_micro_usd,
            ..
        } = usage_event(&usage, &MODELS[0].price)
        else {
            panic!()
        };
        assert_eq!((micro_usd, audio_out_micro_usd), (64_000, 64_000));
    }

    #[test]
    fn session_requests_text_and_every_shared_tool() {
        let s = session_update(&MODELS[0]);
        assert_eq!(s["session"]["output_modalities"], json!(["text"]));
        let tools = s["session"]["tools"].as_array().unwrap();
        assert_eq!(
            tools.len(),
            desktop_tool_declarations().as_array().unwrap().len()
        );
        assert!(
            tools
                .iter()
                .all(|t| t["type"] == "function" && t["parameters"].is_object())
        );
    }

    #[test]
    fn wav_parsing_skips_chunks_and_trims_trailing_silence() {
        let mut wav = b"RIFF\0\0\0\0WAVEfmt \x02\0\0\0xx".to_vec();
        let pcm: Vec<u8> = [0i16, 2000, -1500, 10, 0]
            .iter()
            .flat_map(|s| s.to_le_bytes())
            .collect();
        wav.extend(b"data");
        wav.extend((pcm.len() as u32).to_le_bytes());
        wav.extend(pcm);
        let samples = wav_pcm16(&wav).unwrap();
        assert_eq!(samples, [0, 2000, -1500, 10, 0]);
        assert_eq!(trim_trailing_silence(&samples), [0, 2000, -1500]);
        assert!(wav_pcm16(b"not a wav").is_none());
    }

    #[test]
    fn targets_match_the_screen_and_cases_use_known_targets() {
        let png = SCREEN_PNG;
        assert_eq!(&png[1..4], b"PNG");
        let (w, h) = (
            u32::from_be_bytes(png[16..20].try_into().unwrap()),
            u32::from_be_bytes(png[20..24].try_into().unwrap()),
        );
        assert_eq!((w, h), (960, 540));
        for case in CASES {
            assert!(target_rect(case.target).is_valid());
        }
    }
}
