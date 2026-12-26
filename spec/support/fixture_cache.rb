# frozen_string_literal: true

require "fileutils"
require "json"
require "time"

# The server resolves its checker from the cache and falls back to
# Kotoshu.setup — a network download — on a miss. Specs that spawn the
# server point it at a fixture spelling cache so they stay offline and
# deterministic: a live dictionary download failed on one CI leg and the
# server then published no diagnostics.
module FixtureCache
  module_function

  # Builds the fixture cache under dir and returns the env overrides for
  # the spawned server.
  def build(dir)
    fixture = File.expand_path("../fixtures/dictionaries/hunspell", __dir__)
    spelling = File.join(dir, "cache", "languages", "en", "spelling")
    FileUtils.mkdir_p(spelling)
    FileUtils.cp(File.join(fixture, "en.aff"), File.join(spelling, "index.aff"))
    FileUtils.cp(File.join(fixture, "en.dic"), File.join(spelling, "index.dic"))
    File.write(File.join(spelling, "metadata.json"), JSON.generate(
      "language" => "en", "type" => "spelling",
      "version" => "2026-01-01T00:00:00Z",
      "cached_at" => Time.now.utc.iso8601, "source" => "fixture"
    ))
    {
      "KOTOSHU_CACHE_PATH" => File.join(dir, "cache"),
      "XDG_CONFIG_HOME" => File.join(dir, "config"),
      "XDG_DATA_HOME" => File.join(dir, "local")
    }
  end
end
