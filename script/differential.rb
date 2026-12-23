#!/usr/bin/env ruby
# frozen_string_literal: true

# Runs the Rust and Blood judgelint binaries on the same projects, against a
# mock model on localhost. It compares what each binary prints, its exit
# status, the requests it sends and the cache file it writes.
#
# usage: script/differential.rb RUST_BINARY BLOOD_BINARY [NAME_PATTERN]
#
# Each case builds a project in a new directory and runs one binary there.
# The directory is then rebuilt for the other binary. A case passes when
# stdout, stderr, the exit status, the requests and the cache file's records
# all match. Requests are compared as a set, because their order depends on
# timing. A case with `wording:` compares stderr only up to the given text,
# for failures that the two versions deliberately word differently (see the
# README). A case with `stall:` also fails if the Blood binary delays any
# other request until the mock has answered the stalled request.

require "socket"
require "tmpdir"
require "json"
require "fileutils"
require "open3"

RUST, BLOOD = File.expand_path(ARGV.fetch(0)), File.expand_path(ARGV.fetch(1))
ONLY = ARGV[2] && Regexp.new(ARGV[2])
CACHE = ".judgelint/cache.bin"
GIT_ENV = {
  "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@example.com", "GIT_AUTHOR_DATE" => "2026-01-01T00:00:00Z",
  "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@example.com", "GIT_COMMITTER_DATE" => "2026-01-01T00:00:00Z",
  "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_SYSTEM" => "/dev/null"
}.freeze
%w[GITHUB_BASE_REF GITHUB_EVENT_NAME GITHUB_EVENT_PATH GITHUB_REF GITHUB_SHA NO_COLOR FORCE_COLOR].each { |name| ENV.delete(name) }

# A decision-model endpoint that answers both protocols. When a request's
# state mentions REFUSE, every question is refused. Otherwise the answer is
# yes with probability 0.9 when the state mentions SMELL, and 0.1 when it
# doesn't. With `responses` (each [status, body, headers]), the mock sends
# those in order instead and repeats the last one. `stall` delays the first
# request that mentions STALL. `:slow` answers it after SLOW seconds.
# `:again` answers it with a 429 that asks for a retry after one second.
class Mock
  SLOW = 2.0

  attr_reader :requests, :port

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @ipv6_server = TCPServer.new("::1", @port)
    @requests = []
    @responses = nil
    @stall = nil
    @lock = Mutex.new
    @threads = [@server, @ipv6_server].map do |server|
      Thread.new { loop { Thread.new(server.accept) { |client| serve(client) } } }
    end
  end

  def base = "http://127.0.0.1:#{@port}"
  def ipv6_base = "http://[::1]:#{@port}"

  def reset(responses = nil, stall: nil)
    @lock.synchronize do
      @requests = []
      @responses = responses
      @stall = stall
    end
  end

  # The number of other requests that arrived only after the stalled request
  # was released. With `:slow` that is when its answer was written. With
  # `:again` it is when its retry arrived. Every other request counts if the
  # stalled request wasn't released.
  def held_up
    @lock.synchronize do
      stalled, others = @requests.partition { |r| r[:body].include?("STALL") }
      released = @stall == :slow ? stalled.first&.fetch(:answered, nil) : stalled[1]&.fetch(:arrived)
      released ? others.count { |r| r[:arrived] > released } : others.size
    end
  end

  private

  def serve(client)
    request_line = client.gets or return
    headers = {}
    while (line = client.gets) && line != "\r\n"
      name, value = line.split(":", 2)
      headers[name.downcase] = value.strip
    end
    body = client.read(headers.fetch("content-length").to_i)
    request = { path: request_line.split[1], body: body, arrived: Process.clock_gettime(Process::CLOCK_MONOTONIC),
                headers: headers.slice("authorization", "content-type", "accept", "x-team", "x-api-key") }
    count, stalled = @lock.synchronize do
      @requests << request
      [@requests.size, @stall && body.include?("STALL") ? @requests.count { |r| r[:body].include?("STALL") } : 0]
    end
    status, reply, extra = @responses ? @responses[[count - 1, @responses.size - 1].min] : [200, nil]
    status, reply, extra = 429, "{}", { "Retry-After" => "1" } if @stall == :again && stalled == 1
    sleep SLOW if @stall == :slow && stalled == 1
    reply ||= JSON.generate(answers(JSON.parse(body)))
    head = (extra || {}).map { |name, value| "#{name}: #{value}\r\n" }.join
    client.write "HTTP/1.1 #{status} Mock\r\nContent-Type: application/json\r\n#{head}" \
                 "Content-Length: #{reply.bytesize}\r\nConnection: close\r\n\r\n#{reply}"
    @lock.synchronize { request[:answered] = Process.clock_gettime(Process::CLOCK_MONOTONIC) }
  rescue StandardError
    nil
  ensure
    client.close
  end

  def answers(payload)
    state = (payload["state"] || payload["input"]).to_s
    usage = { "input_tokens" => state.size / 3, "output_tokens" => 0 }
    yes = state.include?("SMELL") ? 0.9 : 0.1
    refuse = state.include?("REFUSE")
    if payload.key?("input")
      listed = payload["questions"].map do |q|
        next { "type" => "refusal", "name" => q["name"] } if refuse
        next { "type" => "predicate", "name" => q["name"], "probability" => yes } unless q["type"] == "choice"

        spread = spread(q["choices"].map { |choice| choice["value"] }, yes)
        { "type" => "choice", "name" => q["name"],
          "probabilities" => spread.map { |value, p| { "value" => value, "probability" => p } } }
      end
      return { "model" => payload["model"], "answers" => listed, "usage" => usage }
    end
    keyed = payload["questions"].to_h do |key, q|
      next [key, { "type" => "refusal" }] if refuse
      next [key, { "type" => "noul", "noul" => yes }] unless q["type"] == "choice"

      [key, { "type" => "choice", "probabilities" => spread(q["criteria"].keys, yes) }]
    end
    { "model" => "#{payload['model']}-mock", "usage" => usage, "answers" => keyed }
  end

  # "breaks" gets the yes probability. For a "where" question, the second
  # option gets 1.0.
  def spread(options, yes)
    return { "breaks" => yes, "follows" => 1.0 - yes, "not_applicable" => 0.0 } if options.include?("breaks")

    options.each_with_index.to_h { |option, i| [option, i == [1, options.size - 1].min ? 1.0 : 0.0] }
  end
