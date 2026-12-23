//! A decision-model endpoint on localhost for the benchmarks. It answers both
//! protocols the same way as the stub in the end-to-end tests: yes with
//! probability 0.9 when the request mentions SMELL, and 0.1 otherwise. Each
//! connection stays open and has a thread to itself, so the mock doesn't slow
//! a run down unless a delay is requested.
//!
//! The first part of the request's path can request a delay before the
//! answer. One mock therefore serves every case, and a config selects the
//! delay with its `api_base`:
//!
//!   /flat/200/...  200 ms before every answer
//!   /varied/7/...  100 to 300 ms for most requests, 500 to 1,000 ms for one
//!                  in ten and 2 s for one in fifty. A hash of the request's
//!                  body and the number chooses the delay, so every client
//!                  gets the same delays, and a different number gives a
//!                  different set.
//!
//! usage: mock [PORT]   (prints the port it listens on, then serves)

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::time::Duration;

enum Json {
    Null,
    Bool,
    Number,
    Text(String),
    List(Vec<Json>),
    Object(Vec<(String, Json)>),
}

struct Parser<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl Parser<'_> {
    fn space(&mut self) {
        while self.at < self.bytes.len() && self.bytes[self.at].is_ascii_whitespace() {
            self.at += 1;
        }
    }

    fn text(&mut self) -> Option<String> {
        self.at += 1;
        let mut out = Vec::new();
        loop {
            let byte = *self.bytes.get(self.at)?;
            self.at += 1;
            match byte {
                b'"' => return Some(String::from_utf8_lossy(&out).into_owned()),
                b'\\' => {
                    let escaped = *self.bytes.get(self.at)?;
                    self.at += 1;
                    match escaped {
                        b'n' => out.push(b'\n'),
                        b't' => out.push(b'\t'),
                        b'r' => out.push(b'\r'),
                        b'u' => {
                            let hex = std::str::from_utf8(self.bytes.get(self.at..self.at + 4)?).ok()?;
                            let code = u32::from_str_radix(hex, 16).ok()?;
                            self.at += 4;
                            let mut buffer = [0; 4];
                            out.extend(char::from_u32(code).unwrap_or('?').encode_utf8(&mut buffer).as_bytes());
                        }
                        other => out.push(other),
                    }
                }
                other => out.push(other),
            }
        }
    }

    fn value(&mut self) -> Option<Json> {
        self.space();
        match *self.bytes.get(self.at)? {
            b'"' => self.text().map(Json::Text),
            b'{' => {
                self.at += 1;
                let mut pairs = Vec::new();
                loop {
                    self.space();
                    match *self.bytes.get(self.at)? {
                        b'}' => {
                            self.at += 1;
                            return Some(Json::Object(pairs));
                        }
                        b',' => self.at += 1,
                        _ => {
                            let key = self.text()?;
                            self.space();
                            self.at += 1;
                            pairs.push((key, self.value()?));
                        }
                    }
                }
            }
            b'[' => {
                self.at += 1;
                let mut items = Vec::new();
                loop {
                    self.space();
                    match *self.bytes.get(self.at)? {
                        b']' => {
                            self.at += 1;
                            return Some(Json::List(items));
                        }
                        b',' => self.at += 1,
                        _ => items.push(self.value()?),
                    }
                }
            }
            b't' => {
                self.at += 4;
                Some(Json::Bool)
            }
            b'f' => {
                self.at += 5;
                Some(Json::Bool)
            }
            b'n' => {
                self.at += 4;
                Some(Json::Null)
            }
            _ => {
                while self.at < self.bytes.len() && !matches!(self.bytes[self.at], b',' | b'}' | b']') {
                    self.at += 1;
                }
                Some(Json::Number)
            }
        }
    }
}

impl Json {
    fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Object(pairs) => pairs.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    fn text(&self) -> &str {
        match self {
            Json::Text(text) => text,
            _ => "",
        }
    }
}

