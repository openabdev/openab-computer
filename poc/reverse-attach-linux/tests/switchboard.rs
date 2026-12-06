use std::fs::{self, OpenOptions};
use std::io::Write;
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};
use tungstenite::handshake::server::{Request, Response};
use tungstenite::protocol::frame::coding::CloseCode;
use tungstenite::protocol::CloseFrame;
use tungstenite::{Message, WebSocket};

struct Scratch(PathBuf);
impl Scratch {
    fn new() -> Self {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path =
            std::env::temp_dir().join(format!("oab-switchboard-{}-{nonce}", std::process::id()));
        fs::create_dir(&path).unwrap();
        Self(path)
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct Daemon(Child);
impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
        if thread::panicking() {
            if let Some(stderr) = self.0.stderr.take() {
                let mut text = String::new();
                let _ =
                    std::io::Read::read_to_string(&mut std::io::BufReader::new(stderr), &mut text);
                eprintln!("{text}");
            }
        }
    }
}

fn accept(listener: &TcpListener, daemon: &mut Daemon, secret: &str) -> WebSocket<TcpStream> {
    listener.set_nonblocking(true).unwrap();
    let deadline = Instant::now() + Duration::from_secs(12);
    let stream = loop {
        match listener.accept() {
            Ok((stream, _)) => break stream,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                assert!(Instant::now() < deadline, "node did not dial");
                assert!(
                    daemon.0.try_wait().unwrap().is_none(),
                    "node exited before attach"
                );
                thread::sleep(Duration::from_millis(20));
            }
            Err(e) => panic!("accept: {e}"),
        }
    };
    stream.set_nonblocking(false).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    stream
        .set_write_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    tungstenite::accept_hdr(stream, |request: &Request, response: Response| {
        assert_eq!(request.uri().path(), "/vm/attach");
        assert_eq!(
            request.headers()["Authorization"],
            format!("Bearer {secret}")
        );
        Ok(response)
    })
    .unwrap()
}

fn rpc(socket: &mut WebSocket<TcpStream>, id: &str, method: &str, params: Value) -> Value {
    socket
        .send(Message::Text(
            json!({
                "jsonrpc":"2.0", "id": id, "method": method, "params": params
            })
            .to_string(),
        ))
        .unwrap();
    loop {
        match socket
            .read()
            .unwrap_or_else(|e| panic!("{method} ({id}): {e}"))
        {
            Message::Text(text) => {
                let reply: Value = serde_json::from_str(&text).unwrap();
                assert_eq!(reply["id"], id);
                return reply;
            }
            Message::Ping(_) => socket.flush().unwrap(),
            other => panic!("expected RPC reply: {other:?}"),
        }
    }
}

fn close(socket: &mut WebSocket<TcpStream>, code: u16) {
    socket
        .close(Some(CloseFrame {
            code: CloseCode::from(code),
            reason: "".into(),
        }))
        .unwrap();
    // Wait for the peer to process the close frame before dropping the stream.
    assert!(matches!(
        socket.read(),
        Ok(Message::Close(_)) | Err(tungstenite::Error::ConnectionClosed)
    ));
}

#[test]
fn outbound_process_serves_observe_without_http_and_redials_only_when_allowed() {
    let scratch = Scratch::new();
    let path = scratch.0.join("secret");
    let mut file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&path)
        .unwrap();
    file.write_all(b"test-secret-one\n").unwrap();
    drop(file);

    let mock = TcpListener::bind("127.0.0.1:0").unwrap();
    let occupied = TcpListener::bind("127.0.0.1:0").unwrap();
    let bind = occupied.local_addr().unwrap();
    let mut daemon = Daemon(
        Command::new(env!("CARGO_BIN_EXE_oab-computer"))
            .arg("--switchboard")
            .arg(format!("ws://{}/vm/attach", mock.local_addr().unwrap()))
            .arg("--switchboard-secret-file")
            .arg(&path)
            .env("BIND", bind.to_string())
            .env_remove("MCP_INSECURE_LOCAL")
            .env_remove("MCP_TOKEN")
            .env_remove("MCP_TOKEN_FILE")
            .env_remove("MCP_ALLOW_LOGIN")
            .stderr(Stdio::piped())
            .spawn()
            .unwrap(),
    );

    let mut socket = accept(&mock, &mut daemon, "test-secret-one");
    drop(occupied);
    assert!(TcpStream::connect_timeout(&bind, Duration::from_millis(150)).is_err());
    let init = rpc(
        &mut socket,
        "sb-init",
        "initialize",
        json!({"protocolVersion":"2025-06-18"}),
    );
    assert_eq!(init["result"]["protocolVersion"], "2025-06-18");
    socket
        .send(Message::Text(
            json!({"jsonrpc":"2.0","method":"notifications/initialized"}).to_string(),
        ))
        .unwrap();
    let list = rpc(&mut socket, "sb-list", "tools/list", json!({}));
    let mut names: Vec<_> = list["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|tool| tool["name"].as_str().unwrap())
        .collect();
    names.sort_unstable();
    assert_eq!(names, ["screenshot", "sys_info"]);
    let sys = rpc(
        &mut socket,
        "sb-sys",
        "tools/call",
        json!({"name":"sys_info","arguments":{}}),
    );
    assert!(sys["error"].is_null() && sys["result"]["content"].is_array());
    assert_ne!(sys["result"]["isError"], true);
    let denied = rpc(
        &mut socket,
        "sb-denied",
        "tools/call",
        json!({"name":"bash","arguments":{}}),
    );
    assert!(!denied["error"].is_null() || denied["result"]["isError"] == true);

    fs::write(&path, b"test-secret-two\n").unwrap();
    close(&mut socket, 1001);
    let mut socket = accept(&mock, &mut daemon, "test-secret-two");
    close(&mut socket, 4003);
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if let Some(status) = daemon.0.try_wait().unwrap() {
            assert!(status.success());
            break;
        }
        assert!(Instant::now() < deadline, "revoked node did not stop");
        thread::sleep(Duration::from_millis(20));
    }
    let mut log = String::new();
    std::io::Read::read_to_string(&mut daemon.0.stderr.take().unwrap(), &mut log).unwrap();
    assert!(!log.contains("test-secret-one") && !log.contains("test-secret-two"));
}

#[test]
fn incomplete_mode_fails_before_http_start() {
    let output = Command::new(env!("CARGO_BIN_EXE_oab-computer"))
        .args(["--switchboard-profile", "observe"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("--switchboard is required"));
}
