//! `fd-daemon realtime turns` compares reconnecting and persistent WebSockets locally.
//! Uses the benchmark's macOS say/afconvert speech cache. No account or device needed.
//! Each JSON line describes one model configuration and connection strategy. Both
//! send the same speech and PNGs. With --explicit-end each VAD run is paired
//! with a simulated button release at the final PCM chunk. The manual protocol
//! is a loopback hypothesis only. No live provider compatibility is implied.
//! The harness supersedes command two after sending arguments. Only the
//! persistent peer also replays that retired response.
//!
//! setup_us covers the handshake through session.updated (including a scripted 25 ms
//! delay), null on reuse. pre_speech_us spans initial image to first audio send,
//! included in speech_us which ends at the last speech chunk. From that chunk,
//! vad_us or commit_ack_us measures endpoint acknowledgment, verified_us marks
//! verified mock injection, and observed_us marks the changed screen send.
//! first_output_us marks item metadata, first_argument_delta_us the first
//! nonempty tool fragment (null without streaming), arguments_us the complete
//! arguments and done_us the terminal response. All are relative to speech end.
//! elapsed_us excludes setup. total_us includes setup and
//! excludes close. Only report a run after the peer verifies the entire exchange.
//! Local timing measures session reuse and the scripted VAD tail, not inference.
use super::*;
use std::collections::HashSet;
use tokio::net::TcpListener;

mod peer;

type Result<T> = std::result::Result<T, Box<dyn Error>>;
const IMAGES: [&[u8]; 4] = [
    include_bytes!("../../fixtures/realtime/turns/0.png"),
    include_bytes!("../../fixtures/realtime/turns/1.png"),
    include_bytes!("../../fixtures/realtime/turns/2.png"),
    include_bytes!("../../fixtures/realtime/turns/3.png"),
];
// Existing screen geometry. Only one blue control is visible at a time.
const BUTTONS: [&str; 4] = ["Save", "Share", "Export", "Archive"];
const COMMANDS: usize = 4;
const SILENCE: usize = SILENCE_DURATION_MS as usize / 20;

#[derive(Clone, Copy, PartialEq)]
enum Endpoint {
    Vad,
    // Fixture button-up position, independent of silence within the speech.
    Release(usize),
}

fn observation(state: usize) -> Value {
    image_item(&format!(
        "data:image/png;base64,{}",
        B64.encode(IMAGES[state])
    ))
}

fn output(id: &str, result: &str) -> Value {
    json!({"type":"conversation.item.create","item":{
        "type":"function_call_output","call_id":id,"output":result}})
}

#[derive(Default)]
struct Board {
    driver: MockOsDriver,
    state: usize,
}

impl Board {
    fn dispatch(&mut self, call: &Value) -> Result<Instant> {
        if call["name"] != "execute_action_burst" {
            return Err("unexpected tool".into());
        }
        let burst: SpeculativeActionBurst =
            serde_json::from_str(call["arguments"].as_str().ok_or("missing arguments")?)?;
        let [
            ActionStep::Click {
                at,
                button: MouseButton::Left,
                count: 1,
            },
        ] = burst.steps.as_slice()
        else {
            return Err("expected exactly one left click".into());
        };
        if self.state + 1 >= IMAGES.len() {
            return Err("unexpected action after final state".into());
        }
        let label = BUTTONS[self.state];
        if !target_rect(label).contains_half_open(*at) {
            return Err("stale or incorrect target".into());
        }
        *self.driver.next_hit_label.lock().unwrap() = Some(label.into());
        *self.driver.effect_override.lock().unwrap() = Some(ActionEffect::Reversible);
        let interrupted = AtomicBool::new(false);
        let report = BurstExecutor::new(&self.driver, &interrupted).execute_burst(&burst, "turns");
        let dispatched = Instant::now();
        // Advance the synthetic application only on a verified mock injection.
        let steps = self.driver.injected_steps.lock().unwrap();
        if report.aborted.is_some() || steps.get(self.state..) != Some(burst.steps.as_slice()) {
            return Err("mock dispatch mismatch".into());
        }
        self.state += 1;
        Ok(dispatched)
    }
}