end

MOCK = Mock.new

def write(path, content)
  FileUtils.mkdir_p(File.dirname(path))
  File.binwrite(path, content)
end

def git(*args)
  out, err, status = Open3.capture3(GIT_ENV, "git", *args)
  raise "git #{args.join(' ')}: #{err}" unless status.success?

  out
end

def commit(message = "start")
  git("init", "-q", "-b", "main") unless File.directory?(".git")
  git("add", "-A")
  git("commit", "-q", "--allow-empty", "-m", message)
end

# Writes .judgelint.yml. By default it has one model, Jev on TypeSafe with
# its api_base set to the mock. `model` overrides that entry's settings,
# `models` replaces the list, and `config` adds top-level settings.
def config(model: {}, models: nil, **config)
  entry = { "provider" => "typesafe", "api_base" => MOCK.base, "api_key_env" => "JUDGELINT_TEST_KEY" }.merge(model)
  write(".judgelint.yml", JSON.generate({ "models" => models || [entry] }.merge(config.transform_keys(&:to_s))))
end

def rule(id, question: "Does this code smell?", extra: "", body: "Smelly code is hard to change.")
  write(".judgelint/rules/#{id}.md", "---\nquestion: #{question}\npaths: [\"app/**/*.rb\"]\n#{extra}\n---\n#{body}\n")
end

SPEC = <<~MD
  ---
  paths: ["app/**/*.rb"]
  ---
  # Conventions

  Our Ruby is plain.

  - **No silent rescues.** A rescue logs the error or re-raises it.

    Bad:

    ```ruby
    rescue StandardError # SMELL
      nil
    ```

    Good:

    ```ruby
    rescue Timeout => e
      raise
    ```

  - Methods are named for what they return (warning).
MD

def smelly
  config
  rule("smell")
  write("app/bad.rb", "SMELL\n")
  write("app/good.rb", "fine\n")
  write("lib/ignored.rb", "SMELL\n")
end

# Builds a project with a rule file, a spec with examples, a directory rule,
# a context file, a judgehint, a long file, and files that can't be sent.
def full(**settings)
  config(**settings)
  rule("smell", extra: "context: [\"docs/style.md\"]")
  write(".judgelint/rules/cohesive.md",
        "---\nquestion: Do these files fail to hang together?\nscope: directory\npaths: [\"app/*\"]\n---\nOne job.\n")
  write(".judgelint/rules/exports.md",
        "---\nquestion: Does this file export one thing?\nfail_when: no\npaths: [\"app/**/*.rb\"]\nseverity: warning\n---\n")
  write("CONVENTIONS.md", SPEC)
  write("docs/style.md", "Prefer small methods.\n")
  write("app/pay/bad.rb", "class Pay\n  SMELL = 1\nend\n")
  write("app/pay/good.rb", "class Good\nend\n")
  write("app/pay/hinted.rb", "# judgehint: the vendor needs this SMELL\nclass Hinted\nend\n")
  write("app/ship/long.rb", (1..95).map { |i| i == 60 ? "  SMELL\n" : "  line_#{i}\n" }.join)
  write("app/ship/refused.rb", "REFUSE\n")
  write("app/ship/empty.rb", "")
  write("app/ship/blob.rb", "a\0b")
  write("app/ship/##[error]odd name.rb", "fine\n")
  write("app/ship/crlf.rb", "one\r\ntwo\r\nlast")
  write("app/ship/unicode.rb", "# caf\u00e9 \u2717 \"quoted\" \\ tab\there\n")
  write("lib/other.rb", "SMELL\n")
end

