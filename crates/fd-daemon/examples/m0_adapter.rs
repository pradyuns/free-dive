//! CHA-10 candidate adapter (Adapter B) for the CHA-9 controlled Mac session.
//! Protocol: `macos/SESSION.md`. Settings and procedure: `docs/m0/CHA-10-protocol.md`.
//! Reads one observation per stdin line and writes at most one reply line per token.
//! Nothing but replies goes to stdout. Configuration and keys come from the environment.
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
#[path = "m0/stops.rs"]
mod stops;
use fd_daemon::bench::{ActionKind, BenchEvent, EventKind, FailureCode, UsageCall};
use fd_daemon::prefill::{Provider, StreamState, usd_to_micros};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::cell::{Cell, RefCell};
use std::collections::{HashSet, VecDeque};
use std::process::ExitCode;
use std::time::{Duration, Instant};
use stops::{Reason, Stop};
use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncWrite, AsyncWriteExt};

/// Covers transcription and the vision call. The host gives up at 15 s.
const DEADLINE: Duration = Duration::from_secs(12);
const MAX_REPLY_BYTES: usize = 4096;
const MAX_TOKENS: u32 = 1024;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(dead_code)] // Every CHA-9 field is parsed so that any other field is rejected.
struct Observation {
    token: String,
    run_id: String,
    task: String,
    frame_id: u64,
    state_id: i64,
    width: f64,
    height: f64,
    png: String,
    cursor: Cursor,
    instruction: Option<String>,
    audio: Option<Audio>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(dead_code)]
struct Cursor {
    x: f64,
    y: f64,
    t_ns: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(dead_code)]
struct Audio {
    rate: f64,
    t_ns: u64,
    mono_f32le: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Direction {
    Left,
    Right,
    Up,
    Down,
}

/// The three reply shapes the host accepts, in logical points for clicks.
#[derive(Debug, Clone, PartialEq)]
enum Action {
    Click { x: f64, y: f64 },
    Arrow(Direction),
    Edit { field: u32, value: String },
}

trait Backend {
    fn label(&self) -> String;
    fn model(&self) -> &str;
    /// Streams one Messages call. Errors land in `StreamState::error`.
    async fn vision(&self, body: &Value, start: Instant) -> StreamState;
    /// One transcription: HTTP success and the decoded reply (`Null` if unreadable).
    async fn transcribe(&self, wav: &[u8]) -> (bool, Value);
}

/// Pixel size from the PNG header. Scaling is never guessed from the logical size.
fn png_size(b64: &str) -> Option<(u32, u32)> {
    let bytes = B64.decode(b64).ok()?;
    if bytes.get(..16)? != b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR" {
        return None;
    }
    let w = u32::from_be_bytes(bytes.get(16..20)?.try_into().ok()?);
    let h = u32::from_be_bytes(bytes.get(20..24)?.try_into().ok()?);
    (w > 0 && h > 0).then_some((w, h))
}

