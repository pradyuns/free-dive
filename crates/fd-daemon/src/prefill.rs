//! CHA-7: speech-to-text and speech-onset prefill benchmark. Network calls run only from
//! `fd-daemon prefill ...`; parsing, scoring and reporting are pure and tested offline.
//! Results: `docs/m0/CHA-7-results.md`.

use crate::bench::{self, BenchEvent, EventKind, FailureCode, UsageCall};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use fd_driver_mock::MockOsDriver;
use fd_executor::BurstExecutor;
use fd_models::desktop_tool_declarations;
use fd_protocol::actions::{ActionStep, MouseButton, SpeculativeActionBurst};
use fd_protocol::driver::OsDriver;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::LazyLock;
use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const FRAME_A: &[u8] = include_bytes!("../fixtures/prefill/frame_a.png");
const FRAME_B: &[u8] = include_bytes!("../fixtures/prefill/frame_b.png");
const FRAME_W: f64 = 800.0;
const FRAME_H: f64 = 500.0;
/// Label and rect (x, y, width, height) in frame points. Must match `make_frames.swift`.
type Target = (&'static str, [f64; 4]);
const TARGETS_A: [Target; 6] = [
    ("Priya Raman", [40., 120., 220., 40.]),
    ("Marcus Lee", [40., 180., 220., 40.]),
    ("Ana Souza", [40., 240., 220., 40.]),
    ("Export", [320., 400., 120., 44.]),
    ("Cancel", [470., 400., 120., 44.]),
    ("Save", [620., 400., 120., 44.]),
];
const TARGETS_B: [Target; 4] = [
    ("Close", [620., 80., 120., 44.]),
    ("Ana Souza", [40., 120., 220., 40.]),
    ("Priya Raman", [40., 180., 220., 40.]),
    ("Marcus Lee", [40., 240., 220., 40.]),
];
const LATER_STEP_COMMAND: &str = "Click Close.";
/// Assumed speech length for every vision trial, so conditions see the same overlap window.
const SPEECH: Duration = Duration::from_millis(1500);
/// Assumed duty cycle for the cost-per-hour column.
const COMMANDS_PER_HOUR: u64 = 60;
/// Stop a live invocation once known spend passes this, in micro-USD.
const SPEND_CAP_MICRO_USD: u64 = 1_500_000;
/// Bounds every provider request, including reading the whole response.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(60);

pub struct Case {
    pub name: &'static str,
    /// Spoken by the user voice. Empty when only the background speaks.
    pub command: &'static str,
    /// Second voice, its text and gain relative to the user voice.
    pub background: Option<(&'static str, &'static str, f32)>,
    pub target: Option<&'static str>,
}

pub const CASES: [Case; 5] = [
    Case {
        name: "short",
        command: "Click Save.",
        background: None,
        target: Some("Save"),
    },
    Case {
        name: "correction",
        command: "Click Save, no, Cancel.",
        background: None,
        target: Some("Cancel"),
    },
    Case {
        name: "name",
        command: "Open the chat with Priya Raman.",
        background: None,
        target: Some("Priya Raman"),
    },
    Case {
        name: "chatter",
        command: "Click Export.",
        background: Some((
            "Daniel",
            "Did you see the game last night? It went to overtime.",
            0.3,
        )),
        target: Some("Export"),
    },
    Case {
        name: "playback",
        command: "",
        background: Some((
            "Karen",
            "Today's forecast calls for light rain in the afternoon.",
            1.0,
        )),
        target: None,
    },
];

fn words(text: &str) -> Vec<String> {
    text.to_lowercase()
        .split(|c: char| !c.is_alphanumeric() && c != '\'')
        .filter(|w| !w.is_empty())
        .map(str::to_owned)
        .collect()
}

/// Word-level edit distance between the reference command and the transcript.
pub fn word_errors(reference: &str, hypothesis: &str) -> u32 {
    let (r, h) = (words(reference), words(hypothesis));
    let mut row: Vec<usize> = (0..=h.len()).collect();
    for (i, rw) in r.iter().enumerate() {
        let mut prev = row[0];
        row[0] = i + 1;
        for (j, hw) in h.iter().enumerate() {
            let cur = (prev + usize::from(rw != hw))
                .min(row[j] + 1)
                .min(row[j + 1] + 1);
            prev = row[j + 1];
            row[j + 1] = cur;
        }
    }
    row[h.len()] as u32
}

/// Identity of a warmed prefix: the per-command session prompt and the exact frame bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PrefixKey {
    session: u64,
    frame: u64,
}

impl PrefixKey {
    pub fn new(session: u64, frame_png: &[u8]) -> Self {
        let mut h = DefaultHasher::new();
        frame_png.hash(&mut h);
        Self {
            session,
            frame: h.finish(),
        }
    }
}

/// A warmed prefix is reused only when nothing in it changed since speech onset.
pub fn reuse_prefix(warmed: Option<PrefixKey>, current: PrefixKey) -> bool {
    warmed == Some(current)
}

#[derive(Debug, Clone)]
pub enum Provider {
    Anthropic {
        model: String,
    },
    /// `endpoint` is the OpenRouter provider tag, pinned with fallbacks off. `mille` marks a
    /// model that answers in a 0-1000 grid whatever the prompt says, so clicks are rescaled.
    OpenRouter {
        model: String,
        endpoint: String,
        mille: bool,
    },
}

impl Provider {
    /// `anthropic:<model>` or `openrouter:<model>@<provider tag>[+mille]`.
    pub fn parse(spec: &str) -> Result<Self, String> {
        match spec.split_once(':') {
            Some(("anthropic", model)) => Ok(Self::Anthropic {
                model: model.into(),
            }),
            Some(("openrouter", rest)) => {
                let (model, endpoint) = rest
                    .split_once('@')
                    .ok_or("openrouter spec needs @<provider tag>")?;
                let (endpoint, mille) = match endpoint.strip_suffix("+mille") {
                    Some(e) => (e, true),
                    None => (endpoint, false),
                };
                Ok(Self::OpenRouter {
                    model: model.into(),
                    endpoint: endpoint.into(),
                    mille,
                })
            }
            _ => Err(format!("unknown provider spec `{spec}`")),
        }
    }

    fn label(&self) -> String {
        match self {
            Self::Anthropic { model } => format!("anthropic/{model}"),
            Self::OpenRouter {
                model,
                endpoint,
                mille,
            } => format!(
                "openrouter/{model}@{endpoint}{}",
                if *mille { "+mille" } else { "" }
            ),
        }
    }
}

fn system_prompt(session: u64) -> String {
    format!(
        "Session {session:016x}. You operate a Mac test window through tools. The screenshot is \
         {FRAME_W}x{FRAME_H} pixels and pixel coordinates equal logical points. When the user asks \
         for a control, call execute_action_burst once with a single click step (button left, \
         count 1) at the center of that control. Use no other tool and reply with no text."
    )
}

pub struct Request<'a> {
    pub session: u64,
    pub frame_b64: &'a str,
    pub text: &'a str,
    /// Marks the end of the shared prefix (tools, system, frame) as cacheable.
    pub cache_frame: bool,
    pub max_tokens: u32,
    pub stream: bool,
}

fn provider_tools(convert: fn(&Value) -> Value) -> Vec<Value> {
    desktop_tool_declarations()
        .as_array()
        .expect("tool declarations are an array")
        .iter()
        .map(convert)
        .collect()
}

static ANTHROPIC_TOOLS: LazyLock<Vec<Value>> = LazyLock::new(|| {
    provider_tools(
        |t| json!({"name": t["name"], "description": t["description"], "input_schema": t["parameters"]}),
    )
});

static OPENROUTER_TOOLS: LazyLock<Vec<Value>> =
    LazyLock::new(|| provider_tools(|t| json!({"type": "function", "function": t})));

pub fn request_body(provider: &Provider, r: &Request) -> Value {
    match provider {
        Provider::Anthropic { model } => {
            let mut image = json!({"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": r.frame_b64}});
            if r.cache_frame {
                image["cache_control"] = json!({"type": "ephemeral"});
            }
            // Thinking off for latency. Sonnet 5.5 rejects `disabled` and offers `between_tools`.
            let thinking = if model.starts_with("claude-sonnet-5-5") {
                "between_tools"
            } else {
                "disabled"
            };
            let mut body = json!({
                "model": model,
                "max_tokens": r.max_tokens,
                "system": system_prompt(r.session),
                "tools": *ANTHROPIC_TOOLS,
                "tool_choice": {"type": "auto"},
                "thinking": {"type": thinking},
                "output_config": {"effort": "low"},
                "messages": [{"role": "user", "content": [image, {"type": "text", "text": r.text}]}],
            });
            if r.stream {
                body["stream"] = json!(true);
            }
            body
        }
        Provider::OpenRouter {
            model, endpoint, ..
        } => {
            json!({
                "model": model,
                "provider": {"order": [endpoint], "allow_fallbacks": false},
                "reasoning": {"enabled": false},
                "max_tokens": r.max_tokens,
                "stream": r.stream,
                "tools": *OPENROUTER_TOOLS,
                "tool_choice": "auto",
                "messages": [
                    {"role": "system", "content": system_prompt(r.session)},
                    {"role": "user", "content": [
                        {"type": "image_url", "image_url": {"url": format!("data:image/png;base64,{}", r.frame_b64)}},
                        {"type": "text", "text": r.text},
                    ]},
                ],
            })
        }
    }
}

#[derive(Debug, Default, Clone, PartialEq)]
pub struct Usage {
    pub input: Option<u64>,
    pub output: Option<u64>,
    pub cache_write: Option<u64>,
    pub cache_read: Option<u64>,
    pub cost_micro_usd: Option<u64>,
}

impl Usage {
    fn event(&self, call: UsageCall) -> EventKind {
        EventKind::Usage {
            call,
            input_tokens: self.input,
            output_tokens: self.output,
            cache_write_tokens: self.cache_write,
            cache_read_tokens: self.cache_read,
            cost_micro_usd: self.cost_micro_usd,
        }
    }
}