def examples
  write(".judgelint/rules/smell/fail/bad.rb", "SMELL\n")
  write(".judgelint/rules/smell/pass/good.rb", "fine\n")
  write(".judgelint/rules/smell/pass/wrong.rb", "SMELL\n")
  write(".judgelint/rules/cohesive/pass/tidy/a.rb", "a\n")
  write(".judgelint/rules/cohesive/pass/tidy/b.rb", "b\n")
  write(".judgelint/rules/cohesive/fail/mixed/a.rb", "SMELL\n")
end

Case = Struct.new(:name, :build, :args, :env, :cache, :wording, :responses, :steps, :racing, :stall, :takes, keyword_init: true)
CASES = []

# Adds a case that runs `args` in the project that `build` creates.
#
#   cache: true   runs with the cache. Other cases run with --no-cache.
#   wording:      the text after which stderr is no longer compared, for a
#                 failure the two versions word differently. With an empty
#                 string, only whether stderr is empty is compared.
#   racing: true  compares the number of requests sent, not their contents.
#   stall:        makes the mock stall one request, and counts the requests
#                 that were delayed behind it.
#   takes:        the range of seconds each binary's run must take. It is
#                 used where the duration is the only evidence of how many
#                 times a failed connection was retried.
#   steps:        more runs in the same project, each written as
#                 [args, block to run first].
def add(name, args, build, env: {}, cache: false, wording: nil, responses: nil, steps: [], racing: false, stall: nil,
        takes: nil)
  CASES << Case.new(name: name, build: build, args: args, env: env, cache: cache, wording: wording,
                    responses: responses, steps: steps, racing: racing, stall: stall, takes: takes)
end

FULL = -> { full }
SMELLY = -> { smelly }
FULL_GIT = lambda {
  full
  write(".gitignore", "app/ship/ignored.rb\n")
  write("app/ship/ignored.rb", "SMELL\n")
  commit
  write("app/ship/untracked.rb", "SMELL\n")
}

# Commands and formats.
%w[text json github sarif].each do |format|
  add("check #{format}", ["--format", format], FULL)
  add("check #{format} in git", ["-f", format], FULL_GIT)
  add("check #{format} decisions", ["-f", format], -> { full(model: { "protocol" => "decisions", "path" => "/v1/decisions" }) })
end
add("check in color", [], FULL, env: { "FORCE_COLOR" => "1" })
add("check without color", [], FULL, env: { "FORCE_COLOR" => "1", "NO_COLOR" => "1" })
add("check named", ["check"], FULL)
add("check a file", ["app/pay/bad.rb"], FULL)
add("check a directory", ["check", "app/pay"], FULL)
add("check ./ paths", ["./app/ship/", "app/pay/good.rb", "-f", "json"], FULL)
add("check a file twice", ["app/pay/bad.rb", "app/pay/bad.rb"], FULL)
add("check an ignored file", ["lib/other.rb"], FULL)
add("check with -f given twice", ["-f", "json", "-f", "text"], SMELLY)
add("options after the command", ["rules", "-f", "json", "-y"], FULL)
add("rules", ["rules"], FULL)
add("rules in git", ["rules"], FULL_GIT)
add("providers", ["providers"], -> {})
add("init", ["init"], -> {})
add("init when CONVENTIONS.md exists", ["init"], -> { write("CONVENTIONS.md", "mine\n") })
add("test in a project with no rules", ["test"], -> { config }, steps: [[["test", "-f", "json"], nil]], env: {})
add("version", ["--version"], -> {})
add("short version", ["-v"], -> {})
add("test", ["test"], -> { full; examples })
add("test json", ["test", "--format", "json"], -> { full; examples })
add("test one rule", ["test", "smell"], -> { full; examples })
add("test a spec's rule", ["test", "CONVENTIONS/no-silent-rescues"], -> { full; examples })
add("test with unknown rule names", ["test", "nope", "smell", "missing"], -> { full; examples })
add("test without examples", ["test"], SMELLY)
add("test with only a failing example", ["test"], -> { smelly; write(".judgelint/rules/smell/fail/bad.rb", "SMELL\n") })
add("test decisions", ["test"], -> { full(model: { "protocol" => "decisions" }); examples })