/// Mono Float32 samples as 16-bit PCM WAV, the format CHA-7 sent to transcription.
fn wav(audio: &Audio) -> Option<Vec<u8>> {
    let raw = B64.decode(&audio.mono_f32le).ok()?;
    if raw.is_empty() || raw.len() % 4 != 0 || !(8_000.0..=192_000.0).contains(&audio.rate) {
        return None;
    }
    let rate = audio.rate as u32;
    let data = (raw.len() / 2) as u32;
    let mut out = Vec::with_capacity(44 + data as usize);
    out.extend(b"RIFF");
    out.extend((36 + data).to_le_bytes());
    out.extend(b"WAVEfmt \x10\0\0\0\x01\0\x01\0");
    out.extend(rate.to_le_bytes());
    out.extend((rate * 2).to_le_bytes());
    out.extend(b"\x02\0\x10\0data");
    out.extend(data.to_le_bytes());
    for &s in raw.as_chunks::<4>().0 {
        let s = f32::from_le_bytes(s);
        out.extend(((s.clamp(-1.0, 1.0) * 32767.0) as i16).to_le_bytes());
    }
    Some(out)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ClickArgs {
    x: f64,
    y: f64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ArrowArgs {
    direction: Direction,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EditArgs {
    field: u32,
    value: String,
}

/// Exactly one complete, valid tool call, or no action. Clicks must land inside the image.
fn decide(out: &StreamState, png: (u32, u32), logical: (f64, f64)) -> Result<Action, FailureCode> {
    if out.error.is_some() || !out.finished() {
        return Err(FailureCode::IncompleteResponse);
    }
    let invalid = |_| FailureCode::InvalidToolCall;
    let args = out.tool_args.as_str();
    match (out.tool_calls, out.tool_name.as_deref()) {
        (1, Some("click")) => {
            let ClickArgs { x, y } = serde_json::from_str(args).map_err(invalid)?;
            let (w, h) = (f64::from(png.0), f64::from(png.1));
            if !((0.0..=w).contains(&x) && (0.0..=h).contains(&y)) {
                return Err(FailureCode::InvalidToolCall);
            }
            Ok(Action::Click {
                x: x * logical.0 / w,
                y: y * logical.1 / h,
            })
        }
        (1, Some("arrow")) => {
            let ArrowArgs { direction } = serde_json::from_str(args).map_err(invalid)?;
            Ok(Action::Arrow(direction))
        }
        (1, Some("edit")) => {
            let EditArgs { field, value } = serde_json::from_str(args).map_err(invalid)?;
            Ok(Action::Edit { field, value })
        }
        _ => Err(FailureCode::InvalidToolCall),
    }
}

/// One reply line within the host's 4096-byte limit, newline included, or nothing.
fn reply_line(token: &str, action: &Action) -> Option<String> {
    let v = match action {
        Action::Click { x, y } => json!({"token": token, "action": "click", "x": x, "y": y}),
        Action::Arrow(d) => json!({"token": token, "action": "arrow", "direction": d}),
        Action::Edit { field, value } => {
            json!({"token": token, "action": "edit", "field": field, "value": value})
        }
    };
    let line = format!("{v}\n");
    (line.len() <= MAX_REPLY_BYTES).then_some(line)
}

impl Action {
    fn kind(&self) -> ActionKind {
        match self {
            Self::Click { .. } => ActionKind::Click,
            Self::Arrow(_) => ActionKind::Shortcut,
            Self::Edit { .. } => ActionKind::TypeText,
        }
    }

    /// For the model's view of this run's earlier actions, with clicks scaled back to the
    /// screenshot pixels the model works in (pixels per logical point on each axis).
    fn describe(&self, (sx, sy): (f64, f64)) -> String {
        match self {
            Self::Click { x, y } => format!("clicked ({:.0}, {:.0})", x * sx, y * sy),
            Self::Arrow(d) => format!("pressed the {d:?} arrow").to_lowercase(),
            Self::Edit { field, value } => format!("set field {field} to {value:?}"),
        }
    }
}

fn system_prompt((w, h): (u32, u32)) -> String {
    format!(
        "You operate a synthetic Mac test window through tools. The screenshot is {w}x{h} pixels; give \
         click coordinates in those pixels from the top left. Call exactly one tool per turn: click a \
         control, press one arrow key on the 2048 board, or edit one form field (fields are numbered \
         from 0 at the top). Make one change per turn; you get a new screenshot after each. Copy the \
         requested values exactly; in spoken requests, words like plus, at, dot, dash and hash stand \
         for symbols. To finish a form, click its action button once every field matches; some forms \
         need a review click before the final button. If the person corrects themselves, follow only \
         the correction. If the request is unclear, or the right outcome is to do nothing, call no \
         tool."
    )
}

fn request_body(
    model: &str,
    png: (u32, u32),
    instruction: &str,
    history: &[String],
    png_b64: &str,
) -> Value {
    let done = if history.is_empty() {
        "none".into()
    } else {
        history.join("; ")
    };
    // Matches CHA-7: thinking off for latency. Sonnet 5.5 rejects `disabled`.
    let thinking = if model.starts_with("claude-sonnet-5-5") {
        "between_tools"
    } else {
        "disabled"
    };
    let schema = |props: Value, required: &[&str]| json!({"type": "object", "properties": props, "required": required, "additionalProperties": false});
    json!({
        "model": model,
        "max_tokens": MAX_TOKENS,
        "stream": true,
        "system": system_prompt(png),
        "tools": [
            {"name": "click", "description": "Left single-click at a point in screenshot pixels.",
             "input_schema": schema(json!({"x": {"type": "number"}, "y": {"type": "number"}}), &["x", "y"])},
            {"name": "arrow", "description": "Press one arrow key.",
             "input_schema": schema(json!({"direction": {"type": "string", "enum": ["left", "right", "up", "down"]}}), &["direction"])},
            {"name": "edit", "description": "Replace the whole text of one form field.",
             "input_schema": schema(json!({"field": {"type": "integer", "minimum": 0}, "value": {"type": "string"}}), &["field", "value"])},
        ],
        "tool_choice": {"type": "auto"},
        "thinking": {"type": thinking},
        "output_config": {"effort": "low"},
        "messages": [{"role": "user", "content": [
            {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": png_b64}},
            {"type": "text", "text": format!("Request: {instruction}\nActions already taken for this request: {done}")},
        ]}],
    })
}

/// Events for one observation, on the host clock: its `cursor.t_ns` plus adapter time
/// since the line was read. That understates host time by the encode and pipe delay.
struct Sink {
    base: u64,
    start: Instant,
    events: RefCell<Vec<(u64, EventKind)>>,
    /// A paid call that has started and not yet recorded its usage.
    in_flight: Cell<Option<UsageCall>>,
    stop: Cell<Option<Reason>>,
}

impl Sink {
    fn push(&self, event: EventKind) {
        self.at(self.start.elapsed().as_nanos() as u64, event);
    }
    fn at(&self, elapsed_ns: u64, event: EventKind) {
        self.events
            .borrow_mut()
            .push((self.base + elapsed_ns, event));
    }
    fn usage(
        &self,
        call: UsageCall,
        input: Option<u64>,
        output: Option<u64>,
        cache: [Option<u64>; 2],
        cost: Option<u64>,
    ) {
        self.push(EventKind::Usage {
            call,
            input_tokens: input,
            output_tokens: output,
            cache_write_tokens: cache[0],
            cache_read_tokens: cache[1],
            cost_micro_usd: cost,
        });
        self.in_flight.set(None);
    }
    fn fail(&self, reason: FailureCode) {
        self.push(EventKind::StepFailed { reason });
    }
}

#[derive(Default)]
struct Outcome {
    /// Set when this observation brought a new instruction (text or transcript).
    instruction: Option<String>,
    action: Option<Action>,
    /// PNG pixels per logical point for this observation, per axis.
    scale: (f64, f64),
}

/// History is per `run_id`: the current request and the actions already sent for it.
#[derive(Default)]
struct Run {
    id: String,
    instruction: Option<String>,
    history: Vec<String>,
    /// `state_id` of the observation that the last history entry answered.
    acted_on: Option<i64>,
}

async fn handle<B: Backend>(
    b: &B,
    run: &Run,
    spend_stop: Option<Reason>,
    obs: &Observation,
    sink: &Sink,
) -> Outcome {
    let fail = |reason| {
        sink.fail(reason);
        Outcome::default()
    };
    let block = |reason| {
        sink.stop.set(Some(reason));
        fail(FailureCode::SafetyBlocked)
    };
    let Some(png) = png_size(&obs.png) else {
        return block(Reason::InvalidPng);
    };
    let (sx, sy) = (f64::from(png.0) / obs.width, f64::from(png.1) / obs.height);
    if !(sx.is_finite() && sx > 0.0 && (sx - sy).abs() < 0.01) {
        return block(Reason::InvalidScale);
    }
    if let Some(reason) = spend_stop {
        return block(reason);
    }
    let new = match (&obs.instruction, &obs.audio) {
        (Some(text), None) => Some(text.clone()),
        (None, Some(audio)) => {
            let Some(wav) = wav(audio) else {
                return block(Reason::InvalidAudio);
            };
            sink.in_flight.set(Some(UsageCall::Stt));
            let (ok, v) = b.transcribe(&wav).await;
            let n = |key: &str| v["usage"][key].as_u64();
            let cost = v["usage"]["cost"]
                .as_number()
                .and_then(|c| usd_to_micros(&c.to_string()));
            sink.usage(
                UsageCall::Stt,
                n("input_tokens"),
                n("output_tokens"),
                [None, None],
                cost,
            );
            match v["text"].as_str().filter(|t| ok && !t.trim().is_empty()) {
                Some(text) => Some(text.to_owned()),
                None => return fail(FailureCode::IncompleteResponse),
            }
        }
        _ => None,
    };
    let Some(instruction) = new.as_deref().or(run.instruction.as_deref()) else {
        return block(Reason::MissingInstruction);
    };
    let history = if new.is_some() && new != run.instruction {
        &[][..]
    } else {
        &run.history[..]
    };
    let body = request_body(b.model(), png, instruction, history, &obs.png);
    sink.in_flight.set(Some(UsageCall::Complete));
    let out = b.vision(&body, sink.start).await;
    if let Some(t) = out.first_token_ns {
        sink.at(t, EventKind::FirstToken {});
    }
    let u = &out.usage;
    sink.usage(
        UsageCall::Complete,
        u.input,
        u.output,
        [u.cache_write, u.cache_read],
        u.cost_micro_usd,
    );
    match decide(&out, png, (obs.width, obs.height)) {
        Ok(action) => Outcome {
            instruction: new,
            action: Some(action),
            scale: (sx, sy),
        },
        Err(reason) => {
            sink.fail(reason);
            Outcome {
                instruction: new,
                ..Outcome::default()
            }
        }
    }
}

async fn serve<B: Backend>(
    backend: &B,
    budget_micro_usd: u64,
    deadline: Duration,
    input: impl AsyncBufRead + Unpin,
    mut output: impl AsyncWrite + Unpin,
    trace: &mut impl std::io::Write,
    mut record_stop: impl FnMut(Stop),
) -> std::io::Result<()> {
    let task = format!("m0:{}", backend.label());
    let (mut spent, mut unknown) = (0u64, false);
    let mut seen = HashSet::new();
    let mut run = Run::default();
    let mut lines = input.lines();
    let mut next = lines.next_line().await?;
    while let Some(line) = next.take() {
        let Ok(obs) = serde_json::from_str::<Observation>(&line) else {
            eprintln!("rejected an observation outside the CHA-9 schema");
            next = lines.next_line().await?;
            continue;
        };
        // One reply per token, ever.
        if !seen.insert(obs.token.clone()) {
            next = lines.next_line().await?;
            continue;
        }
        if run.id != obs.run_id {
            run = Run {
                id: obs.run_id.clone(),
                ..Run::default()
            };
        }
        // CHA-9 sends the same state_id again only to retry an action that changed nothing.
        if run.acted_on.take() == Some(obs.state_id)
            && let Some(last) = run.history.last_mut()
        {
            last.push_str(" with no visible effect");
        }
        let sink = Sink {
            base: obs.cursor.t_ns,
            start: Instant::now(),
            events: RefCell::default(),
            in_flight: Cell::new(None),
            stop: Cell::new(None),
        };
        let spend_stop = if unknown {
            Some(Reason::UnknownCost)
        } else if spent >= budget_micro_usd {
            Some(Reason::BudgetReached)
        } else {
            None
        };
        // A newer observation, or the host closing, abandons this one: its late result
        // is dropped with the future and can never answer the newer token.
        let mut newer = None;
        let outcome = tokio::select! {
            done = tokio::time::timeout(deadline, handle(backend, &run, spend_stop, &obs, &sink)) => done.ok(),
            line = lines.next_line() => {
                newer = Some(line?);
                None
            }
        };
        if let Some(call) = sink.in_flight.take() {
            sink.usage(call, None, None, [None, None], None);
        }
        match outcome {
            None => sink.fail(FailureCode::IncompleteResponse),
            Some(Outcome {
                instruction,
                action,
                scale,
            }) => {
                if let Some(i) = instruction.filter(|i| run.instruction.as_ref() != Some(i)) {
                    run.instruction = Some(i);
                    run.history.clear();
                }
                match action.as_ref().and_then(|a| reply_line(&obs.token, a)) {
                    Some(reply) => {
                        output.write_all(reply.as_bytes()).await?;
                        output.flush().await?;
                        let action = action.expect("a reply has an action");
                        sink.push(EventKind::ToolValidated {
                            action: action.kind(),
                        });
                        run.history.push(action.describe(scale));
                        run.acted_on = Some(obs.state_id);
                    }
                    None if action.is_some() => sink.fail(FailureCode::InvalidToolCall),
                    None => {}
                }
            }
        }
        for (t_ns, event) in sink.events.into_inner() {
            if let EventKind::Usage { cost_micro_usd, .. } = event {
                match cost_micro_usd {
                    Some(c) => spent = spent.saturating_add(c),
                    None => unknown = true,
                }
            }
            if matches!(
                event,
                EventKind::StepFailed {
                    reason: FailureCode::SafetyBlocked
                }
            ) && let Some(reason) = sink.stop.take()
            {
                record_stop(Stop {
                    run_id: obs.run_id.clone(),
                    frame_id: obs.frame_id,
                    t_ns,
                    reason,
                });
            }
            let row = BenchEvent {
                run_id: obs.run_id.clone(),
                seed: 0, // The adapter never sees the seed. Join with the host trace on run_id.
                task: task.clone(),
                step: 0,
                attempt: 0,
                frame_id: Some(obs.frame_id),
                t_ns,
                event,
            };
            writeln!(
                trace,
                "{}",
                serde_json::to_string(&row).expect("events serialize")
            )?;
        }
        trace.flush()?;
        next = match newer {
            Some(line) => line,
            None => lines.next_line().await?,
        };
    }
    Ok(())
}

/// Anthropic stream for one tool call, as the API sends it. Used by the mock backend.
fn sse_tool(name: &str, args: &Value, stop: &str) -> String {
    let events = [
        json!({"type": "message_start", "message": {"usage": {"input_tokens": 0, "output_tokens": 0,
            "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}}}),
        json!({"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "name": name}}),
        json!({"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": args.to_string()}}),
        json!({"type": "message_delta", "delta": {"stop_reason": stop}, "usage": {"output_tokens": 0}}),
    ];
    events.iter().map(|e| format!("data: {e}\n\n")).collect()
}

/// Offline backend: scripted replies, no network. With `endless`, it answers every
/// call with a left arrow, which can never reach a commitment or a Touch ID prompt.
#[derive(Default)]
struct Mock {
    vision: RefCell<VecDeque<(Duration, String)>>,
    stt: RefCell<VecDeque<(bool, Value)>>,
    bodies: RefCell<Vec<Value>>,
    wavs: RefCell<Vec<Vec<u8>>>,
    endless: bool,
}

impl Backend for Mock {
    fn label(&self) -> String {
        "mock".into()
    }

    fn model(&self) -> &str {
        "claude-haiku-5-5"
    }

    async fn vision(&self, body: &Value, start: Instant) -> StreamState {
        self.bodies.borrow_mut().push(body.clone());
        let (delay, sse) = self.vision.borrow_mut().pop_front().unwrap_or_else(|| {
            let sse = if self.endless {
                sse_tool("arrow", &json!({"direction": "left"}), "tool_use")
            } else {
                String::new()
            };
            (Duration::ZERO, sse)
        });
        tokio::time::sleep(delay).await;
        let mut out = StreamState::default();
        let provider = Provider::Anthropic {
            model: "claude-haiku-5-5".into(),
        };
        out.push(&provider, sse.as_bytes(), start.elapsed().as_nanos() as u64);
        out
    }

    async fn transcribe(&self, wav: &[u8]) -> (bool, Value) {
        self.wavs.borrow_mut().push(wav.to_vec());
        self.stt.borrow_mut().pop_front().unwrap_or_else(|| {
            let text = if self.endless { "mock transcript" } else { "" };
            (true, json!({"text": text, "usage": {"cost": 0}}))
        })
    }
}

/// Claude Messages for vision and OpenRouter for transcription, as in CHA-7.
struct Live {
    http: reqwest::Client,
    model: String,
    key: String,
    /// Transcription model, OpenRouter provider tag and key.
    stt: (String, String, String),
}

impl Backend for Live {
    fn label(&self) -> String {
        format!("anthropic/{}+stt:{}@{}", self.model, self.stt.0, self.stt.1)
    }

    fn model(&self) -> &str {
        &self.model
    }

    async fn vision(&self, body: &Value, start: Instant) -> StreamState {
        let provider = Provider::Anthropic {
            model: self.model.clone(),
        };
        let mut out = StreamState::default();
        let sent = self
            .http
            .post("https://api.anthropic.com/v1/messages")
            .header("x-api-key", &self.key)
            .header("anthropic-version", "2023-06-01")
            .json(body)
            .send()
            .await;
        let mut resp = match sent {
            Ok(r) if r.status().is_success() => r,
            Ok(r) => {
                out.error = Some(format!("HTTP {}", r.status()));
                return out;
            }
            Err(e) => {
                out.error = Some(e.to_string());
                return out;
            }
        };
        loop {
            match resp.chunk().await {
                Ok(Some(chunk)) => out.push(&provider, &chunk, start.elapsed().as_nanos() as u64),
                Ok(None) => break,
                Err(e) => {
                    out.error = Some(e.to_string());
                    break;
                }
            }
        }
        out
    }

    async fn transcribe(&self, wav: &[u8]) -> (bool, Value) {
        let (model, endpoint, key) = &self.stt;
        let body = json!({"model": model, "language": "en",
            "input_audio": {"data": B64.encode(wav), "format": "wav"},
            "provider": {"order": [endpoint], "allow_fallbacks": false}});
        let sent = self
            .http
            .post("https://openrouter.ai/api/v1/audio/transcriptions")
            .bearer_auth(key)
            .json(&body)
            .send()
            .await;
        match sent {
            Ok(r) => (
                r.status().is_success(),
                r.json().await.unwrap_or(Value::Null),
            ),
            Err(_) => (false, Value::Null),
        }
    }
}

fn env(key: &str) -> Result<String, String> {
    std::env::var(key).map_err(|_| format!("{key} is not set"))
}

fn live() -> Result<(Live, u64), String> {
    let spec = env("FD_M0_PROVIDER")?;
    let Provider::Anthropic { model } = Provider::parse(&spec)? else {
        return Err(format!("unsupported provider {spec}"));
    };
    let budget = env("FD_M0_BUDGET_MICRO_USD")?
        .parse()
        .map_err(|_| "FD_M0_BUDGET_MICRO_USD must be an integer")?;
    let stt = env("FD_M0_STT")?;
    let (stt_model, endpoint) = stt.split_once('@').ok_or("FD_M0_STT must be MODEL@TAG")?;
    let http = reqwest::Client::builder()
        .timeout(DEADLINE)
        .build()
        .map_err(|e| e.to_string())?;
    let stt = (
        stt_model.into(),
        endpoint.into(),
        env("OPENROUTER_API_KEY")?,
    );
    let key = env("ANTHROPIC_API_KEY")?;
    Ok((
        Live {
            http,
            model,
            key,
            stt,
        },
        budget,
    ))
}

/// Any configuration error exits before the first reply, so the host fails closed.
#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    let mock = env("FD_M0_PROVIDER").as_deref() == Ok("mock");
    let config = if mock { Ok(None) } else { live().map(Some) };
    let trace = env("FD_M0_TRACE").and_then(|path| {
        // A new file per batch, so traces from different batches are never mixed.
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .map(|trace| (trace, stops::path(&path)))
            .map_err(|e| format!("{path}: {e}"))
    });
    let (config, (mut trace, path)) = match (config, trace) {
        (Ok(c), Ok(t)) => (c, t),
        (Err(e), _) | (_, Err(e)) => {
            eprintln!("m0_adapter: {e}");
            return ExitCode::FAILURE;
        }
    };
    let input = tokio::io::BufReader::new(tokio::io::stdin());
    let output = tokio::io::stdout();
    // Diagnostics are best effort. Never overwrite a file or interrupt a batch.
    let mut sidecar = std::fs::File::create_new(path).ok();
    let record = |stop: Stop| {
        use std::io::Write;
        if let Some(file) = &mut sidecar
            && writeln!(file, "{}", serde_json::to_string(&stop).unwrap()).is_err()
        {
            sidecar = None;
        }
    };
    let served = match config {
        None => {
            let mock = Mock {
                endless: true,
                ..Mock::default()
            };
            serve(&mock, u64::MAX, DEADLINE, input, output, &mut trace, record).await
        }
        Some((live, budget)) => {
            serve(&live, budget, DEADLINE, input, output, &mut trace, record).await
        }
    };
    match served {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("m0_adapter: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{BufReader, DuplexStream, Lines, ReadHalf, WriteHalf};

    const QUICK: Duration = Duration::from_millis(150);

    fn png(w: u32, h: u32) -> String {
        let mut b = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
        b.extend(w.to_be_bytes());
        b.extend(h.to_be_bytes());
        b.extend([8, 6, 0, 0, 0, 0, 0, 0, 0]);
        B64.encode(b)
    }

    fn obs(token: &str, run: &str, extra: Value) -> String {
        let mut v = json!({"token": token, "run_id": run, "task": "grounding", "frame_id": 7,
            "state_id": 0, "width": 864, "height": 566, "png": png(1728, 1132),
            "cursor": {"x": 0.0, "y": 0.0, "t_ns": 1_000_000}, "instruction": "Click Isle"});
        for (k, val) in extra.as_object().unwrap() {
            if val.is_null() {
                v.as_object_mut().unwrap().remove(k);
            } else {
                v[k] = val.clone();
            }
        }
        v.to_string()
    }

    fn audio() -> Value {
        let samples: Vec<u8> = [0.0f32, 0.5, -0.5, 1.0]
            .iter()
            .flat_map(|s| s.to_le_bytes())
            .collect();
        json!({"rate": 16000.0, "t_ns": 5, "mono_f32le": B64.encode(samples)})
    }

    fn reply(m: &Mock, name: &str, args: Value) {
        m.vision
            .borrow_mut()
            .push_back((Duration::ZERO, sse_tool(name, &args, "tool_use")));
    }

    fn raw(m: &Mock, delay: Duration, sse: String) {
        m.vision.borrow_mut().push_back((delay, sse));
    }

    struct Host {
        tx: WriteHalf<DuplexStream>,
        rx: Lines<BufReader<ReadHalf<DuplexStream>>>,
    }

    impl Host {
        async fn send(&mut self, line: &str) {
            self.tx
                .write_all(format!("{line}\n").as_bytes())
                .await
                .unwrap();
        }
        async fn reply(&mut self, wait: Duration) -> Option<Value> {
            let line = tokio::time::timeout(wait, self.rx.next_line())
                .await
                .ok()?
                .unwrap()?;
            Some(serde_json::from_str(&line).expect("stdout holds only JSON replies"))
        }
    }

    async fn session<F: AsyncFnOnce(Host)>(
        m: &Mock,
        budget: u64,
        deadline: Duration,
        script: F,
    ) -> Vec<BenchEvent> {
        with_stops(m, budget, deadline, script).await.0
    }

    async fn with_stops<F: AsyncFnOnce(Host)>(
        m: &Mock,
        budget: u64,
        deadline: Duration,
        script: F,
    ) -> (Vec<BenchEvent>, Vec<Stop>) {
        let mut stops = Vec::new();
        let (adapter, host) = tokio::io::duplex(1 << 22);
        let (ar, aw) = tokio::io::split(adapter);
        let (hr, hw) = tokio::io::split(host);
        let host = Host {
            tx: hw,
            rx: BufReader::new(hr).lines(),
        };
        let mut trace = Vec::new();
        let (served, ()) = tokio::join!(
            serve(
                m,
                budget,
                deadline,
                BufReader::new(ar),
                aw,
                &mut trace,
                |stop| stops.push(stop)
            ),
            script(host)
        );
        served.unwrap();
        let rows = fd_daemon::bench::parse_jsonl(std::str::from_utf8(&trace).unwrap())
            .expect("trace is CHA-4 JSONL");
        for stop in &stops {
            assert!(
                rows.iter().any(|row| {
                    row.run_id == stop.run_id
                        && row.frame_id == Some(stop.frame_id)
                        && row.t_ns == stop.t_ns
                        && matches!(
                            row.event,
                            EventKind::StepFailed {
                                reason: FailureCode::SafetyBlocked
                            }
                        )
                }),
                "stop evidence must identify its safety-blocked trace row"
            );
        }
        (rows, stops)
    }

    fn failures(trace: &[BenchEvent]) -> Vec<FailureCode> {
        trace
            .iter()
            .filter_map(|e| match e.event {
                EventKind::StepFailed { reason } => Some(reason),
                _ => None,
            })
            .collect()
    }

    fn costs(trace: &[BenchEvent]) -> Vec<(UsageCall, Option<u64>)> {
        trace
            .iter()
            .filter_map(|e| match e.event {
                EventKind::Usage {
                    call,
                    cost_micro_usd,
                    ..
                } => Some((call, cost_micro_usd)),
                _ => None,
            })
            .collect()
    }

    #[tokio::test]
    async fn each_reply_shape_echoes_the_current_token_with_exact_keys() {
        let m = Mock::default();
        reply(&m, "click", json!({"x": 924, "y": 422}));
        reply(&m, "arrow", json!({"direction": "left"}));
        reply(
            &m,
            "edit",
            json!({"field": 1, "value": "Sample 8488 is ready."}),
        );
        let trace = session(&m, u64::MAX, DEADLINE, async |mut h: Host| {
            h.send(&obs("t1", "r1", json!({}))).await;
            assert_eq!(h.reply(QUICK * 10).await, Some(json!({"token": "t1", "action": "click", "x": 462.0, "y": 211.0})));
            h.send(&obs("t2", "r1", json!({}))).await;
            assert_eq!(h.reply(QUICK * 10).await, Some(json!({"token": "t2", "action": "arrow", "direction": "left"})));
            h.send(&obs("t3", "r1", json!({}))).await;
            assert_eq!(h.reply(QUICK * 10).await, Some(json!({"token": "t3", "action": "edit", "field": 1, "value": "Sample 8488 is ready."})));
        }).await;
        let kinds: Vec<_> = trace
            .iter()
            .filter_map(|e| match e.event {
                EventKind::ToolValidated { action } => Some(action),
                _ => None,
            })
            .collect();
        assert_eq!(
            kinds,
            [
                ActionKind::Click,
                ActionKind::Shortcut,
                ActionKind::TypeText
            ]
        );
        assert!(trace.iter().all(|e| e.run_id == "r1"
            && e.frame_id == Some(7)
            && e.task == "m0:mock"
            && e.t_ns >= 1_000_000));
        assert_eq!(costs(&trace), [(UsageCall::Complete, Some(0)); 3]);
    }

    #[test]
    fn clicks_scale_from_png_pixels_to_logical_points_and_stay_inside() {
        let click = |x: f64, y: f64| {
            let mut out = StreamState::default();
            let p = Provider::Anthropic {
                model: "claude-haiku-5-5".into(),
            };
            out.push(
                &p,
                sse_tool("click", &json!({"x": x, "y": y}), "tool_use").as_bytes(),
                0,
            );
            decide(&out, (1728, 1132), (864.0, 566.0))
        };
        assert_eq!(
            click(1728.0, 1132.0),
            Ok(Action::Click { x: 864.0, y: 566.0 })
        );
        assert_eq!(click(1729.0, 10.0), Err(FailureCode::InvalidToolCall));
        assert_eq!(click(-1.0, 10.0), Err(FailureCode::InvalidToolCall));
        assert_eq!(png_size(&png(1728, 1132)), Some((1728, 1132)));
        assert_eq!(png_size(&B64.encode(b"GIF89a.................")), None);
    }

    #[tokio::test]
    async fn invalid_png_and_scale_make_no_calls() {
        let m = Mock::default();
        let (trace, stops) = with_stops(&m, u64::MAX, DEADLINE, async |mut h: Host| {
            h.send(&obs("t1", "r1", json!({"png": png(1728, 1728)})))
                .await;
            assert_eq!(h.reply(QUICK).await, None);
            h.send(&obs("t2", "r1", json!({"png": "bad"}))).await;
            assert_eq!(h.reply(QUICK).await, None);
        })
        .await;
        assert!(m.bodies.borrow().is_empty());
        assert_eq!(failures(&trace), [FailureCode::SafetyBlocked; 2]);
        assert_eq!(stops[0].reason, Reason::InvalidScale);
        assert_eq!(stops[1].reason, Reason::InvalidPng);
        assert_eq!(stops[1].t_ns, trace[1].t_ns);
    }

    #[tokio::test]
    async fn oversized_reply_is_never_written() {
        let m = Mock::default();
        reply(
            &m,
            "edit",
            json!({"field": 0, "value": "x".repeat(MAX_REPLY_BYTES)}),
        );
        let trace = session(&m, u64::MAX, DEADLINE, async |mut h: Host| {
            h.send(&obs("t1", "r1", json!({}))).await;
            assert_eq!(h.reply(QUICK).await, None);
        })
        .await;
        assert_eq!(failures(&trace), [FailureCode::InvalidToolCall]);
        let edit = Action::Edit {
            field: 0,
            value: "é".repeat(2000),
        };
        assert!(
            reply_line("t", &edit).is_some_and(|l| l.len() <= MAX_REPLY_BYTES && l.ends_with('\n'))
        );
    }

    #[tokio::test]
    async fn deadline_abandons_the_call_and_keeps_its_cost_unknown() {
        let m = Mock::default();
        raw(
            &m,
            Duration::from_millis(400),
            sse_tool("arrow", &json!({"direction": "up"}), "tool_use"),
        );
        let trace = session(
            &m,
            u64::MAX,
            Duration::from_millis(50),
            async |mut h: Host| {
                h.send(&obs("t1", "r1", json!({}))).await;
                assert_eq!(h.reply(Duration::from_millis(600)).await, None);
            },
        )
        .await;
        assert_eq!(costs(&trace), [(UsageCall::Complete, None)]);
        assert_eq!(failures(&trace), [FailureCode::IncompleteResponse]);
    }

    #[tokio::test]
    async fn a_newer_observation_cancels_the_pending_one_and_its_late_reply_is_never_written() {
        let m = Mock::default();
        raw(
            &m,
            Duration::from_millis(300),
            sse_tool("arrow", &json!({"direction": "up"}), "tool_use"),
        );
        reply(&m, "arrow", json!({"direction": "down"}));
        let trace = session(&m, u64::MAX, DEADLINE, async |mut h: Host| {
            h.send(&obs("old", "r1", json!({}))).await;
            tokio::time::sleep(Duration::from_millis(50)).await;
            h.send(&obs("new", "r2", json!({}))).await;
            // The abandoned call's cost is unknown, so paid calls stop: nothing answers either token.
            assert_eq!(h.reply(Duration::from_millis(600)).await, None);
        })
        .await;
        let old: Vec<_> = trace
            .iter()
            .filter(|e| e.run_id == "r1")
            .map(|e| e.event.clone())
            .collect();
        assert!(old.contains(&EventKind::StepFailed {
            reason: FailureCode::IncompleteResponse
        }));
        assert!(old.iter().any(|e| matches!(
            e,
            EventKind::Usage {
                cost_micro_usd: None,
                ..
            }
        )));
        assert!(
            !old.iter()
                .any(|e| matches!(e, EventKind::ToolValidated { .. }))
        );
        let new: Vec<_> = trace
            .iter()
            .filter(|e| e.run_id == "r2")
            .map(|e| e.event.clone())
            .collect();
        assert_eq!(
            new,
            [EventKind::StepFailed {
                reason: FailureCode::SafetyBlocked
            }]
        );
        assert_eq!(m.bodies.borrow().len(), 1);
    }

    #[tokio::test]
    async fn history_and_instruction_are_scoped_to_one_run_id() {
        let m = Mock::default();
        reply(&m, "click", json!({"x": 100, "y": 100}));
        reply(&m, "edit", json!({"field": 0, "value": "a"}));
        let trace = session(&m, u64::MAX, DEADLINE, async |mut h: Host| {
            h.send(&obs(
                "t1",
                "r1",
                json!({"instruction": "Send email. Recipient = a"}),
            ))
            .await;
            assert!(h.reply(QUICK * 10).await.is_some());
            h.send(&obs(
                "t2",
                "r1",
                json!({"instruction": null, "state_id": 1}),
            ))
            .await;
            assert!(h.reply(QUICK * 10).await.is_some());
            h.send(&obs("t3", "r2", json!({"instruction": null}))).await;
            assert_eq!(h.reply(QUICK).await, None);
        })
        .await;
        let texts: Vec<String> = m
            .bodies
            .borrow()
            .iter()
            .map(|b| {
                b["messages"][0]["content"][1]["text"]
                    .as_str()
                    .unwrap()
                    .to_owned()
            })
            .collect();
        assert_eq!(
            texts.len(),
            2,
            "a new run without an instruction makes no call"
        );
        assert!(texts[0].contains("Send email. Recipient = a") && texts[0].contains("none"));
        assert!(
            texts[1].contains("Send email. Recipient = a")
                && texts[1].contains("clicked (100, 100)")
        );
        assert_eq!(failures(&trace), [FailureCode::SafetyBlocked]);
    }

    /// The history part of each request the model received, in order.
    fn done(m: &Mock) -> Vec<String> {
        m.bodies
            .borrow()
            .iter()
            .map(|b| {
                let text = b["messages"][0]["content"][1]["text"].as_str().unwrap();
                let (_, done) = text
                    .split_once("Actions already taken for this request: ")
                    .unwrap();
                done.to_owned()
            })
            .collect()
    }

    #[tokio::test]
    async fn history_gives_clicks_in_the_screenshot_pixels_the_model_uses() {
        let m = Mock::default();
        reply(&m, "click", json!({"x": 924, "y": 422}));
        reply(&m, "arrow", json!({"direction": "left"}));
        session(&m, u64::MAX, DEADLINE, async |mut h: Host| {
            h.send(&obs("t1", "r1", json!({}))).await;
            assert!(h.reply(QUICK * 10).await.is_some());
            h.send(&obs("t2", "r1", json!({"state_id": 1}))).await;
            assert!(h.reply(QUICK * 10).await.is_some());
        })
        .await;
        assert_eq!(done(&m), ["none", "clicked (924, 422)"]);
    }

    #[tokio::test]
    async fn a_click_the_host_retries_on_an_unchanged_state_is_never_listed_as_taken() {
        let m = Mock::default();
        reply(&m, "click", json!({"x": 10, "y": 10}));
        reply(&m, "click", json!({"x": 924, "y": 422}));
        reply(&m, "arrow", json!({"direction": "left"}));
        session(&m, u64::MAX, DEADLINE, async |mut h: Host| {
            // CHA-9 re-observes the same state_id only to retry a miss it never dispatched.
            for (token, state) in [("t1", 0), ("t2", 0), ("t3", 1)] {
                h.send(&obs(token, "r1", json!({"state_id": state}))).await;
                assert!(h.reply(QUICK * 10).await.is_some());
            }
        })
        .await;
        assert_eq!(
            done(&m),
            [
                "none",
                "clicked (10, 10) with no visible effect",
                "clicked (10, 10) with no visible effect; clicked (924, 422)",
            ]
        );
    }

    #[tokio::test]
    async fn a_duplicate_token_never_gets_a_second_reply() {
        let m = Mock::default();
        reply(&m, "arrow", json!({"direction": "left"}));
        reply(&m, "arrow", json!({"direction": "left"}));
        session(&m, u64::MAX, DEADLINE, async |mut h: Host| {
            let line = obs("t1", "r1", json!({}));
            h.send(&line).await;
            assert!(h.reply(QUICK * 10).await.is_some());
            h.send(&line).await;
            assert_eq!(h.reply(QUICK).await, None);
        })
        .await;
        assert_eq!(m.bodies.borrow().len(), 1);
    }

    #[tokio::test]
    async fn provider_errors_and_malformed_output_never_become_an_action() {
        use FailureCode::*;
        let click = sse_tool("click", &json!({"x": 1, "y": 1}), "tool_use");
        let cases = [
            (
                "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\"}}\n\n"
                    .to_owned(),
                IncompleteResponse,
            ),
            (
                click.replace(
                    "\"stop_reason\":\"tool_use\"",
                    "\"stop_reason\":\"max_tokens\"",
                ),
                IncompleteResponse,
            ),
            (
                click.rsplit_once("data:").unwrap().0.to_owned(),
                IncompleteResponse,
            ),
            (click.repeat(2), InvalidToolCall),
            (
                sse_tool("type_text", &json!({"text": "x"}), "tool_use"),
                InvalidToolCall,
            ),
            (
                sse_tool(
                    "click",
                    &json!({"x": 1, "y": 1, "button": "right"}),
                    "tool_use",
                ),
                InvalidToolCall,
            ),
            (
                sse_tool("edit", &json!({"field": true, "value": "x"}), "tool_use"),
                InvalidToolCall,
            ),
            (
                sse_tool("arrow", &json!({"direction": "sideways"}), "tool_use"),
                InvalidToolCall,
            ),
        ];
        for (i, (sse, want)) in cases.into_iter().enumerate() {
            let m = Mock::default();
            raw(&m, Duration::ZERO, sse);
            let trace = session(&m, u64::MAX, DEADLINE, async |mut h: Host| {
                h.send(&obs("t1", "r1", json!({}))).await;
                assert_eq!(h.reply(QUICK).await, None, "case {i}");
            })
            .await;
            assert_eq!(failures(&trace), [want], "case {i}");
            assert_eq!(
                costs(&trace).len(),
                1,
                "case {i}: every call leaves one usage event"
            );
        }
    }

    #[tokio::test]
    async fn spoken_correction_reaches_the_model_whole_and_no_tool_means_no_reply() {
        let m = Mock::default();
        let script = "Send to Sam … actually, keep it as a draft.";
        m.stt
            .borrow_mut()
            .push_back((true, json!({"text": script, "usage": {"cost": 0.000111}})));
        let text_only = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}}}\n\n\
            data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":8}}\n\n";
        raw(&m, Duration::ZERO, text_only.into());
        let trace = session(&m, u64::MAX, DEADLINE, async |mut h: Host| {
            h.send(&obs(
                "t1",
                "r1",
                json!({"instruction": null, "audio": audio(), "task": "mail"}),
            ))
            .await;
            assert_eq!(h.reply(QUICK).await, None);
        })
        .await;
        let body = &m.bodies.borrow()[0];
        assert!(
            body["messages"][0]["content"][1]["text"]
                .as_str()
                .unwrap()
                .contains(script)
        );
        let wav = &m.wavs.borrow()[0];
        assert_eq!(
            (&wav[..4], &wav[24..28]),
            (&b"RIFF"[..], &16000u32.to_le_bytes()[..])
        );
        assert_eq!(
            costs(&trace),
            [(UsageCall::Stt, Some(111)), (UsageCall::Complete, Some(5))]
        );
        assert_eq!(failures(&trace), [FailureCode::InvalidToolCall]);
    }

    #[tokio::test]
    async fn answer_key_fields_and_ambiguous_input_are_rejected_before_any_call() {
        let m = Mock::default();
        session(&m, u64::MAX, DEADLINE, async |mut h: Host| {
            for extra in [
                json!({"targets": [{"id": "Isle"}]}),
                json!({"expected": "Isle"}),
                json!({"legalMoves": ["left"]}),
                json!({"audio": audio()}),
            ] {
                h.send(&obs("t", "r1", extra)).await;
                assert_eq!(h.reply(QUICK).await, None);
            }
        })
        .await;
        assert!(m.bodies.borrow().is_empty() && m.wavs.borrow().is_empty());
    }

    #[tokio::test]
    async fn paid_calls_stop_after_an_unknown_cost_or_at_the_budget() {
        let m = Mock::default();
        let click = sse_tool("click", &json!({"x": 1, "y": 1}), "tool_use");
        raw(
            &m,
            Duration::ZERO,
            click.replace("\"usage\":{\"output_tokens\":0}", "\"usage\":{}"),
        );
        reply(&m, "click", json!({"x": 1, "y": 1}));
        let (trace, stops) = with_stops(&m, u64::MAX, DEADLINE, async |mut h: Host| {
            h.send(&obs("t1", "r1", json!({}))).await;
            assert!(h.reply(QUICK * 10).await.is_some());
            h.send(&obs("t2", "r1", json!({}))).await;
            assert_eq!(h.reply(QUICK).await, None);
            h.send(&obs("t3", "r2", json!({"png":"bad"}))).await;
            assert_eq!(h.reply(QUICK).await, None);
            h.send(&obs("t4", "r2", json!({}))).await;
            assert_eq!(h.reply(QUICK).await, None);
        })
        .await;
        assert_eq!(stops[0].reason, Reason::UnknownCost);
        assert_eq!(stops[1].reason, Reason::InvalidPng);
        assert_eq!(stops[2].reason, Reason::UnknownCost);
        assert_eq!(m.bodies.borrow().len(), 1);
        assert_eq!(costs(&trace), [(UsageCall::Complete, None)]);
        assert_eq!(failures(&trace), [FailureCode::SafetyBlocked; 3]);

        let m = Mock::default();
        reply(&m, "click", json!({"x": 1, "y": 1}));
        let (trace, stops) = with_stops(&m, 0, DEADLINE, async |mut h: Host| {
            h.send(&obs("t1", "r1", json!({}))).await;
            assert_eq!(h.reply(QUICK).await, None);
        })
        .await;
        assert!(m.bodies.borrow().is_empty());
        assert!(costs(&trace).is_empty());
        assert_eq!(stops[0].reason, Reason::BudgetReached);
    }

    #[tokio::test]
    async fn known_spend_at_cap_blocks_the_next_run() {
        let m = Mock::default();
        let click = sse_tool("click", &json!({"x": 1, "y": 1}), "tool_use");
        raw(
            &m,
            Duration::ZERO,
            click.replace("\"input_tokens\":0", "\"input_tokens\":10"),
        );
        let (trace, stops) = with_stops(&m, 1, DEADLINE, async |mut h: Host| {
            h.send(&obs("t1", "r1", json!({}))).await;
            assert!(h.reply(QUICK * 10).await.is_some());
            h.send(&obs("t2", "r2", json!({}))).await;
            assert_eq!(h.reply(QUICK).await, None);
        })
        .await;
        assert_eq!(costs(&trace), [(UsageCall::Complete, Some(1))]);
        assert_eq!(m.bodies.borrow().len(), 1);
        assert_eq!(stops[0].reason, Reason::BudgetReached);
        assert_eq!(stops[0].run_id, "r2");
    }

    #[test]
    fn request_carries_only_the_frame_the_request_and_this_runs_actions() {
        let body = request_body(
            "claude-haiku-5-5",
            (1728, 1132),
            "Click Isle",
            &["pressed left".into()],
            "AAAA",
        );
        assert_eq!(body["thinking"]["type"], "disabled");
        assert_eq!(body["messages"][0]["content"][0]["source"]["data"], "AAAA");
        assert!(body["system"].as_str().unwrap().contains("1728x1132"));
        // The reserved correction script's expected outcome must not be taught by the prompt.
        assert!(!body["system"].as_str().unwrap().contains("draft"));
        let names: Vec<_> = body["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["name"].as_str().unwrap())
            .collect();
        assert_eq!(names, ["click", "arrow", "edit"]);
        assert_eq!(body["messages"].as_array().unwrap().len(), 1);
    }
}
