//! The World's fan-out measure (#1233 part 9): `load_socket <sockets> <messages> <rate>` serves the social service in
//! this process on a fresh file, opens `sockets` guest sockets following the World in a child process (`load_socket
//! clients <addr> <sockets> <messages>`), then posts `messages` signed World messages through the service's own path,
//! `rate` a second (0: one after the other, as fast as they are taken). Prints the messages a second, the latency from a
//! post to its last reader, the sockets dropped, and the service's memory per socket (its resident size with the sockets
//! open, less without, over their count). Writers take turns, with the service's clock 7 seconds on at each turn, so
//! that the World's rate limits never refuse a message.
// A measuring tool: a bad argument or a broken connection ends it with a panic.
#![allow(clippy::unwrap_used, clippy::expect_used, clippy::print_stdout, dead_code)]

#[path = "../tests/common/mod.rs"]
mod common;

use std::io::{BufRead, BufReader};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use common::{Chain, Indexer, ORIGIN, START, TempFile, Writer, chain_id};
use futures_util::{SinkExt, StreamExt};
use paved_protocol::Felt;
use paved_social::store::Store;
use paved_social::{LoginSetup, Player, Social, WorldSetup, routes};
use tokio_tungstenite::tungstenite::Message;

const WRITERS: usize = 50;

fn micros() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_micros() as u64
}

fn resident_kb() -> u64 {
    let status = std::fs::read_to_string("/proc/self/status").unwrap();
    let line = status.lines().find(|l| l.starts_with("VmRSS:")).unwrap();
    line.split_whitespace().nth(1).unwrap().parse().unwrap()
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let arg = |n: usize| args[n].parse::<usize>().unwrap();
    let runtime = tokio::runtime::Runtime::new().unwrap();
    if args[1] == "clients" {
        return runtime.block_on(clients(args[2].clone(), arg(3), arg(4)));
    }
    runtime.block_on(serve(arg(1), arg(2), arg(3) as u64));
}

async fn serve(sockets: usize, messages: usize, rate: u64) {
    let file = TempFile::new("load-socket");
    let (clock, indexer) = (Arc::new(AtomicU64::new(START)), Arc::new(Indexer::default()));
    let read = clock.clone();
    let login = LoginSetup {
        origin: ORIGIN.into(),
        chain_id: chain_id(),
        accounts: Arc::new(Chain::default()),
        guild: None,
    };
    let world = WorldSetup {
        levels: indexer.clone(),
        words: Vec::new(),
    };
    let social = Social::new(Store::open(&file.0).unwrap(), login, world, move || {
        read.load(Ordering::SeqCst)
    })
    .unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app = axum::Router::new().nest("/v1", routes(social.clone()));
    tokio::spawn(async move { axum::serve(listener, app).await });

    // The writers and their posts, signed before the clock starts.
    let mut players = Vec::new();
    let mut posts = Vec::new();
    for i in 0..WRITERS {
        let mut writer = Writer::keyed(Felt::from(0x1000 + i as u64), Felt::from(7 + i as u64));
        indexer.0.lock().unwrap().insert(writer.account, 10);
        let token = social.start_session(writer.account, writer.key).await.unwrap().token;
        players.push(Player {
            account: writer.account,
            public_key: writer.key,
            token,
        });
        posts.push(
            (0..messages.div_ceil(WRITERS))
                .map(|turn| writer.post(&format!("m{}", turn * WRITERS + i), 0, START + 7 * turn as u64))
                .collect::<Vec<_>>(),
        );
    }

    let idle = resident_kb();
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args([
            "clients",
            &addr.to_string(),
            &sockets.to_string(),
            &messages.to_string(),
        ])
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
    assert_eq!(lines.next().unwrap().unwrap(), "ready");
    tokio::time::sleep(Duration::from_secs(1)).await;
    let open = resident_kb();

    let mut sent = vec![0u64; messages];
    let mut pace = tokio::time::interval(Duration::from_micros(1_000_000 / rate.max(1)));
    for (k, at) in sent.iter_mut().enumerate() {
        let (turn, i) = (k / WRITERS, k % WRITERS);
        clock.store(START + 7 * turn as u64, Ordering::SeqCst);
        if rate > 0 {
            pace.tick().await;
        }
        *at = micros();
        social
            .post_world(players[i].clone(), posts[i][turn].clone())
            .await
            .unwrap();
    }

    let (mut latencies, mut last, mut dropped) = (Vec::new(), 0, String::new());
    for line in lines.map(Result::unwrap) {
        match line.split_once(' ') {
            Some(("dropped", n)) => dropped = n.to_owned(),
            Some((k, at)) => {
                let (k, at): (usize, u64) = (k.parse().unwrap(), at.parse().unwrap());
                latencies.push(at.saturating_sub(sent[k]));
                last = last.max(at);
            }
            None => {}
        }
    }
    child.wait().unwrap();
    latencies.sort_unstable();
    let pct = |p: usize| {
        latencies
            .get((latencies.len() * p / 100).min(latencies.len().saturating_sub(1)))
            .map_or(0, |l| l / 1000)
    };
    let seconds = (last.saturating_sub(sent[0])) as f64 / 1e6;
    println!(
        "sockets {sockets} messages {messages} rate {rate}: delivered {} in {seconds:.2} s, {:.0} messages/s, {:.0} frames/s; \
         to the last reader p50 {} ms, p99 {} ms, max {} ms; dropped {dropped}; memory {} kB idle, {} kB with the sockets, {:.1} kB per socket",
        latencies.len(),
        latencies.len() as f64 / seconds,
        (latencies.len() * sockets) as f64 / seconds,
        pct(50),
        pct(99),
        pct(100),
        idle,
        open,
        (open.saturating_sub(idle)) as f64 / sockets as f64,
    );
}

