# judgelint-blood

judgelint, written in [Blood](https://blood-lang.org). It follows
[judgelint](https://github.com/jpcamara/judgelint) 0.2.4, the Rust version:
the same commands, config, rule files, providers, reports and exit codes.
The two can share a cache file. See that README for how to use judgelint.

It uses less memory than the Rust version and does its own work faster. Most
of a real run is spent waiting for the model, and there the two take the same
time. See [Benchmarks](#benchmarks).

## Building

You need Blood 0.0.19.

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood build --release        # writes ./judgelint
```

It uses Blood's `http`, `yaml` and `walk` packages. It contains no C.

## Testing

```sh
blood check
blood test
blood lint
```

The other checks compare against the Rust version, so build that first. You
also need Ruby with minitest.

```sh
git clone --branch v0.2.4 https://github.com/jpcamara/judgelint ../judgelint-0.2.4
(cd ../judgelint-0.2.4 && cargo build --release)
```

Run the Rust version's end-to-end tests against this binary:

```sh
export JUDGELINT_BINARY=$PWD/judgelint
(cd ../judgelint-0.2.4 && ruby -Itest -e 'Dir["test/*_test.rb"].sort.each { |f| require File.expand_path(f) }')
```

Run both binaries on the same projects and compare them:

```sh
script/differential.rb ../judgelint-0.2.4/target/release/judgelint ./judgelint
```

This starts a mock model on localhost and runs 276 cases. For each one it
compares the exit code, stdout, stderr, the requests sent and the cache file
written. Two of the cases delay one request and fail if that delays any
others. It takes a few minutes, partly because one case waits through every
retry.

## Code

Everything is in one namespace, `judgelint`. Unit tests are in the
`*_tests.blood` file next to the code they test.

| File | Contents |
|---|---|
| `main.blood` | Argument parsing and `main` |
| `commands.blood` | `check`, `test`, `rules`, `providers` and `init` |
| `config.blood`, `providers.blood` | `.judgelint.yml` and the built-in providers |
| `project.blood`, `git.blood`, `changes.blood` | Finding files and what changed in them |
| `spec.blood`, `rule.blood`, `fields.blood`, `glob.blood` | Reading conventions and rule files |
| `conventions.blood` | The `CONVENTIONS.md` that `init` writes |
| `source.blood`, `question.blood`, `plan.blood` | Building the list of requests |
| `cache.blood` | The cache file |
| `client.blood`, `protocol.blood`, `send.blood` | Sending requests and reading answers |
| `ipv6.blood` | IPv6 support for the `http` package |
| `settle.blood`, `verdict.blood` | Turning answers into verdicts |
| `report.blood`, `paint.blood`, `usage.blood` | Reports, colors and cost |

[DESIGN.md](DESIGN.md) explains the main design choices and the measurements
behind them.

## Benchmarks

```sh
script/bench.rb ../judgelint-0.2.4/target/release/judgelint ./judgelint
script/bench.rb ../judgelint-0.2.4/target/release/judgelint ./judgelint --git
```

You need hyperfine 2 and rustc. The script checks that both binaries print
the same thing, then alternates between them. Both talk to the same mock
model.

These are mean wall times and peak memory on an Apple M5 Pro with 18 cores and
macOS 27, measured on December 23, 2026:

| Case | Rust | Blood |
|---|---|---|
| plan | 574 ms, 45.3 MB | 542 ms, 38.4 MB |
| cold | 171 ms, 28.2 MB | 142 ms, 14.2 MB |
| warm | 79.3 ms, 14.5 MB | 58.1 ms, 11.0 MB |
| small | 14.2 ms, 8.0 MB | 12.4 ms, 4.7 MB |
| slow | 2.15 s, 27.2 MB | 2.09 s, 14.6 MB |
| flat | 4.20 s, 19.5 MB | 4.20 s, 8.3 MB |
| varied | 6.85 s, 18.8 MB | 7.03 s, 8.0 MB |
| plan, in git | 656 ms, 41.6 MB | 566 ms, 39.2 MB |
| cold, in git | 182 ms, 27.8 MB | 146 ms, 14.5 MB |
| warm, in git | 86.3 ms, 14.1 MB | 59.4 ms, 11.2 MB |

- **plan** reads 50,000 files, works out the requests, and stops at the cost
  limit without sending any.
- **cold** checks 5,000 files with an empty cache. The mock answers at once.
- **warm** checks the same files with every answer cached.
- **small** checks 40 files with every answer cached.
- **slow** is cold with every answer delayed by 10 ms.
- **flat** checks 640 files with every answer delayed by 200 ms.
- **varied** checks 640 files with mixed delays: mostly 100 to 300 ms, one in
  ten 500 to 1,000 ms, and one in fifty 2 seconds.

Neither version is faster in flat or varied. Both keep 32 requests open, so the
mock's delays set the time, and which version comes out slightly ahead in varied
changes from one run of the benchmark to the next.

## Differences from the Rust version

- `--help` and usage errors are worded and laid out by Blood's `std.cli`.
  `--base` or `--pr` before a command other than `check` is reported as an
  unexpected argument. The exit code is still 2.
- Errors that come from a library, such as a YAML syntax error or a failed
  connection, use the Blood library's wording after judgelint's own.
- The `User-Agent` header says `blood`.
- When a host has both IPv4 and IPv6 addresses, the IPv4 addresses are tried
  first. Rust uses the order the system gives.
- Requests go out in plan order. Rust's threads send them in whatever order
  they get to them. When a run fails, the requests already sent can differ.
- New cache records can be in a different order. Both versions read either
  file.
- A host name is looked up once a minute. Rust looks it up for every new
  connection.
- If the cache file is truncated or becomes unreadable during a run, the run
  fails with a cache error.
- If the last write to stdout fails, the exit code is 2. Rust ignores that
  error.
- If a model's answer repeats a JSON key, the first value is used. Rust uses
  the last.
- Outside a git repository, files whose names aren't valid UTF-8 are skipped.