/// Converts a decimal USD amount, as JSON prints it, to micro-USD without floats.
pub fn usd_to_micros(text: &str) -> Option<u64> {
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

/// Prices at list rates in micro-USD per million tokens: input, output, 5-minute cache write, cache read.
fn anthropic_cost(model: &str, u: &Usage) -> Option<u64> {
    let prices = match model {
        "claude-haiku-5-5" => [100_000, 500_000, 125_000, 10_000],
        "claude-sonnet-5-5" => [2_000_000, 10_000_000, 2_500_000, 100_000],
        _ => return None,
    };
    let tokens = [u.input?, u.output?, u.cache_write?, u.cache_read?];
    let total: u64 = tokens.iter().zip(prices).map(|(t, p)| t * p).sum();
    Some((total + 500_000) / 1_000_000)
}

/// Reads a usage object from either API. Anthropic reports no cost, so it is priced here.
pub fn parse_usage(provider: &Provider, usage: &Value) -> Usage {
    let n = |v: &Value| v.as_u64();
    match provider {
        Provider::Anthropic { model } => {
            let mut u = Usage {
                input: n(&usage["input_tokens"]),
                output: n(&usage["output_tokens"]),
                cache_write: n(&usage["cache_creation_input_tokens"]),
                cache_read: n(&usage["cache_read_input_tokens"]),
                cost_micro_usd: None,
            };
            u.cost_micro_usd = anthropic_cost(model, &u);
            u
        }
        Provider::OpenRouter { .. } => Usage {
            input: n(&usage["prompt_tokens"]),
            output: n(&usage["completion_tokens"]),
            // Implicit caching reports writes as 0 or not at all, so only a positive count says anything.
            cache_write: n(&usage["prompt_tokens_details"]["cache_write_tokens"])
                .filter(|&w| w > 0),
            cache_read: n(&usage["prompt_tokens_details"]["cached_tokens"]),
            cost_micro_usd: usage["cost"]
                .as_number()
                .and_then(|c| usd_to_micros(&c.to_string())),
        },
    }
}

/// Incremental server-sent-events reader for one streamed completion.
#[derive(Debug, Default)]
pub struct StreamState {
    pending: Vec<u8>,
    pub first_token_ns: Option<u64>,
    pub tool_name: Option<String>,
    pub tool_args: String,
    /// Every tool call the stream started, including ones after the first.
    pub tool_calls: usize,
    tool_index: Option<u64>,
    pub usage: Usage,
    pub error: Option<String>,
    /// The provider's stop or finish reason, once it arrives.
    pub stop_reason: Option<String>,
}

impl StreamState {
    /// The response finished normally. A truncated (`max_tokens`, `length`) or filtered one did not.
    pub fn finished(&self) -> bool {
        matches!(
            self.stop_reason.as_deref(),
            Some("tool_use" | "end_turn" | "stop_sequence" | "tool_calls" | "stop")
        )
    }

    pub fn push(&mut self, provider: &Provider, bytes: &[u8], now_ns: u64) {
        self.pending.extend_from_slice(bytes);
        while let Some(end) = self.pending.iter().position(|&b| b == b'\n') {
            let line: Vec<u8> = self.pending.drain(..=end).collect();
            let line = String::from_utf8_lossy(&line);
            let Some(data) = line.trim_end().strip_prefix("data:") else {
                continue;
            };
            let Ok(event) = serde_json::from_str::<Value>(data.trim()) else {
                continue; // `[DONE]` and keep-alives
            };
            self.event(provider, &event, now_ns);
        }
    }

    fn event(&mut self, provider: &Provider, e: &Value, now_ns: u64) {
        if !e["error"].is_null() {
            self.error = Some(e["error"].to_string());
        }
        match provider {
            Provider::Anthropic { model } => match e["type"].as_str() {
                // Output tokens, and so cost, are final only in `message_delta`.
                Some("message_start") => {
                    self.usage = Usage {
                        output: None,
                        cost_micro_usd: None,
                        ..parse_usage(provider, &e["message"]["usage"])
                    }
                }
                Some("content_block_start") if e["content_block"]["type"] == "tool_use" => {
                    self.tool_calls += 1;
                    if self.tool_name.is_none() {
                        self.tool_name = e["content_block"]["name"].as_str().map(str::to_owned);
                        self.tool_index = e["index"].as_u64();
                    }
                }
                Some("content_block_delta") => {
                    self.first_token_ns.get_or_insert(now_ns);
                    if e["index"].as_u64() == self.tool_index
                        && let Some(part) = e["delta"]["partial_json"].as_str()
                    {
                        self.tool_args.push_str(part);
                    }
                }
                Some("message_delta") => {
                    if let Some(r) = e["delta"]["stop_reason"].as_str() {
                        self.stop_reason = Some(r.into());
                    }
                    self.usage.output = e["usage"]["output_tokens"].as_u64();
                    self.usage.cost_micro_usd = anthropic_cost(model, &self.usage);
                }
                _ => {}
            },
            Provider::OpenRouter { .. } => {
                if let Some(r) = e["choices"][0]["finish_reason"].as_str() {
                    self.stop_reason = Some(r.into());
                }
                let delta = &e["choices"][0]["delta"];
                let spoke = delta["content"].as_str().is_some_and(|s| !s.is_empty())
                    || delta["reasoning"].as_str().is_some_and(|s| !s.is_empty())
                    || delta["tool_calls"].is_array();
                if spoke {
                    self.first_token_ns.get_or_insert(now_ns);
                }
                for call in delta["tool_calls"].as_array().into_iter().flatten() {
                    // A streamed call sends its name once, in its first chunk.
                    if call["function"]["name"].is_string() {
                        self.tool_calls += 1;
                    }
                    if call["index"].as_u64().unwrap_or(0) != 0 {
                        continue;
                    }
                    if let Some(name) = call["function"]["name"].as_str() {
                        self.tool_name.get_or_insert_with(|| name.to_owned());
                    }
                    if let Some(part) = call["function"]["arguments"].as_str() {
                        self.tool_args.push_str(part);
                    }
                }
                if e["usage"].is_object() {
                    self.usage = parse_usage(provider, &e["usage"]);
                }
            }
        }
    }
}

/// Validates a streamed response as exactly one tool call holding one in-frame left
/// single-click. Warm-up output never reaches this.
pub fn validate_click(
    out: &StreamState,
    mille: bool,
) -> Result<(SpeculativeActionBurst, [f64; 2]), String> {
    if out.tool_calls != 1 {
        return Err(format!("expected one tool call, got {}", out.tool_calls));
    }
    let name = out.tool_name.as_deref();
    if name != Some("execute_action_burst") {
        return Err(format!("unexpected tool {name:?}"));
    }
    let mut burst: SpeculativeActionBurst =
        serde_json::from_str(&out.tool_args).map_err(|e| format!("invalid burst: {e}"))?;
    let at = match burst.steps.as_mut_slice() {
        [
            ActionStep::Click {
                at,
                button: MouseButton::Left,
                count: 1,
            },
        ] => {
            if mille {
                if at.x > 1000.0 || at.y > 1000.0 {
                    return Err(format!("grid click out of range at {at:?}"));
                }
                (at.x, at.y) = (at.x * FRAME_W / 1000.0, at.y * FRAME_H / 1000.0);
            }
            [at.x, at.y]
        }
        _ => return Err("expected exactly one left single-click step".into()),
    };
    let inside = (0.0..=FRAME_W).contains(&at[0]) && (0.0..=FRAME_H).contains(&at[1]);
    inside
        .then_some((burst, at))
        .ok_or_else(|| format!("click outside the frame at {at:?}"))
}

fn on_target(targets: &[Target], label: &str, at: [f64; 2]) -> bool {
    targets.iter().any(|(l, [x, y, w, h])| {
        *l == label && (*x..=x + w).contains(&at[0]) && (*y..=y + h).contains(&at[1])
    })
}

#[derive(Debug, Default, PartialEq)]
pub struct CacheReport {
    pub commands: usize,
    pub attempted: usize,
    pub stale: usize,
    /// Fresh prefixes whose completion was sent before the warm-up returned. Never counted
    /// as eligible or confirmed. `None` when the trace did not record readiness.
    pub overlapped: Option<usize>,
    /// Warm-ups whose prefix met the provider minimum. `None` when usage did not say.
    pub eligible: Option<usize>,
    /// Fresh prefixes the completion read back from cache. `None` when usage did not say.
    pub confirmed: Option<usize>,
    pub calls: usize,
    pub cost_micro_usd: u64,
    pub unknown_cost_calls: usize,
}

impl CacheReport {
    /// Warm-ups that did not turn into a confirmed read, including stale ones.
    pub fn wasted(&self) -> Option<usize> {
        self.confirmed.map(|c| self.attempted - c)
    }
}

pub fn cache_report(events: &[BenchEvent]) -> CacheReport {
    let mut runs: BTreeMap<&str, Vec<&BenchEvent>> = BTreeMap::new();
    for e in events {
        runs.entry(&e.run_id).or_default().push(e);
    }
    let mut r = CacheReport {
        commands: runs.len(),
        overlapped: Some(0),
        eligible: Some(0),
        confirmed: Some(0),
        ..Default::default()
    };
    let bump = |slot: &mut Option<usize>, value: Option<bool>| {
        *slot = match (*slot, value) {
            (Some(n), Some(hit)) => Some(n + usize::from(hit)),
            _ => None,
        }
    };
    for run in runs.values() {
        let usage = |call: UsageCall, step: u32| {
            run.iter().find_map(|e| match &e.event {
                EventKind::Usage {
                    call: c,
                    cache_write_tokens,
                    cache_read_tokens,
                    ..
                } if *c == call && e.step == step => {
                    Some((*cache_write_tokens, *cache_read_tokens))
                }
                _ => None,
            })
        };
        for e in run {
            if let EventKind::Usage { cost_micro_usd, .. } = e.event {
                r.calls += 1;
                match cost_micro_usd {
                    Some(c) => r.cost_micro_usd += c,
                    None => r.unknown_cost_calls += 1,
                }
            }
        }
        if !run.iter().any(|e| e.event == EventKind::PrefillSent {}) {
            continue;
        }
        r.attempted += 1;
        if run.iter().any(|e| e.event == EventKind::PrefixStale {}) {
            r.stale += 1;
            continue;
        }
        let ready = run.iter().find_map(|e| match e.event {
            EventKind::PrefixReady { ready } => Some(ready),
            _ => None,
        });
        bump(&mut r.overlapped, ready.map(|ready| !ready));
        if ready == Some(false) {
            continue;
        }
        let read = |u: Option<(Option<u64>, Option<u64>)>| u.and_then(|u| u.1).map(|t| t > 0);
        let eligible = match usage(UsageCall::Warm, 0) {
            Some((w, rd)) if w.unwrap_or(0) + rd.unwrap_or(0) > 0 => Some(true),
            Some((Some(0), Some(0))) => Some(false),
            _ => None,
        };
        bump(&mut r.eligible, eligible);
        bump(&mut r.confirmed, read(usage(UsageCall::Complete, 0)));
    }
    r
}

fn opt(n: Option<usize>) -> String {
    n.map_or("unknown".into(), |n| n.to_string())
}

fn usd(micros: u64) -> String {
    format!("${}.{:06}", micros / 1_000_000, micros % 1_000_000)
}

fn print_cache(r: &CacheReport) {
    let per_command = r.cost_micro_usd / r.commands.max(1) as u64;
    let unknown = if r.unknown_cost_calls > 0 {
        format!(" (+{} calls with unknown cost)", r.unknown_cost_calls)
    } else {
        String::new()
    };
    println!(
        "prefill attempted={} stale={} overlapped={} eligible={} confirmed_hits={} hits_per_attempt={} wasted_calls={}",
        r.attempted,
        r.stale,
        opt(r.overlapped),
        opt(r.eligible),
        opt(r.confirmed),
        match r.confirmed {
            Some(c) if r.attempted > 0 => format!("{c}/{}", r.attempted),
            Some(_) => "n/a".into(),
            None => "unknown".into(),
        },
        if r.attempted == 0 {
            "0".into()
        } else {
            opt(r.wasted())
        },
    );
    println!(
        "cost commands={} calls={} total={}{unknown} per_command={} per_hour@{COMMANDS_PER_HOUR}/h={}",
        r.commands,
        r.calls,
        usd(r.cost_micro_usd),
        usd(per_command),
        usd(per_command * COMMANDS_PER_HOUR),
    );
}

/// Nearest-rank median and p95, like `bench::summarize`.
fn median_p95(mut v: Vec<u64>) -> Option<(u64, u64)> {
    if v.is_empty() {
        return None;
    }
    v.sort_unstable();
    let n = v.len();
    let median = if n % 2 == 1 {
        v[n / 2]
    } else {
        (v[n / 2 - 1] + v[n / 2]) / 2
    };
    Some((median, v[(n * 95).div_ceil(100) - 1]))
}

fn print_stt(events: &[BenchEvent]) {
    let mut by_case: BTreeMap<String, Vec<&BenchEvent>> = BTreeMap::new();
    for e in events {
        let case = e.run_id.rsplit('/').nth(1).unwrap_or("?").to_owned();
        by_case.entry(case).or_default().push(e);
    }
    for (case, evs) in by_case {
        let (mut delays, mut errs, mut refs, mut false_triggers) = (vec![], 0, 0, 0);
        let mut failed = 0;
        let mut starts = BTreeMap::new();
        for e in &evs {
            match e.event {
                EventKind::SpeechEnd {} => {
                    starts.insert(&e.run_id, e.t_ns);
                }
                EventKind::TranscriptFinal {
                    ref_words,
                    word_errors,
                    false_trigger,
                } => {
                    delays.push(e.t_ns - starts.get(&e.run_id).copied().unwrap_or(0));
                    (errs, refs) = (errs + word_errors, refs + ref_words);
                    false_triggers += usize::from(false_trigger);
                }
                EventKind::StepFailed { .. } => failed += 1,
                _ => {}
            }
        }
        let n = delays.len();
        let (median, p95) = median_p95(delays).unwrap_or_default();
        println!(
            "{case:<11} n={n} failed={failed} delay median={:.1}ms p95~={:.1}ms word_errors={errs}/{refs} false_triggers={false_triggers}",
            median as f64 / 1e6,
            p95 as f64 / 1e6,
        );
    }
}

/// Prints the report for `events`, which were all recorded under `rules`, as `merge_traces`
/// checks.
pub fn print_report(rules: RunnerRules, events: &[BenchEvent]) {
    let mut tasks: BTreeMap<&str, Vec<BenchEvent>> = BTreeMap::new();
    for e in events {
        tasks.entry(&e.task).or_default().push(e.clone());
    }
    for (task, evs) in tasks {
        println!("== {task}");
        if task.starts_with("stt:") {
            print_stt(&evs);
            print_cache(&cache_report(&evs));
            continue;
        }
        // The stale case is a different task, so it is never pooled with the paired cases.
        for (stratum, stale) in [("paired cases", false), (stale_stratum(rules), true)] {
            let part: Vec<BenchEvent> = evs
                .iter()
                .filter(|e| frame_moves(e.seed) == stale)
                .cloned()
                .collect();
            if part.is_empty() {
                continue;
            }
            println!("-- {stratum}");
            print!("{}", bench::summarize(&part));
            let overlapped: Vec<&str> = part
                .iter()
                .filter(|e| e.event == EventKind::PrefixReady { ready: false })
                .map(|e| e.run_id.as_str())
                .collect();
            if !overlapped.is_empty() {
                let ready: Vec<BenchEvent> = part
                    .iter()
                    .filter(|e| !overlapped.contains(&e.run_id.as_str()))
                    .cloned()
                    .collect();
                println!(
                    "-- {stratum}, prefix ready at send only ({} overlapped runs excluded)",
                    overlapped.len()
                );
                print!("{}", bench::summarize(&ready));
            }
            print_cache(&cache_report(&part));
        }
    }
}

#[derive(Clone)]
struct Live {
    http: reqwest::Client,
    provider: Provider,
    key: String,
    url: String,
}

fn env_key(name: &str) -> Result<String, String> {
    std::env::var(name).map_err(|_| format!("{name} is not set"))
}

fn http_client() -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .timeout(REQUEST_TIMEOUT)
        .build()
        .map_err(|e| e.to_string())
}

