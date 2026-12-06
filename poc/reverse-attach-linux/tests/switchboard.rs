use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use rustix::io::Errno;
use rustix::process::{self, Pid};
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

fn accept_stream(listener: &TcpListener, daemon: &mut Daemon) -> TcpStream {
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
    stream
}

fn accept(listener: &TcpListener, daemon: &mut Daemon, secret: &str) -> WebSocket<TcpStream> {
    tungstenite::accept_hdr(
        accept_stream(listener, daemon),
        |request: &Request, response: Response| {
            assert_eq!(request.uri().path(), "/vm/attach");
            assert_eq!(
                request.headers()["Authorization"],
                format!("Bearer {secret}")
            );
            Ok(response)
        },
    )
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
    let path = write_secret(&scratch, "test-secret-one");
    let mock = TcpListener::bind("127.0.0.1:0").unwrap();
    let occupied = TcpListener::bind("127.0.0.1:0").unwrap();
    let bind = occupied.local_addr().unwrap();
    let mut command = daemon_command(&mock, &path);
    command.env("BIND", bind.to_string());
    let mut daemon = Daemon(command.spawn().unwrap());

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
    for name in ["bash", "mouse", "key", "exec_start", "browser_navigate"] {
        let denied = rpc(
            &mut socket,
            "sb-denied",
            "tools/call",
            json!({"name":name,"arguments":{}}),
        );
        assert_eq!(denied["error"]["code"], -32602);
        assert_eq!(
            denied["error"]["message"],
            format!("Invalid params: unknown tool: {name}")
        );
    }

    // The first retry hits a temporarily absent file. It must recover on the
    // transient backoff, not the HTTP 401/403 cooldown.
    fs::remove_file(&path).unwrap();
    close(&mut socket, 1001);
    let (noticed, missing) = std::sync::mpsc::channel();
    let stderr = daemon.0.stderr.take().unwrap();
    let logs = thread::spawn(move || {
        use std::io::BufRead;
        let mut log = String::new();
        for line in std::io::BufReader::new(stderr).lines() {
            let line = line.unwrap();
            if line.contains("cannot open secret file; retrying") {
                let _ = noticed.send(());
            }
            log.push_str(&line);
            log.push('\n');
        }
        log
    });
    missing.recv_timeout(Duration::from_secs(8)).unwrap();
    write_secret(&scratch, "test-secret-two");
    let mut socket = accept(&mock, &mut daemon, "test-secret-two");
    close(&mut socket, 4003);
    assert_eq!(wait_for_exit(&mut daemon), 0);
    let log = logs.join().unwrap();
    assert!(!log.contains("test-secret-one") && !log.contains("test-secret-two"));
}

fn write_secret(scratch: &Scratch, secret: &str) -> PathBuf {
    let path = scratch.0.join("secret");
    let mut file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&path)
        .unwrap();
    writeln!(file, "{secret}").unwrap();
    path
}

fn daemon_command(mock: &TcpListener, path: &Path) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_oab-computer"));
    cmd.arg("--switchboard")
        .arg(format!("ws://{}/vm/attach", mock.local_addr().unwrap()))
        .arg("--switchboard-secret-file")
        .arg(path)
        .env_remove("MCP_INSECURE_LOCAL")
        .env_remove("MCP_TOKEN")
        .env_remove("MCP_TOKEN_FILE")
        .env_remove("MCP_ALLOW_LOGIN")
        .env_remove("MCP_UPSTREAM")
        .env("OAB_BROWSER", "off")
        .stderr(Stdio::piped());
    cmd
}

