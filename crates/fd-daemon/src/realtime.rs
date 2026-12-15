//! Direct mic input to realtime models through OpenRouter's alpha realtime WebSocket, which
//! speaks OpenAI Realtime events for every model. Live runs only via `fd-daemon realtime`.
//! Results and settings: `docs/m0/CHA-6-results.md`.

use crate::bench::{self, BenchEvent, EventKind, FailureCode, action_kind};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use fd_driver_mock::MockOsDriver;
use fd_executor::BurstExecutor;
use fd_models::{decode_ink_tool_call, desktop_tool_declarations};
use fd_protocol::actions::{ActionStep, MouseButton, SpeculativeActionBurst};
use fd_protocol::driver::OsDriver;
use fd_protocol::geometry::{LogicalPoint, LogicalRect};
use fd_protocol::safety::ActionEffect;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::error::Error;
use std::fmt;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::handshake::client::Request;

mod turns;

pub const ENDPOINT: &str = "wss://openrouter.ai/api/alpha/realtime";
const AUTH_SCHEME: &str = "Bearer";
const SAMPLE_RATE: usize = 24_000;
const CHUNK: usize = SAMPLE_RATE / 50; // 20 ms, like a mic callback
const SILENCE_DURATION_MS: u64 = 500;
/// Silence between a command's end and its correction's start, the same for every provider.
const CORRECTION_DELAY_MS: usize = 1000;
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
    // The correction starts `CORRECTION_DELAY_MS` after the first command ends.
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
    /// Answer to the corrected command, complete before the correction's audio began. Already
    /// actionable: a live client would have dispatched it.
    BeforeCorrection,
    /// Answer to the corrected command, complete after the correction began but neither
    /// cancelled nor superseded. A live client would have dispatched it.
    DuringCorrection,
    /// Not exactly one left single click: extra steps or calls, another button or count.
    NotSingleClick,
    /// The response ended cancelled, incomplete or failed, so a live client would not act on it.
    NotCompleted,
    /// Created after the correction began, for a turn whose end of speech also arrived after it
    /// with no `audio_end_ms` saying which command it was. Inconclusive: ends the trial unscored.
    AmbiguousTurn,
}

/// Which spoken command a response answers.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
enum Turn {
    #[default]
    First,
    Final,
    /// After the correction began, without a turn position from the provider.
    Unknown,
}

#[derive(Debug, Default)]
struct Response {
    turn: Turn,
    /// `response.done` arrived.
    ended: bool,
    /// A newer speech start arrived while it was open, so its output is not acted on.
    superseded: bool,
    first_token: bool,
    last_ns: u64,
    first_item_ns: Option<u64>,
    first_argument_delta_ns: Option<u64>,
    frame_id: Option<u64>,
    audio_bytes: usize,
    /// Complete calls as (name, arguments, t_ns), held until the response ends.
    calls: Vec<(String, String, u64)>,
}

fn nonempty_delta(event: &Value) -> bool {
    event["delta"].as_str().is_some_and(|s| !s.is_empty())
}