impl Live {
    fn new(provider: Provider) -> Result<Self, String> {
        let (key, url) = match provider {
            Provider::Anthropic { .. } => (
                env_key("ANTHROPIC_API_KEY")?,
                "https://api.anthropic.com/v1/messages",
            ),
            Provider::OpenRouter { .. } => (
                env_key("OPENROUTER_API_KEY")?,
                "https://openrouter.ai/api/v1/chat/completions",
            ),
        };
        let http = http_client()?;
        Ok(Self {
            http,
            provider,
            key,
            url: url.into(),
        })
    }

    async fn post(&self, body: &Value) -> Result<reqwest::Response, String> {
        let req = self.http.post(&self.url);
        let req = match self.provider {
            Provider::Anthropic { .. } => req
                .header("x-api-key", &self.key)
                .header("anthropic-version", "2023-06-01"),
            Provider::OpenRouter { .. } => req.bearer_auth(&self.key),
        };
        let resp = req.json(body).send().await.map_err(|e| e.to_string())?;
        if resp.status().is_success() {
            Ok(resp)
        } else {
            let status = resp.status();
            Err(format!(
                "HTTP {status}: {}",
                resp.text().await.unwrap_or_default()
            ))
        }
    }

    /// Warms the prefix and returns usage only, so speculative output cannot become an action.
    /// Also returns when the call ended, on the trial's clock.
    async fn warm(self, body: Value, origin: Instant) -> (Usage, u64) {
        let usage = match self.post(&body).await {
            Ok(r) => match r.json::<Value>().await {
                Ok(v) => parse_usage(&self.provider, &v["usage"]),
                Err(_) => Usage::default(),
            },
            Err(e) => {
                eprintln!("warm-up failed: {e}");
                Usage::default()
            }
        };
        (usage, origin.elapsed().as_nanos() as u64)
    }

    /// Streams one completion. Transport and HTTP errors land in `error`, so the call is
    /// still recorded.
    async fn complete(&self, body: &Value, origin: Instant) -> StreamState {
        let mut state = StreamState::default();
        let mut resp = match self.post(body).await {
            Ok(resp) => resp,
            Err(e) => {
                state.error = Some(e);
                return state;
            }
        };
        loop {
            match resp.chunk().await {
                Ok(Some(chunk)) => {
                    state.push(&self.provider, &chunk, origin.elapsed().as_nanos() as u64)
                }
                Ok(None) => break,
                Err(e) => {
                    state.error = Some(e.to_string());
                    break;
                }
            }
        }
        state
    }
}

#[derive(Clone, Copy, Debug)]
enum Condition {
    PostSpeech,
    LocalPrep,
    Prefill,
}

const CONDITIONS: [Condition; 3] = [
    Condition::PostSpeech,
    Condition::LocalPrep,
    Condition::Prefill,
];

impl Condition {
    fn name(self) -> &'static str {
        match self {
            Self::PostSpeech => "post_speech",
            Self::LocalPrep => "local_prep",
            Self::Prefill => "prefill",
        }
    }
}

/// Command case of a vision trial. A trace's `seed` is the trial, so reports can recover it.
fn vision_case(seed: u64) -> &'static Case {
    let commands: Vec<&Case> = CASES.iter().filter(|c| c.target.is_some()).collect();
    commands[seed as usize % commands.len()]
}

/// In the name case the list moves before speech ends, in every condition, so a warmed
/// frame is stale and the other arms face the same changed frame.
fn frame_moves(seed: u64) -> bool {
    vision_case(seed).name == "name"
}

fn vision_run_id(batch: &str, condition: Condition, provider: &str, trial: u32) -> String {
    format!("{batch}/{}-{provider}-{trial}", condition.name())
}

fn stt_run_id(batch: &str, task: &str, case: &str, trial: u32) -> String {
    format!("{batch}/{task}/{case}/{trial}")
}

fn session_id(salt: u64, condition: Condition, trial: u32) -> u64 {
    let mut h = DefaultHasher::new();
    (salt, condition.name(), trial).hash(&mut h);
    h.finish()
}

struct Trace<'a> {
    events: &'a mut Vec<BenchEvent>,
    run_id: String,
    task: String,
    seed: u64,
    origin: Instant,
}

impl Trace<'_> {
    fn now(&self) -> u64 {
        self.origin.elapsed().as_nanos() as u64
    }

    fn at(&mut self, t_ns: u64, step: u32, frame_id: Option<u64>, event: EventKind) {
        self.events.push(BenchEvent {
            run_id: self.run_id.clone(),
            seed: self.seed,
            task: self.task.clone(),
            step,
            attempt: 0,
            frame_id,
            t_ns,
            event,
        });
    }

    fn emit(&mut self, step: u32, frame_id: Option<u64>, event: EventKind) {
        let t = self.now();
        self.at(t, step, frame_id, event);
    }
}

/// Streams one completion, validates it, and dispatches an on-target click to the mock driver.
async fn complete_step(
    live: &Live,
    trace: &mut Trace<'_>,
    step: u32,
    frame_id: u64,
    body: &Value,
    targets: &[Target],
    label: &str,
) -> Result<bool, String> {
    let out = live.complete(body, trace.origin).await;
    let mille = matches!(live.provider, Provider::OpenRouter { mille: true, .. });
    record_step(trace, step, frame_id, &out, mille, targets, label)
}

/// Records one completion and dispatches an on-target click to the mock driver. Every call
/// leaves a usage event; its cost is null when final usage never arrived.
fn record_step(
    trace: &mut Trace<'_>,
    step: u32,
    frame_id: u64,
    out: &StreamState,
    mille: bool,
    targets: &[Target],
    label: &str,
) -> Result<bool, String> {
    if let Some(t) = out.first_token_ns {
        trace.at(t, step, Some(frame_id), EventKind::FirstToken {});
    }
    trace.emit(step, Some(frame_id), out.usage.event(UsageCall::Complete));
    if out.error.is_some() || !out.finished() {
        let reason = FailureCode::IncompleteResponse;
        trace.emit(step, Some(frame_id), EventKind::StepFailed { reason });
        let error = match (&out.error, &out.stop_reason) {
            (Some(e), _) => e.clone(),
            (None, Some(r)) => format!("stopped with {r}"),
            (None, None) => "stream ended without a stop reason".into(),
        };
        return Err(format!("step {step}: {error}"));
    }
    let (burst, at) = match validate_click(out, mille) {
        Ok(ok) => ok,
        Err(e) => {
            eprintln!("{} step {step}: {e}", trace.run_id);
            let reason = FailureCode::InvalidToolCall;
            trace.emit(step, Some(frame_id), EventKind::StepFailed { reason });
            return Ok(false);
        }
    };
    trace.emit(
        step,
        Some(frame_id),
        EventKind::ToolValidated {
            action: bench::action_kind(&burst.steps[0]),
        },
    );
    if !on_target(targets, label, at) {
        eprintln!("{} step {step}: missed {label} at {at:?}", trace.run_id);
        let reason = FailureCode::TargetMiss;
        trace.emit(step, Some(frame_id), EventKind::StepFailed { reason });
        return Ok(false);
    }
    let driver = MockOsDriver::default();
    *driver.next_hit_label.lock().unwrap() = Some("compose".into());
    let barge_in = AtomicBool::new(false);
    if let Some(reason) = BurstExecutor::new(&driver, &barge_in)
        .execute_burst(&burst, "benchmark click")
        .aborted
    {
        let reason = FailureCode::from(&reason);
        trace.emit(step, Some(frame_id), EventKind::StepFailed { reason });
        return Ok(false);
    }
    trace.emit(step, Some(frame_id), EventKind::Dispatched {});
    driver.capture_frame(None, &[]).map_err(|e| e.to_string())?;
    trace.emit(step, Some(frame_id + 1), EventKind::EffectObserved {});
    Ok(true)
}

async fn vision_trial(
    live: &Live,
    batch: &str,
    condition: Condition,
    trial: u32,
    salt: u64,
    events: &mut Vec<BenchEvent>,
) -> Result<(), String> {
    let case = vision_case(trial.into());
    let session = session_id(salt, condition, trial);
    let prefill = matches!(condition, Condition::Prefill);
    let stale = frame_moves(trial.into());
    let (warm_max_tokens, complete_max_tokens) = match live.provider {
        Provider::Anthropic { .. } => (0, 1024),
        Provider::OpenRouter { .. } => (1, 1024),
    };
    let mut trace = Trace {
        events,
        run_id: vision_run_id(batch, condition, &live.provider.label(), trial),
        task: format!("{}:{}", condition.name(), live.provider.label()),
        seed: u64::from(trial),
        origin: Instant::now(),
    };

    let mut prepared = None;
    let mut warm = None;
    if !matches!(condition, Condition::PostSpeech) {
        trace.emit(0, Some(1), EventKind::Observed {});
        let b64 = B64.encode(FRAME_A);
        if prefill {
            let body = request_body(
                &live.provider,
                &Request {
                    session,
                    frame_b64: &b64,
                    text: "(speech in progress)",
                    cache_frame: true,
                    max_tokens: warm_max_tokens,
                    stream: false,
                },
            );
            trace.emit(0, Some(1), EventKind::PrefillSent {});
            warm = Some((
                PrefixKey::new(session, FRAME_A),
                tokio::spawn(live.clone().warm(body, trace.origin)),
            ));
        }
        prepared = Some(b64);
    }
    tokio::time::sleep_until((trace.origin + SPEECH).into()).await;
    trace.emit(0, prepared.as_ref().map(|_| 1), EventKind::SpeechEnd {});

    let (frame, frame_id, targets): (&[u8], u64, &[Target]) = if stale {
        (FRAME_B, 2, &TARGETS_B)
    } else {
        (FRAME_A, 1, &TARGETS_A)
    };
    let reuse = reuse_prefix(warm.as_ref().map(|w| w.0), PrefixKey::new(session, frame));
    if warm.is_some() && !reuse {
        trace.emit(0, Some(frame_id), EventKind::PrefixStale {});
    }
    let b64 = match prepared {
        Some(b64) if !stale => b64,
        _ => {
            trace.emit(0, Some(frame_id), EventKind::Observed {});
            B64.encode(frame)
        }
    };
    let body = request_body(
        &live.provider,
        &Request {
            session,
            frame_b64: &b64,
            text: case.command,
            cache_frame: reuse,
            max_tokens: complete_max_tokens,
            stream: true,
        },
    );
    let label = case.target.expect("command cases have targets");
    let sent_ns = trace.now();
    let step0 = complete_step(live, &mut trace, 0, frame_id, &body, targets, label).await;
    if let Some((_, handle)) = warm {
        let (usage, done_ns) = handle.await.map_err(|e| e.to_string())?;
        let ready = done_ns <= sent_ns;
        trace.at(sent_ns, 0, Some(frame_id), EventKind::PrefixReady { ready });
        trace.at(done_ns, 0, Some(1), EventKind::PrefillDone {});
        trace.emit(0, Some(1), usage.event(UsageCall::Warm));
    }
    step0?;
    // The warm-up's cost is known only now, so check again before the next paid request.
    check_budget(trace.events)?;

    // Later step: always a fresh observation and a full request, timed from `observed`.
    trace.emit(1, Some(3), EventKind::Observed {});
    let b64 = B64.encode(FRAME_B);
    let body = request_body(
        &live.provider,
        &Request {
            session,
            frame_b64: &b64,
            text: LATER_STEP_COMMAND,
            cache_frame: false,
            max_tokens: complete_max_tokens,
            stream: true,
        },
    );
    complete_step(live, &mut trace, 1, 3, &body, &TARGETS_B, "Close").await?;
    Ok(())
}

