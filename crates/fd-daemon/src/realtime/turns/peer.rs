//! Scripted peer. Check messages after deserialization at the receiving socket.
use super::*;
use tokio::net::TcpStream;
use tokio_tungstenite::WebSocketStream;

pub(super) const SETUP_MS: u64 = 25;

type Socket = WebSocketStream<TcpStream>;

async fn expect(ws: &mut Socket, expected: Value) -> Result<()> {
    let Some(Message::Text(text)) = ws.next().await.transpose()? else {
        return Err("missing wire message".into());
    };
    let got: Value = serde_json::from_str(&text)?;
    if got != expected {
        return Err(format!(
            "wire mismatch: expected {}, got {}",
            expected["type"], got["type"]
        )
        .into());
    }
    Ok(())
}

// Construct the expected wire shape independently of the client's image_item.
async fn expect_image(ws: &mut Socket, state: usize) -> Result<()> {
    let url = format!("data:image/png;base64,{}", B64.encode(IMAGES[state]));
    expect(ws, json!({
        "type":"conversation.item.create",
        "item":{"type":"message","role":"user","content":[{"type":"input_image","image_url":url}]}
    })).await
}

async fn emit(ws: &mut Socket, event: Value) -> Result<()> {
    Ok(ws.send(Message::text(event.to_string())).await?)
}

pub(super) fn call(turn: usize) -> Value {
    let (x, y) = [(130, 108), (850, 448), (850, 448), (670, 108)][turn];
    let args = json!({"burst_id":format!("b{turn}"),"steps":[
        {"kind":"click","at":{"x":x,"y":y},"button":"left","count":1}]});
    json!({"type":"response.function_call_arguments.done","response_id":format!("r{turn}"),
        "call_id":format!("c{turn}"),"name":"execute_action_burst","arguments":args.to_string()})
}

pub(super) fn done(turn: usize) -> Value {
    let tool = call(turn);
    json!({"type":"response.done","response":{"id":format!("r{turn}"),"status":"completed",
        "output":[{"type":"function_call","call_id":tool["call_id"],"name":tool["name"],"arguments":tool["arguments"]}]}})
}

