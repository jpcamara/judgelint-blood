#!/usr/bin/env ruby
# frozen_string_literal: true

# Times the Rust and Blood judgelint binaries on the same projects, against
# one mock model on localhost.
#
#   script/bench.rb RUST_BINARY BLOOD_BINARY [--work DIR] [--only CASE] [--git] [--json FILE]
#
# Four cases use a mock that answers immediately:
#
#   plan   50,000 small files with --no-cache and a max_cost_usd low enough
#          that the run is refused after every request is planned.
#   cold   5,000 of the same files with no cache file, --yes --format json.
#          Every request goes to the mock and the answers are saved.
#   warm   The same 5,000 files, with every answer read from a cache that
#          the Rust binary wrote.
#   small  40 files in a git repository, warm, with text output.
#
# Three more use a mock that waits before it answers, as a real model does:
#
#   slow    The cold case with every answer delayed by 10 ms, so most of
#           the time is spent waiting for the mock.
#   flat    640 files, --yes --no-cache --format json, with every answer
#           delayed by 200 ms.
#   varied  The same 640 files, with a delay that depends on the request
#           body: 100 to 300 ms for most requests, 500 to 1000 ms for one in
#           ten, and 2 s for one in fifty. A request gets the same delay
#           from both binaries. The time for a run depends on which
#           requests happen to be sent last, so each round picks a new set
#           of delays and runs each binary once with that set.
#
# Before timing a case, the script runs both binaries once. Their exit
# status, stdout and stderr must match, and stderr must show the expected
# result: a refusal, a request for each file, or no requests. hyperfine then
# times the binaries in alternating batches of a few runs, so that drift in
# the machine affects both. The script records each run's wall, user and
# system time and its peak resident size. The report gives the mean,
# standard deviation, median and minimum of the wall time, and the number of
# standard errors between the two means. `--git` makes the plan, cold and
# warm projects git repositories, where the file list comes from
# `git ls-files`. It skips the three delayed cases, because they don't
# depend on how files are found.
#
# Needs hyperfine 2, rustc (for the mock) and git.

require "fileutils"
require "json"
require "open3"
require "optparse"
require "tmpdir"

HERE = __dir__
KEY = { "JUDGELINT_BENCH_KEY" => "bench" }.freeze

Case = Struct.new(:name, :project, :files, :git, :args, :cost_limit, :cache, :says, :runs, :late, :dealt, keyword_init: true)

# The cases where the mock delays its answers. `late` is the path prefix
# that selects the delay. With `dealt`, a number that changes every round is
# appended to the path.
def late_cases
  [
    Case.new(name: "slow", project: "many", files: 5_000, git: false, args: %w[--yes --format json],
             cache: :absent, says: "5000 requests", runs: 12, late: "/flat/10"),
    Case.new(name: "flat", project: "mid", files: 640, git: false, args: %w[--yes --no-cache --format json],
             cache: :none, says: "640 requests", runs: 6, late: "/flat/200"),
    Case.new(name: "varied", project: "mid", files: 640, git: false, args: %w[--yes --no-cache --format json],
             cache: :none, says: "640 requests", runs: 12, late: "/varied", dealt: true)
  ]
end

def cases(git)
  instant = [
    Case.new(name: "plan", project: "plan", files: 50_000, git: git, args: %w[--no-cache], cost_limit: true,
             cache: :none, says: "over max_cost_usd", runs: 42),
    Case.new(name: "cold", project: "many", files: 5_000, git: git, args: %w[--yes --format json],
             cache: :absent, says: "5000 requests", runs: 21),
    Case.new(name: "warm", project: "many", files: 5_000, git: git, args: %w[--yes --format json],
             cache: :kept, says: "0 requests", runs: 30),
    Case.new(name: "small", project: "small", files: 40, git: true, args: [],
             cache: :kept, says: "0 requests", runs: 60)
  ]
  git ? instant : instant + late_cases
end

# Builds the mock if its binary is out of date, and starts it. Returns its
# pid and port.
def start_mock(work)
  binary = File.join(work, "mock")
  source = File.join(HERE, "mock.rs")
  built = File.exist?(binary) && File.mtime(binary) >= File.mtime(source)
  system("rustc", "-O", "-o", binary, source, exception: true) unless built
  out, child = IO.pipe
  pid = Process.spawn(binary, out: child)
  child.close
  [pid, Integer(out.gets)]
