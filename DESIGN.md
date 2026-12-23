# Design notes

These notes cover the parts of judgelint that decide its speed and memory use:
finding files, reading them, planning requests, the cache, and sending. The
measurements are from an Apple M5 Pro with 18 cores, on macOS with APFS. They
were taken during development, so they can differ a little from the README's
table.

## Where the time goes

Three things account for most of a run, whichever language it's written in:

- **Opening files.** Each `open` takes about 12 µs, and calls from several
  threads compete for locks in the kernel. Opening, reading and closing 50,000
  files takes 0.63 to 0.72 s on one thread, 0.56 s on two, 0.46 s on four, and
  0.59 to 0.69 s on eight. judgelint uses four, as the Rust version does.
- **Running git.** `git ls-files` takes 6.5 ms in a 40-file repository. That is
  more than half of the Rust version's time on the small benchmark.
- **Waiting for the model.**

The remaining work is what this version tries to reduce. It avoids a second
pass over the file list, extra copies of each file, parsing built-in data at
startup, and a thread per request.

## Finding files

In a git repository, judgelint checks the files that `git ls-files` lists.
Outside one, it walks the directory.

Reading git's index directly would save starting a process. But the list also
keeps ignored files such as `.env` from being sent to a model, and a second
implementation of git's ignore rules could get a case wrong. So judgelint asks
git.

The Rust version checks that each listed path is a file before it reads any of
them, which takes about 70 ms for 50,000 files. This version finds out when it
opens the file. Symbolic links are rare and are handled separately: judgelint
resolves the link, checks that the target is inside the project and listed by
git, and opens the target.

The walk uses one thread. A run on 50,000 files with a rule that matches none
of them takes 31 ms, against 33 ms for Rust. Using four threads might save
12 ms, but every function that expands a pattern would then need access to the
task scheduler.

## Reading files

A file must be a regular file inside the project, with no symbolic link
anywhere in its path. Rust asks the kernel to enforce this in one call.
`std.sys.Fs.open` can refuse a link only in the last part of a path, so this
version opens each directory in turn with `std.os.DirFd` and refuses links at
each step. It keeps the directory open while it reads the files in it. This
takes the same time as opening each file by its full path.

Each worker reads into one buffer that it reuses.

## Planning

For each file and group of rules, the plan needs the size of the text that
would be sent, its SHA-256, and the questions to ask.

The Rust version builds the text, encodes it as JSON, and hashes the JSON.
This version writes the encoded text straight into a reused buffer and hashes
that. The same code builds the text again when the request is sent, so the
hash always matches what was sent.

The plan keeps about 120 bytes per file and group of rules. It doesn't keep
the file's contents.

Many files have the same questions, so each worker keeps a table of the
question sets it has seen. The key is built in a reused buffer.

Planning 50,000 files takes 517 to 537 ms. A test program that only opens,
reads and hashes them takes 495 ms. The number of workers matters most:

| Workers | 1 | 2 | 3 | 4 | 8 |
|---|---|---|---|---|---|
| Time (ms) | 896 | 663 | 579 | 544 | 614 |

Two other changes made no difference and were dropped: giving workers batches
of 100 to 1,000 files, and keeping every parent directory open.

## The cache

The cache file is a header followed by records. Each record has a 32-byte key,
a count, and that many 64-bit floats.

The first version loaded the whole file. It was fast but used 17.6 MB on the
warm benchmark, against 14.2 MB for Rust. Reading each answer with its own
system call, as Rust does, takes 20,000 calls on that benchmark.

This version reads the file once and keeps 16 bytes per record: the first
eight bytes of the key and the record's position. It sorts that index and uses
binary search to find a key, then compares the full key in the file. Each
worker reads the file in 16 KB blocks. Answers are saved in roughly the order
they're needed again, so the next one is usually in the same block. This was as
fast as loading the whole file and used less memory.

New answers are collected in memory and appended while the file is locked.
Before appending, judgelint checks the records that other runs have added since
it last looked. It won't write to a file that has been replaced or truncated.

