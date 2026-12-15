//! Adapter B on Claude Haiku 5.5: a redacted frame and a final transcript from a separate
//! speech-to-text step go in; validated ink and action events come out. This is the
//! provisional M0 pick and may change after the CHA-10 go/no-go.
//!
//! `ClaudeSession` does no I/O, so recorded or synthetic streams drive it offline.
//! `ClaudeClient` adds the HTTP calls.
//!
//! Host contract, provisional until the native host confirms it:
//! - The overview JPEG has one pixel per logical point: exactly `bounds.width` by
//!   `bounds.height` pixels. The host resamples the capture before `push_frame`. Anything
//!   else is refused at `begin_turn`, such as the Mac bench's 1024 px overview of an
//!   864-point region. A Retina display is fine once the host has resampled.
//! - The provider must take that image unresized: at most 2576 px per edge and 4784
//!   28 px patches. A 2560x1440-point display fits; 2560x1600 does not and is refused.
//! - Each `Proposal` names the frame and policy generation its turn was built on. A newer
//!   frame under the same policy does not discard a turn. Before dispatch, the host drops
//!   proposals from an older generation and revalidates each target against its latest frame.

use crate::{
    DESKTOP_TOOLS, ModelSession, ModelSessionError, VisionSttConfig, decode_ink_tool_call, valid_id,
};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use fd_protocol::actions::{ActionStep, SpeculativeActionBurst};
use fd_protocol::driver::CaptureFramePacket;
use fd_protocol::geometry::{LogicalPoint, LogicalRect};
use fd_protocol::models::{ModelAdapterKind, ModelOutputEvent};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashSet};
use std::sync::{LazyLock, Mutex};
use std::time::Duration;

pub const HAIKU_5_5: &str = "claude-haiku-5-5";
// CHA-7 measured Haiku 5.5 with this version; moving to a newer one is a separate change.
const API_VERSION: &str = "2023-06-01";
const MAX_TOKENS: u32 = 2048;
const CACHE_TTL_SECS: u32 = 300;
// Haiku 5.5 bills every token of a request at 5x once its prompt passes this length.
const LONG_PROMPT_TOKENS: u64 = 100_000;

// `check_frame_size` enforces the one-pixel-per-point mapping this prompt states.
const SYSTEM_PROMPT: &str = "You operate a Mac desktop for the user through tools. You never \
speak: reply only with tool calls and no text. Each user turn has a screenshot of one display, \
that display's logical bounds and a transcript of what the user said. Screenshot pixel (px, py) \
is the logical point (x + px, y + py), where x and y are the display origin. \
execute_action_burst takes global logical points; ink tools take thousandths of the screenshot. \
If the request is unclear or no tool fits, call no tool.";

// Haiku 5.5 is on the high-resolution vision tier. The provider downscales a larger image,
// which would break the pixel-to-point mapping, so such frames are refused instead.
const MAX_IMAGE_EDGE_PX: u32 = 2576;
const MAX_IMAGE_PATCHES: u32 = 4784;

/// Pixel size from the first JPEG start-of-frame header.
fn jpeg_size(jpeg: &[u8]) -> Option<(u32, u32)> {
    let mut i = 2;
    if !jpeg.starts_with(&[0xFF, 0xD8]) {
        return None;
    }
    while let Some(seg) = jpeg.get(i..i + 9) {
        if seg[0] != 0xFF {
            return None;
        }
        // SOF0-SOF15, except DHT (C4), JPG (C8) and DAC (CC), which share the range.
        if matches!(seg[1], 0xC0..=0xCF) && !matches!(seg[1], 0xC4 | 0xC8 | 0xCC) {
            let h = u16::from_be_bytes([seg[5], seg[6]]);
            let w = u16::from_be_bytes([seg[7], seg[8]]);
            return Some((w.into(), h.into()));
        }
        i += 2 + usize::from(u16::from_be_bytes([seg[2], seg[3]]));
    }
    None
}

/// The overview must be one pixel per logical point and small enough to reach the model
/// unresized, or its coordinates would not map back to the display.
fn check_frame_size(frame: &CaptureFramePacket) -> Result<(), ModelSessionError> {
    let b = frame.display.bounds;
    let Some((w, h)) = jpeg_size(&frame.overview_jpeg) else {
        return Err(ModelSessionError::Capability(
            "overview is not a readable JPEG".into(),
        ));
    };
    if f64::from(w) != b.width || f64::from(h) != b.height {
        return Err(ModelSessionError::Capability(format!(
            "overview is {w}x{h} px but the display is {}x{} points",
            b.width, b.height
        )));
    }
    let (pw, ph) = (w.div_ceil(28), h.div_ceil(28));
    if pw * 28 > MAX_IMAGE_EDGE_PX || ph * 28 > MAX_IMAGE_EDGE_PX || pw * ph > MAX_IMAGE_PATCHES {
        return Err(ModelSessionError::Capability(format!(
            "a {w}x{h} overview would be downscaled by the provider"
        )));
    }
    Ok(())
}

/// The Anthropic key. Read only from `ANTHROPIC_API_KEY` and never printed.
pub struct ApiKey(String);

impl ApiKey {
    pub fn from_env() -> Result<Self, ModelSessionError> {
        std::env::var("ANTHROPIC_API_KEY")
            .ok()
            .filter(|k| !k.is_empty() && reqwest::header::HeaderValue::from_str(k).is_ok())
            .map(Self)
            .ok_or_else(|| ModelSessionError::MissingCredentials("anthropic".into()))
    }
}

impl std::fmt::Debug for ApiKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ApiKey(<redacted>)")
    }
}

/// Token counts and list-price cost of one request attempt, discarded attempts included.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Usage {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_write_tokens: u64,
    pub cache_read_tokens: u64,
    pub cost_micro_usd: u64,
    /// False when the stream ended before the final usage arrived. Output tokens are only
    /// reported at the end, so the cost is then a lower bound.
    pub final_usage: bool,
}

impl Usage {
    fn prompt_tokens(&self) -> u64 {
        self.input_tokens + self.cache_write_tokens + self.cache_read_tokens
    }

    /// Prices at Haiku 5.5 list rates, rounded to the nearest micro-USD.
    fn priced(mut self) -> Self {
        // Micro-USD per million tokens: input, output, 5-minute cache write, cache read.
        let rates: [u64; 4] = if self.prompt_tokens() > LONG_PROMPT_TOKENS {
            [500_000, 2_500_000, 625_000, 50_000]
        } else {
            [100_000, 500_000, 125_000, 10_000]
        };
        let tokens = [
            self.input_tokens,
            self.output_tokens,
            self.cache_write_tokens,
            self.cache_read_tokens,
        ];
        let total: u64 = tokens.iter().zip(rates).map(|(t, r)| t * r).sum();
        self.cost_micro_usd = (total + 500_000) / 1_000_000;
        self
    }
}

static ANTHROPIC_TOOLS: LazyLock<Vec<Value>> = LazyLock::new(|| {
    DESKTOP_TOOLS
        .as_array()
        .expect("tool declarations are an array")
        .iter()
        .map(|t| json!({"name": t["name"], "description": t["description"], "input_schema": t["parameters"]}))
        .collect()
});

/// Checks the endpoint and settings before the first command. `model` is the
/// `GET /v1/models/{id}` response.
pub fn validate_startup(config: &VisionSttConfig, model: &Value) -> Result<(), ModelSessionError> {
    let fail = |why: String| Err(ModelSessionError::Capability(why));
    let supported = |path: &[&str]| {
        path.iter().fold(&model["capabilities"], |v, k| &v[*k])["supported"] == true
    };
    if config.vision_model_id != HAIKU_5_5 || model["id"] != HAIKU_5_5 {
        return fail(format!("only {HAIKU_5_5} has a price table"));
    }
    if !config.vision_base_url.starts_with("https://") {
        return fail("the base URL must use https".into());
    }
    if !supported(&["image_input"]) {
        return fail("no image input".into());
    }
    if !supported(&["thinking", "types", "disabled"]) || !supported(&["effort", "low"]) {
        return fail("thinking cannot be disabled at low effort".into());
    }
    // Half the window leaves room for the turn that crosses the renewal point.
    let half_window = model["max_input_tokens"].as_u64().unwrap_or(0) / 2;
    if !(1..=half_window).contains(&config.renew_at_input_tokens) {
        return fail(format!("renew_at_input_tokens must be 1..={half_window}"));
    }
    if !matches!(config.prompt_cache_ttl_secs, 0 | CACHE_TTL_SECS) {
        return fail("prompt_cache_ttl_secs must be 0 or 300".into());
    }
    for tool in ANTHROPIC_TOOLS.iter() {
        let named = tool["name"].as_str().is_some_and(|n| valid_id(n, 64));
        if !named || tool["input_schema"]["type"] != "object" || !tool["description"].is_string() {
            return fail(format!("malformed tool declaration {}", tool["name"]));
        }
    }
    Ok(())
}

#[derive(Debug)]
enum Block {
    Text(String),
    ToolUse {
        id: String,
        name: String,
        json: String,
    },
    /// Audio or any other block type we did not ask for. Its tokens are still billed.
    Dropped,
}

/// One streamed attempt at a turn's request.
#[derive(Debug, Default)]
struct Stream {
    pending: Vec<u8>,
    /// Each block and whether `content_block_stop` closed it. An unclosed block may have
    /// lost content.
    blocks: BTreeMap<u64, (Block, bool)>,
    usage: Usage,
    stop_reason: Option<String>,
    started: bool,
    complete: bool,
    /// Set at the first terminal event, `message_stop` or `error`. Nothing after it is read,
    /// so a chunk boundary after it cannot change the turn.
    ended: bool,
    error: Option<String>,
}

impl Stream {
    fn push(&mut self, bytes: &[u8]) {
        self.pending.extend_from_slice(bytes);
        while !self.ended
            && let Some(end) = self.pending.iter().position(|&b| b == b'\n')
        {
            let line: Vec<u8> = self.pending.drain(..=end).collect();
            let Ok(line) = std::str::from_utf8(&line) else {
                self.malformed("stream is not UTF-8");
                continue;
            };
            let Some(data) = line.trim_end().strip_prefix("data:") else {
                continue; // `event:` names, comments and blank separators
            };
            match serde_json::from_str::<Value>(data.trim()) {
                Ok(event) => self.event(&event),
                // A lost delta could change tool arguments and still leave valid JSON.
                Err(_) => self.malformed("unparseable stream event"),
            }
        }
        if self.ended {
            self.pending.clear();
        }
    }

    /// The turn is rejected at `finish`. Reading goes on so the usage stays accurate.
    fn malformed(&mut self, why: &str) {
        self.error.get_or_insert_with(|| why.into());
    }