fn wait_for_exit(daemon: &mut Daemon) -> i32 {
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        if let Some(status) = daemon.0.try_wait().unwrap() {
            return status.code().unwrap();
        }
        assert!(Instant::now() < deadline, "node did not stop");
        thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn invalid_daemon_options_fail_before_http_start() {
    for args in [
        &["--switchboard-profile", "observe"][..],
        &["--switchbord", "ws://127.0.0.1/vm/attach"][..],
        &["-switchboard", "ws://127.0.0.1/vm/attach"][..],
        &["--unknown"][..],
    ] {
        let occupied = TcpListener::bind("127.0.0.1:0").unwrap();
        let mut daemon = Daemon(
            Command::new(env!("CARGO_BIN_EXE_oab-computer"))
                .args(args)
                .env("BIND", occupied.local_addr().unwrap().to_string())
                .env("MCP_INSECURE_LOCAL", "1")
                .stderr(Stdio::piped())
                .spawn()
                .unwrap(),
        );
        assert_eq!(wait_for_exit(&mut daemon), 2, "accepted {args:?}");
        let mut errors = String::new();
        daemon
            .0
            .stderr
            .take()
            .unwrap()
            .read_to_string(&mut errors)
            .unwrap();
        assert!(!errors.contains("control server listening") && !errors.contains("failed to bind"));
    }
}

#[test]
fn terminal_close_reaps_running_attached_bash() {
    for code in [4002, 4003] {
        let scratch = Scratch::new();
        let path = write_secret(&scratch, "owner-test-secret");
        let mock = TcpListener::bind("127.0.0.1:0").unwrap();
        let mut daemon = Daemon(
            daemon_command(&mock, &path)
                .args(["--switchboard-profile", "owner"])
                .spawn()
                .unwrap(),
        );
        let mut socket = accept(&mock, &mut daemon, "owner-test-secret");
        let _ = rpc(&mut socket, "init", "initialize", json!({}));
        socket.send(Message::Text(json!({"jsonrpc":"2.0","id":"running","method":"tools/call","params":{
            "name":"bash","arguments":{"cwd":scratch.0,"command":"echo $$ > pid; exec sleep 30"}
        }}).to_string())).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        let pid = loop {
            if let Some(pid) = fs::read_to_string(scratch.0.join("pid"))
                .ok()
                .and_then(|s| s.trim().parse().ok())
                .and_then(Pid::from_raw)
            {
                break pid;
            }
            assert!(Instant::now() < deadline, "fixture did not start");
            thread::sleep(Duration::from_millis(20));
        };
        assert_eq!(process::getpgid(Some(pid)), Ok(pid));
        close(&mut socket, code);
        assert_eq!(wait_for_exit(&mut daemon), 0);
        assert_eq!(process::test_kill_process(pid), Err(Errno::SRCH));
        assert_eq!(process::test_kill_process_group(pid), Err(Errno::SRCH));
    }
}

fn send_http_error(listener: &TcpListener, daemon: &mut Daemon, response: &str) {
    let mut stream = accept_stream(listener, daemon);
    let mut request = Vec::new();
    while !request.ends_with(b"\r\n\r\n") {
        assert!(request.len() < 4096);
        let mut byte = [0];
        stream.read_exact(&mut byte).unwrap();
        request.push(byte[0]);
    }
    assert!(String::from_utf8_lossy(&request)
        .to_ascii_lowercase()
        .contains("authorization: bearer synthetic-test"));
    stream.write_all(response.as_bytes()).unwrap();
}

#[test]
fn handshake_does_not_follow_redirect_or_send_secret_to_target() {
    let scratch = Scratch::new();
    let path = write_secret(&scratch, "synthetic-test");
    let mock = TcpListener::bind("127.0.0.1:0").unwrap();
    let target = TcpListener::bind("127.0.0.1:0").unwrap();
    target.set_nonblocking(true).unwrap();
    let mut daemon = Daemon(daemon_command(&mock, &path).spawn().unwrap());
    let response = format!("HTTP/1.1 302 Found\r\nLocation: ws://{}/vm/attach\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", target.local_addr().unwrap());
    send_http_error(&mock, &mut daemon, &response);
    // The next dial must return to the configured endpoint.
    let mut socket = accept(&mock, &mut daemon, "synthetic-test");
    assert_eq!(
        target.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
    close(&mut socket, 4002);
    assert_eq!(wait_for_exit(&mut daemon), 0);
}

#[test]
fn http_auth_rejection_does_not_use_the_fast_network_retry() {
    let scratch = Scratch::new();
    let path = write_secret(&scratch, "synthetic-test");
    let mock = TcpListener::bind("127.0.0.1:0").unwrap();
    let mut daemon = Daemon(daemon_command(&mock, &path).spawn().unwrap());
    send_http_error(
        &mock,
        &mut daemon,
        "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    );
    thread::sleep(Duration::from_millis(1600));
    assert_eq!(
        mock.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
    assert!(daemon.0.try_wait().unwrap().is_none());
}