## Sending requests

The sender has to:

- keep 32 requests open for as long as there are more to send
- retry what the Rust version retries, after the same waits, without delaying
  other requests
- read each file again just before sending it, and stop if it changed
- stop starting requests after one fails for good, and save the answers that
  did arrive
- use a limited amount of memory for any number of files

`http.Client` can send one request, or send a list and return when all of it is
done. It can't return each response as it arrives. Three designs were built and
measured. The cold case sends 5,000 requests to a mock that answers at once.
The flat and varied cases send 640 requests to a mock that waits, as described
in the README. Memory is from the flat case.

| Design | cold | flat | varied | Memory |
|---|---|---|---|---|
| Rust | 167 ms | 4.19 s | 7.2 to 7.6 s | 19.2 MB |
| Batches of 32 with `execute_all` | 142 ms | 4.24 s | 28.5 s | 9.1 MB |
| 32 tasks, each calling `execute` | 257 ms | 4.20 s | 7.2 s | 17.1 MB |
| One task using `http.ClientReactorCore` | 135 ms | 4.17 s | 7.2 to 7.3 s | 8.2 MB |

**Batches of 32** came first. Every batch waits for its slowest response, so
the varied case took four times as long as Rust. The early benchmarks missed
this because their mock answered at once.

**32 tasks** fixed that, but the tasks share one `http.Client` and spend most
of their time waiting for its lock.

**One task** is the design in use. `http.ClientReactorCore` is the event loop
that `http.Client` is built on. One task starts requests, reads responses and
schedules retries. Nothing is shared, so it needs no locks.

Some details:

- A request waiting to be retried still counts towards the 32. The Rust version
  works this way too, because its thread sleeps. With 150 files and a model
  that always returns 500, both versions send 128 requests.
- When several requests fail, judgelint reports the one that comes first in the
  plan.
- Two more tasks read files and build requests ahead of time, 32 at a time. At
  most three batches are waiting. One such task takes 143 ms on the cold case,
  two take 133 ms, and more don't help.
- `http.Client` would normally look up hosts, load certificates, and resend a
  request when a reused connection turns out to be closed. judgelint does these
  itself, with the `http` package's own functions.

### Retries

judgelint does its own retries because the `http` package's rules differ. The
package doesn't resend a POST and doesn't treat status 529 as temporary.

A refused connection fails at once, because nothing is listening on that port.
Any other connection failure is retried after 2, 4 and 8 seconds, as in the
Rust version. The `http` package reports both as `RequestError.Connect` and
keeps only the text of the system error. `is_connection_refused` in
`client.blood` compares that text with what Blood prints for `ECONNREFUSED`. A
test connects to a closed port and will fail if a new version of Blood changes
the text.

### IPv6

The `http` package only connects to IPv4 addresses. In Blood, host lookup and
the network are services that a program can replace, so `ipv6.blood` provides
both. When a host has an IPv6 address, the lookup returns a stand-in from
240.0.0.0/4, a reserved block of IPv4 addresses that no real host uses. When
the package connects to the stand-in, the network layer connects to the IPv6
address instead. TLS certificates are still checked against the host name from
the URL.

IPv4 addresses are tried first, so a host with both kinds still works on a
network where IPv6 is broken.

### Tests

The unit tests in `send_tests.blood` run the sender against a small server on
localhost, defined in `model_tests.blood`. They cover a normal answer, a retry,
a slow response, a request that fails for good, and a response that isn't JSON.
In the slow test, the server holds the first of 40 requests until the other 39
have arrived.

`script/differential.rb` has two similar cases that compare both binaries. The
mock delays one request of 150 and counts how many others arrive only after
that one is answered. The batch design fails with 118.

## Threads

Four tasks read and plan. One task sends, and up to two prepare requests.
During the benchmarks this version used at most 5 threads. Rust used 9 while
planning and 52 while sending.

## Startup

The built-in providers are a table in the source, so no YAML is parsed for
them. Patterns are matched directly and never compiled. A Blood program starts
in 1.2 ms.