/// Allows another paid request only while every recorded call has a known cost and the
/// total is within the cap.
fn check_budget(events: &[BenchEvent]) -> Result<(), String> {
    let mut spent = 0;
    for e in events {
        if let EventKind::Usage { cost_micro_usd, .. } = e.event {
            spent +=
                cost_micro_usd.ok_or("a call's cost is unknown, so remaining spend is unknown")?;
        }
    }
    if spent > SPEND_CAP_MICRO_USD {
        return Err(format!("spend cap reached at {}", usd(spent)));
    }
    Ok(())
}

fn out_path(kind: &str) -> PathBuf {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    PathBuf::from(format!("target/cha7/{kind}-{secs}.jsonl"))
}

fn write_jsonl(path: &Path, events: &[BenchEvent]) -> Result<(), String> {
    std::fs::create_dir_all(path.parent().expect("has parent")).map_err(|e| e.to_string())?;
    let text: String = events
        .iter()
        .map(|e| serde_json::to_string(e).expect("event serializes") + "\n")
        .collect();
    std::fs::write(path, text).map_err(|e| e.to_string())
}

/// Writes whatever ran, even when the run stopped early, then returns the run's result.
fn persist(path: &Path, events: &[BenchEvent], result: Result<(), String>) -> Result<(), String> {
    if !events.is_empty() {
        write_jsonl(path, events)?;
        println!("trace: {}", path.display());
        // A live run always uses the fixed runner.
        print_report(RunnerRules::Strict, events);
    }
    result
}

async fn run_vision(
    trials: u32,
    providers: &[Provider],
    events: &mut Vec<BenchEvent>,
) -> Result<(), String> {
    let lives = providers
        .iter()
        .cloned()
        .map(Live::new)
        .collect::<Result<Vec<_>, _>>()?;
    let batch = bench::batch_id();
    let salt = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos() as u64;
    // Interleave so provider and condition see the same network conditions.
    for trial in 0..trials {
        for condition in CONDITIONS {
            for live in &lives {
                check_budget(events)?;
                if let Err(e) = vision_trial(live, &batch, condition, trial, salt, events).await {
                    eprintln!(
                        "{} {} trial {trial}: {e}",
                        condition.name(),
                        live.provider.label()
                    );
                }
            }
        }
    }
    Ok(())
}

fn wav_samples(bytes: &[u8]) -> Result<Vec<i16>, String> {
    let mut i = 12;
    while i + 8 <= bytes.len() {
        let len = u32::from_le_bytes(bytes[i + 4..i + 8].try_into().unwrap()) as usize;
        if &bytes[i..i + 4] == b"data" {
            let data = bytes.get(i + 8..i + 8 + len).ok_or("truncated wav")?;
            return Ok(data
                .as_chunks::<2>()
                .0
                .iter()
                .map(|c| i16::from_le_bytes(*c))
                .collect());
        }
        i += 8 + len + (len & 1);
    }
    Err("wav has no data chunk".into())
}

fn wav_bytes(samples: &[i16]) -> Vec<u8> {
    let data_len = (samples.len() * 2) as u32;
    let mut out = Vec::with_capacity(44 + samples.len() * 2);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data_len).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    // PCM, mono, 16 kHz, 32000 bytes/s, block align 2, 16 bits.
    for field in [16u32, 0x0001_0001, 16_000, 32_000, 0x0010_0002] {
        out.extend_from_slice(&field.to_le_bytes());
    }
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_len.to_le_bytes());
    for s in samples {
        out.extend_from_slice(&s.to_le_bytes());
    }
    out
}

fn mix(a: &[i16], b: &[i16], gain: f32) -> Vec<i16> {
    (0..a.len().max(b.len()))
        .map(|i| {
            let x = f32::from(a.get(i).copied().unwrap_or(0));
            let y = f32::from(b.get(i).copied().unwrap_or(0)) * gain;
            (x + y).clamp(f32::from(i16::MIN), f32::from(i16::MAX)) as i16
        })
        .collect()
}

fn say(dir: &Path, name: &str, voice: &str, text: &str) -> Result<Vec<i16>, String> {
    let aiff = dir.join(format!("{name}.aiff"));
    let wav = dir.join(format!("{name}.raw.wav"));
    let run = |cmd: &mut Command| match cmd.status() {
        Ok(s) if s.success() => Ok(()),
        other => Err(format!("{cmd:?} failed: {other:?}")),
    };
    run(Command::new("say")
        .arg("-v")
        .arg(voice)
        .arg("-o")
        .arg(&aiff)
        .arg(text))?;
    run(Command::new("afconvert")
        .args(["-f", "WAVE", "-d", "LEI16@16000", "-c", "1"])
        .arg(&aiff)
        .arg(&wav))?;
    wav_samples(&std::fs::read(&wav).map_err(|e| e.to_string())?)
}

/// Synthesizes each case into `target/cha7/audio` (gitignored). Returns WAV bytes per case.
fn synthesize() -> Result<Vec<Vec<u8>>, String> {
    let dir = Path::new("target/cha7/audio");
    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    CASES
        .iter()
        .map(|case| {
            let user = if case.command.is_empty() {
                Vec::new()
            } else {
                say(
                    dir,
                    &format!("{}-user", case.name),
                    "Samantha",
                    case.command,
                )?
            };
            let samples = match case.background {
                Some((voice, text, gain)) => mix(
                    &user,
                    &say(dir, &format!("{}-bg", case.name), voice, text)?,
                    gain,
                ),
                None => user,
            };
            let bytes = wav_bytes(&samples);
            std::fs::write(dir.join(format!("{}.wav", case.name)), &bytes)
                .map_err(|e| e.to_string())?;
            Ok(bytes)
        })
        .collect()
}

async fn run_stt(
    trials: u32,
    specs: &[String],
    events: &mut Vec<BenchEvent>,
) -> Result<(), String> {
    let audio = synthesize()?;
    let key = env_key("OPENROUTER_API_KEY")?;
    let http = http_client()?;
    let batch = bench::batch_id();
    for trial in 0..trials {
        for spec in specs {
            let (model, endpoint) = spec.split_once('@').unwrap_or((spec, ""));
            let task = format!("stt:openrouter/{spec}");
            for (case, wav) in CASES.iter().zip(&audio) {
                check_budget(events)?;
                let mut trace = Trace {
                    events: &mut *events,
                    run_id: stt_run_id(&batch, &task, case.name, trial),
                    task: task.clone(),
                    seed: u64::from(trial),
                    origin: Instant::now(),
                };
                // Batch upload starts at speech end; the encode is part of the delay.
                trace.emit(0, None, EventKind::SpeechEnd {});
                let mut body = json!({"model": model, "language": "en",
                    "input_audio": {"data": B64.encode(wav), "format": "wav"}});
                if !endpoint.is_empty() {
                    body["provider"] = json!({"order": [endpoint], "allow_fallbacks": false});
                }
                let reply = async {
                    let resp = http
                        .post("https://openrouter.ai/api/v1/audio/transcriptions")
                        .bearer_auth(&key)
                        .json(&body)
                        .send()
                        .await?;
                    Ok::<_, reqwest::Error>((resp.status(), resp.json::<Value>().await?))
                }
                .await;
                // A failed call may still be billed, so it is recorded with unknown cost.
                let (status, v) = match reply {
                    Ok(reply) => reply,
                    Err(e) => {
                        trace.emit(0, None, Usage::default().event(UsageCall::Stt));
                        return Err(format!("{}: {e}", trace.run_id));
                    }
                };
                record_stt(&mut trace, case, status, &v);
            }
        }
    }
    Ok(())
}

/// Scores one transcription reply. Only a success with a `text` string is a transcript;
/// anything else is a failed call. Every call leaves a usage event.
fn record_stt(trace: &mut Trace<'_>, case: &Case, status: reqwest::StatusCode, v: &Value) {
    let usage = Usage {
        input: v["usage"]["input_tokens"].as_u64(),
        output: v["usage"]["output_tokens"].as_u64(),
        cache_write: None,
        cache_read: None,
        cost_micro_usd: v["usage"]["cost"]
            .as_number()
            .and_then(|c| usd_to_micros(&c.to_string())),
    };
    let Some(text) = v["text"].as_str().filter(|_| status.is_success()) else {
        eprintln!("{} HTTP {status}, no transcript: {v}", trace.run_id);
        let reason = FailureCode::IncompleteResponse;
        trace.emit(0, None, EventKind::StepFailed { reason });
        trace.emit(0, None, usage.event(UsageCall::Stt));
        return;
    };
    // Synthetic speech only, so the transcript is safe to show; it never enters the trace.
    eprintln!("{}: {text:?}", trace.run_id);
    trace.emit(
        0,
        None,
        EventKind::TranscriptFinal {
            ref_words: words(case.command).len() as u32,
            word_errors: word_errors(case.command, text),
            false_trigger: case.command.is_empty() && !words(text).is_empty(),
        },
    );
    trace.emit(0, None, usage.event(UsageCall::Stt));
}

/// Runner rules a trace was recorded under, read from the trace itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RunnerRules {
    /// The original runner. Run IDs have no batch prefix, warm-ups record no readiness, and
    /// only the prefill arm saw the stale case's frame move.
    Legacy,
    /// The fixed runner. Every run ID starts with a `bench::batch_id`, every warm-up records
    /// `prefill_done` and `prefix_ready`, and every arm sees the stale case's frame move.
    Strict,
}

/// Heading for the stale stratum. A legacy trace's arms did not face the same frame, so its
/// heading must not read as a cross-arm comparison.
fn stale_stratum(rules: RunnerRules) -> &'static str {
    match rules {
        RunnerRules::Legacy => {
            "stale stress case, legacy: frame moved in the prefill arm only, arms not comparable"
        }
        RunnerRules::Strict => "stale stress case (frame moves at speech end)",
    }
}

/// `bench::batch_id`: lowercase hex epoch nanoseconds, a dash, then a decimal counter.
fn is_batch_id(s: &str) -> bool {
    s.split_once('-').is_some_and(|(ns, n)| {
        !ns.is_empty()
            && !n.is_empty()
            && ns.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
            && n.bytes().all(|b| b.is_ascii_digit())
    })
}

/// Rules one event's run ID was written under. The fixed runner writes the legacy ID behind a
/// batch prefix. `None` when neither runner writes that ID for the event's task and seed.
fn id_rules(e: &BenchEvent) -> Option<RunnerRules> {
    let (rules, id) = match e.run_id.split_once('/') {
        Some((batch, id)) if is_batch_id(batch) => (RunnerRules::Strict, id),
        _ => (RunnerRules::Legacy, e.run_id.as_str()),
    };
    let (arm, provider) = e.task.split_once(':')?;
    let known = if arm == "stt" {
        CASES
            .iter()
            .any(|c| id == format!("{}/{}/{}", e.task, c.name, e.seed))
    } else {
        CONDITIONS.iter().any(|c| c.name() == arm) && id == format!("{arm}-{provider}-{}", e.seed)
    };
    known.then_some(rules)
}