    fn event(&mut self, e: &Value) {
        let index = e["index"].as_u64();
        let text = |v: &Value| v.as_str().unwrap_or_default().to_owned();
        // An event without a string type is malformed, not an unknown type.
        let Some(kind) = e["type"].as_str() else {
            return self.malformed("event without a type");
        };
        let content = kind.starts_with("content_block_");
        if (content || matches!(kind, "message_delta" | "message_stop")) && !self.started {
            self.malformed("event before message_start");
        }
        // `message_delta` closes the content, so a block event after it is out of order.
        if content && self.usage.final_usage {
            return self.malformed("content after message_delta");
        }
        match kind {
            "message_start" if self.started => self.malformed("second message_start"),
            "message_start" => {
                self.started = true;
                self.add_usage(&e["message"]["usage"]);
            }
            "content_block_start" => {
                let b = &e["content_block"];
                let block = match (b["type"].as_str(), b["id"].as_str(), b["name"].as_str()) {
                    (Some("text"), ..) => Block::Text(String::new()),
                    // Arguments arrive only as deltas; any inline would go unread.
                    (Some("tool_use"), Some(id), Some(name))
                        if !id.is_empty() && b["input"] == json!({}) =>
                    {
                        Block::ToolUse {
                            id: id.into(),
                            name: name.into(),
                            json: String::new(),
                        }
                    }
                    (Some("tool_use"), ..) => {
                        return self
                            .malformed("tool call without a string id and name or empty input");
                    }
                    _ => Block::Dropped,
                };
                // Indices count up from 0: a repeat would replace a block, a gap means a lost one.
                match index {
                    Some(i) if i == self.blocks.len() as u64 => {
                        self.blocks.insert(i, (block, false));
                    }
                    _ => self.malformed("content block out of order"),
                }
            }
            "content_block_delta" => {
                let delta = &e["delta"];
                let open = index.and_then(|i| self.blocks.get_mut(&i)).filter(|b| !b.1);
                // A missing or non-string piece would otherwise read as empty text.
                let read = match (open, delta["type"].as_str()) {
                    (Some((Block::Text(t), _)), Some("text_delta")) => {
                        delta["text"].as_str().map(|p| t.push_str(p)).is_some()
                    }
                    (Some((Block::ToolUse { json, .. }, _)), Some("input_json_delta")) => {
                        delta["partial_json"]
                            .as_str()
                            .map(|p| json.push_str(p))
                            .is_some()
                    }
                    (Some((Block::Dropped, _)), _) => true,
                    _ => false,
                };
                if !read {
                    self.malformed("delta for no open block of its type");
                }
            }
            "content_block_stop" => match index.and_then(|i| self.blocks.get_mut(&i)) {
                Some((_, done)) if !*done => *done = true,
                _ => self.malformed("stop for no open block"),
            },
            "message_delta" => {
                // There may be several; one without a stop reason keeps the earlier one.
                match (&e["delta"]["stop_reason"], &self.stop_reason) {
                    (Value::Null, _) => {}
                    (Value::String(new), Some(old)) if new != old => {
                        self.malformed("conflicting stop reasons");
                    }
                    (Value::String(new), _) => self.stop_reason = Some(new.clone()),
                    _ => self.malformed("stop reason is not a string"),
                }
                self.add_usage(&e["usage"]);
                self.usage.final_usage = true;
            }
            "message_stop" => {
                self.complete = true;
                self.ended = true;
            }
            "error" => {
                let err = &e["error"];
                let why = format!("{}: {}", text(&err["type"]), text(&err["message"]));
                self.error.get_or_insert(why);
                self.ended = true;
            }
            // A content-level event we don't know could change a block.
            _ if content || index.is_some() => self.malformed("unknown content event"),
            // Pings, and event types added to the API later outside the content.
            _ => {}
        }
    }

    /// Counts are cumulative, so a later value replaces an earlier one.
    fn add_usage(&mut self, u: &Value) {
        let usage = &mut self.usage;
        for (field, key) in [
            (&mut usage.input_tokens, "input_tokens"),
            (&mut usage.output_tokens, "output_tokens"),
            (&mut usage.cache_write_tokens, "cache_creation_input_tokens"),
            (&mut usage.cache_read_tokens, "cache_read_input_tokens"),
        ] {
            if let Some(n) = u[key].as_u64() {
                *field = n;
            }
        }
        self.usage = self.usage.priced();
    }
}

/// The result the model sees for a call dropped before the host received it.
const CANCELLED: &str = "not run: cancelled before execution";

/// A model output and the observation it was proposed against.
#[derive(Debug, Clone, PartialEq)]
pub struct Proposal {
    /// The tool call it came from, for `report_tool_result`. `None` for ignored text.
    pub tool_use_id: Option<String>,
    /// The frame the turn was built on. A newer frame under the same policy does not discard
    /// the turn, so the host revalidates targets against its latest frame before dispatch.
    pub source_frame_id: u64,
    /// The policy generation of that frame. A newer generation may reuse a frame id, so the
    /// host identifies the observation by both and drops proposals from an older generation.
    pub policy_generation: u64,
    pub event: ModelOutputEvent,
}

struct Turn {
    id: u64,
    body: Value,
    user: Value,
    frame_id: u64,
    policy_generation: u64,
    display: LogicalRect,
    stream: Stream,
}

/// One silent assistant conversation. A turn is one final transcript plus the latest frame.
pub struct ClaudeSession {
    model: String,
    renew_at_input_tokens: u64,
    cache: bool,
    goal: Option<String>,
    history: Vec<Value>,
    /// `tool_result` blocks owed for the last assistant message, in call order.
    open_results: Vec<(String, Value)>,
    dispatched: HashSet<String>,
    frame: Option<CaptureFramePacket>,
    policy_generation: u64,
    turn: Option<Turn>,
    turns_started: u64,
    last_prompt_tokens: u64,
    /// Finished outputs the host has not drained yet.
    proposals: Vec<Proposal>,
    usage: Vec<Usage>,
}

impl ClaudeSession {
    pub fn new(config: &VisionSttConfig) -> Self {
        Self {
            model: config.vision_model_id.clone(),
            renew_at_input_tokens: config.renew_at_input_tokens,
            cache: config.prompt_cache_ttl_secs == CACHE_TTL_SECS,
            goal: None,
            history: Vec::new(),
            open_results: Vec::new(),
            dispatched: HashSet::new(),
            frame: None,
            policy_generation: 0,
            turn: None,
            turns_started: 0,
            last_prompt_tokens: 0,
            proposals: Vec::new(),
            usage: Vec::new(),
        }
    }

    /// The host's statement of the active goal: the only context a renewed session keeps.
    pub fn set_goal(&mut self, goal: Option<String>) {
        self.goal = goal;
    }

    /// Builds the request for a final transcript against the latest frame, superseding any
    /// unfinished turn. Returns the turn id and the streaming request body.
    pub fn begin_turn(
        &mut self,
        final_transcript: &str,
    ) -> Result<(u64, Value), ModelSessionError> {
        self.interrupt();
        let frame = self
            .frame
            .as_ref()
            .ok_or(ModelSessionError::Stale("frame"))?;
        check_frame_size(frame)?;
        if self.last_prompt_tokens >= self.renew_at_input_tokens {
            // Tool results can carry approval details, so only the goal crosses over.
            self.history.clear();
            self.open_results.clear();
            self.last_prompt_tokens = 0;
        }
        let mut content: Vec<Value> = self.open_results.iter().map(|(_, r)| r.clone()).collect();
        if let (true, Some(goal)) = (self.history.is_empty(), &self.goal) {
            content.push(json!({"type": "text", "text": format!("Active goal: {goal}")}));
        }
        let b = frame.display.bounds;
        // The API rejects rather than resizes the image if the check above ever drifts.
        content.push(json!({"type": "image", "source": {
            "type": "base64", "media_type": "image/jpeg", "data": B64.encode(&frame.overview_jpeg)},
            "transformations": {"oversized_image": "error"}}));
        content.push(json!({"type": "text", "text": format!(
            "Display logical bounds: x={} y={} width={} height={}.\nUser said: {final_transcript}",
            b.x, b.y, b.width, b.height)}));
        let user = json!({"role": "user", "content": content});
        let mut messages = self.history.clone();
        messages.push(user.clone());
        if self.cache {
            // Moves forward each turn, so the previous turn's prefix is read from cache.
            let content = messages
                .last_mut()
                .and_then(|m| m["content"].as_array_mut());
            if let Some(last) = content.and_then(|c| c.last_mut()) {
                last["cache_control"] = json!({"type": "ephemeral"});
            }
        }
        let body = json!({
            "model": self.model,
            "max_tokens": MAX_TOKENS,
            "stream": true,
            "system": SYSTEM_PROMPT,
            "tools": *ANTHROPIC_TOOLS,
            "tool_choice": {"type": "auto"},
            "thinking": {"type": "disabled"},
            "output_config": {"effort": "low"},
            "messages": messages,
        });
        self.turns_started += 1;
        self.turn = Some(Turn {
            id: self.turns_started,
            body: body.clone(),
            user,
            frame_id: frame.frame_id,
            policy_generation: frame.policy_generation,
            display: b,
            stream: Stream::default(),
        });
        Ok((self.turns_started, body))
    }

    fn turn_mut(&mut self, turn_id: u64) -> Result<&mut Turn, ModelSessionError> {
        self.turn
            .as_mut()
            .filter(|t| t.id == turn_id)
            .ok_or(ModelSessionError::Stale("turn"))
    }

    /// Returns true once the attempt has ended at `message_stop` or a stream `error`. Bytes
    /// after that, in the same chunk or a later one, are never read. Then call `finish`, or
    /// `reconnect` if the message did not complete.
    pub fn feed(&mut self, turn_id: u64, bytes: &[u8]) -> Result<bool, ModelSessionError> {
        let stream = &mut self.turn_mut(turn_id)?.stream;
        stream.push(bytes);
        Ok(stream.ended)
    }

    /// After a dropped stream: `None` if the message had already completed (call `finish`),
    /// else the same body to resend. Nothing from the dropped attempt is ever dispatched.
    pub fn reconnect(&mut self, turn_id: u64) -> Result<Option<Value>, ModelSessionError> {
        let turn = self.turn_mut(turn_id)?;
        if turn.stream.complete {
            return Ok(None);
        }
        let dropped = std::mem::take(&mut turn.stream);
        let body = turn.body.clone();
        self.record(dropped.usage);
        Ok(Some(body))
    }