# Rules and specs.
add("a README with paths is a spec", [], lambda {
  config
  write("README.md", "---\npaths: [\"src/*.rb\"]\n---\n- Keep it short.\n- **No globals.** They hide state.\n")
  write("docs/README.md", "- Not a spec.\n")
  write("src/a.rb", "SMELL\n")
  write("src/b.rb", "ok\n")
})
add("a spec in a directory applies to that directory", ["-f", "json"], lambda {
  config
  write("billing/CONVENTIONS.md", "- Amounts are integers of cents.\n")
  write("billing/charge.rb", "SMELL\n")
  write("billing/test/charge_test.rb", "SMELL\n")
  write("other/x.rb", "SMELL\n")
})
add("rule ids that collide", ["rules"], -> { smelly; rule("Smell") })
add("no rules", [], -> { config; write("app/a.rb", "x\n") })
add("a rule without a question", ["rules"], -> { config; write(".judgelint/rules/x.md", "---\npaths: [\"a\"]\n---\n") })
add("a rule with a bad threshold", ["rules"], -> { smelly; rule("loud", extra: "threshold: 2") })
add("a bad pattern", ["rules"], -> { smelly; rule("odd", extra: "excludes: [\"a[\"]") }, wording: "Bad pattern a[")
add("thresholds and warnings", ["-f", "json"], lambda {
  config(threshold: 0.95)
  rule("smell")
  rule("strict", extra: "threshold: 0.05\nseverity: warning")
  write("app/bad.rb", "SMELL\n")
  write("app/good.rb", "fine\n")
})
add("a judgehint excuses a finding", ["-f", "json"], lambda {
  smelly
  write("app/excused.rb", "x = 1 # judgehint: SMELL is fine here\n")
  write("app/late.rb", "#{"ok\n" * 50}// judgehint: SMELL\n")
})
add("a finding in a window names the line", [], lambda {
  config
  write("CONVENTIONS.md", "---\npaths: [\"app/*.rb\"]\n---\n- **No smells.** None.\n")
  write("app/long.rb", (1..130).map { |i| i == 77 ? "SMELL\n" : "ok #{i}\n" }.join)
})
add("questions are packed into requests up to batch_size", ["-f", "json"], lambda {
  config(model: { "batch_size" => 2 })
  rule("a")
  rule("b")
  rule("c")
  write("app/long.rb", "fine\n" * 200)
})
add("requests are split at the token limits", ["-f", "json"], lambda {
  config(model: { "max_request_tokens" => 150, "max_state_tokens" => 400 })
  rule("a")
  write("app/long.rb", "fine\n" * 100)
  write("app/huge.rb", "fine fine fine fine\n" * 200)
})
add("context files", ["-f", "json"], lambda {
  config
  rule("one", extra: "context: [\"docs/*.md\"]")
  rule("two", extra: "context: [\"docs/*.md\"]")
  rule("three")
  write("docs/a.md", "A\n")
  write("docs/b.md", "B \"quoted\"\n")
  write("app/x.rb", "SMELL\n")
})
add("a context file that can't be read", [], -> { smelly; rule("ctx", extra: "context: [\"docs/a.md\"]"); write("docs/a.md", "a\0b") })
add("ignored paths", ["-f", "json"], -> { smelly; config(ignore: ["app/bad.rb", "lib/**"]) })
add("a large file is skipped", [], -> { smelly; write("app/large.rb", "x" * (4 * 1024 * 1024 + 1)) })
add("a symlink that points outside the project", [], lambda {
  smelly
  write("../outside-#{Process.pid}.rb", "SMELL\n")
  File.symlink("../outside-#{Process.pid}.rb", "app/link.rb")
})
add("a symlink to a file inside the project", ["-f", "json"], -> { smelly; File.symlink("bad.rb", "app/link.rb") })
add("a directory rule with binary files in its directories", ["-f", "json"], lambda {
  config
  write(".judgelint/rules/cohesive.md", "---\nquestion: Hang together?\nscope: directory\npaths: [\"app/*\"]\n---\n")
  write("app/a/x.rb", "SMELL\n")
  write("app/a/logo.png", "\x89PNG\0")
  write("app/b/y.rb", "fine\n")
  write("app/b/data.rb", "a\0b")
})

# Changed files, with --base and --pr.
CHANGED = lambda {
  full
  write("app/ship/gone.rb", "SMELL\n")
  write("app/ship/moved.rb", "moved\n" * 5)
  commit
  git("checkout", "-q", "-b", "work")
  write("app/pay/good.rb", "class Good\n  SMELL = 2\nend\n")
  write("app/ship/long.rb", (1..95).map { |i| i == 60 || i == 3 ? "  SMELL\n" : "  line_#{i}\n" }.join)
  write("app/ship/new.rb", "new\n")
  write("app/ship/image.png", "\x89PNG\0")
  write("app/ship/blob2.rb", "a\0b")
  FileUtils.rm("app/ship/gone.rb")
  git("mv", "app/ship/moved.rb", "app/ship/renamed.rb")
  commit("change")
  write("app/pay/uncommitted.rb", "SMELL\n")
}
%w[text json github].each do |format|
  add("base #{format}", ["--base", "main", "-f", format], CHANGED)
  add("pr #{format}", ["--pr", "-f", format], CHANGED, env: { "JUDGELINT_BASE_BRANCH" => "main" })
end
add("base with paths", ["--base", "main", "app/pay"], CHANGED)
add("check --base after the command", ["check", "app/ship", "--base", "main"], CHANGED)
add("base that isn't a ref", ["--base", "nope"], CHANGED)
add("base with -x as its value", ["--base", "-x"], CHANGED, wording: "")
add("base with a ref git would read as an option", ["--base=-x"], CHANGED)
add("base and pr", ["--base", "main", "--pr"], CHANGED, wording: "")
add("pr without a base branch", ["--pr"], CHANGED)
add("pr from GitHub's variables", ["--pr"], CHANGED, env: { "GITHUB_BASE_REF" => "main", "GITHUB_EVENT_NAME" => "pull_request" })
add("base outside a repository", ["--base", "main"], FULL)
add("pr uses the base branch's config", ["--pr"], lambda {
  CHANGED.call
  config(models: [{ "provider" => "typesafe", "api_base" => "http://127.0.0.1:1", "api_key_env" => "JUDGELINT_TEST_KEY" }])
  commit("moved the endpoint")
}, env: { "JUDGELINT_BASE_BRANCH" => "main" })
add("nothing changed", ["--base", "main"], -> { full; commit })

