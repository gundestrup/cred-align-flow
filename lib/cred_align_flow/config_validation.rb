# frozen_string_literal: true

module CredAlignFlow
  class Config
    # Names that can never become a managed secret fail every
    # validation, so scaffold bulk-imports report and skip them instead
    # of aborting the batch. Pass the name in remote form (env names are
    # imported upcased). Returns the rejection reason or nil.
    def self.unimportable_secret_name_reason(name)
      name = name.to_s
      return "exceeds the 100-character GitHub limit" if name.length > 100
      unless name.match?(/\A[A-Z_][A-Z0-9_]*\z/)
        return "must be uppercase letters, digits, and underscores " \
               "(providers store secret names uppercase)"
      end
      return "uses the reserved GITHUB_ prefix" if name.start_with?("GITHUB_")

      nil
    end

    private

    def validate!
      validate_keys!(@data, TOP_LEVEL_KEYS, "config")
      validate_version!
      validate_update_check_settings!
      validate_path_settings!
      validate_collections!
      validate_ignored_env_names!
      validate_scaffold_action!
      @sources.each { |id, source| validate_source!(id, source) }
      validate_github_account_auth!
      validate_secrets!
      validate_file_roles!
    end

    def validate_version!
      version = @data.fetch("version", 1)
      raise ConfigError, "version must be the integer 1" unless version.is_a?(Integer) && version == 1
    end

    def validate_collections!
      raise ConfigError, "sources must be a nonempty mapping" unless @sources.is_a?(Hash) && !@sources.empty?
      raise ConfigError, "secrets must be an array" unless @secrets.is_a?(Array)
    end

    def validate_update_check_settings!
      boolean!(@data.fetch("check_for_updates", false), "check_for_updates")
      minimum_age = @data.fetch("update_notice_min_age_days", 7)
      return if minimum_age.is_a?(Integer) && minimum_age >= 0

      raise ConfigError, "update_notice_min_age_days must be a nonnegative integer"
    end

    def validate_path_settings!
      %w[state_file rules_file env_file].each do |key|
        next unless @data.key?(key)

        value = @data[key]
        raise ConfigError, "#{key} must be a nonempty path string" unless value.is_a?(String) && !value.empty?
      end
    end

    def validate_ignored_env_names!
      return unless @data.key?("ignored_env_names")

      ignored = string_list!(@data["ignored_env_names"], "ignored_env_names")
      ignored.each { |name| validate_environment_name!(name, "ignored_env_names entry") }
    end

    def validate_scaffold_action!
      return if SCAFFOLD_ACTIONS.include?(scaffold_action)

      raise ConfigError, "scaffold_action must be one of: #{SCAFFOLD_ACTIONS.join(', ')}"
    end

    # File roles must refer to different real files: a collision lets an
    # atomic state/rules write replace the hand-edited config, env file, or
    # fingerprint key. env_file may be a symlink (secrets-store indirection);
    # other write targets must not be symlinks because atomic replace would
    # substitute the link itself.
    def validate_file_roles!(env_path: nil, state_path: nil)
      env_path ||= self.env_path
      state_path ||= state_file
      roles = {
        "config" => @path,
        "env_file" => File.expand_path(env_path),
        "fingerprint_key" => Fingerprint.default_key_file(env_path),
        "rules_file" => rules_file,
        "state_file" => File.expand_path(state_path)
      }
      validate_role_collisions!(roles)
      validate_role_symlinks!(roles)
    end

    def validate_role_collisions!(roles)
      identities = roles.transform_values { |path| canonical_path(path) }
      roles.to_a.combination(2) do |(a, path_a), (b, path_b)|
        raise ConfigError, "#{a} and #{b} must refer to different files (#{path_a})" if identities[a] == identities[b]

        next unless File.exist?(path_a) && File.exist?(path_b)

        raise ConfigError, "#{a} and #{b} refer to the same file (#{path_a})" if File.identical?(path_a, path_b)
      end
    end

    def validate_role_symlinks!(roles)
      roles.each do |role, path|
        next if role == "env_file"
        next unless File.symlink?(path)

        raise ConfigError, "#{role} must not be a symlink (atomic writes would replace the link): #{path}"
      end
    end

    def canonical_path(path)
      expanded = File.expand_path(path)
      cursor = expanded
      suffix = []
      until File.exist?(cursor) || File.symlink?(cursor)
        parent = File.dirname(cursor)
        break if parent == cursor

        suffix.unshift(File.basename(cursor))
        cursor = parent
      end
      File.join(File.realpath(cursor), *suffix)
    rescue Errno::ENOENT
      expanded
    end

    def validate_source!(id, source)
      validate_source_shape!(id, source)

      case source["type"]
      when "github" then validate_github_source!(id, source)
      when "forgejo" then validate_forgejo_source!(id, source)
      end

      repositories_config(id)
    rescue ProviderError => e
      raise ConfigError, "Invalid source #{id}: #{e.message}"
    end

    def validate_source_shape!(id, source)
      validate_source_id!(id)
      raise ConfigError, "source #{id} must be a mapping" unless source.is_a?(Hash)

      validate_keys!(source, SOURCE_KEYS, "source #{id}")
      validate_source_type!(id, source["type"])
      validate_source_fields!(id, source)
    end

    def validate_source_id!(id)
      return if id.is_a?(String) && !id.empty? && !id.match?(/[|\s]/)

      raise ConfigError, "source name #{id.inspect} must be a nonempty string without whitespace or |"
    end

    def validate_source_type!(id, type)
      raise ConfigError, "source #{id} is missing a string type" unless type.is_a?(String) && !type.empty?
      return if Providers.adapter_for(type)

      raise ConfigError, "unsupported source type #{type.inspect}; supported types: #{Providers.supported_types.join(', ')}"
    end

    def validate_source_fields!(id, source)
      validate_source_string_fields!(id, source)
      validate_environment_name!(source["auth_env"], "source #{id} auth_env") if source.key?("auth_env")
      raise ConfigError, "source #{id} must use only one of url or api_url" if source.key?("url") && source.key?("api_url")
      return unless source.key?("owner") && source["owner"].to_s.match?(/[|\s]/)

      raise ConfigError, "source #{id} owner must not contain whitespace or |"
    end

    def validate_source_string_fields!(id, source)
      %w[host api_url url auth_env].each do |key|
        next unless source.key?(key)
        raise ConfigError, "source #{id} #{key} must be a string" unless source[key].is_a?(String)
      end
    end

    def validate_github_source!(id, source)
      if source.key?("host") && (source.key?("url") || source.key?("api_url"))
        raise ConfigError, "GitHub source #{id} must use host or url/api_url, not both"
      end
      raise ConfigError, "owner_type is only valid for Forgejo sources" if source.key?("owner_type")
      raise ConfigError, "user_secrets is only valid for Forgejo sources" if source.key?("user_secrets")

      validate_nonempty_string!(source["owner"], "source #{id} owner")
      if source.key?("host")
        host = source["host"]
        raise ConfigError, "source #{id} host must be a hostname, not a URL" unless host.match?(/\A[A-Za-z0-9.-]+\z/)
      end
      Providers::GitHub.host_for(source)
    end

    def validate_forgejo_source!(id, source)
      raise ConfigError, "host is only valid for GitHub sources" if source.key?("host")
      raise ConfigError, "source #{id} owner must be a string" if source.key?("owner") && !source["owner"].is_a?(String)

      validate_forgejo_owner!(id, source)
      boolean!(source.fetch("user_secrets", false), "source #{id} user_secrets")

      Providers::Forgejo.new(source, {})
    end

    def validate_forgejo_owner!(id, source)
      owner_type = source.fetch("owner_type", "user")
      unless FORGEJO_OWNER_TYPES.include?(owner_type)
        raise ConfigError, "Forgejo source #{id} owner_type must be user or organization"
      end
      return unless %w[org organization].include?(owner_type) && source["owner"].to_s.empty?

      raise ConfigError, "Forgejo organization source #{id} requires an owner"
    end

    def validate_github_account_auth!
      github_sources_by_host.each do |host, entries|
        next if entries.length < 2

        missing_auth = entries.select { |_id, source| source["auth_env"].to_s.empty? }.map(&:first)
        next if missing_auth.empty?

        raise ConfigError,
              "GitHub sources sharing host #{host} must each set auth_env to select accounts explicitly: " \
              "#{missing_auth.join(', ')}"
      end
    end

    def github_sources_by_host
      @sources.select { |_id, source| source["type"] == "github" }
              .group_by { |_id, source| Providers::GitHub.host_for(source) }
    end

    def validate_secrets!
      names = []
      @secrets.each_with_index do |secret, index|
        context = "secret entry #{index + 1}"
        context += " (including rules-file token_defaults)" if secret.is_a?(Hash) && @rules.default_overlay(secret["name"])
        name = validate_secret!(secret, context)
        raise ConfigError, "duplicate secret name: #{name}" if names.include?(name)

        names << name
      end
    end

    def validate_secret!(secret, context)
      raise ConfigError, "#{context} must be a mapping" unless secret.is_a?(Hash)

      validate_keys!(secret, SECRET_KEYS, context)
      name = validate_secret_name!(secret["name"], context)
      validate_environment_name!(secret["value_env"], "#{context} value_env") if secret.key?("value_env")
      validate_secret_versioning!(secret, context)
      normalize_visibility(secret["visibility"], context) if secret.key?("visibility")
      validate_secret_sources!(secret, context)
      validate_secret_exclusions!(secret, context)
      validate_secret_repository_rules!(secret, context)
      validate_targets!(secret, context)
      name
    end

    def validate_secret_name!(name, context)
      validate_nonempty_string!(name, "#{context} name")
      # GitHub uppercases secret names and compares case-insensitively, so
      # local names are required to already be in remote form; mixed-case
      # names would plan creates forever and leak "unexpected" reports.
      reason = Config.unimportable_secret_name_reason(name)
      raise ConfigError, "secret name #{name.inspect} #{reason}" if reason

      name
    end

    def validate_secret_versioning!(secret, context)
      validate_version_fields!(secret, context)
      version_time = secret_version_time(secret)
      return unless version_time && version_time > Time.now.utc + 300

      raise ConfigError,
            "#{context} version_at is in the future; desired timestamps must not " \
            "predate remote-change detection"
    end

    def validate_version_fields!(secret, context)
      if secret.key?("value_digest") && !Fingerprint.valid_format?(secret["value_digest"])
        raise ConfigError, "#{context} value_digest must be \"hmac-sha256:<64 hex>\" (or legacy \"sha256:<64 hex>\")"
      end
      raise ConfigError, "#{context} version must be a string" if secret.key?("version") && !secret["version"].is_a?(String)
      return unless secret.key?("version_at") && secret.key?("updated_at")

      raise ConfigError, "#{context} must use only one of version_at or updated_at"
    end

    def validate_secret_sources!(secret, context)
      validate_secret_source_list!(secret, context) if secret.key?("sources")
      return unless secret.key?("exclude_sources")

      excluded = string_list!(secret["exclude_sources"], "#{context} exclude_sources")
      unknown = excluded - @sources.keys
      raise ConfigError, "#{context} excludes unknown sources: #{unknown.join(', ')}" unless unknown.empty?
    end

    def validate_secret_source_list!(secret, context)
      sources = string_list!(secret["sources"], "#{context} sources")
      raise ConfigError, "#{context} sources must not be empty; omit it to use all sources" if sources.empty?
      if sources.include?("all") && sources.length != 1
        raise ConfigError, "#{context} sources cannot combine all with named sources"
      end

      unknown = sources.reject { |source_id| source_id == "all" || @sources.key?(source_id) }
      raise ConfigError, "#{context} references unknown sources: #{unknown.join(', ')}" unless unknown.empty?
    end

    def validate_secret_exclusions!(secret, context)
      if secret.key?("exclude_repositories") && secret.key?("exclude_repos")
        raise ConfigError, "#{context} must use only one of exclude_repositories or exclude_repos"
      end

      key = secret.key?("exclude_repositories") ? "exclude_repositories" : "exclude_repos"
      return unless secret.key?(key)

      exclusions = secret[key]
      return string_list!(exclusions, "#{context} #{key}") unless exclusions.is_a?(Hash)

      exclusions.each { |source_id, patterns| validate_source_exclusions!(source_id, patterns, context, key) }
    end

    def validate_source_exclusions!(source_id, patterns, context, key)
      unless source_id == "all" || @sources.key?(source_id)
        raise ConfigError, "#{context} excludes repositories for unknown source #{source_id.inspect}"
      end

      string_list!(patterns, "#{context} #{key}[#{source_id}]")
    end

    def validate_secret_repository_rules!(secret, context)
      return unless secret.key?("repository_rules")

      rules = secret["repository_rules"]
      raise ConfigError, "#{context} repository_rules must be a mapping" unless rules.is_a?(Hash)

      rules.each do |source_id, repositories|
        validate_repository_rule_set!(source_id, repositories, context)
      end
    end

    def validate_repository_rule_set!(source_id, repositories, context)
      unless @sources.key?(source_id)
        raise ConfigError, "#{context} repository_rules references unknown source #{source_id.inspect}"
      end
      raise ConfigError, "#{context} repository_rules for #{source_id} must be a mapping" unless repositories.is_a?(Hash)
      unless repositories.keys.all? { |name| valid_repository_name?(name) }
        raise ConfigError, "#{context} repository names must be exact owner/name pairs"
      end

      repositories.each do |name, rule|
        unless Rules::ACTIONS.include?(rule)
          raise ConfigError, "#{context} repository rule for #{name.inspect} must be default, include, exclude, or delete"
        end
      end
    end

    def valid_repository_name?(name)
      Rules.valid_repository_name?(name)
    end

    def validate_targets!(secret, context)
      return unless secret.key?("targets")

      targets = secret["targets"]
      raise ConfigError, "#{context} targets must be a mapping" unless targets.is_a?(Hash)

      targets.each do |provider_type, configured_contexts|
        validate_provider_targets!(secret, context, provider_type, configured_contexts)
      end
    end

    def validate_provider_targets!(secret, context, provider_type, configured_contexts)
      adapter = Providers.adapter_for(provider_type)
      raise ConfigError, "#{context} targets unsupported provider #{provider_type.inspect}" unless adapter

      contexts = target_context_names(configured_contexts, context, provider_type)
      unknown = contexts.map(&:to_s).uniq - adapter::CONTEXTS
      raise ConfigError, "#{context} has unsupported #{provider_type} contexts: #{unknown.join(', ')}" unless unknown.empty?

      validate_owner_scope_targets!(secret, context, provider_type, adapter,
                                    enabled_target_names(configured_contexts).map(&:to_s))
    end

    def target_context_names(configured, context, provider_type)
      return string_list!(configured, "#{context} targets.#{provider_type}") unless configured.is_a?(Hash)

      configured.each do |name, enabled|
        raise ConfigError, "#{context} target #{provider_type}.#{name} must be boolean" unless [true, false].include?(enabled)
      end
      configured.keys
    end

    def enabled_target_names(configured)
      return Array(configured) unless configured.is_a?(Hash)

      configured.select { |_name, flag| flag }.keys
    end

    # Owner-scope stores (e.g. Forgejo `user`) are write-only and never
    # appear in inventory, so targeting them is gated behind each source's
    # explicit opt-in flag rather than enabled by a target alone.
    def validate_owner_scope_targets!(secret, context, provider_type, adapter, enabled)
      owner_contexts = enabled & adapter.owner_scoped_contexts
      return if owner_contexts.empty?

      @sources.each do |source_id, source|
        next unless source["type"] == provider_type
        next unless secret_applies_to_source?(secret, source_id)
        next if adapter.owner_scope_writable?(source)

        raise ConfigError,
              "#{context} targets #{provider_type} owner scope #{owner_contexts.join(', ')}, " \
              "but source #{source_id} does not opt in; set `user_secrets: true` on the source"
      end
    end

    def validate_keys!(mapping, allowed, context)
      raise ConfigError, "#{context} keys must be strings" unless mapping.keys.all?(String)

      unknown = mapping.keys - allowed
      raise ConfigError, "#{context} has unknown keys: #{unknown.join(', ')}" unless unknown.empty?
    end

    def validate_nonempty_string!(value, context)
      return if value.is_a?(String) && !value.empty?

      raise ConfigError, "#{context} must be a nonempty string"
    end

    def validate_environment_name!(value, context)
      return if value.is_a?(String) && value.match?(ENVIRONMENT_NAME_PATTERN)

      raise ConfigError, "#{context} must be a valid environment variable name"
    end

    def string_list!(value, context)
      value = [value] if value.is_a?(String)
      unless value.is_a?(Array) && value.all? { |entry| entry.is_a?(String) && !entry.empty? }
        raise ConfigError, "#{context} must be a string or an array of nonempty strings"
      end

      value
    end

    def boolean!(value, context)
      return value if [true, false].include?(value)

      raise ConfigError, "#{context} must be true or false"
    end

    def normalize_visibility(value, context = nil)
      prefix = context ? "#{context} " : ""
      raise ConfigError, "#{prefix}visibility must be a string" unless value.is_a?(String)

      visibility = value.downcase
      return visibility if VISIBILITIES.include?(visibility)

      raise ConfigError, "#{prefix}visibility must be public, private, or all (got #{value.inspect})"
    end

    def parse_version_time(value, explicit: false)
      value = value.to_s
      if DATE_PATTERN.match?(value)
        date = Date.iso8601(value)
        return Time.utc(date.year, date.month, date.day)
      end
      return Time.iso8601(value).utc if TIMESTAMP_PATTERN.match?(value)
      if explicit || DATETIME_PATTERN.match?(value)
        raise ConfigError,
              "version_at/updated_at must be an ISO8601 date or include a timezone offset (got #{value.inspect})"
      end

      nil
    rescue ArgumentError => e
      raise ConfigError, "invalid version_at/updated_at timestamp: #{value.inspect} (#{e.message})"
    end
  end
end