    /// Drops the unfinished turn and every undrained output (bursts, recalls, ink, chatter)
    /// on barge-in, cancellation, a new command or a policy change. The model is told those
    /// calls never ran. Usage records are kept.
    pub fn interrupt(&mut self) {
        if let Some(turn) = self.turn.take() {
            self.record(turn.stream.usage);
        }
        for id in self.proposals.drain(..).filter_map(|p| p.tool_use_id) {
            if let Some((_, r)) = self.open_results.iter_mut().find(|(i, _)| *i == id) {
                r["content"] = json!(CANCELLED);
                r["is_error"] = json!(true);
            }
        }
    }

    /// Ends the turn. Outputs are queued only for a complete, well-formed message built
    /// under the current policy generation, and each tool-use id at most once per session.
    /// A newer frame under the same policy does not discard them; see `Proposal`.
    pub fn finish(&mut self, turn_id: u64) -> Result<(), ModelSessionError> {
        self.turn_mut(turn_id)?;
        let Turn {
            user,
            frame_id,
            policy_generation,
            display,
            stream: s,
            ..
        } = self.turn.take().expect("checked above");
        self.record(s.usage);
        if let Some(e) = s.error {
            return Err(ModelSessionError::Transport(e));
        }
        if !s.complete {
            return Err(ModelSessionError::Incomplete("stream ended early".into()));
        }
        match s.stop_reason.as_deref() {
            Some("tool_use" | "end_turn") => {}
            Some("refusal") => return Err(ModelSessionError::Refused),
            other => {
                return Err(ModelSessionError::Incomplete(format!(
                    "stop reason {other:?}"
                )));
            }
        }
        if policy_generation != self.policy_generation {
            return Err(ModelSessionError::Stale("policy generation"));
        }
        if s.blocks.values().any(|(_, done)| !done) {
            return Err(ModelSessionError::Incomplete(
                "unterminated content block".into(),
            ));
        }
        let mut assistant = Vec::new();
        let mut results = Vec::new();
        // Later actions in a reply may depend on earlier calls, so one rejection stops them.
        let mut rejected = false;
        for (block, _) in s.blocks.into_values() {
            match block {
                Block::Text(text) if !text.is_empty() => {
                    assistant.push(json!({"type": "text", "text": text}));
                    self.proposals.push(Proposal {
                        tool_use_id: None,
                        source_frame_id: frame_id,
                        policy_generation,
                        event: ModelOutputEvent::NoOpChatterIgnored,
                    });
                }
                Block::ToolUse { id, name, json, .. } => {
                    if self.dispatched.contains(&id) {
                        continue; // replayed by a retry or proxy
                    }
                    let json = if json.trim().is_empty() { "{}" } else { &json };
                    let input = serde_json::from_str::<Value>(json)
                        .ok()
                        .filter(Value::is_object);
                    let decoded = match &input {
                        _ if rejected && name == "execute_action_burst" => {
                            Err(ModelSessionError::InvalidToolPayload(
                                "not run: an earlier call in this reply was rejected".into(),
                            ))
                        }
                        Some(args) => decode_tool(&id, &name, args.clone(), display),
                        None => Err(ModelSessionError::InvalidToolPayload(
                            "arguments are not a JSON object".into(),
                        )),
                    };
                    rejected |= decoded.is_err();
                    let (content, is_error) = match decoded {
                        Ok(event) => {
                            self.dispatched.insert(id.clone());
                            self.proposals.push(Proposal {
                                tool_use_id: Some(id.clone()),
                                source_frame_id: frame_id,
                                policy_generation,
                                event,
                            });
                            ("dispatched; no result reported".to_owned(), false)
                        }
                        Err(e) => (e.to_string(), true),
                    };
                    assistant.push(json!({"type": "tool_use", "id": id, "name": name,
                        "input": input.unwrap_or_else(|| json!({}))}));
                    results.push((
                        id.clone(),
                        json!({"type": "tool_result", "tool_use_id": id,
                        "content": content, "is_error": is_error}),
                    ));
                }
                _ => {}
            }
        }
        // The API rejects an empty assistant turn, so a reply with nothing usable is not kept.
        if !assistant.is_empty() {
            self.history.push(user);
            self.history
                .push(json!({"role": "assistant", "content": assistant}));
            self.open_results = results;
        }
        Ok(())
    }

    /// Replaces the default result of a dispatched call, such as a burst's execution report.
    /// `burst_id` is the tool-use id. Returns false if no such call awaits a result.
    pub fn report_tool_result(&mut self, tool_use_id: &str, content: &str, is_error: bool) -> bool {
        let Some((_, result)) = self
            .open_results
            .iter_mut()
            .find(|(id, r)| id == tool_use_id && r["content"] != CANCELLED)
        else {
            return false;
        };
        result["content"] = json!(content);
        result["is_error"] = json!(is_error);
        true
    }

    /// Drains finished outputs with their source frames. Prefer this to `drain_events`,
    /// which drops the source the host needs to revalidate targets.
    pub fn drain_proposals(&mut self) -> Vec<Proposal> {
        std::mem::take(&mut self.proposals)
    }

    pub fn drain_usage(&mut self) -> Vec<Usage> {
        std::mem::take(&mut self.usage)
    }

