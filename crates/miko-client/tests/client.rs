//! `miko-client` against an in-process daemon (fake backend).
#![allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]

use std::time::Duration;

use miko_client::{Client, SpawnOptions, shutdown_daemon};
use miko_core::{ErrorCode, MikoPaths};
use miko_daemon::testing::TestDaemon;
use serde_json::json;

#[tokio::test]
async fn unresponsive_handshake_times_out_without_replacing_the_daemon() {
    let tmp = tempfile::tempdir().unwrap();
    let socket = tmp.path().join("unresponsive.sock");
    let listener = tokio::net::UnixListener::bind(&socket).unwrap();
    let peer = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        tokio::time::sleep(Duration::from_secs(7)).await;
        drop(stream);
    });
    let start = std::time::Instant::now();
    let error = Client::connect(&socket, "test").await.unwrap_err();
    assert!(error.message.contains("handshake"));
    assert!(start.elapsed() < Duration::from_secs(7));
    assert!(!peer.is_finished(), "the existing server was left running");
    peer.abort();
}

#[tokio::test]
async fn wait_closed_observes_daemon_disconnect_even_when_already_closed() {
    let tmp = tempfile::tempdir().unwrap();
    let daemon = TestDaemon::start(tmp.path()).await.unwrap();
    let client = Client::connect(&daemon.paths.socket(), "test")
        .await
        .unwrap();
    assert!(
        tokio::time::timeout(Duration::from_millis(20), client.wait_closed())
            .await
            .is_err()
    );
    daemon.stop().await;
    tokio::time::timeout(Duration::from_secs(5), client.wait_closed())
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(1), client.wait_closed())
        .await
        .unwrap();
}

#[tokio::test]
async fn stale_daemon_is_detected_and_can_be_stopped() {
    let tmp = tempfile::tempdir().unwrap();
    let paths = MikoPaths::under(tmp.path().join("j"));
    let daemon = miko_daemon::Daemon::builder(miko_daemon::DaemonConfig {
        paths: paths.clone(),
        idle_timeout: None,
    })
    .version("0.0.0-old")
    .build()
    .unwrap();
    let serving = tokio::spawn(daemon.serve(std::future::pending()));
    while !paths.socket().exists() {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let e = Client::connect(&paths.socket(), "test").await.unwrap_err();
    assert_eq!(e.code, ErrorCode::DaemonStale);
    assert_eq!(e.data.unwrap()["daemon_version"], "0.0.0-old");
    shutdown_daemon(&paths.socket()).await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), serving)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert!(!paths.socket().exists());
}

#[tokio::test]
async fn spawns_miko_daemon_when_none_is_running() {
    let tmp = tempfile::tempdir().unwrap();
    let paths = MikoPaths::under(tmp.path().join("j"));
    // A stand-in `miko` that records how it was called and never listens.
    let marker = tmp.path().join("args.txt");
    let fake = tmp.path().join("miko");
    std::fs::write(
        &fake,
        format!("#!/bin/sh\necho \"$@\" > {}\n", marker.display()),
    )
    .unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o755)).unwrap();
    let opts = SpawnOptions {
        program: Some(fake),
        restart_stale: false,
        timeout: Some(Duration::from_secs(1)),
    };
    let e = Client::connect_or_spawn(&paths, "test", &opts)
        .await
        .unwrap_err();
    assert!(e.message.contains("did not start"), "{e}");
    // The spawned process may lag behind under load.
    for _ in 0..100 {
        if marker.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let log = std::fs::read_to_string(paths.logs.join("daemon.log")).unwrap_or_default();
    let args =
        std::fs::read_to_string(&marker).unwrap_or_else(|_| format!("no marker; log: {log}"));
    assert_eq!(args.trim(), "daemon");
    assert!(paths.logs.join("daemon.log").exists());
}

#[tokio::test]
async fn connect_or_spawn_uses_a_running_daemon() {
    let tmp = tempfile::tempdir().unwrap();
    let d = TestDaemon::start(tmp.path()).await.unwrap();
    let opts = SpawnOptions {
        program: Some("/nonexistent/miko".into()),
        ..Default::default()
    };
    let c = Client::connect_or_spawn(&d.paths, "test", &opts)
        .await
        .unwrap();
    c.call("daemon.status", json!({})).await.unwrap();
    d.stop().await;
    // The connection is gone: calls fail instead of hanging.
    let e = tokio::time::timeout(Duration::from_secs(5), c.call("device.list", json!({})))
        .await
        .unwrap();
    assert!(e.is_err());
}