fn quoted(text: &str) -> String {
    let mut out = String::from("\"");
    for c in text.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// The probabilities for a choice question. With a "breaks" option, "breaks"
/// gets the yes probability and "follows" gets the remainder. For a "where"
/// question, the first option gets 1.0.
fn spread(options: &[&str], yes: f64) -> Vec<(String, f64)> {
    if options.contains(&"breaks") {
        return vec![("breaks".into(), yes), ("follows".into(), 1.0 - yes), ("not_applicable".into(), 0.0)];
    }
    options.iter().enumerate().map(|(i, o)| (o.to_string(), if i == 0 { 1.0 } else { 0.0 })).collect()
}

fn answers(body: &[u8]) -> String {
    let yes = if body.windows(5).any(|w| w == b"SMELL") { 0.9 } else { 0.1 };
    let Some(payload) = (Parser { bytes: body, at: 0 }).value() else { return "{}".into() };
    let model = payload.get("model").map_or("", Json::text);
    let usage = r#""usage":{"input_tokens":10,"output_tokens":0}"#;
    let mut out = String::new();
    if payload.get("input").is_some() {
        let Some(Json::List(questions)) = payload.get("questions") else { return "{}".into() };
        let rendered: Vec<String> = questions
            .iter()
            .map(|q| {
                let name = quoted(q.get("name").map_or("", Json::text));
                if q.get("type").map_or("", Json::text) != "choice" {
                    return format!(r#"{{"type":"predicate","name":{name},"probability":{yes}}}"#);
                }
                let Some(Json::List(choices)) = q.get("choices") else { return "{}".into() };
                let values: Vec<&str> = choices.iter().map(|c| c.get("value").map_or("", Json::text)).collect();
                let pairs: Vec<String> = spread(&values, yes)
                    .iter()
                    .map(|(value, p)| format!(r#"{{"value":{},"probability":{p:?}}}"#, quoted(value)))
                    .collect();
                format!(r#"{{"type":"choice","name":{name},"probabilities":[{}]}}"#, pairs.join(","))
            })
            .collect();
        out.push_str(&format!(r#"{{"model":{},"answers":[{}],{usage}}}"#, quoted(model), rendered.join(",")));
        return out;
    }
    let Some(Json::Object(questions)) = payload.get("questions") else { return "{}".into() };
    let rendered: Vec<String> = questions
        .iter()
        .map(|(key, q)| {
            if q.get("type").map_or("", Json::text) != "choice" {
                return format!(r#"{}:{{"type":"noul","noul":{yes}}}"#, quoted(key));
            }
            let Some(Json::Object(criteria)) = q.get("criteria") else { return "{}".into() };
            let options: Vec<&str> = criteria.iter().map(|(name, _)| name.as_str()).collect();
            let pairs: Vec<String> =
                spread(&options, yes).iter().map(|(value, p)| format!("{}:{p:?}", quoted(value))).collect();
            format!(r#"{}:{{"type":"choice","probabilities":{{{}}}}}"#, quoted(key), pairs.join(","))
        })
        .collect();
    out.push_str(&format!(r#"{{"model":{},{usage},"answers":{{{}}}}}"#, quoted(&format!("{model}-stub")), rendered.join(",")));
    out
}

/// FNV-1a. It gives a body the same delay on every run.
fn hash(body: &[u8]) -> u64 {
    body.iter().fold(0xcbf2_9ce4_8422_2325, |h, b| (h ^ u64::from(*b)).wrapping_mul(0x0000_0100_0000_01b3))
}

/// The delay that `path` requests before the answer to `body`.
fn wait(path: &str, body: &[u8]) -> Duration {
    let mut parts = path.trim_start_matches('/').split('/');
    let millis = match parts.next() {
        Some("flat") => parts.next().and_then(|ms| ms.parse().ok()).unwrap_or(0),
        Some("varied") => {
            let deal: u64 = parts.next().and_then(|n| n.parse().ok()).unwrap_or(0);
            let h = (hash(body) ^ deal).wrapping_mul(0x9e37_79b9_7f4a_7c15) >> 16;
            match (h % 50, h % 10) {
                (0, _) => 2000,
                (_, 0) => 500 + (h / 50) % 501,
                _ => 100 + (h / 50) % 201,
            }
        }
        _ => 0,
    };
    Duration::from_millis(millis)
}

fn serve(stream: TcpStream) -> std::io::Result<()> {
    stream.set_nodelay(true)?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut stream = stream;
    let mut line = String::new();
    loop {
        line.clear();
        if reader.read_line(&mut line)? == 0 {
            return Ok(());
        }
        let path = line.split(' ').nth(1).unwrap_or("").to_string();
        let mut length = 0;
        loop {
            line.clear();
            if reader.read_line(&mut line)? == 0 || line == "\r\n" {
                break;
            }
            match line.split_once(':') {
                Some((name, value)) if name.eq_ignore_ascii_case("content-length") => {
                    length = value.trim().parse().unwrap_or(0);
                }
                _ => {}
            }
        }
        let mut body = vec![0; length];
        reader.read_exact(&mut body)?;
        let answer = answers(&body);
        let pause = wait(&path, &body);
        if !pause.is_zero() {
            std::thread::sleep(pause);
        }
        let head = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n",
            answer.len()
        );
        stream.write_all(&[head.as_bytes(), answer.as_bytes()].concat())?;
    }
}

fn main() -> std::io::Result<()> {
    let port = std::env::args().nth(1).unwrap_or_else(|| "0".into());
    let listener = TcpListener::bind(format!("127.0.0.1:{port}"))?;
    println!("{}", listener.local_addr()?.port());
    for stream in listener.incoming().flatten() {
        std::thread::spawn(move || serve(stream));
    }
    Ok(())
}