pub(super) async fn serve(
    listener: &TcpListener,
    model: &Model,
    pcm: &[i16],
    persistent: bool,
    manual: bool,
    press: tokio::sync::mpsc::Sender<()>,
) -> Result<Value> {
    let mut connections = 0;
    let mut images = 0;
    let mut chunks = 0;
    let mut cancels = 0;
    let mut verified = 0;
    let mut socket = None;
    for (turn, state) in [0, 1, 1, 2].into_iter().enumerate() {
        if socket.is_none() {
            let (tcp, _) = listener.accept().await?;
            tcp.set_nodelay(true)?;
            let mut ws = tokio_tungstenite::accept_hdr_async(
                tcp,
                |req: &tokio_tungstenite::tungstenite::handshake::server::Request, response| {
                    if req.uri().query()
                        != Some(&format!("model={}", model.slug.replace('/', "%2F")))
                        || req.headers().contains_key("Authorization")
                    {
                        return Err(tokio_tungstenite::tungstenite::http::Response::builder()
                            .status(400)
                            .body(None)
                            .unwrap());
                    }
                    Ok(response)
                },
            )
            .await?;
            let mut update = session_update(model);
            if manual {
                update["session"]["audio"]["input"]["turn_detection"] = Value::Null;
            }
            expect(&mut ws, update).await?;
            connections += 1;
            tokio::time::sleep(Duration::from_millis(SETUP_MS)).await;
            emit(&mut ws, json!({"type":"session.updated"})).await?;
            socket = Some(ws);
        }
        let ws = socket.as_mut().unwrap();
        expect_image(ws, state).await?;
        images += 1;
        let mut audio = pcm.to_vec();
        let n = pcm.len().div_ceil(CHUNK);
        audio.resize((n + if manual { 0 } else { SILENCE }) * CHUNK, 0);
        for (i, samples) in audio.chunks_exact(CHUNK).enumerate() {
            if i == n / 2 {
                expect_image(ws, state).await?;
                images += 1;
            }
            let bytes: Vec<_> = samples.iter().flat_map(|s| s.to_le_bytes()).collect();
            expect(
                ws,
                json!({"type":"input_audio_buffer.append","audio":B64.encode(bytes)}),
            )
            .await?;
            chunks += 1;
            if i == 0 && !manual {
                emit(ws, json!({"type":"input_audio_buffer.speech_started"})).await?;
            }
        }
        let id = format!("r{turn}");
        if manual {
            expect(ws, json!({"type":"input_audio_buffer.commit"})).await?;
            emit(
                ws,
                json!({"type":"input_audio_buffer.committed","item_id":format!("u{turn}")}),
            )
            .await?;
            expect(ws, json!({"type":"response.create"})).await?;
        } else {
            emit(ws, json!({"type":"input_audio_buffer.speech_stopped"})).await?;
        }
        emit(ws, json!({"type":"response.created","response":{"id":id}})).await?;
        if persistent && turn == 2 {
            // Same coordinates as the current button. Geometry alone cannot reject this.
            if manual && !model.text_output {
                emit(
                    ws,
                    json!({"type":"response.output_audio.delta","response_id":"r1","delta":"AAA="}),
                )
                .await?;
            }
            emit(ws, json!({"type":"response.function_call_arguments.delta","response_id":"r1","delta":"{"})).await?;
            emit(ws, call(1)).await?;
            emit(ws, done(1)).await?;
        }
        emit(
            ws,
            json!({"type":"response.output_item.added","response_id":id}),
        )
        .await?;
        // The last command models a provider that skips streaming entirely.
        if turn != 3 {
            emit(ws, json!({"type":"response.function_call_arguments.delta","response_id":id,"delta":"{"})).await?;
        }
        emit(ws, call(turn)).await?;
        let cancel = turn == 1;
        if cancel {
            if manual {
                // The harness drives a local button press after sending arguments.
                press.send(()).await?;
                if !model.text_output {
                    emit(ws, json!({"type":"response.output_audio.delta","response_id":id,"delta":"AAA="})).await?;
                }
            } else {
                emit(ws, json!({"type":"input_audio_buffer.speech_started"})).await?;
            }
            if manual {
                // Put completion on the wire without waiting for cancellation.
                emit(ws, done(turn)).await?;
            }
            expect(ws, json!({"type":"response.cancel","response_id":id})).await?;
            cancels += 1;
        }
        if !manual || !cancel {
            emit(ws, done(turn)).await?;
        }
        expect(
            ws,
            json!({"type":"conversation.item.create","item":{"type":"function_call_output",
            "call_id":format!("c{turn}"),"output":if cancel {"cancelled"} else {"clicked"}}}),
        )
        .await?;
        if !cancel {
            expect_image(ws, state + 1).await?;
            images += 1;
            verified += 1;
        }
        if !persistent || turn + 1 == COMMANDS {
            if !matches!(ws.next().await.transpose()?, Some(Message::Close(_))) {
                return Err("extra message or unclean close".into());
            }
            socket = None;
        }
    }
    Ok(
        json!({"connections":connections,"images":images,"pcm_chunks":chunks,
        "cancels":cancels,"verified":verified}),
    )
}

#[tokio::test]
async fn early_release_clears_partial_audio_without_request_or_injection() -> Result<()> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let model = &MODELS[0];
    let pcm = [7; CHUNK * 4];
    let client = async {
        let mut session = Session::connect(&listener, model, Endpoint::Release(1)).await?;
        let mut board = Board::default();
        let (_press, mut resume) = tokio::sync::mpsc::channel(1);
        let result = session
            .command(&mut board, &pcm, Duration::from_millis(1), &mut resume)
            .await;
        assert_eq!(
            result.err().unwrap().to_string(),
            "release truncated speech"
        );
        assert!(board.driver.injected_steps.lock().unwrap().is_empty());
        session.ws.close(None).await?;
        Ok::<_, Box<dyn Error>>(())
    };
    let peer = async {
        let mut ws = tokio_tungstenite::accept_async(listener.accept().await?.0).await?;
        let mut update = session_update(model);
        update["session"]["audio"]["input"]["turn_detection"] = Value::Null;
        expect(&mut ws, update).await?;
        emit(&mut ws, json!({"type":"session.updated"})).await?;
        expect_image(&mut ws, 0).await?;
        expect(&mut ws, audio_append(&pcm[..CHUNK])).await?;
        expect(&mut ws, json!({"type":"input_audio_buffer.clear"})).await?;
        emit(&mut ws, json!({"type":"input_audio_buffer.cleared"})).await?;
        assert!(matches!(
            ws.next().await.transpose()?,
            Some(Message::Close(_))
        ));
        Ok::<_, Box<dyn Error>>(())
    };
    tokio::time::timeout(Duration::from_secs(5), async {
        tokio::try_join!(client, peer)
    })
    .await??;
    Ok(())
}
