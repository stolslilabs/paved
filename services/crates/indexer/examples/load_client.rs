//! The load measure of #1226 (`scripts/services/load.sh`): a closed-loop HTTP/1.1 load client, `load_client <addr>
//! <seconds> <connections> <targets file>`. Each connection is kept alive and sends one request at a time, taking the
//! targets in turn; every answer must be 200. Prints the requests a second and the latency percentiles. `seconds` 0:
//! one pass, each target once.
// A measuring tool: a bad argument or a broken connection ends it with a panic.
#![allow(clippy::unwrap_used, clippy::expect_used, clippy::print_stdout, clippy::print_stderr)]
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let addr = args[1].clone();
    let seconds: u64 = args[2].parse().unwrap();
    let connections: usize = args[3].parse().unwrap();
    let targets: Arc<Vec<String>> = Arc::new(
        std::fs::read_to_string(&args[4])
            .unwrap()
            .lines()
            .map(str::to_owned)
            .collect(),
    );
    let next = Arc::new(AtomicUsize::new(0));
    let end = Instant::now() + Duration::from_secs(if seconds == 0 { 3600 } else { seconds });
    let once = seconds == 0;
    let started = Instant::now();
    let threads: Vec<_> = (0..connections)
        .map(|_| {
            let (addr, targets, next) = (addr.clone(), targets.clone(), next.clone());
            std::thread::spawn(move || {
                let connect = || {
                    let stream = TcpStream::connect(&addr).unwrap();
                    stream.set_nodelay(true).unwrap();
                    (stream.try_clone().unwrap(), BufReader::new(stream))
                };
                let (mut writer, mut reader) = connect();
                let mut latencies = Vec::new();
                let mut errors = 0usize;
                let mut line = String::new();
                while Instant::now() < end {
                    let n = next.fetch_add(1, Ordering::Relaxed);
                    if once && n >= targets.len() {
                        break;
                    }
                    let target = &targets[n % targets.len()];
                    let sent = Instant::now();
                    line.clear();
                    let sent_ok = write!(writer, "GET {target} HTTP/1.1\r\nHost: {addr}\r\n\r\n").is_ok()
                        && reader.read_line(&mut line).is_ok_and(|n| n > 0);
                    if !sent_ok || !line.starts_with("HTTP/1.1 200") {
                        errors += 1;
                        (writer, reader) = connect();
                        continue;
                    }
                    let (mut length, mut chunked) = (0, false);
                    loop {
                        line.clear();
                        reader.read_line(&mut line).unwrap();
                        if line == "\r\n" {
                            break;
                        }
                        let lower = line.to_ascii_lowercase();
                        if let Some(v) = lower.strip_prefix("content-length:") {
                            length = v.trim().parse().unwrap();
                        }
                        if lower.starts_with("transfer-encoding:") && lower.contains("chunked") {
                            chunked = true;
                        }
                    }
                    if chunked {
                        loop {
                            line.clear();
                            reader.read_line(&mut line).unwrap();
                            let size = usize::from_str_radix(line.trim(), 16).unwrap();
                            let mut chunk = vec![0; size + 2];
                            reader.read_exact(&mut chunk).unwrap();
                            if size == 0 {
                                break;
                            }
                        }
                    } else {
                        let mut body = vec![0; length];
                        reader.read_exact(&mut body).unwrap();
                    }
                    latencies.push(sent.elapsed());
                }
                (latencies, errors)
            })
        })
        .collect();
    let mut all = Vec::new();
    let mut errors = 0;
    for t in threads {
        let (l, e) = t.join().unwrap();
        all.extend(l);
        errors += e;
    }
    let elapsed = started.elapsed().as_secs_f64();
    all.sort();
    let p = |q: f64| all[((all.len() as f64 * q) as usize).min(all.len() - 1)].as_secs_f64() * 1e3;
    println!(
        "errors {errors} requests {} rps {:.0} p50 {:.3} ms p99 {:.3} ms max {:.3} ms",
        all.len(),
        all.len() as f64 / elapsed,
        p(0.5),
        p(0.99),
        p(1.0)
    );
}