/// `sockets` guests following the World; prints `ready` once each is subscribed, then, per message, when its last
/// reader got it, and the sockets closed before the end.
async fn clients(addr: String, sockets: usize, messages: usize) {
    let counts: Arc<Vec<AtomicU32>> = Arc::new((0..messages).map(|_| AtomicU32::new(0)).collect());
    let lasts: Arc<Vec<AtomicU64>> = Arc::new((0..messages).map(|_| AtomicU64::new(0)).collect());
    let (ready, dropped) = (Arc::new(tokio::sync::Semaphore::new(0)), Arc::new(AtomicUsize::new(0)));
    let gate = Arc::new(tokio::sync::Semaphore::new(200));
    let mut tasks = Vec::new();
    for _ in 0..sockets {
        let (addr, counts, lasts, ready, dropped) = (
            addr.clone(),
            counts.clone(),
            lasts.clone(),
            ready.clone(),
            dropped.clone(),
        );
        let permit = gate.clone().acquire_owned().await.unwrap();
        tasks.push(tokio::spawn(async move {
            let (mut ws, _) = tokio_tungstenite::connect_async(format!("ws://{addr}/v1/socket"))
                .await
                .unwrap();
            ws.send(Message::text(r#"{"type":"subscribe","conversation":"world"}"#))
                .await
                .unwrap();
            ws.next().await.unwrap().unwrap();
            drop(permit);
            ready.add_permits(1);
            let mut got = 0;
            while got < messages {
                let Ok(Some(Ok(Message::Text(text)))) = tokio::time::timeout(Duration::from_secs(30), ws.next()).await
                else {
                    dropped.fetch_add(1, Ordering::Relaxed);
                    return;
                };
                let Some(start) = text.find(r#""text":"m"#) else {
                    continue;
                };
                let digits: String = text[start + 9..].chars().take_while(char::is_ascii_digit).collect();
                let k: usize = digits.parse().unwrap();
                got += 1;
                if counts[k].fetch_add(1, Ordering::Relaxed) + 1 == sockets as u32 {
                    lasts[k].store(micros(), Ordering::Relaxed);
                }
            }
        }));
    }
    let _ = ready.acquire_many(sockets as u32).await.unwrap();
    println!("ready");
    for task in tasks {
        task.await.unwrap();
    }
    for (k, at) in lasts.iter().enumerate() {
        let at = at.load(Ordering::Relaxed);
        if at > 0 {
            println!("{k} {at}");
        }
    }
    println!("dropped {}", dropped.load(Ordering::Relaxed));
}