    fn record(&mut self, usage: Usage) {
        if usage == Usage::default() {
            return;
        }
        if usage.prompt_tokens() > 0 {
            self.last_prompt_tokens = usage.prompt_tokens();
        }
        self.usage.push(usage);
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BurstArgs {
    // Required by the schema but replaced by the tool-use id.
    #[serde(rename = "burst_id")]
    _burst_id: String,
    steps: Vec<ActionStep>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RecallArgs {
    frame_id: u64,
}

fn decode_tool(
    tool_use_id: &str,
    name: &str,
    args: Value,
    display: LogicalRect,
) -> Result<ModelOutputEvent, ModelSessionError> {
    let invalid = |why: String| ModelSessionError::InvalidToolPayload(format!("{name}: {why}"));
    match name {
        "execute_action_burst" => {
            let a: BurstArgs = serde_json::from_value(args).map_err(|e| invalid(e.to_string()))?;
            // Half-open, so a point on the far edge cannot land on a neighboring display.
            let inside = |p: &LogicalPoint| display.contains_half_open(*p);
            if !(1..=8).contains(&a.steps.len())
                || !a.steps.iter().all(|s| points(s).iter().all(inside))
            {
                return Err(invalid(
                    "steps must be 1-8 and stay on the captured display".into(),
                ));
            }
            // The tool-use id is unique per call, so the host can drop replays by burst id.
            Ok(ModelOutputEvent::ActionBurst(SpeculativeActionBurst {
                burst_id: tool_use_id.into(),
                steps: a.steps,
            }))
        }
        "recall_frame" => {
            let a: RecallArgs = serde_json::from_value(args).map_err(|e| invalid(e.to_string()))?;
            Ok(ModelOutputEvent::RecallKeyframe {
                frame_id: a.frame_id,
            })
        }
        _ => decode_ink_tool_call(name, args, display),
    }
}

fn points(step: &ActionStep) -> Vec<LogicalPoint> {
    match step {
        ActionStep::Move { to } => vec![*to],
        ActionStep::Click { at, .. } | ActionStep::Scroll { at, .. } => vec![*at],
        ActionStep::Drag { from, to, .. } => vec![*from, *to],
        ActionStep::TypeText { .. } | ActionStep::Shortcut { .. } | ActionStep::Wait { .. } => {
            vec![]
        }
    }
}

impl ModelSession for ClaudeSession {
    fn adapter_kind(&self) -> ModelAdapterKind {
        ModelAdapterKind::VisionPlusStt
    }

    fn push_frame(&mut self, frame: &CaptureFramePacket) -> Result<(), ModelSessionError> {
        if frame.policy_generation < self.policy_generation {
            return Err(ModelSessionError::Stale("policy generation"));
        }
        // Frame ids are ordered within a generation. A newer generation always applies:
        // its redaction supersedes every earlier frame, even one re-sent under its old id.
        let same_policy = frame.policy_generation == self.policy_generation;
        if same_policy
            && self
                .frame
                .as_ref()
                .is_some_and(|f| frame.frame_id <= f.frame_id)
        {
            return Err(ModelSessionError::Stale("frame"));
        }
        if frame.policy_generation > self.policy_generation {
            self.interrupt();
            // Earlier screenshots were captured under the old policy and may show what it now hides.
            for message in &mut self.history {
                if let Some(content) = message["content"].as_array_mut() {
                    content.retain(|b| b["type"] != "image");
                }
            }
        }
        self.policy_generation = frame.policy_generation;
        self.frame = Some(frame.clone());
        Ok(())
    }

    fn push_pcm16_audio(&mut self, _: u32, _: &[i16]) -> Result<(), ModelSessionError> {
        Err(ModelSessionError::Capability(
            "Adapter B takes final transcripts from the speech-to-text step, not audio".into(),
        ))
    }

    fn drain_events(&mut self) -> Vec<ModelOutputEvent> {
        self.drain_proposals()
            .into_iter()
            .map(|p| p.event)
            .collect()
    }
}

#[derive(Debug)]
pub struct ClaudeClient {
    http: reqwest::Client,
    base_url: String,
    key: ApiKey,
}

/// A request failure and whether resending the same body may succeed.
type Attempt = Result<(), (ModelSessionError, bool)>;

/// A timed-out turn is not resent: by the time a resend answered, its actions would be stale.
fn transport(e: reqwest::Error) -> (ModelSessionError, bool) {
    let retry = !e.is_timeout();
    (ModelSessionError::Transport(e.to_string()), retry)
}

const IDLE_TIMEOUT: Duration = Duration::from_secs(10);

impl ClaudeClient {
    /// Reads the key from the environment and validates the endpoint before any command.
    pub async fn connect(config: &VisionSttConfig) -> Result<Self, ModelSessionError> {
        // Before the key is read or anything is sent: it must never reach a plain-HTTP host.
        if !config.vision_base_url.starts_with("https://") {
            return Err(ModelSessionError::Capability(
                "the base URL must use https".into(),
            ));
        }
        let client = Self::new(&config.vision_base_url, ApiKey::from_env()?, IDLE_TIMEOUT)?;
        let url = format!("{}/v1/models/{}", client.base_url, config.vision_model_id);
        let model: Value = client
            .send(client.http.get(url))
            .await
            .map_err(|(e, _)| e)?
            .json()
            .await
            .map_err(|e| ModelSessionError::Transport(e.to_string()))?;
        validate_startup(config, &model)?;
        Ok(client)
    }

    fn new(base_url: &str, key: ApiKey, idle: Duration) -> Result<Self, ModelSessionError> {
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(60))
            .read_timeout(idle)
            // A followed redirect would carry the key and the frame to another host.
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(|e| ModelSessionError::Transport(e.to_string()))?;
        Ok(Self {
            http,
            base_url: base_url.trim_end_matches('/').to_owned(),
            key,
        })
    }

    fn authed(&self, req: reqwest::RequestBuilder) -> reqwest::RequestBuilder {
        let mut key = reqwest::header::HeaderValue::from_str(&self.key.0)
            .expect("ApiKey admits only header-safe keys");
        // Keeps the key out of any Debug output of the request, including traces.
        key.set_sensitive(true);
        req.header("x-api-key", key)
            .header("anthropic-version", API_VERSION)
    }

    async fn send(
        &self,
        req: reqwest::RequestBuilder,
    ) -> Result<reqwest::Response, (ModelSessionError, bool)> {
        let resp = self.authed(req).send().await.map_err(transport)?;
        let status = resp.status();
        if status.is_success() {
            return Ok(resp);
        }
        let retry = status.is_server_error() || status.as_u16() == 429;
        let body: Value = resp.json().await.unwrap_or_default();
        let err = &body["error"];
        Err((
            ModelSessionError::Transport(format!(
                "HTTP {status}: {} {}",
                err["type"], err["message"]
            )),
            retry,
        ))
    }

    /// Runs one command turn, resending once if the stream drops before the message
    /// completes. The session is locked only between reads, so the host can push frames or
    /// call `interrupt()` meanwhile. An interrupt or a policy change ends the turn without
    /// dispatching; a newer frame under the same policy does not.
    pub async fn run_turn(
        &self,
        session: &Mutex<ClaudeSession>,
        final_transcript: &str,
    ) -> Result<(), ModelSessionError> {
        let lock = || session.lock().expect("session lock poisoned");
        let (turn, mut body) = lock().begin_turn(final_transcript)?;
        let mut resent = false;
        loop {
            let attempt = self.stream(session, turn, &body).await;
            let Some(resend) = lock().reconnect(turn)? else {
                break;
            };
            let retryable = attempt.as_ref().err().is_none_or(|(_, r)| *r);
            if resent || !retryable {
                lock().interrupt();
                return Err(attempt.err().map_or(
                    ModelSessionError::Incomplete("stream ended early".into()),
                    |(e, _)| e,
                ));
            }
            resent = true;
            body = resend;
        }
        lock().finish(turn)
    }

    async fn stream(&self, session: &Mutex<ClaudeSession>, turn: u64, body: &Value) -> Attempt {
        let url = format!("{}/v1/messages", self.base_url);
        let mut resp = self.send(self.http.post(url).json(body)).await?;
        while let Some(chunk) = resp.chunk().await.map_err(transport)? {
            let mut session = session.lock().expect("session lock poisoned");
            // The attempt ends at message_stop or error even if the connection stays open.
            if session.feed(turn, &chunk).map_err(|e| (e, false))? {
                break;
            }
        }
        // `reconnect` drops the stream, so its error is returned here for the caller.
        let mut session = session.lock().expect("session lock poisoned");
        match session.turn_mut(turn).map(|t| t.stream.error.clone()) {
            Ok(Some(e)) => Err((ModelSessionError::Transport(e), true)),
            _ => Ok(()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fd_protocol::actions::{ActionStep, MouseButton, SpeculativeActionBurst};
    use fd_protocol::geometry::{DisplayMetrics, LogicalPoint, LogicalRect};
    use fd_protocol::overlay::InkCommand;
    use serde_json::json;
    use std::net::SocketAddr;
    use std::sync::Arc;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};
    use tokio::sync::oneshot;
    use tokio::time::timeout;

    const BURST: &[u8] = include_bytes!("../fixtures/claude/burst_click.sse");
    const MALFORMED: &[u8] = include_bytes!("../fixtures/claude/malformed_tools.sse");
    const MODEL: &str = include_str!("../fixtures/claude/model_claude_haiku_5_5.json");
    const FRAME: &[u8] = include_bytes!("../fixtures/claude/frame_dialog.jpg");

    fn config() -> VisionSttConfig {
        VisionSttConfig {
            vision_base_url: "https://api.anthropic.com".into(),
            vision_model_id: HAIKU_5_5.into(),
            stt_websocket_url: "wss://stt.invalid/listen".into(),
            renew_at_input_tokens: 80_000,
            prompt_cache_ttl_secs: 300,
        }
    }

    fn frame(frame_id: u64, policy_generation: u64) -> CaptureFramePacket {
        CaptureFramePacket {
            frame_id,
            monotonic_ns: frame_id * 1_000_000,
            policy_generation,
            display: DisplayMetrics {
                display_id: 1,
                bounds: LogicalRect::new(0., 0., 800., 500.),
                backing_scale_x: 1.,
                backing_scale_y: 1.,
                primary_display_height: 500.,
            },
            overview_jpeg: FRAME.to_vec(),
            fovea_crop_jpeg: None,
            fovea_bounds: None,
            applied_opaque_masks: vec![],
        }
    }

    fn session() -> ClaudeSession {
        let mut s = ClaudeSession::new(&config());
        s.push_frame(&frame(1, 1)).unwrap();
        s
    }

    /// Feeds in odd-sized chunks so events and UTF-8 sequences straddle reads.
    fn feed(s: &mut ClaudeSession, turn: u64, bytes: &[u8]) {
        for chunk in bytes.chunks(7) {
            s.feed(turn, chunk).unwrap();
        }
    }

    /// The fixture up to, but not including, the event that contains `marker`.
    fn cut_before<'a>(bytes: &'a [u8], marker: &str) -> &'a [u8] {
        let text = std::str::from_utf8(bytes).unwrap();
        &bytes[..text.find(marker).unwrap()]
    }

    fn click_burst(id: &str) -> ModelOutputEvent {
        ModelOutputEvent::ActionBurst(SpeculativeActionBurst {
            burst_id: id.into(),
            steps: vec![ActionStep::Click {
                at: LogicalPoint::new(120., 64.),
                button: MouseButton::Left,
                count: 1,
            }],
        })
    }

    fn mentions(body: &Value, needle: &str) -> bool {
        body["messages"].to_string().contains(needle)
    }

    #[test]
    fn startup_accepts_the_recorded_haiku_endpoint_and_rejects_unusable_settings() {
        let model: Value = serde_json::from_str(MODEL).unwrap();
        validate_startup(&config(), &model).unwrap();

        let mut no_vision = model.clone();
        no_vision["capabilities"]["image_input"]["supported"] = json!(false);
        let mut no_disabled_thinking = model.clone();
        no_disabled_thinking["capabilities"]["thinking"]["types"]["disabled"]["supported"] =
            json!(false);
        let mut small_context = model.clone();
        small_context["max_input_tokens"] = json!(100_000);
        for bad in [no_vision, no_disabled_thinking, small_context] {
            assert!(matches!(
                validate_startup(&config(), &bad),
                Err(ModelSessionError::Capability(_))
            ));
        }

        let bad_configs: [fn(&mut VisionSttConfig); 5] = [
            |c| c.vision_model_id = "claude-sonnet-5-5".into(),
            |c| c.vision_base_url = "http://api.anthropic.com".into(),
            |c| c.renew_at_input_tokens = 0,
            |c| c.renew_at_input_tokens = 600_000,
            // A one-hour cache keeps frames longer and its writes are not priced here.
            |c| c.prompt_cache_ttl_secs = 3600,
        ];
        for edit in bad_configs {
            let mut c = config();
            edit(&mut c);
            assert!(validate_startup(&c, &model).is_err());
        }
    }

    #[test]
    fn request_asks_for_streamed_text_and_tools_only() {
        let mut s = session();
        let (_, body) = s.begin_turn("Click Save.").unwrap();
        assert_eq!(body["model"], HAIKU_5_5);
        assert_eq!(body["stream"], true);
        assert_eq!(body["thinking"], json!({"type": "disabled"}));
        assert_eq!(body["output_config"], json!({"effort": "low"}));
        assert_eq!(body["tool_choice"], json!({"type": "auto"}));
        assert_eq!(body["tools"].as_array().unwrap().len(), 8);
        assert!(body["tools"][0]["input_schema"].is_object());
        let content = body["messages"][0]["content"].as_array().unwrap();
        assert_eq!(content[0]["source"]["media_type"], "image/jpeg");
        assert!(
            content[1]["text"]
                .as_str()
                .unwrap()
                .ends_with("Click Save.")
        );
        assert_eq!(content[1]["cache_control"], json!({"type": "ephemeral"}));

        let mut no_cache = config();
        no_cache.prompt_cache_ttl_secs = 0;
        let mut s = ClaudeSession::new(&no_cache);
        s.push_frame(&frame(1, 1)).unwrap();
        let (_, body) = s.begin_turn("Click Save.").unwrap();
        assert!(!body.to_string().contains("cache_control"));
    }

    #[test]
    fn repeated_turns_share_only_the_tool_definitions() {
        let mut s = session();
        let (_, mut first) = s.begin_turn("First transcript").unwrap();
        let expected = first["tools"].clone();
        first["tools"][0]["name"] = json!("changed");
        let (_, next) = s.begin_turn("Second transcript").unwrap();
        assert_eq!(next["tools"], expected);
        assert!(!mentions(&next, "First transcript"));
        assert!(mentions(&next, "Second transcript"));
    }

    #[test]
    fn adapter_takes_transcripts_not_audio() {
        let mut s = session();
        assert_eq!(s.adapter_kind(), ModelAdapterKind::VisionPlusStt);
        assert!(s.push_pcm16_audio(16_000, &[0; 160]).is_err());
    }

    #[test]
    fn a_complete_stream_dispatches_one_burst_keyed_by_tool_use_id_and_reports_cost() {
        let mut s = session();
        let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
        feed(&mut s, turn, BURST);
        s.finish(turn).unwrap();
        // The model's own burst id is replaced by the unique tool-use id.
        assert_eq!(s.drain_events(), vec![click_burst("toolu_fixture_click")]);
        // 312 * $0.10 + 2048 * $0.125 + 58 * $0.50 per MTok = 316.2 micro-USD.
        assert_eq!(
            s.drain_usage(),
            vec![Usage {
                input_tokens: 312,
                output_tokens: 58,
                cache_write_tokens: 2048,
                cache_read_tokens: 0,
                cost_micro_usd: 316,
                final_usage: true,
            }]
        );
    }

    #[test]
    fn a_cut_off_stream_records_its_cost_as_a_lower_bound() {
        let mut s = session();
        let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
        let text = String::from_utf8(BURST.to_vec()).unwrap();
        let cut = &text[..text.find("event: message_delta").unwrap()];
        feed(&mut s, turn, cut.as_bytes());
        s.interrupt();
        let usage = s.drain_usage();
        // Output tokens are only reported at the end, so this cost is missing them.
        assert_eq!(usage.len(), 1);
        assert!(!usage[0].final_usage, "{usage:?}");
        assert!(usage[0].output_tokens < 58, "{usage:?}");
    }

    #[test]
    fn prompts_over_100k_tokens_use_the_long_context_rate_card() {
        let mut s = session();
        let (turn, _) = s.begin_turn("Click.").unwrap();
        let long = String::from_utf8(BURST.to_vec())
            .unwrap()
            .replace("\"input_tokens\":312", "\"input_tokens\":100000");
        feed(&mut s, turn, long.as_bytes());
        s.finish(turn).unwrap();
        // 100000 * $0.50 + 2048 * $0.625 + 58 * $2.50 per MTok.
        assert_eq!(s.drain_usage()[0].cost_micro_usd, 50_000 + 1_280 + 145);
    }

    #[test]
    fn malformed_tool_calls_are_rejected_and_reported_back_to_the_model() {
        let mut s = session();
        let (turn, _) = s.begin_turn("Label compose.").unwrap();
        feed(&mut s, turn, MALFORMED);
        s.finish(turn).unwrap();
        let events = s.drain_events();
        assert_eq!(events.len(), 2, "{events:?}");
        assert_eq!(events[0], ModelOutputEvent::NoOpChatterIgnored);
        assert!(matches!(
            events[1],
            ModelOutputEvent::Ink(InkCommand::DrawText { .. })
        ));
        // Output tokens of the dropped non-text block are still paid for.
        assert_eq!(s.drain_usage()[0].output_tokens, 240);

        let (_, next) = s.begin_turn("Try again.").unwrap();
        let results = next["messages"][2]["content"].as_array().unwrap();
        let error_of = |id: &str| {
            results
                .iter()
                .find(|r| r["tool_use_id"] == id)
                .map(|r| r["is_error"] == true)
        };
        assert_eq!(error_of("toolu_fixture_offscreen"), Some(true));
        assert_eq!(error_of("toolu_fixture_unknown"), Some(true));
        assert_eq!(error_of("toolu_fixture_badjson"), Some(true));
        assert_eq!(error_of("toolu_fixture_ink"), Some(false));
        assert!(!mentions(&next, "server_audio"));
    }

    #[test]
    fn stale_frames_and_policy_generations_are_rejected() {
        let mut s = ClaudeSession::new(&config());
        s.push_frame(&frame(5, 2)).unwrap();
        assert!(matches!(
            s.push_frame(&frame(6, 1)),
            Err(ModelSessionError::Stale(_))
        ));
        assert!(matches!(
            s.push_frame(&frame(4, 2)),
            Err(ModelSessionError::Stale(_))
        ));

        let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
        feed(&mut s, turn, BURST);
        // The window set changed while the model was answering about the old frame.
        s.push_frame(&frame(7, 3)).unwrap();
        assert!(matches!(s.finish(turn), Err(ModelSessionError::Stale(_))));
        assert!(s.drain_events().is_empty());
        assert_eq!(
            s.drain_usage().len(),
            1,
            "the discarded request is still billed"
        );
        let (_, next) = s.begin_turn("Again.").unwrap();
        assert_eq!(next["messages"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn partial_superseded_truncated_or_refused_output_never_dispatches() {
        let mut s = session();
        let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
        // The tool call is complete, but the message is not.
        feed(&mut s, turn, cut_before(BURST, "event: message_delta"));
        assert!(s.drain_events().is_empty());
        // Barge-in: the old turn's late output is refused.
        s.interrupt();
        assert!(matches!(
            s.feed(turn, b"data: {}\n"),
            Err(ModelSessionError::Stale(_))
        ));
        assert!(matches!(s.finish(turn), Err(ModelSessionError::Stale(_))));

        let truncated = String::from_utf8(BURST.to_vec()).unwrap().replace(
            "\"stop_reason\":\"tool_use\"",
            "\"stop_reason\":\"max_tokens\"",
        );
        let refused = String::from_utf8(BURST.to_vec()).unwrap().replace(
            "\"stop_reason\":\"tool_use\"",
            "\"stop_reason\":\"refusal\"",
        );
        let (turn, _) = s.begin_turn("Click.").unwrap();
        feed(&mut s, turn, truncated.as_bytes());
        assert!(matches!(
            s.finish(turn),
            Err(ModelSessionError::Incomplete(_))
        ));
        let (turn, _) = s.begin_turn("Click.").unwrap();
        feed(&mut s, turn, refused.as_bytes());
        assert!(matches!(s.finish(turn), Err(ModelSessionError::Refused)));
        // No stop sequences are requested, so this stop reason is unexplained.
        let stop_sequence = String::from_utf8(BURST.to_vec()).unwrap().replace(
            "\"stop_reason\":\"tool_use\"",
            "\"stop_reason\":\"stop_sequence\"",
        );
        let (turn, _) = s.begin_turn("Click.").unwrap();
        feed(&mut s, turn, stop_sequence.as_bytes());
        assert!(matches!(
            s.finish(turn),
            Err(ModelSessionError::Incomplete(_))
        ));
        // A new command also supersedes an unfinished one.
        let (old, _) = s.begin_turn("Click.").unwrap();
        feed(&mut s, old, BURST);
        let (_, _) = s.begin_turn("No, the other one.").unwrap();
        assert!(s.finish(old).is_err());
        assert!(s.drain_events().is_empty());
    }

    #[test]
    fn a_dropped_stream_reconnects_without_duplicating_the_action() {
        let mut s = session();
        let (turn, body) = s.begin_turn("Click the first contact.").unwrap();
        feed(&mut s, turn, cut_before(BURST, "event: message_stop"));
        let resend = s
            .reconnect(turn)
            .unwrap()
            .expect("incomplete stream is resent");
        assert_eq!(resend, body);
        // A replaying proxy sends the same tool-use id again.
        feed(&mut s, turn, BURST);
        assert_eq!(
            s.reconnect(turn).unwrap(),
            None,
            "complete stream is not resent"
        );
        s.finish(turn).unwrap();
        assert_eq!(s.drain_events(), vec![click_burst("toolu_fixture_click")]);
        assert_eq!(
            s.drain_usage().len(),
            2,
            "the dropped attempt is billed too"
        );

        assert!(s.report_tool_result("toolu_fixture_click", "clicked", false));
        let (turn, body) = s.begin_turn("Click it again.").unwrap();
        feed(&mut s, turn, BURST);
        s.finish(turn).unwrap();
        assert!(
            s.drain_events().is_empty(),
            "an id already dispatched never runs twice"
        );
        assert_eq!(body.to_string().matches("toolu_fixture_click").count(), 2);
    }

    #[test]
    fn renewal_carries_only_the_goal() {
        let mut c = config();
        c.renew_at_input_tokens = 1_000;
        let mut s = ClaudeSession::new(&c);
        s.push_frame(&frame(1, 1)).unwrap();
        s.set_goal(Some("Save the quarterly notes".into()));
        let (turn, first) = s.begin_turn("Click the first contact.").unwrap();
        assert!(mentions(&first, "Save the quarterly notes"));
        feed(&mut s, turn, BURST);
        s.finish(turn).unwrap();
        s.report_tool_result("toolu_fixture_click", "approved with token apr-7f3a", false);

        // The fixture's prompt was 2360 tokens, past the 1000-token renewal point.
        let (_, renewed) = s.begin_turn("Now click Save.").unwrap();
        let messages = renewed["messages"].as_array().unwrap();
        assert_eq!(messages.len(), 1);
        assert!(mentions(&renewed, "Save the quarterly notes"));
        assert!(!mentions(&renewed, "tool_use"));
        assert!(!mentions(&renewed, "tool_result"));
        assert!(!mentions(&renewed, "apr-7f3a"));
    }

    /// One Haiku call, well under $0.01. Run with
    /// `ANTHROPIC_API_KEY=... cargo test -p fd-models live_ -- --ignored`.
    #[tokio::test(flavor = "multi_thread")]
    #[ignore = "calls the Anthropic API"]
    async fn live_haiku_clicks_save_on_the_recorded_dialog() {
        let client = ClaudeClient::connect(&config()).await.unwrap();
        let s = Mutex::new(session());
        client.run_turn(&s, "Click Save.").await.unwrap();
        let mut s = s.into_inner().unwrap();
        let usage = s.drain_usage();
        let cost: u64 = usage.iter().map(|u| u.cost_micro_usd).sum();
        println!("usage {usage:?}");
        assert!((1..10_000).contains(&cost), "cost {cost} micro-USD");
        let events = s.drain_events();
        let Some(ModelOutputEvent::ActionBurst(burst)) = events.first() else {
            panic!("expected one burst, got {events:?}");
        };
        // The Save button in `frame_dialog.jpg` spans x 620-740, y 400-444.
        let [ActionStep::Click { at, .. }] = burst.steps.as_slice() else {
            panic!("expected one click, got {burst:?}");
        };
        assert!(
            (620. ..=740.).contains(&at.x) && (400. ..=444.).contains(&at.y),
            "{at:?}"
        );
        assert!(burst.burst_id.starts_with("toolu_"));
    }

    #[test]
    fn the_key_never_appears_in_debug_output_or_unredacted_headers() {
        let secret = "test-only-fake-key-0000";
        let client = ClaudeClient {
            http: reqwest::Client::new(),
            base_url: "https://api.anthropic.com".into(),
            key: ApiKey(secret.into()),
        };
        assert!(!format!("{client:?}").contains(secret));
        assert!(!format!("{:?}", config()).contains(secret));
        let req = client
            .authed(client.http.get("https://api.anthropic.com/v1/models"))
            .build()
            .unwrap();
        let header = &req.headers()["x-api-key"];
        assert!(header.is_sensitive());
        assert!(!format!("{:?}", req.headers()).contains(secret));
    }

    /// A complete reply made only of tool calls, each `(id, name, arguments JSON)`.
    fn tool_reply(calls: &[(&str, &str, &str)]) -> String {
        let mut events = vec![json!({"type": "message_start",
            "message": {"usage": {"input_tokens": 10, "output_tokens": 1}}})];
        for (i, (id, name, args)) in calls.iter().enumerate() {
            events.push(json!({"type": "content_block_start", "index": i,
                "content_block": {"type": "tool_use", "id": id, "name": name, "input": {}}}));
            events.push(json!({"type": "content_block_delta", "index": i,
                "delta": {"type": "input_json_delta", "partial_json": args}}));
            events.push(json!({"type": "content_block_stop", "index": i}));
        }
        events.push(
            json!({"type": "message_delta", "delta": {"stop_reason": "tool_use"},
            "usage": {"output_tokens": 20}}),
        );
        events.push(json!({"type": "message_stop"}));
        events.iter().map(|e| format!("data: {e}\n\n")).collect()
    }

    fn click_args(x: f64, y: f64) -> String {
        json!({"burst_id": "b", "steps": [{"kind": "click", "at": {"x": x, "y": y},
            "button": "left", "count": 1}]})
        .to_string()
    }

    /// The smallest JPEG header `jpeg_size` reads: SOI, an APP0 segment, then SOF0.
    fn fake_jpeg(width: u16, height: u16) -> Vec<u8> {
        let ([h1, h0], [w1, w0]) = (height.to_be_bytes(), width.to_be_bytes());
        vec![
            0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 0, 0, 0xFF, 0xC0, 0, 11, 8, h1, h0, w1, w0, 1, 1, 0x11,
            0, 0xFF, 0xD9,
        ]
    }

    fn frame_of(bounds: LogicalRect, jpeg: Vec<u8>) -> CaptureFramePacket {
        let mut f = frame(1, 1);
        f.display.bounds = bounds;
        f.overview_jpeg = jpeg;
        f
    }

    #[test]
    fn a_rejected_action_stops_later_actions_in_the_same_reply() {
        let mut s = session();
        let (turn, _) = s.begin_turn("Click Save, then press Enter.").unwrap();
        let enter =
            r#"{"burst_id":"b","steps":[{"kind":"shortcut","key":"enter","modifiers":[]}]}"#;
        let reply = tool_reply(&[
            (
                "toolu_offscreen",
                "execute_action_burst",
                &click_args(9000., 64.),
            ),
            ("toolu_enter", "execute_action_burst", enter),
        ]);
        feed(&mut s, turn, reply.as_bytes());
        s.finish(turn).unwrap();
        assert!(
            s.drain_events().is_empty(),
            "Enter must not run after the click failed"
        );
        let (_, next) = s.begin_turn("Again.").unwrap();
        let results = next["messages"][2]["content"].as_array().unwrap();
        assert!(
            results[..2].iter().all(|r| r["is_error"] == true),
            "{results:?}"
        );
    }

    #[test]
    fn an_unterminated_tool_block_never_widens_a_targeted_clear() {
        let complete = tool_reply(&[("toolu_clear", "clear_ink", "")]);
        let stop = format!(
            "data: {}\n\n",
            json!({"type": "content_block_stop", "index": 0})
        );
        // The delta that named the target and the block's stop were lost in transit.
        let unterminated = complete.replace(&stop, "");
        let mut s = session();
        let (turn, _) = s.begin_turn("Clear the arrow.").unwrap();
        feed(&mut s, turn, unterminated.as_bytes());
        assert!(matches!(
            s.finish(turn),
            Err(ModelSessionError::Incomplete(_))
        ));
        assert!(s.drain_events().is_empty());

        // A terminated call with no arguments is a real clear-all.
        let (turn, _) = s.begin_turn("Clear everything.").unwrap();
        feed(&mut s, turn, complete.as_bytes());
        s.finish(turn).unwrap();
        assert_eq!(
            s.drain_events(),
            vec![ModelOutputEvent::Ink(InkCommand::ClearInk {
                target_id: None
            })]
        );
    }

    #[test]
    fn a_policy_change_purges_earlier_screenshots_from_the_next_request() {
        let mut s = session();
        let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
        feed(&mut s, turn, BURST);
        s.finish(turn).unwrap();
        s.push_frame(&frame(2, 2)).unwrap();
        let (_, next) = s.begin_turn("Now click Save.").unwrap();
        let images = next["messages"]
            .to_string()
            .matches(r#""type":"image""#)
            .count();
        assert_eq!(images, 1, "only the generation 2 screenshot may be sent");
        assert_eq!(
            next["messages"].as_array().unwrap().len(),
            3,
            "text history is kept"
        );
    }

    #[test]
    fn interruption_and_policy_change_cancel_every_undrained_output_but_keep_usage() {
        // Prad's probe: a recall of frame 1 queued, then policy generation 2, then a drain.
        let recall = tool_reply(&[("toolu_recall", "recall_frame", r#"{"frame_id":1}"#)]);
        let cancels: [fn(&mut ClaudeSession); 3] = [
            |s| s.interrupt(),
            |s| s.push_frame(&frame(2, 2)).unwrap(),
            |s| drop(s.begin_turn("No, stop.").unwrap()),
        ];
        // A burst, a recall, and text plus ink (MALFORMED's accepted calls).
        for (reply, id) in [
            (BURST, "toolu_fixture_click"),
            (recall.as_bytes(), "toolu_recall"),
            (MALFORMED, "toolu_fixture_ink"),
        ] {
            for cancel in cancels {
                let mut s = session();
                let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
                feed(&mut s, turn, reply);
                s.finish(turn).unwrap();
                cancel(&mut s);
                assert!(s.drain_events().is_empty(), "{id}");
                assert_eq!(s.drain_usage().len(), 1);
                // The model is told the call never ran.
                let (_, next) = s.begin_turn("Again.").unwrap();
                let results = next["messages"][2]["content"].as_array().unwrap();
                let result = results.iter().find(|r| r["tool_use_id"] == id).unwrap();
                assert_eq!(result["is_error"], true, "{result}");
                // A late report cannot tell the model the cancelled call ran.
                assert!(!s.report_tool_result(id, "ran", false));
            }
        }
    }

    #[test]
    fn a_newer_policy_on_an_older_frame_id_still_cancels_and_purges() {
        let mut s = session();
        s.push_frame(&frame(5, 1)).unwrap();
        let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
        feed(&mut s, turn, BURST);
        s.finish(turn).unwrap();
        // The host re-redacts an earlier capture under the new policy.
        s.push_frame(&frame(3, 2)).unwrap();
        assert!(s.drain_events().is_empty());
        let (_, next) = s.begin_turn("Again.").unwrap();
        let images = next["messages"]
            .to_string()
            .matches(r#""type":"image""#)
            .count();
        assert_eq!(images, 1, "only the generation 2 screenshot may be sent");
        // Frame order still holds within a generation.
        assert!(matches!(
            s.push_frame(&frame(2, 2)),
            Err(ModelSessionError::Stale(_))
        ));
        // Frame 3 under generation 2 is told apart from any frame 3 under generation 1.
        let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
        let reply = tool_reply(&[("toolu_gen2", "execute_action_burst", &click_args(1., 1.))]);
        feed(&mut s, turn, reply.as_bytes());
        s.finish(turn).unwrap();
        let sources: Vec<_> = s
            .drain_proposals()
            .iter()
            .map(|p| (p.source_frame_id, p.policy_generation))
            .collect();
        assert_eq!(sources, vec![(3, 2)]);
    }

    #[test]
    fn proposals_name_their_source_frame_and_survive_a_newer_frame_under_the_same_policy() {
        let mut s = session();
        let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
        feed(&mut s, turn, BURST);
        // Newer frames under the same policy, before finish and before the drain.
        s.push_frame(&frame(2, 1)).unwrap();
        s.finish(turn).unwrap();
        s.push_frame(&frame(3, 1)).unwrap();
        assert_eq!(
            s.drain_proposals(),
            vec![Proposal {
                tool_use_id: Some("toolu_fixture_click".into()),
                source_frame_id: 1,
                policy_generation: 1,
                event: click_burst("toolu_fixture_click"),
            }]
        );

        let (turn, _) = s.begin_turn("Label compose.").unwrap();
        feed(&mut s, turn, MALFORMED);
        s.finish(turn).unwrap();
        let sources: Vec<_> = s
            .drain_proposals()
            .into_iter()
            .map(|p| (p.tool_use_id, p.source_frame_id))
            .collect();
        assert_eq!(
            sources,
            vec![(None, 3), (Some("toolu_fixture_ink".into()), 3)]
        );
    }

    #[test]
    fn burst_points_on_a_far_display_edge_are_refused_for_every_step_kind() {
        // Prad's probe: a click at (800, 500) on the 800x500 capture.
        let mut s = session();
        let (turn, _) = s.begin_turn("Click the corner.").unwrap();
        let corner = click_args(800., 500.);
        let reply = tool_reply(&[("toolu_corner", "execute_action_burst", &corner)]);
        feed(&mut s, turn, reply.as_bytes());
        s.finish(turn).unwrap();
        assert!(s.drain_events().is_empty());

        let p = |(x, y): (f64, f64)| json!({"x": x, "y": y});
        // (display, an inside point, accepted points, refused points)
        let cases = [
            (
                LogicalRect::new(0., 0., 800., 500.),
                (1., 1.),
                vec![(0., 0.), (799.5, 499.5)],
                vec![(800., 0.), (0., 500.), (800., 500.), (-0.5, 0.), (0., -0.5)],
            ),
            // Above and left of the primary: maxX and maxY are both 0.
            (
                LogicalRect::new(-1600., -900., 1600., 900.),
                (-1599., -899.),
                vec![(-1600., -900.), (-0.5, -0.5)],
                vec![
                    (0., -900.),
                    (-1600., 0.),
                    (0., 0.),
                    (-1600.5, -900.),
                    (-1600., -900.5),
                ],
            ),
        ];
        for (display, inner, accepted, refused) in cases {
            let points = accepted
                .into_iter()
                .map(|pt| (pt, true))
                .chain(refused.into_iter().map(|pt| (pt, false)));
            for (pt, ok) in points {
                for step in [
                    json!({"kind": "click", "at": p(pt), "button": "left", "count": 1}),
                    json!({"kind": "move", "to": p(pt)}),
                    json!({"kind": "scroll", "at": p(pt), "delta_x": 0, "delta_y": -3}),
                    json!({"kind": "drag", "from": p(pt), "to": p(inner), "interpolation_steps": 8}),
                    json!({"kind": "drag", "from": p(inner), "to": p(pt), "interpolation_steps": 8}),
                ] {
                    let args = json!({"burst_id": "b", "steps": [step]});
                    let decoded = decode_tool("toolu_t", "execute_action_burst", args, display);
                    assert_eq!(decoded.is_ok(), ok, "{display:?} {step}");
                }
            }
        }
    }

    fn sse(events: &[Value]) -> String {
        events.iter().map(|e| format!("data: {e}\n\n")).collect()
    }

    /// Events that must never be read once the message has stopped.
    fn trailing_events() -> [Vec<Value>; 5] {
        let enter =
            r#"{"burst_id":"b","steps":[{"kind":"shortcut","key":"enter","modifiers":[]}]}"#;
        let call = |index: u64, id: &str, args: &str| {
            vec![
                json!({"type": "content_block_start", "index": index,
                    "content_block": {"type": "tool_use", "id": id, "name": "execute_action_burst", "input": {}}}),
                json!({"type": "content_block_delta", "index": index,
                    "delta": {"type": "input_json_delta", "partial_json": args}}),
                json!({"type": "content_block_stop", "index": index}),
            ]
        };
        [
            // Prad's probe: another tool call.
            call(1, "toolu_trailing", enter),
            // A replacement for the call at index 0.
            call(0, "toolu_replaced", &click_args(10., 10.)),
            vec![
                json!({"type": "content_block_start", "index": 1,
                    "content_block": {"type": "text", "text": ""}}),
                json!({"type": "content_block_delta", "index": 1,
                    "delta": {"type": "text_delta", "text": "Done."}}),
                json!({"type": "content_block_stop", "index": 1}),
            ],
            vec![json!({"type": "error", "error": {"type": "overloaded_error", "message": "x"}})],
            vec![
                json!({"type": "message_delta", "delta": {"stop_reason": "refusal"},
                "usage": {"output_tokens": 999}}),
            ],
        ]
    }

    #[test]
    fn nothing_after_message_stop_is_read_with_or_without_a_chunk_boundary() {
        let mut reference = Stream::default();
        reference.push(BURST);
        let state = |s: &Stream| {
            format!(
                "{:?} {:?} {:?} {} {:?}",
                s.blocks, s.usage, s.stop_reason, s.complete, s.error
            )
        };
        for trailing in trailing_events() {
            let bytes = [BURST, b"\n", sse(&trailing).as_bytes()].concat();
            // A chunk boundary anywhere, including right after message_stop, or none.
            for split in 0..=bytes.len() {
                let mut s = Stream::default();
                s.push(&bytes[..split]);
                s.push(&bytes[split..]);
                assert_eq!(state(&s), state(&reference), "split at {split}");
            }
            let after_stop = BURST.len();
            for chunks in [
                vec![&bytes[..]],
                vec![&bytes[..after_stop], &bytes[after_stop..]],
            ] {
                let mut s = session();
                let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
                for chunk in chunks {
                    s.feed(turn, chunk).unwrap();
                }
                s.finish(turn).unwrap();
                assert_eq!(s.drain_events(), vec![click_burst("toolu_fixture_click")]);
                assert_eq!(s.drain_usage()[0].output_tokens, 58);
            }
        }
    }

    #[test]
    fn a_stream_error_ends_the_attempt_and_nothing_after_it_is_read() {
        let error = sse(&[json!({"type": "error",
            "error": {"type": "overloaded_error", "message": "busy"}})]);
        let bytes = String::from_utf8(BURST.to_vec()).unwrap().replacen(
            "event: message_delta",
            &(error + "event: message_delta"),
            1,
        );
        let mut s = session();
        let (turn, body) = s.begin_turn("Click the first contact.").unwrap();
        assert!(s.feed(turn, bytes.as_bytes()).unwrap(), "the error ends it");
        // The message_stop after the error is not read, so the same body is resent.
        assert_eq!(s.reconnect(turn).unwrap(), Some(body));

        let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
        s.feed(turn, bytes.as_bytes()).unwrap();
        let result = s.finish(turn);
        assert!(
            matches!(&result, Err(ModelSessionError::Transport(e)) if e.contains("overloaded")),
            "{result:?}"
        );
        assert!(s.drain_events().is_empty());
    }

    #[test]
    fn out_of_order_or_mistyped_stream_events_reject_the_turn() {
        let base = String::from_utf8(BURST.to_vec()).unwrap();
        let before = |marker: &str, extra: Vec<Value>| {
            let mut s = base.clone();
            s.insert_str(base.find(marker).unwrap(), &sse(&extra));
            s
        };
        let pre_delta = |extra| before("event: message_delta", extra);
        let start = |index: u64, id: &str| {
            json!({"type": "content_block_start", "index": index,
                "content_block": {"type": "tool_use", "id": id, "name": "execute_action_burst", "input": {}}})
        };
        let args = |index: u64, args: &str| {
            json!({"type": "content_block_delta", "index": index,
                "delta": {"type": "input_json_delta", "partial_json": args}})
        };
        let stop = |index: u64| json!({"type": "content_block_stop", "index": index});
        let final_delta = |reason: Value| {
            json!({"type": "message_delta", "delta": {"stop_reason": reason},
                "usage": {"output_tokens": 58}})
        };
        let message_start = json!({"type": "message_start",
            "message": {"usage": {"input_tokens": 10, "output_tokens": 1}}});
        // A targeted clear whose target arrives in a malformed shape.
        let clear = |input: Value, partial_json: Value| {
            sse(&[
                message_start.clone(),
                json!({"type": "content_block_start", "index": 0, "content_block":
                    {"type": "tool_use", "id": "toolu_clear", "name": "clear_ink", "input": input}}),
                json!({"type": "content_block_delta", "index": 0,
                    "delta": {"type": "input_json_delta", "partial_json": partial_json}}),
                stop(0),
                final_delta(json!("tool_use")),
                json!({"type": "message_stop"}),
            ])
        };
        let cases = [
            // A refusal that a later message_delta would turn back into tool_use.
            pre_delta(vec![final_delta(json!("refusal"))]),
            // A second message inside the first, or content with no message at all.
            pre_delta(vec![message_start.clone()]),
            base[base.find("event: content_block_start").unwrap()..].to_owned(),
            // Arguments that are not a string would read as empty: a clear-all.
            clear(json!({}), Value::Null),
            clear(json!({}), json!({"target_id": "arrow"})),
            // Arguments inline in the start event are not read, so they are refused.
            clear(json!({"target_id": "arrow"}), json!("")),
            // A tool call without a string id.
            base.replace(r#""id":"toolu_fixture_click""#, r#""id":7"#),
            // A text delta for a tool call, or a block with no index.
            before(
                "event: content_block_stop",
                vec![json!({"type": "content_block_delta", "index": 0,
                    "delta": {"type": "text_delta", "text": "x"}})],
            ),
            pre_delta(vec![json!({"type": "content_block_start",
                "content_block": {"type": "text", "text": ""}})]),
            // A gap in block indices: a whole block was lost.
            base.replace(r#""index":0"#, r#""index":1"#),
            pre_delta(vec![
                start(2, "toolu_after_gap"),
                args(2, &click_args(10., 10.)),
                stop(2),
            ]),
            // Events whose type is missing or not a string, or data that is not an event.
            pre_delta(vec![
                json!({"index": 0, "delta": {"type": "input_json_delta", "partial_json": ""}}),
            ]),
            pre_delta(vec![json!({"type": 7})]),
            pre_delta(vec![json!(5)]),
            pre_delta(vec![json!([])]),
            pre_delta(vec![Value::Null]),
            // Unknown content-level events could change a block.
            pre_delta(vec![json!({"type": "content_block_annotate", "index": 0})]),
            pre_delta(vec![json!({"type": "mystery", "index": 0})]),
            // A stop reason that is not a string.
            before("event: message_stop", vec![final_delta(json!(["refusal"]))]),
            // A second start for index 0 would replace the terminated call.
            pre_delta(vec![
                start(0, "toolu_other"),
                args(0, &click_args(10., 10.)),
                stop(0),
            ]),
            // A delta or stop for a block that never started.
            pre_delta(vec![args(5, "{}")]),
            pre_delta(vec![stop(5)]),
            // Arguments, or a second stop, after the call's stop.
            pre_delta(vec![args(0, " ")]),
            pre_delta(vec![stop(0)]),
            // A text block that never stopped.
            pre_delta(vec![json!({"type": "content_block_start", "index": 1,
                "content_block": {"type": "text", "text": ""}})]),
            // A call after the final message_delta.
            before(
                "event: message_stop",
                vec![
                    start(1, "toolu_late"),
                    args(1, &click_args(10., 10.)),
                    stop(1),
                ],
            ),
        ];
        let state = |s: &Stream| {
            format!(
                "{:?} {:?} {:?} {} {:?}",
                s.blocks, s.usage, s.stop_reason, s.complete, s.error
            )
        };
        for case in cases {
            let mut s = session();
            let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
            feed(&mut s, turn, case.as_bytes());
            assert!(s.finish(turn).is_err(), "{case}");
            assert!(s.drain_events().is_empty(), "{case}");
            // The same verdict at every chunk boundary.
            let mut whole = Stream::default();
            whole.push(case.as_bytes());
            for split in 0..=case.len() {
                let mut s = Stream::default();
                s.push(&case.as_bytes()[..split]);
                s.push(&case.as_bytes()[split..]);
                assert_eq!(state(&s), state(&whole), "split at {split}: {case}");
            }
        }

        // A later message_delta without a stop reason keeps the earlier one, and an unknown
        // event type outside the content is ignored.
        let mut s = session();
        let (turn, _) = s.begin_turn("Click the first contact.").unwrap();
        let extra = before(
            "event: message_stop",
            vec![final_delta(Value::Null), json!({"type": "mystery"})],
        );
        feed(&mut s, turn, extra.as_bytes());
        s.finish(turn).unwrap();
        assert_eq!(s.drain_events(), vec![click_burst("toolu_fixture_click")]);
    }

    #[test]
    fn a_fixture_sized_overview_is_refused_until_the_host_resamples_it_to_one_pixel_per_point() {
        // The Mac bench captures an 864x566-point region at 2x and encodes a 1024 px overview.
        let bounds = LogicalRect::new(-1200., -650., 864., 566.);
        let mut retina = frame_of(bounds, fake_jpeg(1024, 670));
        retina.display.backing_scale_x = 2.;
        retina.display.backing_scale_y = 2.;
        let mut s = ClaudeSession::new(&config());
        s.push_frame(&retina).unwrap();
        assert!(matches!(
            s.begin_turn("Click Save."),
            Err(ModelSessionError::Capability(_))
        ));
        // The same Retina capture, after the host's conversion, is accepted.
        s.push_frame(&host_normalized(&retina)).unwrap();
        let (_, body) = s.begin_turn("Click Save.").unwrap();
        assert!(mentions(&body, "x=-1200 y=-650 width=864 height=566"));
    }

    /// The host-side step the contract requires before `push_frame`: resample the overview
    /// to one pixel per logical point. `fake_jpeg` stands in for the resampled image.
    fn host_normalized(f: &CaptureFramePacket) -> CaptureFramePacket {
        let b = f.display.bounds;
        let mut out = f.clone();
        out.frame_id += 1;
        out.overview_jpeg = fake_jpeg(b.width as u16, b.height as u16);
        out
    }

    #[test]
    fn frames_the_provider_would_resize_or_that_are_not_one_pixel_per_point_are_refused() {
        for (bounds, jpeg) in [
            // Past the 2576 px long edge, so Haiku 5.5 would downscale it.
            (
                LogicalRect::new(0., 0., 3440., 1440.),
                fake_jpeg(3440, 1440),
            ),
            // A Retina capture at two pixels per point.
            (LogicalRect::new(0., 0., 800., 500.), fake_jpeg(1600, 1000)),
            (LogicalRect::new(0., 0., 800., 500.), b"not a jpeg".to_vec()),
        ] {
            let mut s = ClaudeSession::new(&config());
            s.push_frame(&frame_of(bounds, jpeg)).unwrap();
            let result = s.begin_turn("Click Save.");
            assert!(
                matches!(result, Err(ModelSessionError::Capability(_))),
                "{bounds:?}"
            );
        }
    }

    #[test]
    fn a_large_display_left_of_the_primary_round_trips_screenshot_pixels_to_global_points() {
        // 2560x1440 is exactly the tier's token budget: 92 x 52 = 4784 patches.
        let bounds = LogicalRect::new(-2560., 0., 2560., 1440.);
        let mut s = ClaudeSession::new(&config());
        s.push_frame(&frame_of(bounds, fake_jpeg(2560, 1440)))
            .unwrap();
        let (turn, body) = s.begin_turn("Click the bottom-right corner.").unwrap();
        let image = &body["messages"][0]["content"][0];
        assert_eq!(
            image["transformations"],
            json!({"oversized_image": "error"})
        );
        // Screenshot pixel (2559, 1439) is global point (-2560 + 2559, 0 + 1439).
        let reply = tool_reply(&[
            (
                "toolu_corner",
                "execute_action_burst",
                &click_args(-1., 1439.),
            ),
            ("toolu_primary", "execute_action_burst", &click_args(1., 0.)),
        ]);
        feed(&mut s, turn, reply.as_bytes());
        s.finish(turn).unwrap();
        let events = s.drain_events();
        let [ModelOutputEvent::ActionBurst(burst)] = events.as_slice() else {
            panic!("expected only the on-display click, got {events:?}");
        };
        assert_eq!(burst.burst_id, "toolu_corner");
    }

    const SSE_HEAD: &[u8] = b"HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n";

    /// Reads one request: headers plus a `content-length` body.
    async fn read_request(sock: &mut TcpStream) -> String {
        let mut buf = Vec::new();
        let mut chunk = [0; 8192];
        loop {
            let n = sock.read(&mut chunk).await.unwrap();
            buf.extend_from_slice(&chunk[..n]);
            let text = String::from_utf8_lossy(&buf).into_owned();
            let Some(end) = text.find("\r\n\r\n") else {
                if n == 0 {
                    return text;
                }
                continue;
            };
            let len = text[..end]
                .lines()
                .find_map(|l| {
                    let l = l.to_ascii_lowercase();
                    l.strip_prefix("content-length:")
                        .map(|v| v.trim().parse().unwrap())
                })
                .unwrap_or(0);
            if n == 0 || buf.len() >= end + 4 + len {
                return text;
            }
        }
    }

    /// Serves one request with `head`, then `tail` once `go` fires, then holds the
    /// connection open. Signals `sent` after the head is written.
    fn serve_once(
        listener: TcpListener,
        head: Vec<u8>,
        tail: Vec<u8>,
        sent: oneshot::Sender<()>,
        go: oneshot::Receiver<()>,
    ) {
        tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.unwrap();
            read_request(&mut sock).await;
            sock.write_all(&head).await.unwrap();
            let _ = sent.send(());
            let _ = go.await;
            let _ = sock.write_all(&tail).await;
            tokio::time::sleep(Duration::from_secs(30)).await;
        });
    }

    fn test_client(addr: SocketAddr, idle: Duration) -> ClaudeClient {
        let key = ApiKey("test-only-dummy-key".into());
        ClaudeClient::new(&format!("http://{addr}"), key, idle).unwrap()
    }

    async fn listener() -> (TcpListener, SocketAddr) {
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        (l, addr)
    }

    #[tokio::test]
    async fn connect_refuses_plain_http_before_sending_the_key() {
        if std::env::var_os("ANTHROPIC_API_KEY").is_none() {
            // SAFETY: no other test in this crate reads or writes the environment concurrently.
            unsafe { std::env::set_var("ANTHROPIC_API_KEY", "test-only-dummy-key") };
        }
        let (plain, addr) = listener().await;
        let mut c = config();
        c.vision_base_url = format!("http://{addr}");
        let result = timeout(Duration::from_secs(1), ClaudeClient::connect(&c))
            .await
            .expect("connect waited on the plain-HTTP host");
        assert!(
            matches!(result, Err(ModelSessionError::Capability(_))),
            "{result:?}"
        );
        let contacted = timeout(Duration::from_millis(200), plain.accept()).await;
        assert!(contacted.is_err(), "the plain-HTTP host was contacted");
    }

    #[tokio::test]
    async fn redirects_are_refused_so_neither_the_key_nor_the_frame_moves() {
        let (origin, origin_addr) = listener().await;
        let (target, target_addr) = listener().await;
        tokio::spawn(async move {
            let (mut sock, _) = origin.accept().await.unwrap();
            read_request(&mut sock).await;
            let redirect = format!(
                "HTTP/1.1 307 Temporary Redirect\r\nlocation: http://{target_addr}/v1/messages\r\n\
                 content-length: 0\r\n\r\n"
            );
            sock.write_all(redirect.as_bytes()).await.unwrap();
        });
        let (leak_tx, mut leak_rx) = oneshot::channel();
        tokio::spawn(async move {
            let (mut sock, _) = target.accept().await.unwrap();
            let _ = leak_tx.send(read_request(&mut sock).await);
        });
        let s = Mutex::new(session());
        let client = test_client(origin_addr, Duration::from_secs(5));
        let result = timeout(Duration::from_secs(2), client.run_turn(&s, "Click Save."))
            .await
            .expect("turn hung");
        assert!(result.is_err());
        tokio::task::yield_now().await;
        if let Ok(leaked) = leak_rx.try_recv() {
            panic!(
                "redirect target received a request:\n{}",
                &leaked[..leaked.len().min(400)]
            );
        }
        assert!(s.lock().unwrap().drain_events().is_empty());
    }

    #[tokio::test]
    async fn a_policy_change_or_interrupt_during_the_network_wait_discards_the_turn() {
        let cancels: [fn(&mut ClaudeSession); 2] =
            [|s| s.push_frame(&frame(2, 2)).unwrap(), |s| s.interrupt()];
        for cancel in cancels {
            let (l, addr) = listener().await;
            let head = cut_before(BURST, "event: message_delta");
            let (sent_tx, sent_rx) = oneshot::channel();
            let (go_tx, go_rx) = oneshot::channel();
            serve_once(
                l,
                [SSE_HEAD, head].concat(),
                BURST[head.len()..].to_vec(),
                sent_tx,
                go_rx,
            );
            let s = Arc::new(Mutex::new(session()));
            let client = test_client(addr, Duration::from_secs(5));
            let task = tokio::spawn({
                let s = s.clone();
                async move { client.run_turn(&s, "Click the first contact.").await }
            });
            sent_rx.await.unwrap();
            // The host keeps capturing while the model answers.
            cancel(&mut s.lock().unwrap());
            go_tx.send(()).unwrap();
            let result = timeout(Duration::from_secs(2), task)
                .await
                .unwrap()
                .unwrap();
            assert!(
                matches!(result, Err(ModelSessionError::Stale(_))),
                "{result:?}"
            );
            assert!(s.lock().unwrap().drain_events().is_empty());
        }
    }

    #[tokio::test]
    async fn a_complete_message_ends_at_message_stop_while_the_connection_stays_open() {
        let (l, addr) = listener().await;
        let (sent_tx, _sent) = oneshot::channel();
        let (_go, go_rx) = oneshot::channel();
        serve_once(l, [SSE_HEAD, BURST].concat(), vec![], sent_tx, go_rx);
        let s = Mutex::new(session());
        // An idle bound far past the test's deadline: only message_stop can end the turn.
        let client = test_client(addr, Duration::from_secs(30));
        let turn = client.run_turn(&s, "Click the first contact.");
        timeout(Duration::from_secs(2), turn)
            .await
            .expect("waited for close")
            .unwrap();
        assert_eq!(
            s.lock().unwrap().drain_events(),
            vec![click_burst("toolu_fixture_click")]
        );
    }

    #[tokio::test]
    async fn a_repeated_stream_error_is_returned_with_its_text() {
        let (l, addr) = listener().await;
        let error = sse(&[json!({"type": "error",
            "error": {"type": "overloaded_error", "message": "busy"}})]);
        let reply = [SSE_HEAD, error.as_bytes()].concat();
        tokio::spawn(async move {
            for _ in 0..2 {
                let (mut sock, _) = l.accept().await.unwrap();
                read_request(&mut sock).await;
                sock.write_all(&reply).await.unwrap();
            }
        });
        let s = Mutex::new(session());
        let client = test_client(addr, Duration::from_secs(5));
        let result = timeout(Duration::from_secs(2), client.run_turn(&s, "Click Save."))
            .await
            .expect("turn hung");
        assert!(
            matches!(&result, Err(ModelSessionError::Transport(e)) if e.contains("overloaded")),
            "{result:?}"
        );
        assert!(s.lock().unwrap().drain_events().is_empty());
    }

    #[tokio::test]
    async fn a_stalled_stream_times_out_without_dispatching() {
        let (l, addr) = listener().await;
        let (sent_tx, _sent) = oneshot::channel();
        let (_go, go_rx) = oneshot::channel();
        let head = cut_before(BURST, "event: message_stop");
        serve_once(l, [SSE_HEAD, head].concat(), vec![], sent_tx, go_rx);
        let s = Mutex::new(session());
        let client = test_client(addr, Duration::from_millis(200));
        let turn = client.run_turn(&s, "Click the first contact.");
        let result = timeout(Duration::from_secs(2), turn)
            .await
            .expect("idle time unbounded");
        assert!(
            matches!(result, Err(ModelSessionError::Transport(_))),
            "{result:?}"
        );
        let mut s = s.lock().unwrap();
        assert!(s.drain_events().is_empty());
        assert!(
            !s.drain_usage().is_empty(),
            "the stalled attempt is still billed"
        );
    }
}