fn completed_call<'a>(
    response: &Value,
    call: &'a Value,
    seen: &mut HashSet<String>,
) -> Result<&'a str> {
    let id = call["call_id"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or("missing call id")?;
    let Some([item]) = response["output"].as_array().map(Vec::as_slice) else {
        return Err("expected exactly one output".into());
    };
    if response["status"] != "completed"
        || item["type"] != "function_call"
        || ["name", "arguments", "call_id"]
            .iter()
            .any(|key| item[*key] != call[*key])
        || !seen.insert(id.into())
    {
        return Err("incomplete, inconsistent or duplicate call".into());
    }
    Ok(id)
}

struct Session {
    ws: Ws,
    endpoint: Endpoint,
    retired: HashSet<String>,
    calls: HashSet<String>,
}

impl Session {
    async fn connect(listener: &TcpListener, model: &Model, endpoint: Endpoint) -> Result<Self> {
        let request = model_request(&format!("ws://{}/", listener.local_addr()?), model)?;
        let ws = match endpoint {
            Endpoint::Vad => open_session(request, model).await?,
            Endpoint::Release(_) => {
                let (mut ws, _) = tokio_tungstenite::connect_async(request).await?;
                let mut update = session_update(model);
                update["session"]["audio"]["input"]["turn_detection"] = Value::Null;
                send(&mut ws, &update).await?;
                ws
            }
        };
        let mut session = Self {
            ws,
            endpoint,
            retired: HashSet::new(),
            calls: HashSet::new(),
        };
        session.expect("session.updated").await?;
        Ok(session)
    }

    async fn next(&mut self) -> Result<Value> {
        loop {
            let Some(Message::Text(text)) = self.ws.next().await.transpose()? else {
                return Err("expected WebSocket text".into());
            };
            let event: Value = serde_json::from_str(&text)?;
            let id = event["response_id"]
                .as_str()
                .or(event["response"]["id"].as_str());
            if event["type"] != "response.created" && id.is_some_and(|id| self.retired.contains(id))
            {
                continue;
            }
            return Ok(event);
        }
    }

    async fn expect(&mut self, kind: &str) -> Result<Value> {
        let event = self.next().await?;
        if event["type"] != kind {
            return Err(format!("expected {kind}, got {}", event["type"]).into());
        }
        Ok(event)
    }

    async fn stream_input(
        &mut self,
        state: usize,
        pcm: &[i16],
        pace: Duration,
    ) -> Result<(Instant, Instant)> {
        let image = observation(state);
        send(&mut self.ws, &image).await?;

        let mut mic = tokio::time::interval(pace);
        let n = pcm.len().div_ceil(CHUNK);
        let mut speech_end = None;
        let mut started = false;
        let mut i = 0;
        let end = match self.endpoint {
            Endpoint::Vad => n + SILENCE,
            Endpoint::Release(at) if at > 0 && at <= n => at,
            Endpoint::Release(_) => return Err("invalid release position".into()),
        };
        let mut first_audio = None;
        while i < end {
            tokio::select! {
                event = self.next() => {
                    if self.endpoint != Endpoint::Vad || started || event?["type"] != "input_audio_buffer.speech_started" {
                        return Err("unexpected event during input".into());
                    }
                    started = true;
                }
                _ = mic.tick() => {
                    if i == n / 2 {
                        send(&mut self.ws, &image).await?;
                    }
                    let mut chunk = [0; CHUNK];
                    if i < n {
                        let samples = &pcm[i * CHUNK..pcm.len().min((i + 1) * CHUNK)];
                        chunk[..samples.len()].copy_from_slice(samples);
                    }
                    first_audio.get_or_insert_with(Instant::now);
                    send(&mut self.ws, &audio_append(&chunk)).await?;
                    i += 1;
                    if i == n { speech_end = Some(Instant::now()); }
                }
            }
        }
        match self.endpoint {
            Endpoint::Vad => {
                if !started {
                    self.expect("input_audio_buffer.speech_started").await?;
                }
                self.expect("input_audio_buffer.speech_stopped").await?;
            }
            Endpoint::Release(_) if i < n => {
                // Only an offline fixture knows that speech remains after release.
                send(&mut self.ws, &json!({"type":"input_audio_buffer.clear"})).await?;
                self.expect("input_audio_buffer.cleared").await?;
                return Err("release truncated speech".into());
            }
            Endpoint::Release(_) => {
                send(&mut self.ws, &json!({"type":"input_audio_buffer.commit"})).await?;
                self.expect("input_audio_buffer.committed").await?;
            }
        }
        Ok((
            first_audio.ok_or("empty speech")?,
            speech_end.ok_or("empty speech")?,
        ))
    }

