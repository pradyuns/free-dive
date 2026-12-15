//! Adapter B on Claude Haiku 5.5: a redacted frame and a final transcript from a separate
//! speech-to-text step go in; validated ink and action events come out. This is the
//! provisional M0 pick and may change after the CHA-10 go/no-go.
//!
//! `ClaudeSession` does no I/O, so recorded or synthetic streams drive it offline.
//! `ClaudeClient` adds the HTTP calls.

use crate::{
    ModelSession, ModelSessionError, VisionSttConfig, decode_ink_tool_call,
    desktop_tool_declarations, valid_id,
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
use std::time::Duration;

pub const HAIKU_5_5: &str = "claude-haiku-5-5";
// CHA-7 measured Haiku 5.5 with this version; moving to a newer one is a separate change.
const API_VERSION: &str = "2023-06-01";
const MAX_TOKENS: u32 = 2048;
const CACHE_TTL_SECS: u32 = 300;
// Haiku 5.5 bills every token of a request at 5x once its prompt passes this length.
const LONG_PROMPT_TOKENS: u64 = 100_000;

// shortcut: assumes the host encodes the overview at one pixel per logical point, as CHA-7
// measured; scale the coordinates here if the host starts downsampling frames.
const SYSTEM_PROMPT: &str = "You operate a Mac desktop for the user through tools. You never \
speak: reply only with tool calls and no text. Each user turn has a screenshot of one display, \
that display's logical bounds and a transcript of what the user said. Screenshot pixel (px, py) \
is the logical point (x + px, y + py), where x and y are the display origin. \
execute_action_burst takes global logical points; ink tools take thousandths of the screenshot. \
If the request is unclear or no tool fits, call no tool.";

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

fn anthropic_tools() -> Vec<Value> {
    let tools = desktop_tool_declarations();
    tools
        .as_array()
        .into_iter()
        .flatten()
        .map(|t| json!({"name": t["name"], "description": t["description"], "input_schema": t["parameters"]}))
        .collect()
}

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
    for tool in anthropic_tools() {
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
    blocks: BTreeMap<u64, Block>,
    usage: Usage,
    stop_reason: Option<String>,
    complete: bool,
    error: Option<String>,
}

impl Stream {
    fn push(&mut self, bytes: &[u8]) {
        self.pending.extend_from_slice(bytes);
        while let Some(end) = self.pending.iter().position(|&b| b == b'\n') {
            let line: Vec<u8> = self.pending.drain(..=end).collect();
            let Ok(line) = std::str::from_utf8(&line) else {
                self.error
                    .get_or_insert_with(|| "stream is not UTF-8".into());
                continue;
            };
            let Some(data) = line.trim_end().strip_prefix("data:") else {
                continue; // `event:` names, comments and blank separators
            };
            match serde_json::from_str::<Value>(data.trim()) {
                Ok(event) => self.event(&event),
                // A lost delta could change tool arguments and still leave valid JSON.
                Err(_) => {
                    self.error
                        .get_or_insert_with(|| "unparseable stream event".into());
                }
            }
        }
    }

    fn event(&mut self, e: &Value) {
        let index = e["index"].as_u64();
        let text = |v: &Value| v.as_str().unwrap_or_default().to_owned();
        match e["type"].as_str().unwrap_or_default() {
            "message_start" => self.add_usage(&e["message"]["usage"]),
            "content_block_start" => {
                let b = &e["content_block"];
                let block = match b["type"].as_str() {
                    Some("text") => Block::Text(String::new()),
                    Some("tool_use") => Block::ToolUse {
                        id: text(&b["id"]),
                        name: text(&b["name"]),
                        json: String::new(),
                    },
                    _ => Block::Dropped,
                };
                if let Some(i) = index {
                    self.blocks.insert(i, block);
                }
            }
            "content_block_delta" => {
                let delta = &e["delta"];
                match (
                    index.and_then(|i| self.blocks.get_mut(&i)),
                    delta["type"].as_str(),
                ) {
                    (Some(Block::Text(t)), Some("text_delta")) => t.push_str(&text(&delta["text"])),
                    (Some(Block::ToolUse { json, .. }), Some("input_json_delta")) => {
                        json.push_str(&text(&delta["partial_json"]))
                    }
                    _ => {}
                }
            }
            "message_delta" => {
                self.stop_reason = e["delta"]["stop_reason"].as_str().map(str::to_owned);
                self.add_usage(&e["usage"]);
                self.usage.final_usage = true;
            }
            "message_stop" => self.complete = true,
            "error" => {
                let err = &e["error"];
                self.error = Some(format!("{}: {}", text(&err["type"]), text(&err["message"])));
            }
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

struct Turn {
    id: u64,
    body: Value,
    user: Value,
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
    events: Vec<ModelOutputEvent>,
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
            events: Vec::new(),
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
        content.push(json!({"type": "image", "source": {
            "type": "base64", "media_type": "image/jpeg", "data": B64.encode(&frame.overview_jpeg)}}));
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
            "tools": anthropic_tools(),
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

    pub fn feed(&mut self, turn_id: u64, bytes: &[u8]) -> Result<(), ModelSessionError> {
        self.turn_mut(turn_id)?.stream.push(bytes);
        Ok(())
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

    /// Drops the unfinished turn on barge-in or cancellation. Its late output is stale.
    pub fn interrupt(&mut self) {
        if let Some(turn) = self.turn.take() {
            self.record(turn.stream.usage);
        }
    }

    /// Ends the turn. Actions are emitted only for a complete message whose frame is still
    /// current, and each tool-use id at most once per session.
    pub fn finish(&mut self, turn_id: u64) -> Result<(), ModelSessionError> {
        self.turn_mut(turn_id)?;
        let Turn {
            user,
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
            Some("tool_use" | "end_turn" | "stop_sequence") => {}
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
        let mut assistant = Vec::new();
        let mut results = Vec::new();
        for block in s.blocks.into_values() {
            match block {
                Block::Text(text) if !text.is_empty() => {
                    assistant.push(json!({"type": "text", "text": text}));
                    self.events.push(ModelOutputEvent::NoOpChatterIgnored);
                }
                Block::ToolUse { id, name, json } => {
                    if self.dispatched.contains(&id) {
                        continue; // replayed by a retry or proxy
                    }
                    let json = if json.trim().is_empty() { "{}" } else { &json };
                    let input = serde_json::from_str::<Value>(json)
                        .ok()
                        .filter(Value::is_object);
                    let decoded = match &input {
                        Some(args) => decode_tool(&id, &name, args.clone(), display),
                        None => Err(ModelSessionError::InvalidToolPayload(
                            "arguments are not a JSON object".into(),
                        )),
                    };
                    let (content, is_error) = match decoded {
                        Ok(event) => {
                            self.dispatched.insert(id.clone());
                            self.events.push(event);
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
            .find(|(id, _)| id == tool_use_id)
        else {
            return false;
        };
        result["content"] = json!(content);
        result["is_error"] = json!(is_error);
        true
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
            let inside = |p: &LogicalPoint| {
                p.x >= display.x
                    && p.y >= display.y
                    && p.x <= display.x + display.width
                    && p.y <= display.y + display.height
            };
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
        if self
            .frame
            .as_ref()
            .is_some_and(|f| frame.frame_id <= f.frame_id)
        {
            return Err(ModelSessionError::Stale("frame"));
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
        std::mem::take(&mut self.events)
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

impl ClaudeClient {
    /// Reads the key from the environment and validates the endpoint before any command.
    pub async fn connect(config: &VisionSttConfig) -> Result<Self, ModelSessionError> {
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(60))
            .build()
            .map_err(|e| ModelSessionError::Transport(e.to_string()))?;
        let client = Self {
            http,
            base_url: config.vision_base_url.trim_end_matches('/').to_owned(),
            key: ApiKey::from_env()?,
        };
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
        let transport = |e: reqwest::Error| (ModelSessionError::Transport(e.to_string()), true);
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
    /// completes. Hosts cancel this future on barge-in, then call `session.interrupt()`.
    pub async fn run_turn(
        &self,
        session: &mut ClaudeSession,
        final_transcript: &str,
    ) -> Result<(), ModelSessionError> {
        let (turn, mut body) = session.begin_turn(final_transcript)?;
        let mut resent = false;
        loop {
            let attempt = self.stream(session, turn, &body).await;
            let Some(resend) = session.reconnect(turn)? else {
                break;
            };
            let retryable = attempt.as_ref().err().is_none_or(|(_, r)| *r);
            if resent || !retryable {
                session.interrupt();
                return Err(attempt.err().map_or(
                    ModelSessionError::Incomplete("stream ended early".into()),
                    |(e, _)| e,
                ));
            }
            resent = true;
            body = resend;
        }
        session.finish(turn)
    }

    async fn stream(&self, session: &mut ClaudeSession, turn: u64, body: &Value) -> Attempt {
        let url = format!("{}/v1/messages", self.base_url);
        let mut resp = self.send(self.http.post(url).json(body)).await?;
        let transport = |e: reqwest::Error| (ModelSessionError::Transport(e.to_string()), true);
        while let Some(chunk) = resp.chunk().await.map_err(transport)? {
            session.feed(turn, &chunk).map_err(|e| (e, false))?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fd_protocol::actions::{ActionStep, MouseButton, SpeculativeActionBurst};
    use fd_protocol::geometry::{DisplayMetrics, LogicalPoint, LogicalRect};
    use fd_protocol::overlay::InkCommand;
    use serde_json::json;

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
        let mut s = session();
        client.run_turn(&mut s, "Click Save.").await.unwrap();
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
}