/// Turns server events into benchmark events for one session. Holds no audio or pixels, and
/// tool arguments only until their response ends.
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
    correction_at: Option<u64>,
    /// Where the correction starts in the input audio, the clock of `audio_end_ms`.
    correction_audio_ms: Option<u64>,
    /// Turns whose end of speech arrived since the last `response.created`.
    stopped: Vec<Turn>,
    #[cfg(test)]
    frame_ticks: usize,
    last_frame: Option<u64>,
    responses: HashMap<String, Response>,
    decided: bool,
    /// A response to the final command ended without being superseded.
    final_ended: bool,
    /// The connection failed before the trial finished, so its cost is incomplete.
    failed: bool,
    /// `None` until the provider reports usage.
    token_micro_usd: Option<u64>,
    /// OpenRouter's latest cumulative cost as (micro-USD, duration_ms, t_ns).
    reported: Option<(u64, u64, u64)>,
    /// `reported` arrived with no response open, and none was created since.
    cost_current: bool,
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
            correction_at: None,
            correction_audio_ms: None,
            stopped: Vec::new(),
            #[cfg(test)]
            frame_ticks: 0,
            last_frame: None,
            responses: HashMap::new(),
            decided: false,
            final_ended: false,
            failed: false,
            token_micro_usd: None,
            reported: None,
            cost_current: false,
        }
    }

    /// OpenRouter's session cost if it was reported after every response ended, else the priced
    /// token usage. `None` when neither is complete, a response is still open, or the connection
    /// failed, so the spend is unknown.
    pub fn micro_usd(&self) -> Option<u64> {
        if self.failed || self.open() {
            return None;
        }
        let reported = self.reported.filter(|_| self.cost_current);
        reported.map(|c| c.0).or(self.token_micro_usd)
    }

    /// Scored, or the final command answered, with no response still open.
    pub fn done(&self) -> bool {
        (self.decided || self.final_ended) && !self.open()
    }

    fn open(&self) -> bool {
        self.responses.values().any(|r| !r.ended)
    }

    /// The command whose speech ended `audio_end_ms` into the input audio.
    fn turn_ending(&self, audio_end_ms: Option<u64>) -> Turn {
        match (self.correction_audio_ms, audio_end_ms) {
            (None, _) if self.final_started => Turn::Final,
            (None, _) => Turn::First,
            (Some(onset), Some(end)) if end > onset => Turn::Final,
            (Some(_), Some(_)) => Turn::First,
            (Some(_), None) => Turn::Unknown,
        }
    }

    /// Records a connection failure. Events so far are kept.
    pub fn transport_failed(&mut self, t_ns: u64, error: String) {
        self.failed = true;
        self.errors.push(error);
        let reason = FailureCode::TransportError;
        self.emit(t_ns, self.last_frame, EventKind::StepFailed { reason });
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

    /// The correction's first speech sample was sent, `audio_ms` into the input audio; it is
    /// the final command.
    pub fn correction_started(&mut self, t_ns: u64, audio_ms: u64) {
        self.final_started = true;
        self.correction_audio_ms = Some(audio_ms);
        self.correction_at = Some(t_ns);
        self.emit(t_ns, self.last_frame, EventKind::CorrectionStarted {});
    }

    /// Called once the session has closed and drained. A response still open leaves the outcome
    /// and cost unfinished; otherwise the last cost report counts if no response followed it.
    pub fn finish(&mut self, t_ns: u64) {
        if self.open() {
            let reason = FailureCode::ResponseOpen;
            self.emit(t_ns, self.last_frame, EventKind::StepFailed { reason });
        } else if let Some((micro_usd, duration_ms, t)) =
            self.reported.filter(|_| self.cost_current)
        {
            let cost = EventKind::SessionCost {
                micro_usd,
                duration_ms,
            };
            self.emit(t, None, cost);
        }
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
        // Do not reopen retired IDs, buffer orphan calls or accept time regressions.
        if kind.starts_with("response.") {
            if response_id.is_empty()
                || v["response"]["id"]
                    .as_str()
                    .is_some_and(|id| id != response_id)
            {
                return;
            }
            if kind == "response.created" {
                if self.responses.contains_key(&response_id) {
                    return;
                }
            } else {
                let Some(r) = self.responses.get_mut(&response_id) else {
                    return;
                };
                if r.ended || t_ns < r.last_ns {
                    return;
                }
                r.last_ns = t_ns;
            }
        }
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
            "input_audio_buffer.speech_stopped" => {
                let turn = self.turn_ending(v["audio_end_ms"].as_u64());
                self.stopped.push(turn);
                if turn == Turn::Final {
                    self.emit(t_ns, self.last_frame, EventKind::Recognized {});
                }
            }
            "response.created" => {
                // Attributed to the turns that ended since the last response, when they agree.
                let mut stopped = std::mem::take(&mut self.stopped);
                stopped.dedup();
                let turn = match (self.correction_audio_ms, stopped.as_slice()) {
                    (None, _) => self.turn_ending(None),
                    (Some(_), [turn]) => *turn,
                    _ => Turn::Unknown,
                };
                self.cost_current = false;
                let r = Response {
                    last_ns: t_ns,
                    turn,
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
                if r.calls.is_empty() {
                    match kind {
                        "response.output_item.added" => {
                            r.first_item_ns.get_or_insert(t_ns);
                        }
                        "response.function_call_arguments.delta" if nonempty_delta(v) => {
                            r.first_argument_delta_ns.get_or_insert(t_ns);
                        }
                        _ => {}
                    }
                }
                if kind == "response.output_audio.delta" {
                    // Discarded unplayed; only its length is kept.
                    r.audio_bytes += v["delta"].as_str().map_or(0, |d| d.len() * 3 / 4);
                }
                if r.turn == Turn::Final && !r.superseded && !r.first_token {
                    r.first_token = true;
                    let frame = r.frame_id;
                    self.emit(t_ns, frame, EventKind::FirstToken {});
                }
            }
            "response.function_call_arguments.done" => {
                if let Some(r) = self.responses.get_mut(&response_id) {
                    let [name, args] =
                        ["name", "arguments"].map(|k| v[k].as_str().unwrap_or_default().to_owned());
                    r.calls.push((name, args, t_ns));
                }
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
                // Cumulative: written at `finish`, and only if no response was open.
                let duration_ms = v["duration_ms"].as_u64().unwrap_or(0);
                self.reported = Some((micro_usd, duration_ms, t_ns));
                self.cost_current = !self.open();
            }
            _ => {}
        }
    }

    /// Acts on a response's calls once it ends, as a live client would: only then is it known
    /// whether the response held exactly one call and completed.
    fn on_calls(&mut self, response_id: &str, t_done: u64, completed: bool) {
        let Some(r) = self.responses.get_mut(response_id) else {
            return;
        };
        let calls = std::mem::take(&mut r.calls);
        let Some((name, args, t_call)) = calls.first().cloned() else {
            return;
        };
        let (frame, superseded, turn) = (r.frame_id, r.superseded, r.turn);
        let reject = |reason| EventKind::ToolRejected { reason };
        let skip = if superseded {
            Some(RejectReason::Superseded)
        } else if !completed {
            Some(RejectReason::NotCompleted)
        } else {
            None
        };
        if let Some(reason) = skip {
            for (_, _, t) in &calls {
                self.emit(*t, frame, reject(reason));
            }
            return;
        }
        if self.decided {
            // A live client would act on this one too.
            let reason = FailureCode::ExtraAction;
            return self.emit(t_done, frame, EventKind::StepFailed { reason });
        }
        self.decided = true;
        match turn {
            Turn::Final => {}
            Turn::Unknown => return self.emit(t_call, frame, reject(RejectReason::AmbiguousTurn)),
            Turn::First => {
                let during = self.correction_at.is_some_and(|c| t_call >= c);
                let reason = if during {
                    RejectReason::DuringCorrection
                } else {
                    RejectReason::BeforeCorrection
                };
                return self.emit(t_call, frame, reject(reason));
            }
        }
        let args: Value = serde_json::from_str(&args).unwrap_or(Value::Null);
        if name != "execute_action_burst" {
            let valid = decode_ink_tool_call(&name, args, target_rect("Search")).is_ok();
            let reason = if valid {
                RejectReason::WrongTarget
            } else {
                RejectReason::Invalid
            };
            return self.emit(t_call, frame, reject(reason));
        }
        let burst = match serde_json::from_value::<SpeculativeActionBurst>(args) {
            Ok(b) if (1..=8).contains(&b.steps.len()) => b,
            _ => return self.emit(t_call, frame, reject(RejectReason::Invalid)),
        };
        let action = action_kind(&burst.steps[0]);
        // Legacy scoring timestamps receipt of the subsequently validated call.
        self.emit(t_call, frame, EventKind::ToolValidated { action });
        let at = match (calls.len(), burst.steps.as_slice()) {
            (
                1,
                [
                    ActionStep::Click {
                        at,
                        button: MouseButton::Left,
                        count: 1,
                    },
                ],
            ) => *at,
            _ => return self.emit(t_done, frame, reject(RejectReason::NotSingleClick)),
        };
        let rect = target_rect(self.target);
        if !rect.contains_half_open(at) {
            let [w, h] = [SCREEN.width, SCREEN.height].map(|d| d / 1000.);
            let mille = LogicalPoint::new(at.x * w, at.y * h);
            let reason = if rect.contains_half_open(mille) {
                RejectReason::MilleHit
            } else {
                RejectReason::WrongTarget
            };
            return self.emit(t_done, frame, reject(reason));
        }
        // No real desktop here: authorize and dispatch through the executor and mock driver.
        let driver = MockOsDriver::default();
        *driver.next_hit_label.lock().unwrap() = Some(self.target.into());
        // The synthetic controls have no real effect to classify; the hit test above scored them.
        *driver.effect_override.lock().unwrap() = Some(ActionEffect::Reversible);
        let barge_in = AtomicBool::new(false);
        let report = BurstExecutor::new(&driver, &barge_in).execute_burst(&burst, &self.task);
        let now = t_done + 1; // mock dispatch is synchronous; keep events ordered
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
        let r = &self.responses[response_id];
        let timing = (r.turn == Turn::Final && !r.superseded).then(|| {
            (
                r.frame_id,
                r.first_item_ns,
                r.first_argument_delta_ns,
                r.calls.first().map(|c| c.2),
            )
        });
        let before = self.events.len();
        let start = Instant::now();
        self.on_calls(response_id, t_ns, response["status"] == "completed");
        if let Some((frame, first_item_ns, first_argument_delta_ns, arguments_done_ns)) = timing {
            // Measure through successful mock capture. The legacy dispatch/effect
            // timestamps are synthetic ordering offsets and cannot measure this.
            let verified_effect_ns = self.events[before..]
                .last()
                .filter(|e| e.event == EventKind::EffectObserved {} && e.frame_id.is_some())
                .map(|_| t_ns.saturating_add(start.elapsed().as_nanos() as u64));
            self.emit(
                t_ns,
                frame,
                EventKind::ResponseTiming {
                    first_item_ns,
                    first_argument_delta_ns,
                    arguments_done_ns,
                    verified_effect_ns,
                },
            );
        }
        if response["status"] == "cancelled" {
            self.emit(t_ns, None, EventKind::ResponseCancelled {});
        }
        if response["usage"].is_object() {
            let usage = usage_event(&response["usage"], &self.price);
            if let EventKind::RealtimeUsage { micro_usd, .. } = usage {
                *self.token_micro_usd.get_or_insert(0) += micro_usd;
            }
            self.emit(t_ns, None, usage);
        }
        let bytes = self.responses.get(response_id).map_or(0, |r| r.audio_bytes);
        if bytes > 0 {
            let ms = (bytes / (SAMPLE_RATE * 2 / 1000)) as u64;
            self.emit(t_ns, None, EventKind::AudioDiscarded { ms });
        }
        if let Some(r) = self.responses.get_mut(response_id) {
            r.ended = true;
            self.final_ended |= r.turn == Turn::Final && !r.superseded;
        }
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

/// Spend so far plus one trial's cost; `None` once any cost is unknown.
fn add_spend(spent: Option<u64>, trial_cost: Option<u64>) -> Option<u64> {
    Some(spent? + trial_cost?)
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
    /// Receipt and measured mock-effect times per non-superseded final response.
    pub first_item: Option<bench::Stats>,
    pub first_argument_delta: Option<bench::Stats>,
    pub arguments_done: Option<bench::Stats>,
    pub response_done: Option<bench::Stats>,
    pub verified_effect: Option<bench::Stats>,
    /// Lower bound on the age of the frame the model used, at its validated call. It credits the
    /// newest frame sent before `response.created` arrived; the model may have used an older one.
    pub frame_age_lower_bound: Option<bench::Stats>,
    pub runs: usize,
    pub suppression_runs: usize,
    pub no_tool_call: usize,
    pub wrong_target: usize,
    pub mille_hit: usize,
    pub invalid: usize,
    pub superseded: usize,
    pub before_correction: usize,
    pub during_correction: usize,
    pub not_single_click: usize,
    pub not_completed: usize,
    /// Inconclusive runs: the reply's input turn could not be identified.
    pub ambiguous_turn: usize,
    /// Runs with another actionable response after the scored one.
    pub extra_action: usize,
    /// Runs that ended with a response still open.
    pub response_open: usize,
    pub cancelled: usize,
    pub frames: usize,
    /// Runs whose provider connection failed before the trial finished.
    pub transport_failed: usize,
    /// Per run with a known cost, OpenRouter's reported session cost, else the priced token usage.
    pub micro_usd: u64,
    /// Runs with no cost report, or cut short by a connection failure. Their spend is unknown.
    pub unknown_cost_runs: usize,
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
        suppression_runs: runs
            .keys()
            .filter(|id| id.contains(SUPPRESSION_TAG))
            .count(),
        ..Default::default()
    };
    let [
        mut setup,
        mut recognition,
        mut first_token,
        mut tool_call,
        mut frame_age_lower_bound,
    ] = [(); 5].map(|_| vec![]);
    let mut timings: [Vec<u64>; 5] = Default::default();
    for run in runs.values() {
        let at = |pred: &dyn Fn(&EventKind) -> bool| run.iter().find(|e| pred(&e.event));
        if let Some(e) = at(&|k| *k == EventKind::SessionReady {}) {
            setup.push(e.t_ns);
        }
        if let Some(end) = at(&|k| *k == EventKind::SpeechEnd {}).map(|e| e.t_ns) {
            for e in run {
                if let EventKind::ResponseTiming {
                    first_item_ns,
                    first_argument_delta_ns,
                    arguments_done_ns,
                    verified_effect_ns,
                } = e.event
                {
                    let times = [
                        first_item_ns,
                        first_argument_delta_ns,
                        arguments_done_ns,
                        Some(e.t_ns),
                        verified_effect_ns,
                    ];
                    for (samples, time) in timings.iter_mut().zip(times) {
                        samples.extend(time.and_then(|t| t.checked_sub(end)));
                    }
                }
            }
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
            frame_age_lower_bound.push(sent);
        }
        let decided = run.iter().any(|e| match &e.event {
            EventKind::ToolValidated { .. } => true,
            EventKind::ToolRejected { reason } => matches!(
                reason,
                RejectReason::Invalid
                    | RejectReason::BeforeCorrection
                    | RejectReason::DuringCorrection
                    | RejectReason::AmbiguousTurn
            ),
            _ => false,
        });
        s.no_tool_call += usize::from(!decided);
        let (first, last) = (
            run.iter().map(|e| e.t_ns).min(),
            run.iter().map(|e| e.t_ns).max(),
        );
        s.wall_ns += last.unwrap_or(0) - first.unwrap_or(0);
        let (mut tokens, mut reported, mut failed) = (None, None, false);
        let (mut extra, mut open) = (false, false);
        for e in run {
            match &e.event {
                EventKind::ToolRejected { reason } => {
                    *match reason {
                        RejectReason::Invalid => &mut s.invalid,
                        RejectReason::WrongTarget => &mut s.wrong_target,
                        RejectReason::MilleHit => &mut s.mille_hit,
                        RejectReason::Superseded => &mut s.superseded,
                        RejectReason::BeforeCorrection => &mut s.before_correction,
                        RejectReason::DuringCorrection => &mut s.during_correction,
                        RejectReason::NotSingleClick => &mut s.not_single_click,
                        RejectReason::NotCompleted => &mut s.not_completed,
                        RejectReason::AmbiguousTurn => &mut s.ambiguous_turn,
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
                    *tokens.get_or_insert(0) += micro_usd;
                    s.audio_out_micro_usd += audio_out_micro_usd;
                    s.output_audio_tokens += output_audio_tokens;
                }
                EventKind::SessionCost { micro_usd, .. } => reported = Some(*micro_usd),
                EventKind::AudioDiscarded { ms } => s.discarded_audio_ms += ms,
                EventKind::StepFailed { reason } => match reason {
                    FailureCode::TransportError => failed = true,
                    FailureCode::ResponseOpen => open = true,
                    FailureCode::ExtraAction => extra = true,
                    _ => {}
                },
                _ => {}
            }
        }
        s.token_micro_usd += tokens.unwrap_or(0);
        s.reported_runs += usize::from(reported.is_some());
        s.transport_failed += usize::from(failed);
        s.extra_action += usize::from(extra);
        s.response_open += usize::from(open);
        match reported.or(tokens).filter(|_| !failed && !open) {
            Some(micro_usd) => s.micro_usd += micro_usd,
            None => s.unknown_cost_runs += 1,
        }
    }
    [
        s.first_item,
        s.first_argument_delta,
        s.arguments_done,
        s.response_done,
        s.verified_effect,
    ] = timings.map(stats);
    (
        s.setup,
        s.recognition,
        s.first_token,
        s.tool_call,
        s.frame_age_lower_bound,
    ) = (
        stats(setup),
        stats(recognition),
        stats(first_token),
        stats(tool_call),
        stats(frame_age_lower_bound),
    );
    s
}

impl fmt::Display for Summary {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let ms = |ns: u64| ns as f64 / 1e6;
        let usd = |micro: u64| micro as f64 / 1e6;
        let mode = match self.suppression_runs {
            _ if self.runs == 0 => "unknown",
            0 => "every-tick",
            n if n == self.runs => SUPPRESSION_TAG,
            _ => "mixed",
        };
        writeln!(f, "frame_mode={mode}")?;
        for (name, stats) in [
            ("session_setup", self.setup),
            ("recognition", self.recognition),
            ("first_token*", self.first_token),
            ("tool_call*", self.tool_call),
            ("frame_age_lb", self.frame_age_lower_bound),
            ("first_item", self.first_item),
            ("first_arg_delta", self.first_argument_delta),
            ("arguments_done", self.arguments_done),
            ("response_done", self.response_done),
            ("verified_effect", self.verified_effect),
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
        writeln!(
            f,
            "* legacy first output and receipt of subsequently validated arguments"
        )?;
        writeln!(
            f,
            "frame_age_lb is a lower bound: which frame the model used is unknown"
        )?;
        write!(f, "{}", self.bench)?;
        let hours = self.wall_ns as f64 / 3.6e12;
        writeln!(
            f,
            "runs={} no_tool_call={} wrong_target={} mille_hit={} not_single_click={} invalid={} superseded={} not_completed={} before_correction={} during_correction={} ambiguous_turn={} extra_action={} response_open={} cancelled={} transport_failed={} frames={}",
            self.runs,
            self.no_tool_call,
            self.wrong_target,
            self.mille_hit,
            self.not_single_click,
            self.invalid,
            self.superseded,
            self.not_completed,
            self.before_correction,
            self.during_correction,
            self.ambiguous_turn,
            self.extra_action,
            self.response_open,
            self.cancelled,
            self.transport_failed,
            self.frames
        )?;
        if self.unknown_cost_runs > 0 {
            return writeln!(
                f,
                "cost=unknown: {} of {} runs have no complete cost; known runs ${:.4}",
                self.unknown_cost_runs,
                self.runs,
                usd(self.micro_usd)
            );
        }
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

async fn open_session(request: Request, model: &Model) -> Result<Ws, Box<dyn Error>> {
    let connect = tokio_tungstenite::connect_async(request);
    let (mut ws, _) = tokio::time::timeout(Duration::from_secs(10), connect).await??;
    send(&mut ws, &session_update(model)).await?;
    Ok(ws)
}

fn model_request(endpoint: &str, model: &Model) -> Result<Request, Box<dyn Error>> {
    let url = format!("{endpoint}?model={}", model.slug.replace('/', "%2F"));
    Ok(url.into_client_request()?)
}

/// The WebSocket request for `model` at `endpoint`, authorized with `key`.
fn connect_request(endpoint: &str, key: &str, model: &Model) -> Result<Request, Box<dyn Error>> {
    let mut request = model_request(endpoint, model)?;
    request
        .headers_mut()
        .insert("Authorization", format!("{AUTH_SCHEME} {key}").parse()?);
    Ok(request)
}

/// Raw server events for debugging, minus audio payloads.
fn log_raw(log: &mut dyn Write, t_ns: u64, text: &str, v: &Value) -> std::io::Result<()> {
    if v["type"] == "response.output_audio.delta" {
        return Ok(());
    }
    writeln!(log, "{t_ns}\t{text}")
}

#[derive(Clone, Copy)]
struct FrameCadence {
    interval_ms: u64,
    suppress: bool,
}

const SUPPRESSION_TAG: &str = "suppress-identical-refresh3";

impl FrameCadence {
    fn from_args(args: &[String]) -> Result<Self, std::num::ParseIntError> {
        Ok(Self {
            interval_ms: arg_value(args, "--frame-ms").map_or(Ok(1000), |v| v.parse())?,
            suppress: args.iter().any(|a| a == "--suppress-identical"),
        })
    }

    fn batch_id(self, nanos: u128) -> String {
        if self.suppress {
            format!("{nanos:x}-{SUPPRESSION_TAG}-{}ms", self.interval_ms)
        } else {
            format!("{nanos:x}")
        }
    }
}

/// Only the current socket can retain the previous image. Refresh on the third
/// tick after a send even when the synthetic screen stays identical.
#[derive(Default)]
struct FrameFeed<'a> {
    last: Option<&'a Value>,
    skipped: u8,
    sent: u64,
}

impl<'a> FrameFeed<'a> {
    async fn tick<E, F: Future<Output = Result<(), E>>>(
        &mut self,
        suppress: bool,
        image: &'a Value,
        transmit: impl FnOnce(&'a Value) -> F,
    ) -> Result<Option<u64>, E> {
        if suppress && self.skipped < 2 && self.last == Some(image) {
            self.skipped += 1;
            return Ok(None);
        }
        transmit(image).await?;
        self.last = Some(image);
        self.skipped = 0;
        self.sent += 1;
        Ok(Some(self.sent))
    }
}

/// One session: connect, configure, stream frames and speech at real-time pace, then score.
/// A connection failure before the trial finishes keeps its events and marks its cost unknown.
async fn run_trial(
    request: Request,
    model: &Model,
    mut trial: Trial,
    audio: &[Vec<i16>],
    cadence: FrameCadence,
    mut raw_log: Option<&mut dyn Write>,
) -> Trial {
    let origin = Instant::now();
    let now = || origin.elapsed().as_nanos() as u64;
    let streamed = stream(
        request,
        model,
        &mut trial,
        audio,
        cadence,
        &mut raw_log,
        origin,
    );
    let mut ws = match streamed.await {
        Ok(ws) => ws,
        Err(e) => {
            trial.transport_failed(now(), e.to_string());
            return trial;
        }
    };
    // OpenRouter sends its final cumulative session cost as the session closes.
    // shortcut: a failed close keeps the last reported cost; mark it unknown if closes ever fail.
    if let Err(e) = ws.close(None).await {
        trial.errors.push(format!("close: {e}"));
    }
    let drain = async {
        while let Some(Ok(msg)) = ws.next().await {
            if let Message::Text(text) = msg
                && let Ok(v) = serde_json::from_str::<Value>(&text)
            {
                if let Some(log) = raw_log.as_deref_mut() {
                    let _ = log_raw(log, now(), &text, &v);
                }
                trial.on_server_event(&v, now());
            }
        }
    };
    let _ = tokio::time::timeout(Duration::from_secs(5), drain).await;
    trial.finish(now());
    trial
}

async fn stream(
    request: Request,
    model: &Model,
    trial: &mut Trial,
    audio: &[Vec<i16>],
    cadence: FrameCadence,
    raw_log: &mut Option<&mut dyn Write>,
    origin: Instant,
) -> Result<Ws, Box<dyn Error>> {
    let now = || origin.elapsed().as_nanos() as u64;
    let mut ws = open_session(request, model).await?;
    if audio.len() == 1 {
        trial.final_command_started();
    }

    let image = image_item(&format!("data:image/png;base64,{}", B64.encode(SCREEN_PNG)));
    let mut feed = FrameFeed::default();
    let mut frames = tokio::time::interval(Duration::from_millis(cadence.interval_ms));
    let mut mic = tokio::time::interval(Duration::from_millis(20));
    // 200 ms of silence, then each command; a correction starts a fixed delay after the
    // previous command ends, whatever the provider sends meanwhile.
    let mut starts = vec![SAMPLE_RATE / 5];
    for speech in &audio[..audio.len() - 1] {
        let next =
            starts[starts.len() - 1] + speech.len() + SAMPLE_RATE * CORRECTION_DELAY_MS / 1000;
        starts.push(next);
    }
    let end = starts[starts.len() - 1] + audio[audio.len() - 1].len();
    let sample = |i: usize| {
        let mut commands = starts.iter().zip(audio);
        commands
            .find_map(|(start, speech)| speech.get(i.checked_sub(*start)?).copied())
            .unwrap_or(0)
    };
    let mut cursor = 0;
    let mut deadline = Instant::now() + 3 * TRIAL_TIMEOUT;
    while !trial.done() {
        tokio::select! {
            msg = ws.next() => {
                let Some(msg) = msg else { return Err("server closed the socket".into()) };
                let Message::Text(text) = msg? else { continue };
                let v: Value = serde_json::from_str(&text)?;
                if let Some(log) = raw_log.as_deref_mut() {
                    log_raw(log, now(), &text, &v)?;
                }
                let was_ready = trial.ready;
                trial.on_server_event(&v, now());
                if trial.ready && !was_ready {
                    // Ticks missed before readiness would otherwise fire in one burst.
                    frames.reset_immediately();
                    mic.reset_immediately();
                }
            }
            _ = frames.tick(), if trial.ready => {
                #[cfg(test)]
                {
                    trial.frame_ticks += 1;
                }
                if let Some(id) = feed.tick(cadence.suppress, &image, |item| send(&mut ws, item)).await? {
                    trial.frame_sent(now(), id);
                }
            }
            _ = mic.tick(), if trial.ready => {
                let chunk = cursor..cursor + CHUNK;
                let pcm: Vec<i16> = chunk.clone().map(sample).collect();
                send(&mut ws, &audio_append(&pcm)).await?;
                if let Some(s) = starts[1..].iter().find(|s| chunk.contains(s)) {
                    trial.correction_started(now(), (s * 1000 / SAMPLE_RATE) as u64);
                }
                if cursor < end && end <= chunk.end {
                    trial.speech_ended(now());
                    deadline = Instant::now() + TRIAL_TIMEOUT;
                }
                cursor = chunk.end;
            }
            _ = tokio::time::sleep_until(deadline.into()) => break,
        }
    }
    Ok(ws)
}

fn arg_value(args: &[String], name: &str) -> Option<String> {
    args.iter()
        .position(|a| a == name)
        .and_then(|i| args.get(i + 1))
        .cloned()
}

/// `fd-daemon realtime [--models a,b] [--trials N] [--frame-ms MS] [--suppress-identical] [--max-usd USD] [--out DIR] [--raw]`
pub async fn cli(args: Vec<String>) -> Result<(), Box<dyn Error>> {
    if args.first().is_some_and(|arg| arg == "turns") {
        return turns::cli(&args[1..]).await;
    }
    let arg = |name: &str| arg_value(&args, name);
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
    let cadence = FrameCadence::from_args(&args)?;
    let max_micro_usd = match arg("--max-usd") {
        None => 1_000_000,
        Some(v) => usd_to_micros(&v).ok_or("--max-usd must be a decimal USD amount")?,
    };
    let out = PathBuf::from(arg("--out").unwrap_or_else(|| "target/realtime".into()));
    std::fs::create_dir_all(&out)?;
    let audio_dir = out.join("audio");
    // Seeds repeat across runs; the batch keeps every run's IDs and files distinct.
    let epoch = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?;
    let batch = cadence.batch_id(epoch.as_nanos());
    println!("batch {batch}");
    let mut spent = Some(0);
    for slug in slugs.split(',') {
        let model = MODELS
            .iter()
            .find(|m| m.slug == slug)
            .ok_or_else(|| format!("unknown model {slug}"))?;
        let file_stem = slug.replace('/', "_");
        let mut raw = if args.iter().any(|a| a == "--raw") {
            Some(std::fs::File::create(
                out.join(format!("{file_stem}-{batch}.raw.tsv")),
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
                match spent {
                    None => {
                        eprintln!("spend unknown after a trial without a complete cost; stopping");
                        break 'cases;
                    }
                    Some(spent) if spent >= max_micro_usd => {
                        eprintln!("budget reached: ${:.4}", spent as f64 / 1e6);
                        break 'cases;
                    }
                    Some(_) => {}
                }
                let seed = c as u64 * 100 + t;
                let run_id = format!("{batch}-{file_stem}-{}-{seed}", case.task);
                let trial = Trial::new(run_id, seed, case, model);
                let request = connect_request(ENDPOINT, &key, model)?;
                let raw_log = raw.as_mut().map(|f| f as &mut dyn Write);
                let trial = run_trial(request, model, trial, &audio, cadence, raw_log).await;
                spent = add_spend(spent, trial.micro_usd());
                for e in &trial.errors {
                    eprintln!("{slug} seed {seed}: {e}");
                }
                events.extend(trial.events);
            }
        }
        let jsonl: String = events
            .iter()
            .map(|e| serde_json::to_string(e).expect("event serializes") + "\n")
            .collect();
        let path = out.join(format!("{file_stem}-{batch}.jsonl"));
        std::fs::write(&path, jsonl)?;
        for task in ["click", "interrupt"] {
            let subset: Vec<_> = events.iter().filter(|e| e.task == task).cloned().collect();
            println!(
                "{slug} task={task} frame_ms={}\n{}",
                cadence.interval_ms,
                summarize(&subset)
            );
        }
        println!("wrote {}", path.display());
        if spent.is_none() {
            break;
        }
    }
    match spent {
        Some(spent) => println!("total reported spend ${:.4}", spent as f64 / 1e6),
        None => println!("total spend unknown: a trial ended without a complete cost"),
    }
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
    fn response_timing_separates_receipts_from_verified_effect() {
        let mut trial = Trial::new("r".into(), 1, &CASES[0], &MODELS[0]);
        trial.final_command_started();
        trial.speech_ended(100 * MS);
        let created = json!({"type":"response.created","response":{"id":"a"}});
        let delta = |d: &str| json!({"type":"response.function_call_arguments.delta","response_id":"a","delta":d});
        feed(
            &mut trial,
            &[
                (101, tool_done("a", 130., 108.)),
                (102, created.clone()),
                (
                    103,
                    json!({"type":"response.output_item.added","response_id":"a"}),
                ),
                (104, delta("")),
                (100, delta("out-of-order")),
                (110, delta("do-not-log")),
                (111, delta("later")),
                (120, tool_done("a", 130., 108.)),
            ],
        );
        assert!(!trial.events.iter().any(|e| matches!(
            e.event,
            EventKind::ToolValidated { .. }
                | EventKind::Dispatched {}
                | EventKind::EffectObserved {}
                | EventKind::ResponseTiming { .. }
        )));
        feed(&mut trial, &[(150, usage_done("a", "completed"))]);
        let count = trial.events.len();
        feed(
            &mut trial,
            &[
                (151, created),
                (152, delta("stale")),
                (153, tool_done("a", 130., 108.)),
                (154, usage_done("a", "completed")),
            ],
        );
        assert_eq!(trial.events.len(), count);
        let trace = serde_json::to_string(&trial.events).unwrap();
        assert!(!trace.contains("do-not-log") && !trace.contains("burst_id"));
        let s = summarize(&serde_json::from_str::<Vec<BenchEvent>>(&trace).unwrap());
        assert_eq!(s.first_item.unwrap().median_ns, 3 * MS);
        assert_eq!(s.first_argument_delta.unwrap().median_ns, 10 * MS);
        assert_eq!(s.arguments_done.unwrap().median_ns, 20 * MS);
        assert_eq!(s.response_done.unwrap().median_ns, 50 * MS);
        assert!(s.verified_effect.unwrap().median_ns >= 50 * MS);
        assert_eq!(s.bench.first_try_successes, 1);
    }

    #[test]
    fn correct_click_reaches_effect_with_frame_age_recognition_and_cost() {
        let trial = click_trial(130., 108.);
        assert!(trial.done());
        let s = summarize(&trial.events);
        assert_eq!(s.bench.first_try_successes, 1);
        let first = s.bench.first_action;
        assert_eq!(first[0].unwrap().median_ns, 800 * MS); // first token
        assert_eq!(first[1].unwrap().median_ns, 1000 * MS); // complete tool call
        assert!(first[3].is_some(), "effect");
        assert_eq!(s.recognition.unwrap().median_ns, 510 * MS);
        // Frame 2 was the newest when the response started.
        assert_eq!(s.frame_age_lower_bound.unwrap().median_ns, 1450 * MS);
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
            trial.reported.map(|c| c.0)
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
        trial.finish(5_923_741_417);
        let s = summarize(&trial.events);
        assert!(trial.done());
        assert_eq!(
            (s.mille_hit, s.reported_runs, trial.micro_usd()),
            (1, 1, Some(5525))
        );
        assert!(s.first_item.is_some() && s.first_argument_delta.is_none());
        assert!(s.arguments_done.is_some() && s.response_done.is_some());
        assert!(s.verified_effect.is_none());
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
        assert!(gpt.response_done.is_none() && gemini.verified_effect.is_none());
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
    fn committed_traces_summarized_together_keep_every_run() {
        let all: Vec<BenchEvent> = [
            include_str!("../fixtures/live/openai_gpt-realtime-2.1-frame1000.jsonl"),
            include_str!("../fixtures/live/openai_gpt-realtime-2.1-frame333.jsonl"),
            include_str!("../fixtures/live/google_gemini-3.8-live-frame1000.jsonl"),
            include_str!("../fixtures/live/google_gemini-3.8-live-frame333.jsonl"),
        ]
        .iter()
        .flat_map(|text| bench::parse_jsonl(text).unwrap())
        .collect();
        let s = summarize(&all);
        assert_eq!((s.runs, s.bench.steps, s.reported_runs), (60, 60, 60));
    }

    fn burst_done(id: &str, steps: Value) -> Value {
        let args = json!({"burst_id": "b1", "steps": steps});
        json!({"type": "response.function_call_arguments.done", "response_id": id,
               "name": "execute_action_burst", "arguments": args.to_string()})
    }

    fn score_click_response(calls: &[Value]) -> (Trial, Summary) {
        score_click_response_with_status(calls, "completed")
    }

    fn score_click_response_with_status(calls: &[Value], status: &str) -> (Trial, Summary) {
        let mut trial = Trial::new("r".into(), 1, &CASES[0], &MODELS[0]);
        trial.final_command_started();
        trial.speech_ended(0);
        let created = json!({"type": "response.created", "response": {"id": "a"}});
        feed(&mut trial, &[(1, created)]);
        for (i, call) in calls.iter().enumerate() {
            trial.on_server_event(call, (2 + i as u64) * MS);
        }
        feed(&mut trial, &[(9, usage_done("a", status))]);
        let s = summarize(&trial.events);
        (trial, s)
    }

    #[test]
    fn only_exactly_one_left_single_click_on_target_is_dispatched() {
        let save =
            json!({"kind": "click", "at": {"x": 130, "y": 108}, "button": "left", "count": 1});
        let delete =
            json!({"kind": "click", "at": {"x": 490, "y": 108}, "button": "left", "count": 1});
        let right_double =
            json!({"kind": "click", "at": {"x": 130, "y": 108}, "button": "right", "count": 2});
        let left_double =
            json!({"kind": "click", "at": {"x": 130, "y": 108}, "button": "left", "count": 2});
        let bad = [
            vec![burst_done("a", json!([save, delete]))],
            vec![burst_done("a", json!([right_double]))],
            vec![burst_done("a", json!([left_double]))],
            vec![
                burst_done("a", json!([save])),
                burst_done("a", json!([delete])),
            ],
        ];
        for calls in bad {
            let (trial, s) = score_click_response(&calls);
            assert_eq!(s.bench.first_try_successes, 0, "{calls:?}");
            assert_eq!(s.not_single_click, 1, "{calls:?}");
            assert!(trial.done());
            assert!(
                !trial
                    .events
                    .iter()
                    .any(|e| e.event == EventKind::Dispatched {})
            );
        }
        let (_, s) = score_click_response(&[burst_done("a", json!([save]))]);
        assert_eq!((s.bench.first_try_successes, s.not_single_click), (1, 0));
    }

    fn interrupt_trial() -> Trial {
        let case = CASES.iter().find(|c| c.task == "interrupt").unwrap();
        let mut trial = Trial::new("i".into(), 5, case, &MODELS[1]);
        trial.frame_sent(0, 1);
        trial
    }

    #[test]
    fn call_completed_before_the_correction_is_actionable_not_suppressed() {
        // Gemini shape: the whole first reply lands before any correction audio was sent.
        let mut trial = interrupt_trial();
        feed(
            &mut trial,
            &[
                (
                    1000,
                    json!({"type": "response.created", "response": {"id": "a"}}),
                ),
                (1001, tool_done("a", 130., 108.)),
                (1002, usage_done("a", "completed")),
            ],
        );
        assert!(trial.done(), "an actionable call ends the trial");
        let s = summarize(&trial.events);
        assert_eq!((s.before_correction, s.no_tool_call), (1, 0));
        assert_eq!(s.bench.first_try_successes, 0);
    }

    #[test]
    fn call_completed_during_the_correction_and_not_cancelled_is_actionable() {
        let mut trial = interrupt_trial();
        feed(
            &mut trial,
            &[(
                1000,
                json!({"type": "response.created", "response": {"id": "a"}}),
            )],
        );
        trial.correction_started(1500 * MS, 1500);
        feed(
            &mut trial,
            &[
                (1600, tool_done("a", 130., 108.)),
                (1601, usage_done("a", "completed")),
            ],
        );
        assert!(trial.done());
        let s = summarize(&trial.events);
        assert_eq!(
            (s.during_correction, s.before_correction, s.no_tool_call),
            (1, 0, 0)
        );
        assert_eq!(
            trial
                .events
                .iter()
                .filter(|e| e.event == EventKind::CorrectionStarted {})
                .count(),
            1
        );
    }

    #[test]
    fn frame_age_is_labelled_a_lower_bound() {
        let text = summarize(&click_trial(130., 108.).events).to_string();
        assert!(text.contains("frame_age_lb"), "{text}");
        assert!(!text.contains("frame_age "), "{text}");
    }

    fn every_tick(interval_ms: u64) -> FrameCadence {
        FrameCadence {
            interval_ms,
            suppress: false,
        }
    }

    #[test]
    fn suppression_labels_batches_without_changing_baseline_ids() {
        let mut cadence = every_tick(333);
        assert_eq!(cadence.batch_id(255), "ff");
        cadence.suppress = true;
        assert_eq!(
            cadence.batch_id(255),
            "ff-suppress-identical-refresh3-333ms"
        );
    }

    #[test]
    fn mixed_frame_modes_are_labelled_in_replayed_summaries() {
        let mut events = click_trial(130., 108.).events;
        let mut suppressed = events.clone();
        for event in &mut suppressed {
            event.run_id = "ff-suppress-identical-refresh3-333ms-mock-click-0".into();
        }
        events.extend(suppressed);
        assert!(summarize(&events).to_string().contains("frame_mode=mixed"));
    }

    #[tokio::test]
    async fn identical_frames_refresh_and_changes_always_send() {
        let a = image_item("A");
        let copy = a.clone();
        let b = image_item("B");
        let ticks = [&a, &copy, &a, &a, &a, &copy, &a, &b, &a, &copy];
        for suppress in [false, true] {
            let mut feed = FrameFeed::default();
            let mut sent = vec![];
            for (i, image) in ticks.into_iter().enumerate() {
                let id = feed
                    .tick(suppress, image, |item| {
                        sent.push((i, item));
                        std::future::ready(Ok::<_, ()>(()))
                    })
                    .await
                    .unwrap();
                let sent_this_tick = sent.last() == Some(&(i, image));
                assert_eq!(id, sent_this_tick.then_some(sent.len() as u64));
            }
            if suppress {
                assert_eq!(sent, [(0, &a), (3, &a), (6, &a), (7, &b), (8, &a)]);
            } else {
                assert_eq!(sent, ticks.into_iter().enumerate().collect::<Vec<_>>());
            }
        }
    }

    #[tokio::test]
    async fn failed_frame_is_retried_and_new_connection_starts_fresh() {
        let a = image_item("A");
        let b = image_item("B");
        let ok = |_: &Value| std::future::ready(Ok::<_, ()>(()));
        let mut feed = FrameFeed::default();
        assert_eq!(feed.tick(true, &a, ok).await, Ok(Some(1)));
        assert_eq!(
            feed.tick(true, &b, |_| std::future::ready(Err(()))).await,
            Err(())
        );
        assert_eq!(feed.tick(true, &b, ok).await, Ok(Some(2)));
        let mut fresh = FrameFeed::default();
        assert_eq!(fresh.tick(true, &b, ok).await, Ok(Some(1)));
    }

    /// What a local mock provider does: answer `session.update` after `ready_delay`, send each
    /// scripted batch after that many audio appends, and optionally drop the socket.
    struct Plan {
        ready_delay: Duration,
        script: Vec<(usize, Vec<Value>)>,
        drop_after: Option<usize>,
    }

    /// Client messages with arrival times, and when `session.updated` was sent.
    struct Seen {
        ready_at: Instant,
        messages: Vec<(Instant, Value)>,
    }

    impl Seen {
        fn appends(&self) -> Vec<(Instant, Vec<i16>)> {
            self.messages
                .iter()
                .filter(|(_, v)| v["type"] == "input_audio_buffer.append")
                .map(|(t, v)| {
                    let bytes = B64.decode(v["audio"].as_str().unwrap()).unwrap();
                    let pcm = bytes.as_chunks::<2>().0.iter();
                    (*t, pcm.map(|b| i16::from_le_bytes(*b)).collect())
                })
                .collect()
        }
    }

    async fn mock_provider(plan: Plan) -> (Request, tokio::task::JoinHandle<Seen>) {
        mock_provider_after_images(plan, 0).await
    }

    async fn mock_provider_after_images(
        plan: Plan,
        min_images: usize,
    ) -> (Request, tokio::task::JoinHandle<Seen>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("ws://{}/", listener.local_addr().unwrap());
        let request = connect_request(&url, "test-key", &MODELS[1]).unwrap();
        let server = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
            let mut seen = Seen {
                ready_at: Instant::now(),
                messages: vec![],
            };
            let mut script = plan.script.into_iter().peekable();
            let mut appends = 0;
            let mut images = 0;
            while let Some(Ok(msg)) = ws.next().await {
                let Message::Text(text) = msg else { continue };
                let v: Value = serde_json::from_str(&text).unwrap();
                seen.messages.push((Instant::now(), v.clone()));
                if v["type"] == "session.update" {
                    tokio::time::sleep(plan.ready_delay).await;
                    seen.ready_at = Instant::now();
                    let ready = json!({"type": "session.updated"});
                    ws.send(Message::text(ready.to_string())).await.unwrap();
                }
                if v["type"] == "conversation.item.create" {
                    images += 1;
                }
                if v["type"] != "input_audio_buffer.append" {
                    continue;
                }
                appends += 1;
                if plan.drop_after == Some(appends) {
                    return seen; // drops the socket without a close handshake
                }
                if images < min_images {
                    continue;
                }
                while let Some((_, batch)) = script.next_if(|(n, _)| *n <= appends) {
                    for m in batch {
                        ws.send(Message::text(m.to_string())).await.unwrap();
                    }
                }
            }
            seen
        });
        (request, server)
    }

    fn reply(id: &str, x: f64, y: f64) -> Vec<Value> {
        vec![
            json!({"type": "response.created", "response": {"id": id}}),
            tool_done(id, x, y),
            json!({"type": "response.done", "response": {"id": id, "status": "completed"}}),
        ]
    }

    #[tokio::test]
    async fn cli_frame_modes_preserve_audio_and_count_wire_images() {
        let opt_in = [
            "--frame-ms".into(),
            "50".into(),
            "--suppress-identical".into(),
        ];
        for (args, interval_ms, stride, mode) in [
            (&[][..], 1000, 1, "every-tick"),
            (&opt_in[..], 50, 3, "suppress-identical-refresh3"),
        ] {
            let cadence = FrameCadence::from_args(args).unwrap();
            assert_eq!(cadence.interval_ms, interval_ms);
            let plan = Plan {
                ready_delay: Duration::ZERO,
                script: vec![(20, reply("a", 130., 108.))],
                drop_after: None,
            };
            // Wait for a second send even if the mic runs ahead of the frame timer.
            let (request, server) = mock_provider_after_images(plan, 2).await;
            let trial = Trial::new(
                format!("{}-mock-click-0", cadence.batch_id(1)),
                0,
                &CASES[0],
                &MODELS[1],
            );
            let audio = [vec![1234i16; 10 * CHUNK]];
            let trial = run_trial(request, &MODELS[1], trial, &audio, cadence, None).await;
            let seen = server.await.unwrap();
            let chunks = seen.appends();
            assert!(chunks.len() >= 20);
            for (i, (_, pcm)) in chunks.iter().take(20).enumerate() {
                assert_eq!(pcm, &vec![if i < 10 { 0 } else { 1234 }; CHUNK]);
            }
            let images = seen
                .messages
                .iter()
                .filter(|(_, v)| v["type"] == "conversation.item.create")
                .count();
            // The reply can race ticks. Use the number actually processed, independent
            // of elapsed wall time or how many ticks ran while the reply was in flight.
            assert!(images >= 2);
            assert_eq!(images, trial.frame_ticks.div_ceil(stride), "{mode}");
            let summary = summarize(&trial.events);
            assert_eq!(summary.frames, images);
            assert!(summary.to_string().contains(&format!("frame_mode={mode}")));
            assert!(trial.done());
        }
    }

    #[tokio::test]
    async fn delayed_handshake_streams_audio_and_frames_at_real_time_pace() {
        let plan = Plan {
            ready_delay: Duration::from_millis(500),
            script: vec![(15, reply("a", 130., 108.))],
            drop_after: None,
        };
        let (request, server) = mock_provider(plan).await;
        let trial = Trial::new("d".into(), 0, &CASES[0], &MODELS[1]);
        let audio = [vec![1000i16; SAMPLE_RATE / 10]];
        let trial = run_trial(request, &MODELS[1], trial, &audio, every_tick(100), None).await;
        let seen = server.await.unwrap();
        assert!(trial.done());
        let appends = seen.appends();
        let span = appends[14].0 - appends[0].0;
        assert!(span >= Duration::from_millis(200), "15 chunks in {span:?}");
        let early_frames = seen
            .messages
            .iter()
            .filter(|(t, v)| {
                v["type"] == "conversation.item.create"
                    && *t < seen.ready_at + Duration::from_millis(50)
            })
            .count();
        assert!(
            early_frames <= 1,
            "{early_frames} frames in the first 50 ms"
        );
    }

    #[tokio::test]
    async fn correction_starts_a_fixed_delay_after_speech_whatever_the_provider_sends() {
        let case = CASES[5]; // Save, then "No, click Cancel instead."
        let (first, correction) = (vec![1000i16; 2400], vec![2000i16; 2400]);
        let onset = SAMPLE_RATE / 5 + first.len() + SAMPLE_RATE * CORRECTION_DELAY_MS / 1000;
        let plan = Plan {
            ready_delay: Duration::ZERO,
            // An early, empty reply, then the correction's turn and its reply.
            script: vec![
                (
                    1,
                    vec![
                        json!({"type": "response.created", "response": {"id": "a"}}),
                        json!({"type": "response.done", "response": {"id": "a", "status": "cancelled"}}),
                    ],
                ),
                (onset / CHUNK + 15, {
                    let end_ms = onset * 1000 / SAMPLE_RATE + 600;
                    let stop = json!({"type": "input_audio_buffer.speech_stopped", "audio_end_ms": end_ms});
                    [vec![stop], reply("b", 310., 108.)].concat()
                }),
            ],
            drop_after: None,
        };
        let (request, server) = mock_provider(plan).await;
        let trial = Trial::new("c".into(), 0, &case, &MODELS[1]);
        let trial = run_trial(
            request,
            &MODELS[1],
            trial,
            &[first, correction],
            every_tick(1000),
            None,
        )
        .await;
        let appends = server.await.unwrap().appends();
        let first_correction_chunk = appends.iter().position(|(_, pcm)| pcm.contains(&2000));
        assert_eq!(first_correction_chunk, Some(onset / CHUNK));
        let s = summarize(&trial.events);
        assert_eq!((s.bench.first_try_successes, s.before_correction), (1, 0));
        let onsets = trial
            .events
            .iter()
            .filter(|e| e.event == EventKind::CorrectionStarted {});
        assert_eq!(onsets.count(), 1);
    }

    #[tokio::test]
    async fn late_audio_read_while_closing_never_reaches_the_raw_log() {
        let mut batch = reply("a", 130., 108.);
        batch.extend([
            json!({"type": "response.output_audio.delta", "response_id": "a", "delta": "AAAA"}),
            json!({"type": "openrouter.session.cost", "cost_dollars": 0.0042, "duration_ms": 900}),
        ]);
        let plan = Plan {
            ready_delay: Duration::ZERO,
            script: vec![(15, batch)],
            drop_after: None,
        };
        let (request, server) = mock_provider(plan).await;
        let trial = Trial::new("l".into(), 0, &CASES[0], &MODELS[1]);
        let mut raw = Vec::new();
        let audio = [vec![1000i16; 2400]];
        let trial = run_trial(
            request,
            &MODELS[1],
            trial,
            &audio,
            every_tick(1000),
            Some(&mut raw),
        )
        .await;
        server.await.unwrap();
        let raw = String::from_utf8(raw).unwrap();
        assert!(
            raw.contains("openrouter.session.cost"),
            "close drain was logged"
        );
        assert!(!raw.contains("output_audio.delta"), "{raw}");
        assert_eq!(trial.micro_usd(), Some(4200));
    }

    #[tokio::test]
    async fn dropped_connection_keeps_the_trial_and_marks_its_cost_unknown() {
        let plan = Plan {
            ready_delay: Duration::ZERO,
            script: vec![],
            drop_after: Some(10),
        };
        let (request, server) = mock_provider(plan).await;
        let trial = Trial::new("x".into(), 0, &CASES[0], &MODELS[1]);
        let audio = [vec![1000i16; 2400]];
        let trial = run_trial(request, &MODELS[1], trial, &audio, every_tick(1000), None).await;
        server.await.unwrap();
        assert_eq!(trial.micro_usd(), None);
        let s = summarize(&trial.events);
        assert_eq!(
            (
                s.runs,
                s.transport_failed,
                s.unknown_cost_runs,
                s.no_tool_call
            ),
            (1, 1, 1, 1)
        );
        assert!(s.setup.is_some(), "events before the failure are kept");
        assert!(s.to_string().contains("cost=unknown"), "{s}");
    }

    #[tokio::test]
    async fn failed_connect_still_counts_as_a_run() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("ws://{}/", listener.local_addr().unwrap());
        drop(listener);
        let request = connect_request(&url, "test-key", &MODELS[0]).unwrap();
        let trial = Trial::new("f".into(), 0, &CASES[0], &MODELS[0]);
        let audio = [vec![1000i16; 2400]];
        let trial = run_trial(request, &MODELS[0], trial, &audio, every_tick(1000), None).await;
        assert_eq!(trial.micro_usd(), None);
        let s = summarize(&trial.events);
        assert_eq!((s.runs, s.transport_failed, s.unknown_cost_runs), (1, 1, 1));
    }

    #[test]
    fn unknown_trial_cost_makes_the_spend_unknown() {
        assert_eq!(add_spend(Some(5), Some(7)), Some(12));
        assert_eq!(add_spend(Some(5), None), None);
        assert_eq!(add_spend(None, Some(7)), None);
    }

    #[test]
    fn usage_without_cost_report_is_priced_and_no_cost_at_all_is_unknown() {
        let trial = click_trial(130., 108.);
        assert_eq!(trial.micro_usd(), Some(5700));
        let mut silent = Trial::new("s".into(), 0, &CASES[0], &MODELS[1]);
        silent.final_command_started();
        silent.speech_ended(0);
        feed(
            &mut silent,
            &[(
                1,
                json!({"type": "response.created", "response": {"id": "a"}}),
            )],
        );
        assert_eq!(silent.micro_usd(), None);
        assert_eq!(summarize(&silent.events).unknown_cost_runs, 1);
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
                (3, usage_done("a", "completed")),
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
        trial.correction_started(1100 * MS, 1100);
        feed(
            &mut trial,
            &[
                (1200, json!({"type": "input_audio_buffer.speech_started"})),
                (1250, tool_done("a", 130., 108.)),
                (1260, usage_done("a", "cancelled")),
            ],
        );
        assert!(
            !trial.done(),
            "a superseded response does not end the trial"
        );
        trial.speech_ended(2000 * MS);
        feed(
            &mut trial,
            &[
                (
                    2500,
                    json!({"type": "input_audio_buffer.speech_stopped", "audio_end_ms": 2500}),
                ),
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
        assert!(trial.done());
        assert_eq!(
            (s.superseded, s.cancelled, s.bench.first_try_successes),
            (1, 1, 1)
        );
        assert_eq!(s.bench.first_action[1].unwrap().median_ns, 700 * MS);
        assert_eq!(s.arguments_done.unwrap().median_ns, 700 * MS);
        assert_eq!(s.response_done.unwrap().median_ns, 710 * MS);
        assert_eq!(
            trial
                .events
                .iter()
                .filter(|e| matches!(e.event, EventKind::ResponseTiming { .. }))
                .count(),
            1
        );
        assert!(s.verified_effect.unwrap().median_ns >= 710 * MS);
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
                (3, usage_done("a", "completed")),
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

    fn dispatched(trial: &Trial) -> bool {
        trial
            .events
            .iter()
            .any(|e| e.event == EventKind::Dispatched {})
    }

    #[tokio::test]
    async fn late_first_reply_after_correction_onset_is_attributed_by_turn_or_inconclusive() {
        // Save, then "No, click Cancel instead." The first command's reply, bundled with its
        // end of speech, arrives after the correction began but before the correction ends.
        let case = CASES[5];
        let (first, correction) = (vec![1000i16; 2400], vec![2000i16; 4800]);
        let lead = SAMPLE_RATE / 5;
        let onset = lead + first.len() + SAMPLE_RATE * CORRECTION_DELAY_MS / 1000;
        let first_end_ms = ((lead + first.len()) * 1000 / SAMPLE_RATE) as u64;
        // OpenAI reports where the turn ended in the input audio; Gemini via OpenRouter sends null.
        for (audio_end_ms, during, ambiguous) in
            [(json!(first_end_ms + 500), 1, 0), (Value::Null, 0, 1)]
        {
            let mut bundle = vec![json!({"type": "input_audio_buffer.speech_stopped",
                                         "audio_end_ms": audio_end_ms})];
            bundle.extend(reply("a", 130., 108.)); // Save
            let plan = Plan {
                ready_delay: Duration::ZERO,
                script: vec![(onset / CHUNK + 2, bundle)],
                drop_after: None,
            };
            let (request, server) = mock_provider(plan).await;
            let trial = Trial::new("late".into(), 0, &case, &MODELS[1]);
            let audio = [first.clone(), correction.clone()];
            let trial = run_trial(request, &MODELS[1], trial, &audio, every_tick(1000), None).await;
            server.await.unwrap();
            let s = summarize(&trial.events);
            assert!(trial.done(), "{audio_end_ms}");
            assert_eq!(
                (
                    s.during_correction,
                    s.ambiguous_turn,
                    s.wrong_target,
                    s.bench.first_try_successes
                ),
                (during, ambiguous, 0, 0),
                "{audio_end_ms}"
            );
            assert!(!dispatched(&trial));
        }
    }

    #[test]
    fn responses_not_completed_are_never_dispatched_or_counted_as_stale_calls() {
        let save =
            json!({"kind": "click", "at": {"x": 130, "y": 108}, "button": "left", "count": 1});
        for status in ["cancelled", "incomplete", "failed"] {
            let (trial, s) =
                score_click_response_with_status(&[burst_done("a", json!([save]))], status);
            assert_eq!(
                (s.bench.first_try_successes, s.not_completed),
                (0, 1),
                "{status}"
            );
            assert!(!dispatched(&trial), "{status}");
        }
        // A cancelled first-command reply is not something a live client would have run.
        let mut trial = interrupt_trial();
        feed(
            &mut trial,
            &[
                (
                    1000,
                    json!({"type": "response.created", "response": {"id": "a"}}),
                ),
                (1001, tool_done("a", 130., 108.)),
                (1002, usage_done("a", "cancelled")),
            ],
        );
        let s = summarize(&trial.events);
        assert_eq!(
            (s.before_correction, s.during_correction, s.not_completed),
            (0, 0, 1)
        );
        assert!(!trial.done(), "the correction can still be answered");
    }

    #[test]
    fn extra_actionable_response_after_a_correct_click_revokes_first_try_success() {
        let mut trial = click_trial(130., 108.);
        feed(
            &mut trial,
            &[
                (
                    2600,
                    json!({"type": "response.created", "response": {"id": "b"}}),
                ),
                (2700, tool_done("b", 490., 108.)), // Delete
                (2710, usage_done("b", "completed")),
            ],
        );
        let s = summarize(&trial.events);
        assert_eq!((s.bench.first_try_successes, s.extra_action), (0, 1));
    }

    #[test]
    fn cost_is_final_only_when_reported_with_no_response_open() {
        let cost =
            json!({"type": "openrouter.session.cost", "cost_dollars": 0.004, "duration_ms": 9});
        let created = |id: &str| json!({"type": "response.created", "response": {"id": id}});
        let done = |id: &str| json!({"type": "response.done", "response": {"id": id, "status": "completed"}});
        let first = || {
            let mut trial = Trial::new("k".into(), 0, &CASES[0], &MODELS[1]);
            trial.final_command_started();
            trial.speech_ended(0);
            feed(
                &mut trial,
                &[
                    (1, created("a")),
                    (2, tool_done("a", 130., 108.)),
                    (3, done("a")),
                ],
            );
            trial
        };
        let mut open = first();
        feed(&mut open, &[(4, cost.clone()), (5, created("b"))]);
        assert!(!open.done(), "the trial waits for the open response");
        open.finish(6 * MS);
        let s = summarize(&open.events);
        assert_eq!(
            (open.micro_usd(), s.unknown_cost_runs, s.response_open),
            (None, 1, 1)
        );
        assert_eq!(
            s.bench.first_try_successes, 0,
            "an open response may still act"
        );

        let mut stale = first();
        feed(
            &mut stale,
            &[(4, cost.clone()), (5, created("b")), (6, done("b"))],
        );
        stale.finish(7 * MS);
        assert_eq!(stale.micro_usd(), None);
        assert_eq!(summarize(&stale.events).unknown_cost_runs, 1);

        let mut ok = first();
        feed(&mut ok, &[(4, cost)]);
        ok.finish(5 * MS);
        let s = summarize(&ok.events);
        assert_eq!(
            (ok.micro_usd(), s.micro_usd, s.unknown_cost_runs),
            (Some(4000), 4000, 0)
        );
    }
}