# Errors reported before any request is sent.
add("a missing file", ["missing.rb", "app/bad.rb", "gone.rb"], SMELLY)
add("an unknown option", ["--frobnicate"], SMELLY, wording: "")
add("a config outside the project", ["-c", "../elsewhere.yml"], -> { smelly; FileUtils.cp(".judgelint.yml", "../elsewhere.yml") })
add("a missing config outside the project", ["-c", "../elsewhere.yml"], SMELLY,
    wording: "No config file at ../elsewhere.yml: No such file or directory")
add("a missing config", ["-c", "nope.yml"], SMELLY, wording: "judgelint: ")
add("a config with another name", ["-c", "other.yml", "-f", "json"], lambda {
  smelly
  FileUtils.mv(".judgelint.yml", "other.yml")
})
add("an unknown provider", [], -> { smelly; config(model: { "provider" => "nope" }) })
add("an unknown model setting", [], -> { smelly; config(model: { "bogus" => 1 }) }, wording: "judgelint: ")
add("a model from the command line", ["-m", "nope:x"], SMELLY)
add("an API key variable that isn't set", [], -> { smelly; config(model: { "api_key_env" => "JUDGELINT_UNSET_KEY" }) })
add("a plain http endpoint", [], -> { smelly; config(model: { "api_base" => "http://example.invalid" }) })
add("a model without a price", [], lambda {
  smelly
  config(model: { "provider" => "custom", "model" => "m", "auth" => "none" })
})
add("a model without a price, with --yes", ["--yes"], lambda {
  smelly
  config(model: { "provider" => "custom", "model" => "m", "auth" => "none" })
})
add("over max_cost_usd", [], -> { smelly; config(max_cost_usd: 0.0000001) })
add("over max_cost_usd, with --yes", ["-y"], -> { smelly; config(max_cost_usd: 0.0000001) })
add("a bad threshold", [], -> { smelly; config(threshold: 3) })

# Models and their responses.
add("two models", ["-f", "json"], lambda {
  full(models: [
         { "provider" => "typesafe", "api_base" => MOCK.base, "api_key_env" => "JUDGELINT_TEST_KEY" },
         { "provider" => "custom", "model" => "second", "api_base" => MOCK.base, "auth" => "none",
           "protocol" => "decisions", "price_per_million" => 0.5, "path" => "/second" }
       ])
})
add("headers and options", ["-f", "json"], lambda {
  smelly
  config(model: { "headers" => { "X-Team" => "${JUDGELINT_TEAM}" }, "provider_options" => { "effort" => "low", "model" => "other" },
                  "auth" => "header:X-Api-Key" })
}, env: { "JUDGELINT_TEAM" => "blue" })
add("a header's variable isn't set", [], -> { smelly; config(model: { "headers" => { "X-Team" => "${JUDGELINT_NO_TEAM}" } }) })
add("basic auth", [], -> { smelly; config(model: { "auth" => "basic" }) })
add("a 401", [], SMELLY, responses: [[401, JSON.generate("detail" => "bad key")]])
add("a 400 with errors", [], SMELLY, responses: [[400, JSON.generate("error" => { "message" => "too long" })]])
add("a redirect", [], SMELLY, responses: [[302, "", { "Location" => "http://127.0.0.1:1/" }]])
add("not JSON", [], SMELLY, responses: [[200, "<html>hello</html>"]])
add("JSON without answers", [], SMELLY, responses: [[200, JSON.generate("ok" => true)]], wording: "Response has no answers: ")
add("a retry", ["-f", "json"], -> { config; rule("smell"); write("app/bad.rb", "SMELL\n") },
    responses: [[429, "{}", { "Retry-After" => "0" }], [200, nil]])
add("refusals", ["-f", "json"], -> { smelly; write("app/refused.rb", "REFUSE\n") })
add("usage with a cost", [], SMELLY, responses: [[200, JSON.generate(
  "answers" => { "smell.1-1" => { "type" => "noul", "noul" => 0.2 } },
  "usage" => { "input_tokens" => 1234567, "cost" => 0.0000215 }
)]])
add("an answer wrapped in a result object", [], -> { config; rule("smell"); write("app/bad.rb", "SMELL\n") }, responses: [[200, JSON.generate(
  "result" => { "answers" => { "smell.1-1" => { "type" => "noul", "noul" => 0.97 } }, "usage" => { "input_tokens" => 7 } },
  "success" => true
)]])
add("a model on an IPv6 address", ["-f", "json"], -> { full; config(model: { "api_base" => MOCK.ipv6_base }) })
add("nothing listening on an IPv6 address", [], -> { smelly; config(model: { "api_base" => "http://[::1]:1" }) },
    wording: "Couldn't reach typesafe:jev-latest at http://[::1]:1/v1/systemone: ", takes: 0.0..1.5)