/// Rules one run was recorded under. Its ID and its warm-up readiness events must agree.
fn run_rules(run: &[&BenchEvent]) -> Result<RunnerRules, String> {
    let rules = id_rules(run[0])
        .filter(|&r| run.iter().all(|e| id_rules(e) == Some(r)))
        .ok_or("not a run ID this runner writes for its task and seed")?;
    let has = |f: fn(&EventKind) -> bool| run.iter().any(|e| f(&e.event));
    let warmed = has(|k| *k == EventKind::PrefillSent {});
    let ready = has(|k| matches!(k, EventKind::PrefixReady { .. }));
    let done = has(|k| *k == EventKind::PrefillDone {});
    let consistent = match rules {
        RunnerRules::Legacy => !ready && !done,
        RunnerRules::Strict => ready == warmed && done == warmed,
    };
    if !consistent {
        return Err(format!(
            "{rules:?} run ID, but prefill_sent={warmed} prefix_ready={ready} prefill_done={done}"
        ));
    }
    Ok(rules)
}

/// Joins trace files recorded under one set of runner rules. Refuses an empty file, a run in
/// two files or in one file given twice, a run ID neither runner writes, and legacy runs
/// with strict ones, in any order or inside one file.
fn merge_traces(
    files: Vec<(&str, Vec<BenchEvent>)>,
) -> Result<(RunnerRules, Vec<BenchEvent>), String> {
    let mut owner: BTreeMap<String, &str> = BTreeMap::new();
    let mut first: Option<(RunnerRules, String)> = None;
    let mut all = Vec::new();
    for (file, events) in files {
        if events.is_empty() {
            return Err(format!("{file} has no events"));
        }
        let mut runs: BTreeMap<&str, Vec<&BenchEvent>> = BTreeMap::new();
        for e in &events {
            runs.entry(&e.run_id).or_default().push(e);
        }
        for (id, run) in runs {
            if let Some(other) = owner.insert(id.to_owned(), file) {
                return Err(format!("run {id} is in both {other} and {file}"));
            }
            let rules = run_rules(&run).map_err(|e| format!("{file}: run {id}: {e}"))?;
            let here = format!("run {id} in {file}");
            match &first {
                None => first = Some((rules, here)),
                Some((seen, there)) if *seen != rules => {
                    let (legacy, strict) = match rules {
                        RunnerRules::Legacy => (&here, there),
                        RunnerRules::Strict => (there, &here),
                    };
                    return Err(format!(
                        "refusing to pool legacy and strict traces: {legacy} is legacy, \
                         {strict} is strict. Report each set on its own."
                    ));
                }
                Some(_) => {}
            }
        }
        all.extend(events);
    }
    let (rules, _) = first.ok_or("no trace files given")?;
    Ok((rules, all))
}

/// Reads the trace files given to `prefill report`.
fn load_report(paths: &[String]) -> Result<(RunnerRules, Vec<BenchEvent>), String> {
    let mut files = Vec::new();
    for path in paths {
        let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
        let events = bench::parse_jsonl(&text).map_err(|e| format!("{path}: {e}"))?;
        files.push((path.as_str(), events));
    }
    merge_traces(files)
}

const USAGE: &str = "usage: fd-daemon prefill vision <trials> <anthropic:MODEL | openrouter:MODEL@TAG[+mille]>...\n\
                     \x20      fd-daemon prefill stt <trials> <MODEL[@TAG]>...\n\
                     \x20      fd-daemon prefill report <trace.jsonl>...";

