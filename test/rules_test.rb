# frozen_string_literal: true

require_relative "test_helper"

class RulesTest < Minitest::Test
  def test_missing_file_is_empty_and_save_round_trips
    Dir.mktmpdir do |dir|
      path = File.join(dir, "nested", "config.rules.json")
      rules = CredAlignFlow::Rules.new(path)

      assert_equal({}, rules.entries)
      assert_nil rules.rule("github-main", "example/repo", "SONAR_TOKEN")
      refute rules.any_include?("github-main", "SONAR_TOKEN")

      rules = CredAlignFlow::Rules.new(
        path,
        data: {
          "version" => 1,
          "rules" => { "github-main" => { "example/repo" => { "SONAR_TOKEN" => "include" } } }
        }
      )
      rules.save!

      assert_equal 0o600, File.stat(path).mode & 0o777
      loaded = CredAlignFlow::Rules.new(path)

      assert_equal "include", loaded.rule("github-main", "example/repo", "SONAR_TOKEN")
      assert loaded.any_include?("github-main", "SONAR_TOKEN")
      refute loaded.any_include?("github-main", "OTHER_TOKEN")
    end
  end

  def test_rejects_malformed_shapes
    Dir.mktmpdir do |dir|
      path = File.join(dir, "config.rules.json")
      invalid = [
        ["[]", "JSON object"],
        [{ "version" => 1, "rules" => [] }, "mapping"],
        [{ "version" => 1, "rules" => { "github-main" => [] } }, "mapping"],
        [{ "version" => 1, "rules" => { "github-main" => { "repo" => {} } } }, "owner/name"],
        [{ "version" => 1, "rules" => { "github-main" => { "example/repo" => { "T" => "maybe" } } } },
         "default, include, exclude, or delete"]
      ]

      invalid.each do |content, fragment|
        data = content.is_a?(String) ? nil : content
        File.write(path, content.is_a?(String) ? content : "") if content.is_a?(String)

        error = assert_raises(CredAlignFlow::ConfigError) do
          data ? CredAlignFlow::Rules.new(path, data: data) : CredAlignFlow::Rules.new(path)
        end

        assert_includes error.message, fragment
      end
    end
  end

  def test_rejects_invalid_source_and_token_names
    Dir.mktmpdir do |dir|
      path = File.join(dir, "config.rules.json")

      error = assert_raises(CredAlignFlow::ConfigError) do
        CredAlignFlow::Rules.new(
          path,
          data: { "version" => 1, "rules" => { "bad id" => {} } }
        )
      end

      assert_includes error.message, "invalid source name"

      error = assert_raises(CredAlignFlow::ConfigError) do
        CredAlignFlow::Rules.new(
          path,
          data: {
            "version" => 1,
            "rules" => { "github-main" => { "example/repo" => { "BAD-NAME!" => "include" } } }
          }
        )
      end

      assert_includes error.message, "valid secret names"
    end
  end

  def test_validate_references_flags_unknown_sources_and_tokens
    Dir.mktmpdir do |dir|
      path = File.join(dir, "config.rules.json")
      rules = CredAlignFlow::Rules.new(
        path,
        data: { "version" => 1, "rules" => { "github-main" => { "example/repo" => { "SONAR_TOKEN" => "include" } } } }
      )

      rules.validate_references!(["github-main"], ["SONAR_TOKEN"])

      source_error = assert_raises(CredAlignFlow::ConfigError) do
        rules.validate_references!(["github-alt"], ["SONAR_TOKEN"])
      end
      assert_includes source_error.message, "unknown source"

      token_error = assert_raises(CredAlignFlow::ConfigError) do
        rules.validate_references!(["github-main"], ["OTHER_TOKEN"])
      end
      assert_includes token_error.message, "unknown tokens"
    end
  end

  def test_version_2_round_trips_token_defaults
    Dir.mktmpdir do |dir|
      path = File.join(dir, "config.rules.json")
      rules = CredAlignFlow::Rules.new(
        path,
        data: {
          "version" => 2,
          "rules" => {},
          "token_defaults" => { "SONAR_TOKEN" => { "visibility" => "all", "sources" => ["github-main"] } }
        }
      )
      rules.save!

      loaded = CredAlignFlow::Rules.new(path)

      assert_equal 2, loaded.data.fetch("version")
      assert_equal(
        { "visibility" => "all", "sources" => ["github-main"] },
        loaded.default_overlay("SONAR_TOKEN")
      )
    end
  end

  def test_version_normalizes_down_when_no_v2_sections_are_present
    Dir.mktmpdir do |dir|
      path = File.join(dir, "config.rules.json")
      CredAlignFlow::Rules.new(
        path,
        data: { "version" => 2, "rules" => {}, "token_defaults" => {} }
      ).save!

      assert_equal 1, JSON.parse(File.read(path)).fetch("version")
    end
  end

  def test_version_1_file_cannot_contain_v2_sections
    Dir.mktmpdir do |dir|
      path = File.join(dir, "config.rules.json")
      File.write(path, JSON.generate(
                         "version" => 1,
                         "rules" => {},
                         "token_defaults" => { "SONAR_TOKEN" => { "visibility" => "all" } }
                       ))

      error = assert_raises(CredAlignFlow::ConfigError) { CredAlignFlow::Rules.new(path) }

      assert_includes error.message, "version 1"
    end
  end

  def test_rejects_unsupported_versions_and_bad_v2_shapes
    Dir.mktmpdir do |dir|
      path = File.join(dir, "config.rules.json")
      invalid = [
        [{ "version" => 3, "rules" => {} }, "1 or 2"],
        [{ "version" => 2, "rules" => {}, "token_defaults" => [] }, "token_defaults must be a mapping"],
        [{ "version" => 2, "rules" => {}, "token_defaults" => { "bad name!" => {} } }, "valid secret names"],
        [{ "version" => 2, "rules" => {},
           "token_defaults" => { "SONAR_TOKEN" => { "value_env" => "X" } } }, "unknown keys"],
        [{ "version" => 2, "rules" => {},
           "token_defaults" => { "SONAR_TOKEN" => { "visibility" => 3 } } }, "invalid shape"],
        [{ "version" => 2, "rules" => {}, "presets" => {} }, "unknown keys"]
      ]

      invalid.each do |data, fragment|
        error = assert_raises(CredAlignFlow::ConfigError) do
          CredAlignFlow::Rules.new(path, data: data)
        end

        assert_includes error.message, fragment
      end
    end
  end

  def test_stale_references_reports_dead_rules_and_defaults
    Dir.mktmpdir do |dir|
      path = File.join(dir, "config.rules.json")
      rules = CredAlignFlow::Rules.new(
        path,
        data: {
          "version" => 2,
          "rules" => {
            "github-main" => {
              "example/repo" => { "SONAR_TOKEN" => "include", "GONE_TOKEN" => "exclude" }
            },
            "gone-source" => { "example/repo" => { "SONAR_TOKEN" => "include" } }
          },
          "token_defaults" => { "GONE_TOKEN" => { "visibility" => "all" } }
        }
      )

      stale = rules.stale_references(["github-main"], ["SONAR_TOKEN"])

      assert_equal 3, stale.length
      assert_equal(
        { "source" => "github-main", "repository" => "example/repo",
          "secret" => "GONE_TOKEN", "rule" => "exclude", "reason" => "token not in config" },
        stale[0]
      )
      assert_equal "source not in config", stale[1].fetch("reason")
      assert_equal "SONAR_TOKEN", stale[1].fetch("secret")
      assert_equal({ "section" => "token_defaults", "secret" => "GONE_TOKEN",
                     "reason" => "token not in config" }, stale[2])
      assert_empty rules.stale_references(
        %w[github-main gone-source], %w[SONAR_TOKEN GONE_TOKEN]
      )
    end
  end

  def test_live_entries_and_defaults_drop_dead_references
    Dir.mktmpdir do |dir|
      path = File.join(dir, "config.rules.json")
      rules = CredAlignFlow::Rules.new(
        path,
        data: {
          "version" => 2,
          "rules" => {
            "github-main" => {
              "example/repo" => { "SONAR_TOKEN" => "include", "GONE_TOKEN" => "exclude" }
            },
            "gone-source" => { "example/repo" => { "SONAR_TOKEN" => "include" } }
          },
          "token_defaults" => {
            "SONAR_TOKEN" => { "visibility" => "all" },
            "GONE_TOKEN" => { "visibility" => "all" }
          }
        }
      )

      assert_equal(
        { "github-main" => { "example/repo" => { "SONAR_TOKEN" => "include" } } },
        rules.live_entries(["github-main"], ["SONAR_TOKEN"])
      )
      assert_equal(
        { "SONAR_TOKEN" => { "visibility" => "all" } },
        rules.live_token_defaults(["SONAR_TOKEN"])
      )
    end
  end

  def test_validate_references_flags_unknown_token_defaults
    Dir.mktmpdir do |dir|
      path = File.join(dir, "config.rules.json")
      rules = CredAlignFlow::Rules.new(
        path,
        data: { "version" => 2, "rules" => {}, "token_defaults" => { "GONE_TOKEN" => {} } }
      )

      error = assert_raises(CredAlignFlow::ConfigError) do
        rules.validate_references!(["github-main"], ["SONAR_TOKEN"])
      end

      assert_includes error.message, "token_defaults references unknown tokens"
    end
  end

  def test_default_path_derives_from_the_config_file_name
    assert_equal(
      "/repo/cred-align.rules.json",
      CredAlignFlow::Rules.default_path_for("/repo/cred-align.local.yml")
    )
    assert_equal(
      "/home/user/.config/cred-align-flow/rules.json",
      CredAlignFlow::Rules.default_path_for("/home/user/.config/cred-align-flow/config.yml")
    )
    assert_equal(
      "/repo/config/rules.json",
      CredAlignFlow::Rules.default_path_for("/repo/config/config.yml")
    )
    assert_equal(
      "/repo/config/cred-align.rules.json",
      CredAlignFlow::Rules.default_path_for("/repo/config/cred-align.local.yml")
    )
  end
end