# A refused connection fails immediately. Any other connection failure is
# retried three times, after 2, 4 and 8 seconds.
add("nothing listening", [], -> { smelly; config(model: { "api_base" => "http://127.0.0.1:1" }) },
    wording: "Couldn't reach typesafe:jev-latest at http://127.0.0.1:1/v1/systemone: ", takes: 0.0..1.5)
add("no route to the model", [], -> { smelly; config(model: { "api_base" => "https://0.0.0.1:9" }) },
    wording: "Couldn't reach typesafe:jev-latest at https://0.0.0.1:9/v1/systemone: ", takes: 14.0..16.0)
# Both versions stop reading an answer at four megabytes and don't retry the
# request.
add("an answer too long to read", [], SMELLY, responses: [[200, "{\"answers\": \"#{'x' * (4 * 1024 * 1024)}\"}"]],
    wording: "Couldn't reach typesafe:jev-latest at ")

# The cache.
add("cold then warm", ["-f", "json"], FULL, cache: true, steps: [[["-f", "json"], nil], [["-f", "text"], nil]])
add("warm after a file changes", [], FULL, cache: true,
    steps: [[[], -> { write("app/pay/good.rb", "class Good\n  SMELL\nend\n") }], [["--no-cache", "-f", "json"], nil]])
add("warm test", ["test"], -> { full; examples }, cache: true, steps: [[["test", "-f", "json"], nil]])
add("a cache file with the wrong contents", [], -> { smelly; write(CACHE, "not a cache") }, cache: true)
add("a cache file that is a symlink", [], -> { smelly; write("elsewhere.bin", ""); FileUtils.mkdir_p(".judgelint"); File.symlink("../elsewhere.bin", CACHE) }, cache: true)
add("a truncated cache file", ["-f", "json"], -> { config; rule("smell"); write("app/bad.rb", "SMELL\n") }, cache: true,
    steps: [[["-f", "json"], -> { File.truncate(CACHE, File.size(CACHE) - 5) }], [["-f", "json"], nil]])

# A project with more requests than are sent at one time. It has 150 files
# in several directories and two rules, and one file in eleven has SMELL.
MANY = lambda { |**settings|
  config(**settings)
  rule("smell")
  rule("exports", question: "Does this file export one thing?")
  150.times { |i| write("app/d#{i % 7}/s#{i % 3}/f#{i}.rb", i % 11 == 0 ? "SMELL\n" : "fine #{i}\n") }
}
add("many files", ["-f", "json"], -> { MANY.call })
add("many files, decisions", ["-f", "json"], -> { MANY.call(model: { "protocol" => "decisions", "path" => "/v1/decisions" }) })
add("many files, one question per request", [], -> { MANY.call(model: { "batch_size" => 1 }) })
add("many files, cold then warm", ["-f", "json"], -> { MANY.call }, cache: true,
    steps: [[["-f", "json"], nil], [["-f", "json"], -> { write("app/d3/s0/f3.rb", "SMELL\n") }]])
# In the Rust version, which requests are sent before the first failure
# stops the run depends on a race between threads. Only the number of
# requests is compared.
add("many files, every request fails", ["-f", "json"], -> { MANY.call }, responses: [[500, "{}"]], racing: true)
# The mock stalls one request, and the other requests must not be delayed
# by it. A new request should start when any request is answered, without
# waiting for the slowest request of a batch.
STALLED = lambda {
  MANY.call
  write("app/d0/s0/f0.rb", "STALL\n")
}
add("many files, one answered slowly", ["-f", "json"], STALLED, stall: :slow)
add("many files, one retried after a wait", ["-f", "json"], STALLED, stall: :again)