    async fn command(
        &mut self,
        board: &mut Board,
        pcm: &[i16],
        pace: Duration,
        resume: &mut tokio::sync::mpsc::Receiver<()>,
    ) -> Result<Stages> {
        let start = Instant::now();
        let (first_audio, speech_end) = self.stream_input(board.state, pcm, pace).await?;
        let recognized = Instant::now();
        let manual = self.endpoint != Endpoint::Vad;
        if manual {
            send(&mut self.ws, &json!({"type":"response.create"})).await?;
        }
        let created = self.expect("response.created").await?;
        let created_at = Instant::now();
        let id = created["response"]["id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or("missing response id")?;
        if self.retired.contains(id) {
            return Err("reused response id".into());
        }
        let mut cancelled = false;
        let mut call = None;
        let mut first = None;
        let mut first_argument_delta = None;
        let mut arguments = None;
        loop {
            // A new button press is local input, never a server VAD event in
            // manual mode. Prefer it even when a completion is already readable.
            let event = tokio::select! {
                biased;
                Some(()) = resume.recv(), if manual && !cancelled => None,
                event = self.next() => {
                    let event = event?;
                    if !manual && !cancelled && event["type"] == "input_audio_buffer.speech_started" {
                        None
                    } else {
                        Some(event)
                    }
                },
            };
            let Some(event) = event else {
                cancelled = true;
                send(
                    &mut self.ws,
                    &json!({"type":"response.cancel","response_id":id}),
                )
                .await?;
                continue;
            };
            match event["type"].as_str() {
                // Never play provider audio. In-flight output can outlive a press.
                Some("response.output_audio.delta") if event["response_id"] == id => {}
                Some("response.output_item.added") if event["response_id"] == id => {
                    first.get_or_insert_with(Instant::now);
                }
                Some("response.function_call_arguments.delta") if event["response_id"] == id => {
                    if call.is_none() && nonempty_delta(&event) {
                        first_argument_delta.get_or_insert_with(Instant::now);
                    }
                }
                Some("response.function_call_arguments.done")
                    if event["response_id"] == id && call.is_none() =>
                {
                    arguments = Some(Instant::now());
                    call = Some(event);
                }
                Some("response.done") if event["response"]["id"] == id => {
                    let done = Instant::now();
                    self.retired.insert(id.into());
                    let mut stages = Stages {
                        speech_us: us(speech_end - start),
                        pre_speech_us: us(first_audio - start),
                        vad_us: (!manual).then(|| us(recognized - speech_end)),
                        commit_ack_us: manual.then(|| us(recognized - speech_end)),
                        created_us: us(created_at - speech_end),
                        first_output_us: first.map(|t| us(t - speech_end)),
                        first_argument_delta_us: first_argument_delta.map(|t| us(t - speech_end)),
                        arguments_us: arguments.map(|t| us(t - speech_end)),
                        done_us: us(done - speech_end),
                        dispatch_us: None,
                        verified_us: None,
                        observed_us: None,
                        elapsed_us: 0,
                    };
                    if cancelled && event["response"]["status"] == "cancelled" {
                        stages.elapsed_us = us(start.elapsed());
                        return Ok(stages);
                    }
                    let call = call.ok_or("no call")?;
                    let call_id = completed_call(&event["response"], &call, &mut self.calls)?;
                    if cancelled {
                        send(&mut self.ws, &output(call_id, "cancelled")).await?;
                    } else {
                        let dispatched = board.dispatch(&call)?;
                        stages.dispatch_us = Some(us(dispatched - speech_end));
                        stages.verified_us = Some(us(speech_end.elapsed()));
                        send(&mut self.ws, &output(call_id, "clicked")).await?;
                        send(&mut self.ws, &observation(board.state)).await?;
                        stages.observed_us = Some(us(speech_end.elapsed()));
                    }
                    stages.elapsed_us = us(start.elapsed());
                    return Ok(stages);
                }
                _ => return Err("unexpected, duplicate or uncorrelated response event".into()),
            }
        }
    }
}

fn us(d: Duration) -> u64 {
    d.as_micros() as u64
}

#[derive(serde::Serialize)]
struct Stages {
    speech_us: u64,
    pre_speech_us: u64,
    vad_us: Option<u64>,
    commit_ack_us: Option<u64>,
    created_us: u64,
    first_output_us: Option<u64>,
    first_argument_delta_us: Option<u64>,
    arguments_us: Option<u64>,
    done_us: u64,
    dispatch_us: Option<u64>,
    verified_us: Option<u64>,
    observed_us: Option<u64>,
    elapsed_us: u64,
}

async fn compare(
    model: &Model,
    pcm: &[i16],
    persistent: bool,
    pace: Duration,
    endpoint: Endpoint,
) -> Result<Value> {
    if pcm.len() <= CHUNK {
        return Err("need at least two speech chunks".into());
    }
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let (press, mut resume) = tokio::sync::mpsc::channel(1);
    let client = async {
        let mut board = Board::default();
        let mut socket = None;
        let mut rows = Vec::new();
        for command in 0..COMMANDS {
            let start = Instant::now();
            let setup = if socket.is_none() {
                socket = Some(Session::connect(&listener, model, endpoint).await?);
                Some(us(start.elapsed()))
            } else {
                None
            };
            let session = socket.as_mut().unwrap();
            let stages = session.command(&mut board, pcm, pace, &mut resume).await?;
            let total = us(start.elapsed());
            rows.push(json!({
                "command": command + 1,
                "position": if command == 0 {"first"} else {"later"},
                "setup_us": setup,
                "stages": stages,
                "total_us": total,
                "state": board.state,
                "outcome": if stages.dispatch_us.is_some() { "verified" } else { "cancelled" }
            }));
            if !persistent || command + 1 == COMMANDS {
                session.ws.close(None).await?;
                socket = None;
            }
        }
        Ok::<_, Box<dyn Error>>(rows)
    };
    let server = peer::serve(
        &listener,
        model,
        pcm,
        persistent,
        endpoint != Endpoint::Vad,
        press,
    );
    let (rows, wire) = tokio::time::timeout(Duration::from_secs(30), async {
        tokio::try_join!(client, server)
    })
    .await??;
    Ok(
        json!({"model":model.slug,"mode":if persistent {"persistent"} else {"reconnect"},
        "transport":"offline-loopback",
        "endpoint":if endpoint == Endpoint::Vad {"server_vad"} else {"explicit_release"},
        "scripted_setup_ms":peer::SETUP_MS,"wire":wire,"commands":rows}),
    )
}

pub(super) async fn cli(args: &[String]) -> Result<()> {
    if !args.is_empty() && args != ["--explicit-end"] {
        return Err("usage: fd-daemon realtime turns [--explicit-end]".into());
    }
    let pcm = command_audio(Path::new("target/realtime/audio"), "Click the blue button.")?;
    let mut endpoints = vec![Endpoint::Vad];
    if !args.is_empty() {
        endpoints.push(Endpoint::Release(pcm.len().div_ceil(CHUNK)));
    }
    for model in &MODELS {
        for persistent in [false, true] {
            for &endpoint in &endpoints {
                println!(
                    "{}",
                    compare(model, &pcm, persistent, Duration::from_millis(20), endpoint).await?
                );
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn paired_wire_runs_recover_after_cancel_and_late_replay() {
        let pcm: Vec<_> = (-500..501).collect();
        for model in &MODELS {
            for persistent in [false, true] {
                let run = compare(
                    model,
                    &pcm,
                    persistent,
                    Duration::from_millis(1),
                    Endpoint::Vad,
                )
                .await
                .unwrap();
                assert_eq!(
                    run["wire"],
                    json!({"connections":if persistent {1} else {4},
                    "images":11,"pcm_chunks":112,"cancels":1,"verified":3})
                );
                for (i, state) in [1, 1, 2, 3].into_iter().enumerate() {
                    let row = &run["commands"][i];
                    assert_eq!(row["state"], state);
                    assert_eq!(row["setup_us"].is_null(), persistent && i > 0);
                    let stages = &row["stages"];
                    let mut last = 0;
                    for key in [
                        "vad_us",
                        "created_us",
                        "first_output_us",
                        "arguments_us",
                        "done_us",
                    ] {
                        let t = stages[key].as_u64().unwrap();
                        assert!(t >= last);
                        last = t;
                    }
                    let delta = &stages["first_argument_delta_us"];
                    if i == 3 {
                        assert!(delta.is_null());
                    } else {
                        let delta = delta.as_u64().unwrap();
                        assert!(delta >= stages["first_output_us"].as_u64().unwrap());
                        assert!(delta <= stages["arguments_us"].as_u64().unwrap());
                    }
                    for key in ["dispatch_us", "verified_us", "observed_us"] {
                        if i == 1 {
                            assert!(stages[key].is_null());
                        } else {
                            let t = stages[key].as_u64().unwrap();
                            assert!(t >= last);
                            last = t;
                        }
                    }
                    assert!(
                        row["total_us"].as_u64().unwrap()
                            >= row["setup_us"].as_u64().unwrap_or(0)
                                + stages["elapsed_us"].as_u64().unwrap()
                    );
                }
            }
        }
    }

    #[tokio::test]
    async fn release_keeps_long_pause_and_resume_then_suppresses_racing_tool_and_audio() {
        // More than 500 ms of silence inside a held command. The peer checks
        // every sample after the pause before it accepts the single commit.
        let mut pcm = vec![123; CHUNK];
        pcm.resize(CHUNK * (SILENCE + 2), 0);
        pcm.extend([456; CHUNK]);
        let chunks = pcm.len() / CHUNK;
        for persistent in [false, true] {
            let run = compare(
                &MODELS[1],
                &pcm,
                persistent,
                Duration::from_millis(1),
                Endpoint::Release(chunks),
            )
            .await
            .unwrap();
            assert_eq!(run["wire"]["pcm_chunks"], chunks * COMMANDS);
            assert_eq!(run["wire"]["cancels"], 1);
            assert_eq!(run["wire"]["verified"], 3);
            for (i, state) in [1, 1, 2, 3].into_iter().enumerate() {
                let row = &run["commands"][i];
                assert_eq!(row["state"], state);
                assert_eq!(row["setup_us"].is_null(), persistent && i > 0);
                let stages = &row["stages"];
                assert!(stages["vad_us"].is_null());
                assert!(
                    stages["commit_ack_us"].as_u64().unwrap()
                        <= stages["created_us"].as_u64().unwrap()
                );
                assert!(stages["arguments_us"].is_number());
                for key in ["dispatch_us", "verified_us", "observed_us"] {
                    assert_eq!(stages[key].is_null(), i == 1);
                }
            }
        }
    }

    #[test]
    fn stale_coordinates_and_multiple_steps_never_inject() {
        let mut board = Board::default();
        board.dispatch(&peer::call(0)).unwrap();
        assert!(board.dispatch(&peer::call(0)).is_err());
        let mut call = peer::call(1);
        let mut args: Value = serde_json::from_str(call["arguments"].as_str().unwrap()).unwrap();
        let step = args["steps"][0].clone();
        args["steps"].as_array_mut().unwrap().push(step);
        call["arguments"] = json!(args.to_string());
        assert!(board.dispatch(&call).is_err());
        assert_eq!(board.state, 1);
        assert_eq!(board.driver.injected_steps.lock().unwrap().len(), 1);
    }

    #[test]
    fn require_single_consistent_completed_output_and_unique_call_id() {
        let call = peer::call(0);
        let mut seen = HashSet::new();
        let response = &peer::done(0)["response"];
        for status in ["cancelled", "incomplete", "failed"] {
            let mut bad = response.clone();
            bad["status"] = json!(status);
            assert!(completed_call(&bad, &call, &mut seen).is_err());
        }
        let mut extra = response.clone();
        extra["output"]
            .as_array_mut()
            .unwrap()
            .push(response["output"][0].clone());
        assert!(completed_call(&extra, &call, &mut seen).is_err());
        assert!(completed_call(response, &peer::call(1), &mut seen).is_err());
        assert!(completed_call(response, &call, &mut seen).is_ok());
        assert!(completed_call(response, &call, &mut seen).is_err());
    }
}
