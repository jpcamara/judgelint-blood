#!/usr/bin/env ruby
# frozen_string_literal: true

# Times two judgelint binaries, the Rust one and this one, on the same
# projects against one mock model on localhost.
#
#   script/bench.rb RUST_BINARY BLOOD_BINARY [--work DIR] [--only CASE] [--git] [--json FILE]
#
# The cases:
#
#   plan   50,000 small files, --no-cache, and a max_cost_usd so low the run
#          is refused once every request is planned.
#   cold   5,000 such files and no cache file, --yes --format json: every
#          request goes to the mock, and the answers are saved.
#   warm   the same 5,000, every answer from a cache the Rust binary wrote.
#   small  40 files in a git repository, warm, as text.
#
# and three where the mock waits before it answers, as a model does:
#
#   slow    cold, with every answer 10 ms late: the mock is the slow part.
#   flat    640 files, --yes --no-cache --format json, every answer 200 ms
#           late.
#   varied  the same 640, each answer late by an amount its request's body
#           picks: 100 to 300 ms for most, 500 to 1000 ms for one in ten,
#           2 s for one in fifty. The same request waits as long for both.
#           How long a run takes then depends on which requests happen to
#           go last, so each turn deals the waits anew and runs each binary
#           once on that dealing.
#
# Before a case is timed, both binaries run it once, and their exit status,
# stdout and stderr must be the same, and say what the case is for: a
# refusal, a request for each file, or none. Then hyperfine times them, a
# few runs of one and a few of the other in turn, so drift in the machine
# falls on both. Each run's wall, user and system time and peak resident
# size are kept. The report gives the mean, standard deviation, median and
# minimum of the wall time, and how many standard errors apart the two
# means are. `--git` makes the plan, cold and warm projects git
# repositories, where the files come from `git ls-files`, and leaves out
# the three with a late mock, which don't depend on how files are found.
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

# The cases where the mock answers late: `late` is the path that tells it
# how, and `dealt` adds a number to it that changes from turn to turn.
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

# Builds the mock and starts it; returns its pid and port.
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

# Points a project's config at the mock, on the path that says how late it
# answers and, for a case that's dealt, which way the waits fall this turn.
def point(dir, kase, port, turn)
  path = kase.dealt ? "#{kase.late}/#{turn + 1}" : kase.late
  config = +"models:\n  - provider: typesafe\n    api_base: http://127.0.0.1:#{port}#{path}\n    api_key_env: JUDGELINT_BENCH_KEY\n"
  config << "max_cost_usd: 0.0001\n" if kase.cost_limit
  File.write(File.join(dir, ".judgelint.yml"), config)
end

# Makes a case's project, unless an earlier case made it.
def build(work, kase, port)
  dir = File.join(work, kase.git ? "#{kase.project}-git" : kase.project)
  unless File.exist?(File.join(dir, "CONVENTIONS.md"))
    system(File.join(HERE, "fixture.rb"), dir, kase.files.to_s, *(kase.git ? ["--git"] : []), exception: true)
  end
  point(dir, kase, port, 0)
  dir
end

def cache_file(dir) = File.join(dir, ".judgelint", "cache.bin")

# One run, for its status and output.
def observe(binary, kase, dir)
  FileUtils.rm_f(cache_file(dir)) if kase.cache == :absent
  out, err, status = Open3.capture3(KEY, binary, *kase.args, chdir: dir)
  [status.exitstatus, out, err]
end

# Both binaries must do the same, and what the case is for.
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

# A few runs of one binary under hyperfine; returns each run's measurements.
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

# What a binary's runs came to.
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

# Times the two in turn, three runs at a time, the first turns warming up
# more, except where a run is seconds of waiting for the mock. A case
# that's dealt has one run of each a turn, on the same dealing.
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

# How many standard errors apart the two means are: the noise the
# difference has to clear. Where each turn dealt the waits anew, the runs
# are compared turn by turn, since most of the spread is the dealing's.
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