end

# Writes a project's config so that it points at the mock. The path selects
# the delay. For a `dealt` case it also has the round number, which selects
# that round's set of delays.
def point(dir, kase, port, turn)
  path = kase.dealt ? "#{kase.late}/#{turn + 1}" : kase.late
  config = +"models:\n  - provider: typesafe\n    api_base: http://127.0.0.1:#{port}#{path}\n    api_key_env: JUDGELINT_BENCH_KEY\n"
  config << "max_cost_usd: 0.0001\n" if kase.cost_limit
  File.write(File.join(dir, ".judgelint.yml"), config)
end

# Creates the project for a case, unless an earlier case already created it.
def build(work, kase, port)
  dir = File.join(work, kase.git ? "#{kase.project}-git" : kase.project)
  unless File.exist?(File.join(dir, "CONVENTIONS.md"))
    system(File.join(HERE, "fixture.rb"), dir, kase.files.to_s, *(kase.git ? ["--git"] : []), exception: true)
  end
  point(dir, kase, port, 0)
  dir
end

def cache_file(dir) = File.join(dir, ".judgelint", "cache.bin")

# Runs a binary once and returns its exit status, stdout and stderr.
def observe(binary, kase, dir)
  FileUtils.rm_f(cache_file(dir)) if kase.cache == :absent
  out, err, status = Open3.capture3(KEY, binary, *kase.args, chdir: dir)
  [status.exitstatus, out, err]
end

# Checks that both binaries exit and print the same, and that stderr has
# the text the case expects. For a warm case, the Rust binary writes the
# cache first. Returns the exit status.
def check_same(kase, dir, rust, blood)
  if kase.cache == :kept
    FileUtils.rm_f(cache_file(dir))
    Open3.capture3(KEY, rust, "--yes", chdir: dir)
  end
  seen = [observe(rust, kase, dir), observe(blood, kase, dir)]
  %w[status stdout stderr].each_with_index do |part, i|
    abort "#{kase.name}: the two differ in #{part}" unless seen[0][i] == seen[1][i]
  end
  abort "#{kase.name}: expected stderr to say #{kase.says.inspect}, got #{seen[0][2].inspect}" unless seen[0][2].include?(kase.says)
  seen[0][0]
end

# Runs one binary a few times under hyperfine and returns each run's
# measurements.
def batch(binary, kase, dir, runs, warmup)
  json = File.join(dir, ".bench.json")
  command = ["hyperfine", "-N", "--runs", runs.to_s, "--warmup", warmup.to_s, "--metrics", "time_wall_clock,time_user,time_system,memory_peak_resident",
             "--ignore-failure", "--export-json", json]
  command += ["--prepare", "rm -f .judgelint/cache.bin"] if kase.cache == :absent
  command << [binary, *kase.args].join(" ")
  _, err, status = Open3.capture3(KEY, *command, chdir: dir)
  abort "hyperfine failed: #{err}" unless status.success?
  runs = JSON.parse(File.read(json)).fetch("results")[0].fetch("measurements")
  File.delete(json)
  runs
end

def mean(values) = values.sum / values.size
def spread(values) = Math.sqrt(values.sum { |v| (v - mean(values))**2 } / (values.size - 1))
def median(values) = values.sort.then { |s| (s[(s.size - 1) / 2] + s[s.size / 2]) / 2 }

# Summarizes one binary's runs. Aborts if a run exited with a status other
# than `status`.
def summary(runs, status)
  abort "a run exited #{runs.map { |r| r['exit_code'] }.uniq} instead of #{status}" unless runs.all? { |r| r["exit_code"] == status }
  wall = runs.map { |r| r.dig("time_wall_clock", "value") * 1000 }
  {
    runs: runs.size, wall_ms: wall, mean_ms: mean(wall), stddev_ms: spread(wall), median_ms: median(wall), min_ms: wall.min,
    user_ms: mean(runs.map { |r| r.dig("time_user", "value") * 1000 }),
    system_ms: mean(runs.map { |r| r.dig("time_system", "value") * 1000 }),
    peak_mb: runs.map { |r| r.dig("memory_peak_resident", "value") }.max / 1_048_576.0
  }