/// Entry point for `fd-daemon prefill ...`. Live modes read keys from the environment.
pub async fn cli(args: &[String]) -> Result<(), String> {
    let trials = || -> Result<u32, String> {
        args.get(1)
            .and_then(|n| n.parse().ok())
            .ok_or_else(|| USAGE.to_owned())
    };
    let mut events = Vec::new();
    let (kind, result) = match args.first().map(String::as_str) {
        Some("vision") => {
            let providers = args
                .get(2..)
                .unwrap_or_default()
                .iter()
                .map(|s| Provider::parse(s))
                .collect::<Result<Vec<_>, _>>()?;
            let result = run_vision(trials()?, &providers, &mut events).await;
            ("vision", result)
        }
        Some("stt") => {
            let specs = args.get(2..).unwrap_or_default();
            ("stt", run_stt(trials()?, specs, &mut events).await)
        }
        Some("report") => {
            let (rules, events) = load_report(&args[1..])?;
            print_report(rules, &events);
            return Ok(());
        }
        _ => return Err(USAGE.into()),
    };
    persist(&out_path(kind), &events, result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn anthropic() -> Provider {
        Provider::Anthropic {
            model: "claude-haiku-5-5".into(),
        }
    }

    fn openrouter() -> Provider {
        Provider::parse("openrouter:vendor/model@together").unwrap()
    }

    #[test]
    fn provider_specs_parse_endpoint_and_grid() {
        let p = Provider::parse("openrouter:a/b@together+mille").unwrap();
        assert!(
            matches!(&p, Provider::OpenRouter { endpoint, mille: true, .. } if endpoint == "together")
        );
        assert_eq!(p.label(), "openrouter/a/b@together+mille");
        assert!(Provider::parse("openrouter:a/b").is_err());
        assert!(Provider::parse("other:x").is_err());
    }

    #[test]
    fn stale_frame_or_new_session_rejects_the_warmed_prefix() {
        let warmed = PrefixKey::new(7, FRAME_A);
        assert!(reuse_prefix(Some(warmed), PrefixKey::new(7, FRAME_A)));
        assert!(!reuse_prefix(Some(warmed), PrefixKey::new(7, FRAME_B)));
        assert!(!reuse_prefix(Some(warmed), PrefixKey::new(8, FRAME_A)));
        assert!(!reuse_prefix(None, PrefixKey::new(7, FRAME_A)));
        let mut one_pixel = FRAME_A.to_vec();
        *one_pixel.last_mut().unwrap() ^= 1;
        assert!(!reuse_prefix(Some(warmed), PrefixKey::new(7, &one_pixel)));
    }

    #[test]
    fn cache_marker_only_on_reusable_anthropic_frame() {
        let req = |cache_frame| Request {
            session: 1,
            frame_b64: "AAAA",
            text: "Click Save.",
            cache_frame,
            max_tokens: 0,
            stream: false,
        };
        let warm = request_body(&anthropic(), &req(true));
        assert_eq!(
            warm["messages"][0]["content"][0]["cache_control"]["type"],
            "ephemeral"
        );
        assert_eq!(warm["tools"][0]["input_schema"]["type"], "object");
        assert!(warm.get("stream").is_none(), "max_tokens 0 rejects stream");
        let cold = request_body(&anthropic(), &req(false));
        assert!(!cold.to_string().contains("cache_control"));
        let or = request_body(&openrouter(), &req(true));
        assert_eq!(or["provider"]["order"][0], "together");
        assert_eq!(or["tools"][0]["type"], "function");
        assert_eq!(or["reasoning"], json!({"enabled": false}));
        assert_eq!(warm["tools"], cold["tools"]);
        let declarations = desktop_tool_declarations();
        let tools = declarations.as_array().unwrap();
        assert_eq!(warm["tools"].as_array().unwrap().len(), tools.len());
        assert_eq!(or["tools"].as_array().unwrap().len(), tools.len());
        for (i, tool) in tools.iter().enumerate() {
            assert_eq!(
                or["tools"][i],
                json!({"type": "function", "function": tool})
            );
            assert_eq!(
                warm["tools"][i],
                json!({
                    "name": tool["name"],
                    "description": tool["description"],
                    "input_schema": tool["parameters"],
                })
            );
        }
        assert_eq!(
            request_body(&anthropic(), &req(true))["system"],
            request_body(&anthropic(), &req(false))["system"]
        );
    }

    #[test]
    fn usd_strings_convert_to_micros_without_floats() {
        assert_eq!(usd_to_micros("0.000508"), Some(508));
        assert_eq!(usd_to_micros("5.08e-5"), Some(51));
        assert_eq!(usd_to_micros("1.25"), Some(1_250_000));
        assert_eq!(usd_to_micros("0"), Some(0));
        assert_eq!(usd_to_micros("1e-30"), Some(0));
        assert_eq!(usd_to_micros("2E1"), Some(20_000_000));
        assert_eq!(usd_to_micros("-1"), None);
        assert_eq!(usd_to_micros("abc"), None);
    }

    #[test]
    fn anthropic_usage_is_priced_and_missing_fields_stay_unknown() {
        let u = parse_usage(
            &anthropic(),
            &json!({"input_tokens": 20, "output_tokens": 40, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 4000}),
        );
        // 20*0.10 + 40*0.50 + 4000*0.01 = 62 micro-USD.
        assert_eq!(u.cost_micro_usd, Some(62));
        assert_eq!(u.cache_read, Some(4000));
        let partial = parse_usage(&anthropic(), &json!({"input_tokens": 20}));
        assert_eq!((partial.output, partial.cost_micro_usd), (None, None));
        let unpriced = Provider::Anthropic {
            model: "claude-unknown".into(),
        };
        let u = parse_usage(
            &unpriced,
            &json!({"input_tokens": 1, "output_tokens": 1, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}),
        );
        assert_eq!(u.cost_micro_usd, None);
    }

    #[test]
    fn openrouter_usage_reads_cached_tokens_and_cost() {
        let u = parse_usage(
            &openrouter(),
            &json!({"prompt_tokens": 3000, "completion_tokens": 30, "cost": 0.000123,
                    "prompt_tokens_details": {"cached_tokens": 2800}}),
        );
        assert_eq!(
            u,
            Usage {
                input: Some(3000),
                output: Some(30),
                cache_write: None,
                cache_read: Some(2800),
                cost_micro_usd: Some(123),
            }
        );
        assert_eq!(parse_usage(&openrouter(), &json!({})), Usage::default());
    }

    const ANTHROPIC_SSE: &str = "event: message_start\n\
data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":12,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":3900,\"output_tokens\":1}}}\n\n\
event: content_block_start\n\
data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"execute_action_burst\",\"input\":{}}}\n\n\
event: ping\ndata: {\"type\":\"ping\"}\n\n\
event: content_block_delta\n\
data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"burst_id\\\":\\\"b\\\",\\\"steps\\\":[{\\\"kind\\\":\\\"click\\\",\"}}\n\n\
event: content_block_delta\n\
data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"at\\\":{\\\"x\\\":680,\\\"y\\\":422},\\\"button\\\":\\\"left\\\",\\\"count\\\":1}]}\"}}\n\n\
event: message_delta\n\
data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":48}}\n\n";

    #[test]
    fn anthropic_stream_split_mid_line_yields_tool_call_and_usage() {
        let mut s = StreamState::default();
        let bytes = ANTHROPIC_SSE.as_bytes();
        for (i, chunk) in bytes.chunks(37).enumerate() {
            s.push(&anthropic(), chunk, i as u64 * 10);
        }
        assert_eq!(s.tool_name.as_deref(), Some("execute_action_burst"));
        assert!(
            s.first_token_ns.is_some_and(|t| t > 0),
            "message_start is not a token"
        );
        assert_eq!((s.usage.output, s.usage.cache_read), (Some(48), Some(3900)));
        // 12*0.10 + 48*0.50 + 3900*0.01 = 64.2 -> 64 micro-USD.
        assert_eq!(s.usage.cost_micro_usd, Some(64));
        let (_, at) = validate_click(&s, false).unwrap();
        assert!(on_target(&TARGETS_A, "Save", at));
        assert!(!on_target(&TARGETS_A, "Cancel", at));
    }

    #[test]
    fn openrouter_stream_collects_tool_arguments_and_final_usage() {
        let sse = r#": OPENROUTER PROCESSING
data: {"choices":[{"delta":{"role":"assistant","content":""}}]}
data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"execute_action_burst","arguments":"{\"burst_id\":\"b\",\"steps\":[{\"kind\":\"click\","}}]}}]}
data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"at\":{\"x\":150,\"y\":140},\"button\":\"left\",\"count\":1}]}"}}]}}]}
data: {"choices":[{"delta":{}}],"usage":{"prompt_tokens":3100,"completion_tokens":40,"cost":0.0004,"prompt_tokens_details":{"cached_tokens":0}}}
data: [DONE]
"#;
        let mut s = StreamState::default();
        for (i, line) in sse.lines().enumerate() {
            s.push(&openrouter(), format!("{line}\n").as_bytes(), i as u64);
        }
        assert_eq!(s.first_token_ns, Some(2), "empty role chunk is not a token");
        assert_eq!(s.usage.cost_micro_usd, Some(400));
        let (_, at) = validate_click(&s, false).unwrap();
        assert!(on_target(&TARGETS_A, "Priya Raman", at));
        assert!(
            !on_target(&TARGETS_B, "Priya Raman", at),
            "row moved in frame B"
        );
    }

    #[test]
    fn a_second_tool_call_fails_validation_even_after_a_correct_click() {
        // Anthropic: a second tool_use block after the correct Save click.
        let second = ANTHROPIC_SSE.replace(
            "event: message_delta",
            "event: content_block_start\n\
data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"u\",\"name\":\"execute_action_burst\",\"input\":{}}}\n\n\
event: message_delta",
        );
        let mut s = StreamState::default();
        s.push(&anthropic(), second.as_bytes(), 0);
        assert_eq!(s.tool_calls, 2);
        assert!(validate_click(&s, false).is_err());

        // OpenRouter: a second call at index 1.
        let mut s = StreamState::default();
        for line in [
            r#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"execute_action_burst","arguments":"{\"burst_id\":\"b\",\"steps\":[{\"kind\":\"click\",\"at\":{\"x\":680,\"y\":422},\"button\":\"left\",\"count\":1}]}"}}]}}]}"#,
            r#"data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"d","function":{"name":"draw_text","arguments":"{}"}}]}}]}"#,
            r#"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":1,"completion_tokens":1,"cost":0.0001}}"#,
        ] {
            s.push(&openrouter(), format!("{line}\n").as_bytes(), 0);
        }
        assert_eq!(s.tool_calls, 2);
        assert!(validate_click(&s, false).is_err());
    }

    /// Records one step-0 completion parsed from `sse`, after a speech end.
    fn record(provider: &Provider, sse: &str) -> Vec<BenchEvent> {
        let mut out = StreamState::default();
        out.push(provider, sse.as_bytes(), 1);
        let mut events = vec![ev("r", 0, EventKind::SpeechEnd {})];
        let mut trace = Trace {
            events: &mut events,
            run_id: "r".into(),
            task: "prefill:test".into(),
            seed: 0,
            origin: Instant::now(),
        };
        let _ = record_step(&mut trace, 0, 1, &out, false, &TARGETS_A, "Save");
        events
    }

    fn complete_costs(events: &[BenchEvent]) -> Vec<Option<u64>> {
        events
            .iter()
            .filter_map(|e| match e.event {
                EventKind::Usage {
                    call: UsageCall::Complete,
                    cost_micro_usd,
                    ..
                } => Some(cost_micro_usd),
                _ => None,
            })
            .collect()
    }

    fn failed(events: &[BenchEvent], reason: FailureCode) -> bool {
        events
            .iter()
            .any(|e| e.event == EventKind::StepFailed { reason })
    }

    #[test]
    fn complete_anthropic_stream_is_a_success_with_known_cost() {
        let events = record(&anthropic(), ANTHROPIC_SSE);
        assert_eq!(complete_costs(&events), vec![Some(64)]);
        assert_eq!(bench::summarize(&events).first_try_successes, 1);
    }

    #[test]
    fn stream_cut_before_message_delta_is_not_a_success_and_has_unknown_cost() {
        let cut = &ANTHROPIC_SSE[..ANTHROPIC_SSE.find("event: message_delta").unwrap()];
        let events = record(&anthropic(), cut);
        assert_eq!(complete_costs(&events), vec![None], "partial cost credited");
        assert!(failed(&events, FailureCode::IncompleteResponse));
        assert_eq!(bench::summarize(&events).first_try_successes, 0);
    }

    #[test]
    fn stream_error_after_message_start_keeps_the_call_with_unknown_cost() {
        let start = &ANTHROPIC_SSE[..ANTHROPIC_SSE.find("event: content_block_start").unwrap()];
        let sse = format!(
            "{start}event: error\ndata: {{\"type\":\"error\",\"error\":{{\"type\":\"overloaded_error\"}}}}\n\n"
        );
        let events = record(&anthropic(), &sse);
        assert_eq!(complete_costs(&events), vec![None]);
        assert!(failed(&events, FailureCode::IncompleteResponse));
    }

    #[test]
    fn openrouter_stream_without_finish_reason_is_not_a_success() {
        let click = r#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"execute_action_burst","arguments":"{\"burst_id\":\"b\",\"steps\":[{\"kind\":\"click\",\"at\":{\"x\":680,\"y\":422},\"button\":\"left\",\"count\":1}]}"}}]}}]}"#;
        let finish = r#"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":1,"completion_tokens":1,"cost":0.0001}}"#;
        let cut = record(&openrouter(), &format!("{click}\n"));
        assert_eq!(complete_costs(&cut), vec![None]);
        assert!(failed(&cut, FailureCode::IncompleteResponse));
        let done = record(&openrouter(), &format!("{click}\n{finish}\n"));
        assert_eq!(complete_costs(&done), vec![Some(100)]);
        assert_eq!(bench::summarize(&done).first_try_successes, 1);
    }

    #[test]
    fn invalid_tool_call_is_recorded_as_a_failed_step() {
        let right = ANTHROPIC_SSE.replace(r#"\"button\":\"left\""#, r#"\"button\":\"right\""#);
        assert_ne!(right, ANTHROPIC_SSE);
        let events = record(&anthropic(), &right);
        assert!(failed(&events, FailureCode::InvalidToolCall));
        assert_eq!(bench::summarize(&events).first_try_successes, 0);
    }

    #[test]
    fn stream_error_is_reported() {
        let mut s = StreamState::default();
        s.push(
            &anthropic(),
            b"data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\"}}\n",
            0,
        );
        assert!(s.error.unwrap().contains("overloaded"));
    }

    /// A complete stream holding one tool call, or none when `name` is `None`.
    fn call(name: Option<&str>, args: &str) -> StreamState {
        StreamState {
            tool_calls: usize::from(name.is_some()),
            tool_name: name.map(str::to_owned),
            tool_args: args.into(),
            ..Default::default()
        }
    }

    #[test]
    fn validation_rejects_other_tools_multi_step_and_out_of_frame_clicks() {
        let click = |x: f64| {
            format!(
                r#"{{"burst_id":"b","steps":[{{"kind":"click","at":{{"x":{x},"y":10}},"button":"left","count":1}}]}}"#
            )
        };
        assert!(validate_click(&call(Some("execute_action_burst"), &click(10.0)), false).is_ok());
        assert!(validate_click(&call(Some("draw_text"), &click(10.0)), false).is_err());
        assert!(validate_click(&call(None, &click(10.0)), false).is_err());
        assert!(validate_click(&call(Some("execute_action_burst"), &click(900.0)), false).is_err());
        assert!(
            validate_click(
                &call(Some("execute_action_burst"), "{\"burst_id\":\"b\""),
                false
            )
            .is_err()
        );
        let two = r#"{"burst_id":"b","steps":[{"kind":"wait","duration_ms":5},{"kind":"wait","duration_ms":5}]}"#;
        assert!(validate_click(&call(Some("execute_action_burst"), two), false).is_err());
        let (burst, at) =
            validate_click(&call(Some("execute_action_burst"), &click(850.0)), true).unwrap();
        assert_eq!(at, [680.0, 5.0]);
        assert!(matches!(burst.steps[0], ActionStep::Click { at, .. } if at.x == 680.0));
        assert!(validate_click(&call(Some("execute_action_burst"), &click(1001.0)), true).is_err());
    }

    #[test]
    fn validation_rejects_right_and_double_clicks_on_the_target() {
        let click = |button: &str, count: u8| {
            format!(
                r#"{{"burst_id":"b","steps":[{{"kind":"click","at":{{"x":680,"y":422}},"button":"{button}","count":{count}}}]}}"#
            )
        };
        let ok =
            |args: &str| validate_click(&call(Some("execute_action_burst"), args), false).is_ok();
        assert!(ok(&click("left", 1)));
        assert!(!ok(&click("right", 1)), "right-click accepted");
        assert!(!ok(&click("left", 2)), "double-click accepted");
        assert!(!ok(&click("middle", 1)), "middle-click accepted");
    }

    #[test]
    fn word_errors_count_substitutions_insertions_and_deletions() {
        assert_eq!(
            word_errors("Click Save, no, Cancel.", "click save no cancel"),
            0
        );
        assert_eq!(word_errors("Click Save.", "Click safe."), 1);
        assert_eq!(word_errors("Click Export.", "click export did you see"), 3);
        assert_eq!(
            word_errors("Open the chat with Priya Raman.", "open chat with Priya"),
            2
        );
        assert_eq!(word_errors("", "today's forecast"), 2);
    }

    fn ev(run: &str, step: u32, event: EventKind) -> BenchEvent {
        BenchEvent {
            run_id: run.into(),
            seed: 0,
            task: "prefill:test".into(),
            step,
            attempt: 0,
            frame_id: Some(1),
            t_ns: 0,
            event,
        }
    }

    fn usage(
        call: UsageCall,
        write: Option<u64>,
        read: Option<u64>,
        cost: Option<u64>,
    ) -> EventKind {
        EventKind::Usage {
            call,
            input_tokens: Some(10),
            output_tokens: Some(1),
            cache_write_tokens: write,
            cache_read_tokens: read,
            cost_micro_usd: cost,
        }
    }

    #[test]
    fn cache_report_counts_hits_stale_waste_and_unknowns() {
        let events = vec![
            // Hit: warm wrote, completion read.
            ev("a", 0, EventKind::PrefillSent {}),
            ev(
                "a",
                0,
                usage(UsageCall::Warm, Some(3900), Some(0), Some(500)),
            ),
            ev(
                "a",
                0,
                usage(UsageCall::Complete, Some(0), Some(3900), Some(60)),
            ),
            ev(
                "a",
                1,
                usage(UsageCall::Complete, Some(0), Some(0), Some(400)),
            ),
            // Stale: frame changed, warm wasted.
            ev("b", 0, EventKind::PrefillSent {}),
            ev("b", 0, EventKind::PrefixStale {}),
            ev(
                "b",
                0,
                usage(UsageCall::Warm, Some(3900), Some(0), Some(500)),
            ),
            ev("b", 0, usage(UsageCall::Complete, Some(0), Some(0), None)),
            // Eligible but the read did not land.
            ev("c", 0, EventKind::PrefillSent {}),
            ev(
                "c",
                0,
                usage(UsageCall::Warm, Some(3900), Some(0), Some(500)),
            ),
            ev(
                "c",
                0,
                usage(UsageCall::Complete, Some(0), Some(0), Some(400)),
            ),
            // No prefill: cold baseline.
            ev(
                "d",
                0,
                usage(UsageCall::Complete, Some(0), Some(0), Some(400)),
            ),
        ];
        let r = cache_report(&events);
        assert_eq!(
            r,
            CacheReport {
                commands: 4,
                attempted: 3,
                stale: 1,
                overlapped: None,
                eligible: Some(2),
                confirmed: Some(1),
                calls: 8,
                cost_micro_usd: 2760,
                unknown_cost_calls: 1,
            }
        );
        assert_eq!(r.wasted(), Some(2));
    }

    #[test]
    fn completion_sent_before_the_warm_up_returned_is_overlapped_not_warmed() {
        let run = |id: &str, ready: bool| {
            vec![
                ev(id, 0, EventKind::PrefillSent {}),
                ev(id, 0, EventKind::PrefixReady { ready }),
                ev(id, 0, EventKind::PrefillDone {}),
                ev(id, 0, usage(UsageCall::Warm, Some(3900), Some(0), Some(5))),
                // The completion read the cache either way; only readiness tells them apart.
                ev(
                    id,
                    0,
                    usage(UsageCall::Complete, Some(0), Some(3900), Some(5)),
                ),
            ]
        };
        let events = [run("warm", true), run("overlap", false)].concat();
        let r = cache_report(&events);
        assert_eq!(
            (r.attempted, r.overlapped, r.confirmed),
            (2, Some(1), Some(1))
        );
        // Traces from before readiness was recorded cannot say.
        let old: Vec<BenchEvent> = run("old", true)
            .into_iter()
            .filter(|e| !matches!(e.event, EventKind::PrefixReady { .. }))
            .collect();
        assert_eq!(cache_report(&old).overlapped, None);
    }

    #[test]
    fn warm_up_timing_events_are_closed() {
        for event in [
            EventKind::PrefillDone {},
            EventKind::PrefixReady { ready: false },
        ] {
            let line = serde_json::to_string(&ev("a", 0, event)).unwrap();
            assert_eq!(bench::parse_jsonl(&line).unwrap().len(), 1);
            let extra = line
                .replace(r#""}}"#, r#"","text":"x"}}"#)
                .replace(r#"e}}"#, r#"e,"text":"x"}}"#);
            assert_ne!(extra, line);
            assert!(bench::parse_jsonl(&extra).is_err(), "accepted {extra}");
        }
    }

    #[test]
    fn missing_cache_fields_make_hits_unknown_not_zero() {
        let events = vec![
            ev("a", 0, EventKind::PrefillSent {}),
            ev("a", 0, usage(UsageCall::Warm, None, Some(0), Some(5))),
            ev("a", 0, usage(UsageCall::Complete, None, None, Some(5))),
        ];
        let r = cache_report(&events);
        assert_eq!((r.eligible, r.confirmed, r.wasted()), (None, None, None));
    }

    #[test]
    fn usage_events_round_trip_and_reject_text_fields() {
        let e = ev("a", 0, usage(UsageCall::Warm, None, Some(1), None));
        let line = serde_json::to_string(&e).unwrap();
        assert_eq!(bench::parse_jsonl(&line).unwrap(), vec![e]);
        let bad = line.replace(r#""call":"warm""#, r#""call":"warm","text":"click save""#);
        assert!(bench::parse_jsonl(&bad).is_err());
        let free_text = line.replace(r#""call":"warm""#, r#""call":"warm click save""#);
        assert!(bench::parse_jsonl(&free_text).is_err());
    }

    #[tokio::test]
    async fn cli_with_missing_arguments_returns_usage_instead_of_panicking() {
        for args in [&[][..], &["vision"], &["stt"], &["vision", "x"]] {
            let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
            assert!(cli(&args).await.unwrap_err().starts_with("usage:"));
        }
    }

    #[test]
    fn budget_stops_new_requests_at_the_cap_or_when_spend_is_unknown() {
        let call = |cost| ev("a", 0, usage(UsageCall::Complete, None, None, cost));
        assert!(check_budget(&[]).is_ok());
        assert!(check_budget(&[call(Some(SPEND_CAP_MICRO_USD))]).is_ok());
        assert!(check_budget(&[call(Some(SPEND_CAP_MICRO_USD)), call(Some(1))]).is_err());
        let unknown = check_budget(&[call(Some(1)), call(None)]).unwrap_err();
        assert!(unknown.contains("unknown"), "{unknown}");
    }

    #[test]
    fn a_run_that_stops_early_still_writes_its_partial_trace() {
        let dir = std::env::temp_dir().join(format!("cha7-persist-{}", std::process::id()));
        let path = dir.join("vision.jsonl");
        let events = vec![ev("a", 0, usage(UsageCall::Complete, None, None, None))];
        let stopped = persist(&path, &events, Err("spend cap reached".into()));
        assert_eq!(stopped.unwrap_err(), "spend cap reached");
        let written = std::fs::read_to_string(&path).unwrap();
        assert_eq!(bench::parse_jsonl(&written).unwrap(), events);
        let empty = dir.join("empty.jsonl");
        assert!(persist(&empty, &[], Err("no key".into())).is_err());
        assert!(!empty.exists(), "nothing ran, so nothing to keep");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn wav_round_trip_and_mix_clamps() {
        let samples = [0i16, 1000, -1000, i16::MAX];
        assert_eq!(wav_samples(&wav_bytes(&samples)).unwrap(), samples);
        let mixed = mix(&[i16::MAX, 10], &[i16::MAX, 10, 10], 0.5);
        assert_eq!(mixed, vec![i16::MAX, 15, 5]);
    }

    #[test]
    fn live_fixtures_replay_to_the_published_numbers() {
        let vision = bench::parse_jsonl(include_str!(
            "../fixtures/live/cha7-vision-haiku-nemotron.jsonl"
        ))
        .unwrap();
        let task = |name: &str| -> Vec<BenchEvent> {
            vision.iter().filter(|e| e.task == name).cloned().collect()
        };
        let haiku = cache_report(&task("prefill:anthropic/claude-haiku-5-5"));
        assert_eq!(
            (
                haiku.attempted,
                haiku.stale,
                haiku.eligible,
                haiku.confirmed
            ),
            (8, 2, Some(6), Some(6))
        );
        let nemotron = cache_report(&task(
            "prefill:openrouter/nvidia/nemotron-3.5-super-vl@together+mille",
        ));
        assert_eq!((nemotron.eligible, nemotron.confirmed), (None, Some(0)));
        let cold = bench::summarize(&task("post_speech:anthropic/claude-haiku-5-5"));
        assert_eq!(cold.first_action[0].unwrap().n, 8);
        let sonnet =
            bench::parse_jsonl(include_str!("../fixtures/live/cha7-vision-sonnet.jsonl")).unwrap();
        assert_eq!(cache_report(&sonnet).confirmed, Some(4));
        let stt = bench::parse_jsonl(include_str!("../fixtures/live/cha7-stt.jsonl")).unwrap();
        let false_triggers = stt
            .iter()
            .filter(|e| {
                matches!(
                    e.event,
                    EventKind::TranscriptFinal {
                        false_trigger: true,
                        ..
                    }
                )
            })
            .count();
        assert_eq!(
            false_triggers, 10,
            "both recognizers transcribe every playback trial"
        );
    }

    #[test]
    fn the_frame_moves_for_the_stale_case_whatever_the_condition() {
        // `frame_moves` takes only the trial seed, so every arm of a trial sees the same frames.
        let moved: Vec<u64> = (0..8).filter(|&seed| frame_moves(seed)).collect();
        assert_eq!(moved, vec![2, 6]);
        assert!((0..8).all(|seed| frame_moves(seed) == (vision_case(seed).name == "name")));
    }

    #[test]
    fn committed_traces_split_into_paired_and_stale_strata() {
        let vision = bench::parse_jsonl(include_str!(
            "../fixtures/live/cha7-vision-haiku-nemotron.jsonl"
        ))
        .unwrap();
        let part = |task: &str, stale: bool| -> Vec<BenchEvent> {
            vision
                .iter()
                .filter(|e| e.task == task && frame_moves(e.seed) == stale)
                .cloned()
                .collect()
        };
        let runs = |events: &[BenchEvent]| cache_report(events).commands;
        let prefill = "prefill:anthropic/claude-haiku-5-5";
        let cold = "post_speech:anthropic/claude-haiku-5-5";
        assert_eq!(
            (runs(&part(prefill, false)), runs(&part(cold, false))),
            (6, 6)
        );
        let paired = cache_report(&part(prefill, false));
        assert_eq!(
            (paired.attempted, paired.stale, paired.confirmed),
            (6, 0, Some(6))
        );
        assert_eq!(paired.overlapped, None, "readiness was not recorded");
        let stale = cache_report(&part(prefill, true));
        assert_eq!((stale.attempted, stale.stale), (2, 2));
    }

    #[test]
    fn two_batches_of_the_same_trials_never_share_a_run_id() {
        let label = anthropic().label();
        let (a, b) = (bench::batch_id(), bench::batch_id());
        let id = |batch: &str| vision_run_id(batch, Condition::Prefill, &label, 0);
        assert_ne!(id(&a), id(&b));
        let step = |batch: &str| ev(&id(batch), 0, EventKind::SpeechEnd {});
        assert_eq!(bench::summarize(&[step(&a), step(&b)]).steps, 2);
    }

    #[test]
    fn report_refuses_a_run_id_found_in_two_files() {
        let sonnet =
            bench::parse_jsonl(include_str!("../fixtures/live/cha7-vision-sonnet.jsonl")).unwrap();
        let stt = bench::parse_jsonl(include_str!("../fixtures/live/cha7-stt.jsonl")).unwrap();
        let merged = merge_traces(vec![("sonnet", sonnet.clone()), ("stt", stt.clone())]);
        assert_eq!(merged.unwrap().1.len(), sonnet.len() + stt.len());
        let twice = merge_traces(vec![("a", sonnet.clone()), ("b", sonnet)]).unwrap_err();
        assert!(twice.contains("both a and b"), "{twice}");
    }

    fn fixture_path(name: &str) -> String {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("fixtures/live")
            .join(name);
        path.to_str().unwrap().to_owned()
    }

    fn fixture(name: &str) -> Vec<BenchEvent> {
        bench::parse_jsonl(&std::fs::read_to_string(fixture_path(name)).unwrap()).unwrap()
    }

    const LEGACY: &str = "cha7-vision-haiku-nemotron.jsonl";
    const STRICT: &str = "recheck/cha7-vision-haiku-strict-recheck.jsonl";

    #[tokio::test]
    async fn report_command_refuses_legacy_and_strict_files_in_either_order() {
        let (legacy, strict) = (fixture_path(LEGACY), fixture_path(STRICT));
        for paths in [[&legacy, &strict], [&strict, &legacy]] {
            let args = ["report".to_owned(), paths[0].clone(), paths[1].clone()];
            let err = cli(&args).await.unwrap_err();
            assert!(err.contains("refusing to pool"), "{err}");
            assert!(err.contains(&legacy) && err.contains(&strict), "{err}");
        }
    }

    #[test]
    fn report_refuses_one_file_holding_legacy_and_strict_runs() {
        let mut mixed = fixture(LEGACY);
        mixed.extend(fixture(STRICT));
        let err = merge_traces(vec![("mixed.jsonl", mixed)]).unwrap_err();
        assert!(
            err.contains("refusing to pool") && err.contains("mixed.jsonl"),
            "{err}"
        );
    }

    #[test]
    fn report_refuses_run_ids_neither_runner_writes() {
        // A CHA-6 realtime trace sits in the same folder, so `fixtures/live/*.jsonl` finds it.
        let realtime = "openai_gpt-realtime-2.1-frame333.jsonl";
        for files in [
            vec![(realtime, fixture(realtime))],
            vec![(LEGACY, fixture(LEGACY)), (realtime, fixture(realtime))],
            vec![(realtime, fixture(realtime)), (LEGACY, fixture(LEGACY))],
        ] {
            let err = merge_traces(files).unwrap_err();
            assert!(
                err.contains(realtime) && err.contains("not a run ID"),
                "{err}"
            );
        }
        // The report recovers each run's case from its seed, so the run ID must agree.
        let mut wrong_seed = fixture(LEGACY);
        wrong_seed[0].seed += 1;
        let err = merge_traces(vec![(LEGACY, wrong_seed)]).unwrap_err();
        assert!(err.contains("not a run ID"), "{err}");
        // `bench::batch_id` writes lowercase hex, so an uppercase prefix is not a batch.
        let mut upper = fixture(STRICT);
        for e in &mut upper {
            let (batch, id) = e.run_id.split_once('/').unwrap();
            e.run_id = format!("{}/{id}", batch.to_uppercase());
        }
        let err = merge_traces(vec![(STRICT, upper)]).unwrap_err();
        assert!(err.contains("not a run ID"), "{err}");
    }

    #[tokio::test]
    async fn report_refuses_an_empty_file_or_no_files() {
        let sonnet = fixture("cha7-vision-sonnet.jsonl");
        for files in [
            vec![("empty.jsonl", vec![])],
            vec![("sonnet.jsonl", sonnet), ("empty.jsonl", vec![])],
        ] {
            let err = merge_traces(files).unwrap_err();
            assert!(err.contains("empty.jsonl"), "{err}");
        }
        assert!(cli(&["report".to_owned()]).await.is_err());
    }

    #[test]
    fn report_refuses_the_same_file_given_twice() {
        let sonnet = fixture("cha7-vision-sonnet.jsonl");
        let err = merge_traces(vec![("a", sonnet.clone()), ("a", sonnet)]).unwrap_err();
        assert!(err.contains("is in both a and a"), "{err}");
    }

    #[test]
    fn report_refuses_readiness_events_that_contradict_the_run_id() {
        let is_readiness = |e: &BenchEvent| {
            matches!(
                e.event,
                EventKind::PrefixReady { .. } | EventKind::PrefillDone {}
            )
        };
        let mut legacy = fixture(LEGACY);
        let warmed = legacy
            .iter()
            .find(|e| e.event == EventKind::PrefillSent {})
            .unwrap()
            .clone();
        legacy.push(BenchEvent {
            event: EventKind::PrefixReady { ready: true },
            ..warmed
        });
        let mut strict = fixture(STRICT);
        strict.retain(|e| !is_readiness(e));
        let mut half = fixture(STRICT);
        half.retain(|e| e.event != EventKind::PrefillDone {});
        for (name, events) in [(LEGACY, legacy), (STRICT, strict), (STRICT, half)] {
            let err = merge_traces(vec![(name, events)]).unwrap_err();
            assert!(err.contains("prefill_sent="), "{err}");
        }
    }

    #[test]
    fn each_runner_writes_run_ids_the_report_recognizes() {
        for name in ["cha7-stt.jsonl", LEGACY, "cha7-vision-sonnet.jsonl"] {
            let (rules, _) = merge_traces(vec![(name, fixture(name))]).unwrap();
            assert_eq!(rules, RunnerRules::Legacy, "{name}");
        }
        let (rules, _) = merge_traces(vec![(STRICT, fixture(STRICT))]).unwrap();
        assert_eq!(rules, RunnerRules::Strict);
        // No strict STT trace is committed, so use the fixed runner's ID builder. A live
        // vision trial is checked in `failed_warm_up_stops_the_trial_before_the_later_step`.
        let task = "stt:openrouter/deepgram/nova-3@deepgram";
        let mut stt = ev(
            &stt_run_id(&bench::batch_id(), task, "chatter", 4),
            0,
            EventKind::SpeechEnd {},
        );
        (stt.task, stt.seed) = (task.to_owned(), 4);
        let (rules, _) = merge_traces(vec![("stt", vec![stt])]).unwrap();
        assert_eq!(rules, RunnerRules::Strict);
    }

    #[test]
    fn legacy_stale_stratum_says_only_the_prefill_arm_saw_the_frame_move() {
        assert!(stale_stratum(RunnerRules::Legacy).contains("frame moved in the prefill arm only"));
        assert!(!stale_stratum(RunnerRules::Strict).contains("legacy"));
    }

    /// Runs every `prefill report` command published in the results doc through the CLI's
    /// loader, expanding a `*` in a file name as the shell would.
    fn published_reports() -> Vec<(RunnerRules, Vec<BenchEvent>)> {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        include_str!("../../../docs/m0/CHA-7-results.md")
            .lines()
            .filter_map(|l| l.strip_prefix("cargo run -p fd-daemon -- prefill report "))
            .map(|args| {
                let mut paths = Vec::new();
                for arg in args.split_whitespace() {
                    let (dir, name) = arg.rsplit_once('/').unwrap();
                    let Some((pre, post)) = name.split_once('*') else {
                        paths.push(root.join(arg));
                        continue;
                    };
                    let mut matched: Vec<PathBuf> = std::fs::read_dir(root.join(dir))
                        .unwrap()
                        .map(|e| e.unwrap().path())
                        .filter(|p| {
                            let n = p.file_name().unwrap().to_str().unwrap();
                            n.starts_with(pre) && n.ends_with(post)
                        })
                        .collect();
                    matched.sort();
                    paths.extend(matched);
                }
                let paths: Vec<String> = paths
                    .iter()
                    .map(|p| p.to_str().unwrap().to_owned())
                    .collect();
                load_report(&paths).unwrap()
            })
            .collect()
    }

    #[test]
    fn published_report_commands_reproduce_the_published_paired_first_actions() {
        let reports = published_reports();
        assert_eq!(reports.len(), 2, "original trials and strict re-check");
        assert_eq!(reports[0].0, RunnerRules::Legacy);
        assert_eq!(reports[1].0, RunnerRules::Strict);
        let arms = ["post_speech", "local_prep", "prefill"];
        let first_action = |events: &[BenchEvent], arm: &str, provider: &str| {
            let task = format!("{arm}:{provider}");
            let paired: Vec<BenchEvent> = events
                .iter()
                .filter(|e| e.task == task && !frame_moves(e.seed))
                .cloned()
                .collect();
            bench::summarize(&paired).first_action[1].unwrap()
        };
        // Per command: paired first actions per arm, and validated-call medians in ms for
        // post-speech, local preparation and prefill, as published.
        let haiku = "anthropic/claude-haiku-5-5";
        for (events, n, medians) in [
            (&reports[0].1, 6, [970, 989, 990]),
            (&reports[1].1, 2, [967, 896, 858]),
        ] {
            for (arm, median) in arms.into_iter().zip(medians) {
                let s = first_action(events, arm, haiku);
                let ms = (s.median_ns + 500_000) / 1_000_000;
                assert_eq!((s.n, ms), (n, median), "{arm}");
            }
        }
        // Nemotron's arms rank on different sets of successful steps, as published.
        let nemotron = "openrouter/nvidia/nemotron-3.5-super-vl@together+mille";
        let n = arms.map(|arm| first_action(&reports[0].1, arm, nemotron).n);
        assert_eq!(n, [6, 5, 5]);
    }

    /// Reads one HTTP/1.1 request, headers and body, and returns it as text.
    async fn read_request(sock: &mut tokio::net::TcpStream) -> String {
        use tokio::io::AsyncReadExt;
        let mut buf = Vec::new();
        let mut chunk = [0; 8192];
        loop {
            let n = sock.read(&mut chunk).await.unwrap();
            buf.extend_from_slice(&chunk[..n]);
            let text = String::from_utf8_lossy(&buf).into_owned();
            let Some(end) = text.find("\r\n\r\n") else {
                assert!(n > 0, "connection closed mid-headers");
                continue;
            };
            let len = text[..end]
                .lines()
                .find_map(|l| {
                    let l = l.to_ascii_lowercase();
                    l.strip_prefix("content-length:")
                        .map(|v| v.trim().parse::<usize>().unwrap())
                })
                .unwrap_or(0);
            if buf.len() >= end + 4 + len || n == 0 {
                return text;
            }
        }
    }

    /// A local stand-in for the provider: HTTP 500 to the warm-up, which is not streamed,
    /// and `sse` to every streamed completion. Returns its URL and a request counter.
    async fn mock_provider(sse: &'static str) -> (String, Arc<AtomicUsize>) {
        use tokio::io::AsyncWriteExt;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/v1/messages", listener.local_addr().unwrap());
        let requests = Arc::new(AtomicUsize::new(0));
        let counter = requests.clone();
        tokio::spawn(async move {
            loop {
                let (mut sock, _) = listener.accept().await.unwrap();
                let counter = counter.clone();
                tokio::spawn(async move {
                    let streamed = read_request(&mut sock).await.contains(r#""stream":true"#);
                    counter.fetch_add(1, Ordering::SeqCst);
                    let (status, body) = if streamed {
                        ("200 OK", sse)
                    } else {
                        ("500 Internal Server Error", r#"{"type":"error"}"#)
                    };
                    let resp = format!(
                        "HTTP/1.1 {status}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    sock.write_all(resp.as_bytes()).await.unwrap();
                });
            }
        });
        (url, requests)
    }

    #[tokio::test]
    async fn failed_warm_up_stops_the_trial_before_the_later_step() {
        let (url, requests) = mock_provider(ANTHROPIC_SSE).await;
        let live = Live {
            http: http_client().unwrap(),
            provider: anthropic(),
            key: "test".into(),
            url,
        };
        let mut events = Vec::new();
        let batch = bench::batch_id();
        let result = vision_trial(&live, &batch, Condition::Prefill, 0, 1, &mut events).await;
        assert_eq!(
            requests.load(Ordering::SeqCst),
            2,
            "only warm-up and step 0"
        );
        assert!(result.unwrap_err().contains("unknown"));
        // The partial trace keeps step 0 and the warm-up's unknown cost, and nothing later.
        assert!(
            events
                .iter()
                .any(|e| e.step == 0 && e.event == EventKind::Dispatched {})
        );
        assert!(events.iter().any(|e| matches!(
            e.event,
            EventKind::Usage {
                call: UsageCall::Warm,
                cost_micro_usd: None,
                ..
            }
        )));
        assert!(events.iter().all(|e| e.step == 0));
        // The report reads the fixed runner's partial trace as strict.
        assert_eq!(
            merge_traces(vec![("trial", events)]).unwrap().0,
            RunnerRules::Strict
        );
    }

    fn stt(status: reqwest::StatusCode, reply: Value) -> Vec<BenchEvent> {
        let playback = CASES.iter().find(|c| c.name == "playback").unwrap();
        let mut events = Vec::new();
        let mut trace = Trace {
            events: &mut events,
            run_id: "s".into(),
            task: "stt:test".into(),
            seed: 0,
            origin: Instant::now(),
        };
        record_stt(&mut trace, playback, status, &reply);
        events
    }

    #[test]
    fn stt_reply_without_text_is_a_failed_call_not_a_clean_playback() {
        let transcribed = |events: &[BenchEvent]| {
            events
                .iter()
                .filter(|e| matches!(e.event, EventKind::TranscriptFinal { .. }))
                .count()
        };
        let usage = |events: &[BenchEvent]| {
            events
                .iter()
                .filter(|e| matches!(e.event, EventKind::Usage { .. }))
                .count()
        };
        let ok = reqwest::StatusCode::OK;
        for reply in [
            stt(ok, json!({"error": {"message": "upstream failed"}})),
            stt(ok, json!({"text": null})),
            stt(reqwest::StatusCode::BAD_GATEWAY, json!({"text": ""})),
        ] {
            assert!(failed(&reply, FailureCode::IncompleteResponse), "{reply:?}");
            assert_eq!((transcribed(&reply), usage(&reply)), (0, 1));
        }
        let heard = stt(ok, json!({"text": "Today's forecast"}));
        assert!(heard.iter().any(|e| matches!(
            e.event,
            EventKind::TranscriptFinal {
                false_trigger: true,
                ..
            }
        )));
        let silent = stt(ok, json!({"text": ""}));
        assert_eq!(
            transcribed(&silent),
            1,
            "an empty transcript is a valid reply"
        );
    }

    #[test]
    fn truncated_response_is_incomplete_even_when_the_first_click_parses() {
        let truncated = ANTHROPIC_SSE.replace(
            r#""stop_reason":"tool_use""#,
            r#""stop_reason":"max_tokens""#,
        );
        assert_ne!(truncated, ANTHROPIC_SSE);
        let events = record(&anthropic(), &truncated);
        assert!(failed(&events, FailureCode::IncompleteResponse));
        assert_eq!(complete_costs(&events), vec![Some(64)], "call still priced");
        assert_eq!(bench::summarize(&events).first_try_successes, 0);

        let click = r#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"execute_action_burst","arguments":"{\"burst_id\":\"b\",\"steps\":[{\"kind\":\"click\",\"at\":{\"x\":680,\"y\":422},\"button\":\"left\",\"count\":1}]}"}}]}}]}"#;
        for reason in ["length", "content_filter", "error"] {
            let finish = format!(
                r#"data: {{"choices":[{{"delta":{{}},"finish_reason":"{reason}"}}],"usage":{{"prompt_tokens":1,"completion_tokens":1,"cost":0.0001}}}}"#
            );
            let events = record(&openrouter(), &format!("{click}\n{finish}\n"));
            assert!(failed(&events, FailureCode::IncompleteResponse), "{reason}");
            assert_eq!(bench::summarize(&events).first_try_successes, 0);
        }
    }

    #[test]
    fn command_cases_exist_in_frame_a_and_stale_case_in_both_frames() {
        for case in CASES.iter().filter_map(|c| c.target) {
            assert!(TARGETS_A.iter().any(|t| t.0 == case), "{case}");
        }
        assert!(TARGETS_B.iter().any(|t| t.0 == "Priya Raman"));
        assert!(TARGETS_B.iter().any(|t| t.0 == "Close"));
    }
}