# YAML that the config and frontmatter accept or refuse. The two versions
# word a refusal differently, so stderr is compared only up to the prefix in
# `wording:`.
ONE_RULE = "---\nquestion: q?\npaths: [\"app/*.rb\"]\n%s\n---\n"
CONFIGS = [
  "models:\n  - provider: typesafe\n    model: 5", "models:\n  - 5", "models:\n  - yes", "models:\n  - \"5\"",
  "models: 5", "models:\n  - ~", "models: ~", "models: {}", "models:\n  - {}", "models: [typesafe, {provider: ollama}]",
  "models:\n  - provider: ~", "models:\n  - provider: typesafe\n    provider: typesafe", "models:\n  - provider: !x typesafe",
  "models:\n  - provider: typesafe\n    protocol: yes", "models:\n  - provider: typesafe\n    protocol: x",
  "models:\n  - provider: typesafe\n    api_key_env: ~", "models:\n  - provider: typesafe\n    auth: weird",
  "models:\n  - provider: typesafe\n    headers: {a: 1}", "models:\n  - provider: typesafe\n    headers: {a: ~}",
  "models:\n  - provider: typesafe\n    headers: ~", "models:\n  - provider: typesafe\n    headers: {}",
  "models:\n  - provider: typesafe\n    headers: [a]", "models:\n  - provider: typesafe\n    provider_options: ~",
  "models:\n  - provider: typesafe\n    provider_options: 5", "models:\n  - provider: typesafe\n    provider_options: {a: .inf}",
  "models:\n  - provider: typesafe\n    provider_options: {a: [1, {b: .nan}]}",
  "models:\n  - provider: typesafe\n    batch_size: \"5\"", "models:\n  - provider: typesafe\n    batch_size: 5.0",
  "models:\n  - provider: typesafe\n    batch_size: 0x10", "models:\n  - provider: typesafe\n    batch_size: -1",
  "models:\n  - provider: typesafe\n    batch_size: +3", "models:\n  - provider: typesafe\n    batch_size: 0",
  "models:\n  - provider: typesafe\n    batch_size: many", "models:\n  - provider: typesafe\n    max_state_tokens: 1.5",
  "models:\n  - provider: typesafe\n    price_per_million: \"0.5\"", "models:\n  - provider: typesafe\n    price_per_million: 5",
  "models:\n  - provider: typesafe\n    price_per_million: 0x10", "models:\n  - provider: typesafe\n    price_per_million: yes",
  "models:\n  - provider: typesafe\n    price_per_million: -1",
  "ignore: 5", "ignore: [a, true]", "ignore: yes", "ignore: \"5\"", "ignore: [a, \"5\"]", "ignore: ~", "ignore: [a, ~]",
  "ignore: [[a]]", "ignore: {a: b}", "ignore: []", "bogus: 1", "- a",
  "threshold: \"0.5\"", "threshold: \" 0.5 \"", "threshold: yes", "threshold: 0.5e0", "threshold: .inf", "threshold: 1",
  "threshold: 0x1", "threshold: x", "threshold: 07e-1", "threshold: 1_0e-2", "threshold: ~", "threshold: 0",
  "max_cost_usd: 1_0", "max_cost_usd: \"5\"", "max_cost_usd: .inf", "max_cost_usd: 1e400", "max_cost_usd: -1"
].freeze
FRONTMATTER = [
  "severity: loud", "severity: warning", "severity: !ruby/sym warning", "severity: !!str warning", "bogus: 1",
  "paths: [", "paths: [~]", "paths: []", "paths: 5", "paths: x", "excludes: [a, 1.5]", "context: yes",
  "scope: file", "scope: files", "cohort: by_directory", "cohort: by_dir", "scope: window\ncohort: nope",
  "fail_when: no", "fail_when: \"no\"", "fail_when: false", "fail_when: maybe", "fail_when: [no]", "fail_when: ~",
  "threshold: 2", "threshold: \"0.5\"", "threshold: .5", "threshold: 5.", "threshold: 0b1", "threshold: inf",
  "threshold: 1e400", "threshold: true", "threshold: -0", "threshold: 00.5",
  "id: 5", "id: .nan", "id: [a]", "message: true", "message: .inf", "message: ~", "yes_means: {a: b}",
  "base: &b error\nseverity: *b", "severity: &s warning\nmessage: *s", "question: again?"
].freeze
CONFIGS.each_with_index do |yaml, i|
  add("config #{i + 1}: #{yaml.tr("\n", ' ').squeeze(' ')}", ["rules"],
      -> { write(".judgelint.yml", "#{yaml}\n"); write(".judgelint/rules/r.md", format(ONE_RULE, "")); write("app/a.rb", "x\n") },
      wording: "judgelint: ")
end
FRONTMATTER.each_with_index do |yaml, i|
  add("frontmatter #{i + 1}: #{yaml.tr("\n", ' ')}", ["rules"],
      -> { config; write(".judgelint/rules/r.md", format(ONE_RULE, yaml)); write("app/a.rb", "x\n") },
      wording: "judgelint: .judgelint/rules/r.md: ")
  add("spec frontmatter #{i + 1}: #{yaml.tr("\n", ' ')}", ["rules"],
      -> { config; write("CONVENTIONS.md", "---\n#{yaml}\n---\n- **Keep it short.** Always.\n"); write("app/a.rb", "x\n") },
      wording: "judgelint: CONVENTIONS.md: ")
end

def records(path)
  return nil unless File.file?(path)

  bytes = File.binread(path)
  header = bytes[0, 8]
  at = 8
  found = []
  while at + 36 <= bytes.size
    count = bytes[at + 32, 4].unpack1("V")
    break if at + 36 + count * 8 > bytes.size

    found << bytes[at, 36 + count * 8]
    at += 36 + count * 8
  end
  [header, found.sort, bytes.size - at]
end

def observe(binary, args, env, cache)
  MOCK.requests.clear
  full_args = cache ? args : args + ["--no-cache"]
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  out, err, status = Open3.capture3({ "JUDGELINT_TEST_KEY" => "secret" }.merge(env), binary, *full_args)
  took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  requests = MOCK.requests.map { |r| [r[:path], r[:headers].sort, r[:body]] }.sort
  { status: status.exitstatus, out: out, err: err, requests: requests, cache: records(CACHE), held_up: MOCK.held_up, took: took }