end

# Times the binaries in alternating rounds of three runs each. The first two
# rounds use two warmup runs and later rounds use one. A delayed case always
# uses one, because each run spends seconds waiting for the mock. A `dealt`
# case has one run of each binary per round, with no warmup, on the same set
# of delays.
def time(kase, dir, binaries, status, port)
  runs = binaries.to_h { |name, _| [name, []] }
  size = kase.dealt ? 1 : 3
  warmup = if kase.dealt then 0 elsif kase.late then 1 end
  (kase.runs / size).times do |turn|
    point(dir, kase, port, turn)
    order = turn.even? ? binaries.keys : binaries.keys.reverse
    order.each { |name| runs[name].concat(batch(binaries[name], kase, dir, size, warmup || (turn < 2 ? 2 : 1))) }
  end
  runs.transform_values { |measured| summary(measured, status) }
end

def row(name, s)
  format("| %-5s | %8.1f ± %-5.1f | %11.1f | %8.1f | %9.1f | %8.1f | %7.1f |", name, s[:mean_ms], s[:stddev_ms],
         s[:median_ms], s[:min_ms], s[:user_ms], s[:system_ms], s[:peak_mb])
end

# The number of standard errors between the two means, which shows whether
# the difference is larger than the noise. For a `dealt` case the runs are
# compared round by round, because most of the spread comes from the delays,
# which change every round.
def errors_apart(rust, blood, dealt)
  if dealt
    gaps = rust[:wall_ms].zip(blood[:wall_ms]).map { |r, b| r - b }
    return mean(gaps) / (spread(gaps) / Math.sqrt(gaps.size))
  end
  error = Math.sqrt(rust[:stddev_ms]**2 / rust[:runs] + blood[:stddev_ms]**2 / blood[:runs])
  (rust[:mean_ms] - blood[:mean_ms]) / error
end

options = { git: false }
parser = OptionParser.new do |o|
  o.banner = "usage: script/bench.rb RUST_BINARY BLOOD_BINARY [--work DIR] [--only CASE] [--git] [--json FILE]"
  o.on("--work DIR", "Keep the projects and the mock here, to use again") { |v| options[:work] = File.expand_path(v) }
  o.on("--only CASE", "Run one case") { |v| options[:only] = v }
  o.on("--git", "Make the plan, cold and warm projects git repositories") { options[:git] = true }
  o.on("--json FILE", "Write the numbers here too") { |v| options[:json] = File.expand_path(v) }
end
parser.parse!
abort parser.banner unless ARGV.size == 2
binaries = { "rust" => File.expand_path(ARGV[0]), "blood" => File.expand_path(ARGV[1]) }
work = options[:work] || Dir.mktmpdir("judgelint-bench")
FileUtils.mkdir_p(work)
pid, port = start_mock(work)
results = {}
begin
  cases(options[:git]).each do |kase|
    next if options[:only] && options[:only] != kase.name

    dir = build(work, kase, port)
    status = check_same(kase, dir, binaries["rust"], binaries["blood"])
    found = time(kase, dir, binaries, status, port)
    results[kase.name] = found
    faster = (1 - found["blood"][:mean_ms] / found["rust"][:mean_ms]) * 100
    smaller = (1 - found["blood"][:peak_mb] / found["rust"][:peak_mb]) * 100
    puts "#{kase.name}: #{kase.files} files#{kase.git ? ' in git' : ''}, `#{['judgelint', *kase.args].join(' ')}`, " \
         "#{found['rust'][:runs]} runs each, output the same (exit #{status})"
    puts "|       | mean ± σ (ms)    | median (ms) | min (ms) | user (ms) | sys (ms) | peak MB |"
    puts "|-------|------------------|-------------|----------|-----------|----------|---------|"
    found.each { |name, s| puts row(name, s) }
    puts format("blood: %.1f%% less time, %.1f standard errors apart%s; %.1f%% less memory", faster,
                errors_apart(found["rust"], found["blood"], kase.dealt), kase.dealt ? " turn by turn" : "", smaller), ""
  end
ensure
  Process.kill("TERM", pid)
  Process.wait(pid)
  FileUtils.rm_rf(work) unless options[:work]
end
File.write(options[:json], JSON.pretty_generate(results)) if options[:json]
