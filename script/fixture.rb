#!/usr/bin/env ruby
# Writes a project of COUNT small Ruby files and a CONVENTIONS.md with two
# bullets. With --git, it commits them to a new repository.
# usage: fixture.rb DIR COUNT [--git]
require "fileutils"

dir, count = ARGV[0], Integer(ARGV[1])
git = ARGV.include?("--git")
FileUtils.rm_rf(dir)
FileUtils.mkdir_p(dir)
File.write(File.join(dir, "CONVENTIONS.md"), <<~MD)
  # Conventions

  - Methods are named for what they return, not how they compute it.
  - No method reaches into another object's instance variables.
MD
WORDS = %w[order invoice ledger basket parcel tariff voucher roster quota batch cursor digest].freeze
count.times do |i|
  sub = File.join(dir, "app", format("m%03d", i / 1000), format("c%02d", (i / 100) % 10))
  FileUtils.mkdir_p(sub) if (i % 100).zero?
  word = WORDS[i % WORDS.size]
  lines = ["# frozen_string_literal: true", "", "class #{word.capitalize}#{i}"]
  (3 + i % 5).times do |m|
    lines << "  def #{word}_#{m}(amount)"
    lines << "    total = amount * #{i % 97 + m}"
    lines << "    total + #{m}"
    lines << "  end"
    lines << ""
  end
  lines << "end"
  File.write(File.join(sub, "#{word}_#{i}.rb"), lines.join("\n") + "\n")
end
if git
  Dir.chdir(dir) do
    system("git", "init", "-q", ".", exception: true)
    system("git", "add", "-A", exception: true)
    system("git", "-c", "user.name=bench", "-c", "user.email=bench@example.com", "commit", "-q", "-m", "fixture", exception: true)
  end
end