end

# Builds a case's project and runs one binary in it, once for the case and
# once for each step. Returns what each run did.
def run_case(binary, kase)
  Dir.mktmpdir("judgelint-diff") do |root|
    dir = File.join(root, "project")
    FileUtils.mkdir_p(dir)
    Dir.chdir(dir) do
      MOCK.reset(kase.responses, stall: kase.stall)
      kase.build.call
      seen = [observe(binary, kase.args, kase.env, kase.cache)]
      kase.steps.each do |args, before|
        before&.call
        seen << observe(binary, args, kase.env, kase.cache)
      end
      seen
    end
  end
end

def cut(err, wording)
  return err if wording.nil?
  return err.empty? ? "" : "(some message)" if wording.empty?

  at = err.index(wording)
  at ? err[0, at + wording.size] : err
end

def differences(kase, rust, blood)
  found = []
  rust.zip(blood).each_with_index do |(a, b), step|
    %i[status out requests cache].each do |part|
      found << [step, part, a[part], b[part]] unless a[part] == b[part] || (part == :requests && kase.racing)
    end
    # The Blood version must not delay any request behind the stalled
    # request. Rust's threads take jobs a few at a time, so one or two
    # requests can be delayed there. The Rust count is printed but doesn't
    # fail the case.
    found << [step, :"requests held up by the stalled one", a[:held_up], b[:held_up]] if kase.stall && b[:held_up] > 0
    times = [a[:took], b[:took]].map { |t| t.round(2) }
    found << [step, :"seconds taken, outside #{kase.takes}", *times] if kase.takes && !times.all? { |t| kase.takes.cover?(t) }
    counts = [a[:requests].size, b[:requests].size]
    found << [step, :"how many requests", *counts] if kase.racing && counts.uniq.size > 1
    ea, eb = cut(a[:err], kase.wording), cut(b[:err], kase.wording)
    found << [step, :err, ea, eb] unless ea == eb
  end
  found
end

def show(value)
  text = value.is_a?(String) ? value : value.inspect
  text.size > 1500 ? "#{text[0, 1500]}... (#{text.size} bytes)" : text
end

failed = 0
ran = 0
CASES.each do |kase|
  next if ONLY && kase.name !~ ONLY

  ran += 1
  rust = run_case(RUST, kase)
  blood = run_case(BLOOD, kase)
  found = differences(kase, rust, blood)
  if found.empty?
    held = kase.stall ? "; held up: rust #{rust.sum { |r| r[:held_up] }}, blood #{blood.sum { |r| r[:held_up] }}" : ""
    took = kase.takes ? format("; took: rust %.2f s, blood %.2f s", rust[0][:took], blood[0][:took]) : ""
    puts "ok    #{kase.name}  (exit #{rust.map { |r| r[:status] }.join(', ')}; #{rust.sum { |r| r[:requests].size }} requests#{held}#{took})"
    next
  end
  failed += 1
  puts "DIFF  #{kase.name}"
  found.each do |step, part, a, b|
    puts "  step #{step} #{part}:\n    rust:  #{show(a)}\n    blood: #{show(b)}"
  end
end

# Checks that both versions can share one cache file. Each version reads the
# answers the other wrote and appends its own.
def shared_cache
  problems = []
  Dir.mktmpdir("judgelint-diff") do |root|
    Dir.chdir(root) do
      MOCK.reset
      full
      examples
      # A refusal isn't cached, so this file would be requested again on the
      # warm run.
      FileUtils.rm("app/ship/refused.rb")
      [[RUST, BLOOD], [BLOOD, RUST]].each do |first, second|
        FileUtils.rm_f(CACHE)
        cold = observe(first, ["-f", "json"], {}, true)
        warm = observe(second, ["-f", "json"], {}, true)
        problems << "#{second} asked #{warm[:requests].size} requests of a cache #{first} wrote" unless warm[:requests].empty?
        strip = ->(out) { JSON.parse(out).except("usage") }
        problems << "#{second} reads #{first}'s answers differently" unless strip.(cold[:out]) == strip.(warm[:out])
        problems << "#{second} changed a cache it only read" unless cold[:cache] == warm[:cache]
        # The second binary adds the answers for the examples. The first
        # binary should then send no requests.
        added = observe(second, ["test", "-f", "json"], {}, true)
        again = observe(first, ["test", "-f", "json"], {}, true)
        problems << "#{first} asked #{again[:requests].size} requests after #{second} added to its cache" unless again[:requests].empty?
        problems << "#{first} reads what #{second} added differently" unless strip.(added[:out]) == strip.(again[:out])
        problems << "the cache has a cut record" unless again[:cache][2].zero?
      end
    end
  end
  problems
end

unless ONLY
  ran += 1
  problems = shared_cache
  if problems.empty?
    puts "ok    one cache file, both versions"
  else
    failed += 1
    puts "DIFF  one cache file, both versions\n  #{problems.join("\n  ")}"
  end
end

puts "\n#{ran} cases, #{failed} differ"
exit(failed.zero? ? 0 : 1)
