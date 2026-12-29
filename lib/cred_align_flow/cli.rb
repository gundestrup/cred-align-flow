# frozen_string_literal: true

require "digest"
require "io/console"
require "json"
require "optparse"

require_relative "environment"

module CredAlignFlow
  class CLI
    COMMANDS = %w[doctor inventory pull plan diff check apply prune ui scaffold help].freeze

    def run(argv)
      exit_code = informational_exit(argv)
      return exit_code if exit_code

      command = extract_command(argv)
      return command if command.is_a?(Integer)

      options = parse_options(command, argv)
      config, state, env_values = load_context(options)
      validate_filters!(options, config)
      dispatch_command(command, config, state, env_values, options)
    rescue Error, OptionParser::ParseError, SystemCallError => e
      warn "cred-align-flow: #{e.message}"
      1
    end

    VALUE_OPTION_ARITY = {
      "--config" => 1,
      "--env-file" => 1,
      "--state" => 1,
      "--port" => 1,
      "--source" => 1,
      "--repo" => 1,
      "--secret" => 1,
      "--context" => 1,
      "--only" => 1,
      "--ignore" => 1,
      "--target" => 1
    }.freeze
    FLAG_OPTIONS = %w[--offline --strict --verify --dry-run --force --yes --digests-only --help --version].freeze

    private

    # --version/--help/bare invocation print and exit before any command
    # is resolved; returns nil when real command processing should run.
    def informational_exit(argv)
      return puts(VERSION) || 0 if contains_global_flag?(argv, %w[--version -v])
      return puts(help_text) || 0 if argv.empty? || contains_global_flag?(argv, %w[--help -h])

      nil
    end

    # Removes the command word from argv and returns it, or an Integer
    # exit code when no runnable command was given.
    def extract_command(argv)
      command_index = find_command_index(argv)
      unless command_index
        return puts(help_text) || 0 if options_only?(argv)

        warn "cred-align-flow: expected one of #{COMMANDS.join(', ')}; run `cred-align-flow help`"
        return 1
      end
      command = argv.delete_at(command_index)
      return command unless command == "help"

      raise OptionParser::ParseError, "unexpected arguments: #{argv.join(' ')}" unless argv.empty?

      puts(help_text) || 0
    end

    def dispatch_command(command, config, state, env_values, options)
      case command
      when "doctor" then doctor(config, env_values, verify: options[:verify])
      when "scaffold" then scaffold_secrets(config, env_values, options)
      when "ui" then run_ui(config, state, options)
      when "inventory", "pull"
        refresh_inventory(config, state, env_values, source_filter: options[:source])
        0
      when "plan", "diff", "check" then run_plan_command(command, config, state, env_values, options)
      when "apply" then run_apply(config, state, env_values, options)
      when "prune" then run_prune(config, state, env_values, options)
      end
    end

    def run_ui(config, state, options)
      editor = ConfigEditor.new(config_path: config.path, env_path: @env_path, state_path: state.path)
      server = ConfigServer.new(editor: editor, port: options[:port] || ConfigServer::DEFAULT_PORT)
      options[:stop] ? server.stop : server.start
      0
    end

    def run_plan_command(command, config, state, env_values, options)
      load_inventory(config, state, env_values, options)
      planner = build_planner(config, state, env_values, options)
      print_items(planner.plan)
      validate_repo_filter!(options, config, state)
      return 0 unless command == "check"

      planner.blocking_items(strict: options[:strict]).empty? ? 0 : 1
    end

    # Shared prelude for apply/prune: refresh the inventory, reload it,
    # verify coverage and input stability, then plan. Returns the live
    # state, the planner, the plan, and the input revision to re-verify
    # after approval.
    def prepare_mutable_plan(config, state, env_values, options)
      refresh_inventory(config, state, env_values, source_filter: options[:source],
                                                   context_filter: options[:context])
      state = State.new(state.path)
      ensure_inventory!(config, state, source_filter: options[:source], context_filter: options[:context])
      verify_loaded_inputs!(config, @env_path)
      planner = build_planner(config, state, env_values, options)
      [state, planner, planner.plan, input_revision(config, @env_path, state.path)]
    end

    def run_apply(config, state, env_values, options)
      state, planner, plan, plan_revision = prepare_mutable_plan(config, state, env_values, options)
      print_items(plan)
      validate_repo_filter!(options, config, state)
      return report_dry_run if options[:dry_run]

      execute_apply(config, state, env_values, options, planner, plan, plan_revision)
    end

    def report_dry_run
      puts
      puts "Dry run: no remote secrets were changed."
      0
    end

    def execute_apply(config, state, env_values, options, planner, plan, plan_revision)
      actionable = planner.actionable_items(force: options[:force])
      blockers = apply_blockers(plan, options[:force])
      return report_outcomes([], blockers: blockers) if actionable.empty?

      approval = apply_approval(options, actionable.length)
      unless approval == :approved
        puts "Cancelled; no remote secrets were changed." if approval == :declined
        return approval == :declined && blockers.empty? ? 0 : 1
      end

      verify_plan_inputs!(config, @env_path, state.path, plan_revision)
      outcomes = Applier.new(config, state, env_values).apply(actionable, force: options[:force])
      report_outcomes(outcomes, blockers: blockers)
    end

    # Executes only the "delete" plan items — remote secrets marked for
    # removal by repository rules (the UI's `delete` rule option or YAML
    # `repository_rules`). The inventory is refreshed exactly like `apply`
    # so the printed list matches live remotes. Every item then gets its
    # own single-key confirmation: y deletes, n skips, c (or any other
    # input, including EOF) stops the walk — a stray keystroke must never
    # delete. Noninteractive runs must pass --yes, which approves every
    # printed deletion. Write items are never touched here.
    def run_prune(config, state, env_values, options)
      state, _planner, plan, plan_revision = prepare_mutable_plan(config, state, env_values, options)
      validate_repo_filter!(options, config, state)

      marked = plan.select { |item| item.action == "delete" }
      return report_no_prune_marks if marked.empty?

      deletable, blocked = prune_candidates(config, marked)
      return blocked.empty? ? 0 : 1 if deletable.empty?
      return 1 unless prune_input_allowed?(options)

      verify_plan_inputs!(config, @env_path, state.path, plan_revision)
      applier = Applier.new(config, state, env_values)
      confirm_prune_walk(deletable, applier, config, assume_yes: options[:yes])
    end

    def report_no_prune_marks
      puts "No remote secrets are marked for deletion by repository rules."
      0
    end

    def prune_candidates(config, marked)
      deletable, blocked = marked.partition { |item| provider_deletable?(config, item) }
      print_items(marked)
      report_undeletable(blocked)
      [deletable, blocked]
    end

    def report_undeletable(blocked)
      blocked.each do |item|
        puts "undeletable #{item.source} #{item.repository} #{item.context} #{item.secret}: " \
             "the provider cannot delete secrets in this context"
      end
    end

    def prune_input_allowed?(options)
      return true if options[:yes] || $stdin.tty?

      warn "prune requires --yes when stdin is not interactive"
      false
    end

    # Walks the marked items one at a time. `n` skips a single item, a
    # failure is reported and the walk continues, and a cancel stops it —
    # the untouched remainder counts as left marked. Each delete first
    # re-verifies that the local inputs (including the rules file holding
    # the marks) did not change mid-walk.
    def confirm_prune_walk(deletable, applier, config, assume_yes:)
      tally = { deleted: 0, skipped: 0, failed: 0 }
      cancelled = false
      deletable.each do |item|
        decision = assume_yes ? :yes : confirm_delete(item)
        if decision == :skip
          tally[:skipped] += 1
          next
        end
        if decision == :cancel
          cancelled = true
          break
        end

        verify_loaded_inputs!(config, @env_path)
        tally_prune_outcome(tally, applier.delete_item(item))
      end
      tally[:skipped] += deletable.length - tally.values.sum
      report_prune_summary(tally, cancelled)
    end

    def tally_prune_outcome(tally, outcome)
      case outcome.status
      when "applied"
        tally[:deleted] += 1
        puts "deleted #{outcome.item.source} #{outcome.item.repository} #{outcome.item.secret} (#{outcome.item.context})"
      when "skipped"
        tally[:skipped] += 1
        puts "skipped #{outcome.item.repository} #{outcome.item.secret}: #{outcome.detail}"
      else
        tally[:failed] += 1
        puts "FAILED #{outcome.item.repository} #{outcome.item.secret}: #{outcome.detail}"
      end
    end

    def report_prune_summary(tally, cancelled)
      puts "Prune: #{tally[:deleted]} deleted" \
           "#{"; #{tally[:skipped]} left marked" unless tally[:skipped].zero?}" \
           "#{"; #{tally[:failed]} failed" unless tally[:failed].zero?}" \
           "#{' (stopped early)' if cancelled}."
      tally[:failed].zero? ? 0 : 1
    end

    # One keypress per marked secret: y deletes, n skips, anything else —
    # including c, Enter, and EOF — stops the walk. A stray keystroke must
    # never delete.
    def confirm_delete(item, input: $stdin, output: $stdout)
      output.print "Delete #{item.secret} from #{item.source} #{item.repository} (#{item.context})? [y/n/c] "
      output.flush
      choice = (input.respond_to?(:getch) ? input.getch : input.getc).to_s.downcase
      output.puts choice
      return :yes if choice == "y"
      return :skip if choice == "n"

      :cancel
    end

    def provider_deletable?(config, item)
      adapter = Providers.adapter_for(config.source(item.source)["type"])
      adapter.nil? || adapter.deletable?(item.context)
    end

    def contains_global_flag?(argv, flags)
      index = 0
      while index < argv.length
        argument = argv[index]
        return true if flags.include?(argument)

        index = next_argument_index(argv, index)
      end
      false
    end

    def find_command_index(argv)
      index = 0
      while index < argv.length
        argument = argv[index]
        unless argument.start_with?("--")
          return index if COMMANDS.include?(argument)

          index += 1
          next
        end

        index = next_argument_index(argv, index)
      end
      nil
    end

    # True when every token is a known option (with its value) — invoked
    # without a command that prints help rather than an error.
    def options_only?(argv)
      index = 0
      while index < argv.length
        argument = argv[index]
        return false unless argument.start_with?("--")

        option = argument.split("=", 2).first
        arity = VALUE_OPTION_ARITY[option]
        return false unless arity || FLAG_OPTIONS.include?(option)

        index = next_argument_index(argv, index)
      end
      true
    end

    def next_argument_index(argv, index)
      argument = argv[index]
      option = argument.split("=", 2).first
      arity = VALUE_OPTION_ARITY[option]
      index + (arity && !argument.include?("=") ? arity + 1 : 1)
    end

    def parse_options(command, argv)
      options = {
        offline: false,
        force: false,
        strict: false,
        dry_run: false,
        verify: false,
        source: nil,
        repo: nil,
        secret: nil,
        context: nil,
        port: nil,
        only: nil,
        ignore: nil,
        targets: [],
        digests_only: false,
        yes: false
      }
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: cred-align-flow #{command} [options]"
        register_path_options(opts, options, command)
        register_filter_options(opts, options, command)
        register_command_options(opts, options, command)
      end
      parser.parse!(argv)
      raise OptionParser::ParseError, "unexpected arguments: #{argv.join(' ')}" unless argv.empty?
      if command == "apply" && options[:dry_run] && options[:yes]
        raise OptionParser::ParseError, "--yes cannot be combined with --dry-run"
      end

      options
    end

    def register_path_options(opts, options, command)
      opts.on("--config PATH", "Configuration file") { |value| options[:config] = value }
      opts.on("--env-file PATH", "Local environment/value file") { |value| options[:env_file] = value }
      opts.on("--state PATH", "Inventory state file") { |value| options[:state] = value }
      opts.on("--port PORT", Integer, "Local config UI port") { |value| options[:port] = value } if command == "ui"
      opts.on("--stop", "Stop a running local config UI") { options[:stop] = true } if command == "ui"
    end

    def register_filter_options(opts, options, command)
      if %w[inventory pull plan diff check apply prune].include?(command)
        opts.on("--source PATTERN", "Limit to matching source names") { |value| options[:source] = value }
      end
      return unless %w[plan diff check apply prune].include?(command)

      opts.on("--repo PATTERN", "Limit to matching repository names") { |value| options[:repo] = value }
      opts.on("--secret PATTERN", "Limit to matching secret names") { |value| options[:secret] = value }
      opts.on("--context PATTERN", "Limit to matching provider contexts") { |value| options[:context] = value }
    end

    def register_command_options(opts, options, command)
      opts.on("--offline", "Use cached inventory") { options[:offline] = true } if %w[plan diff check].include?(command)
      opts.on("--strict", "Treat unexpected remote secrets as failures") { options[:strict] = true } if command == "check"
      opts.on("--verify", "Also probe provider authentication/connectivity") { options[:verify] = true } if command == "doctor"
      opts.on("--yes", "Approve every printed deletion without prompting") { options[:yes] = true } if command == "prune"
      register_apply_options(opts, options) if command == "apply"
      register_scaffold_options(opts, options) if command == "scaffold"
    end

    def register_apply_options(opts, options)
      opts.on("--dry-run", "Refresh and report without writing remote secrets") { options[:dry_run] = true }
      opts.on("--force", "Overwrite unverified or remotely newer secrets") { options[:force] = true }
      opts.on("--yes", "Approve the exact plan printed by this invocation") { options[:yes] = true }
    end

    def register_scaffold_options(opts, options)
      opts.on("--only NAMES", "Import only these comma-separated env names") { |value| options[:only] = value.split(",") }
      opts.on("--target TARGET", "Exact SOURCE|CONTEXT|OWNER/REPO destination; repeat for every tuple") do |value|
        target = value.split("|", -1)
        validate_target_option!(target)
        options[:targets] << target
      end
      opts.on("--ignore NAMES", "Add env names to ignored_env_names and skip them") do |value|
        options[:ignore] = value.split(",")
      end
      opts.on("--digests-only", "Refresh value digests without importing new names") do
        options[:digests_only] = true
      end
    end

    def validate_target_option!(target)
      return if target.length == 3 && target.none?(&:empty?)

      raise OptionParser::ParseError, "expected SOURCE|CONTEXT|OWNER/REPO"
    end

    def load_context(options)
      config_path = options[:config] || Config.default_path
      config = Config.new(config_path)
      warn_stale_rules(config)
      env_path = File.expand_path(options[:env_file] || config.env_path)
      state_path = File.expand_path(options[:state] || config.state_file)
      config.validate_runtime_paths!(env_path: env_path, state_path: state_path)
      state = State.new(state_path)
      configure_fingerprint!(config, state, env_path)
      @env_path = env_path
      @config_input_revision = input_revision(config, env_path)
      env_values = Dotenv.load(env_path)
      verify_loaded_inputs!(config, env_path)
      [config, state, env_values]
    end

    def configure_fingerprint!(config, state, env_path)
      return if Fingerprint.configured?

      Fingerprint.configure!(
        Fingerprint.default_key_file(env_path),
        require_existing: Fingerprint.protected_records_present?(config, state)
      )
    end

    # Rules for tokens or sources removed from the YAML can never fire,
    # so they are reported instead of failing the load — the file is
    # cleaned by the next config UI save.
    def warn_stale_rules(config)
      stale = config.stale_rules
      return if stale.empty?

      warn "cred-align-flow: #{File.basename(config.rules_file)} has #{stale.length} stale " \
           "rule#{'s' unless stale.length == 1} referencing tokens or sources no longer in the " \
           "config; they are ignored and dropped on the next config UI save"
    end

    def input_revision(config, env_path, state_path = nil)
      paths = [config.path, config.rules.path, env_path, Fingerprint.default_key_file(env_path), state_path].compact.uniq
      inputs = paths.map { |path| input_file_digest(path) }
      Digest::SHA256.hexdigest(JSON.generate(inputs))
    rescue SystemCallError => e
      raise ConfigError, "could not verify local apply inputs (#{e.class})"
    end

    def input_file_digest(path)
      expanded = File.expand_path(path)
      [expanded, Fingerprint.digest("apply-input:#{expanded}", File.binread(expanded))]
    rescue Errno::ENOENT
      [expanded, nil]
    end

    def verify_loaded_inputs!(config, env_path)
      return if input_revision(config, env_path) == @config_input_revision

      raise ConfigError, "config, rules, env file, or fingerprint key changed while preparing this command; rerun"
    end

    def verify_plan_inputs!(config, env_path, state_path, expected_revision)
      return if input_revision(config, env_path, state_path) == expected_revision

      raise ConfigError, "local inputs or inventory changed while approval was pending; no remote write was attempted"
    end

    # Source/secret/context filters match configured names here; repository
    # filters are checked against refreshed inventory after provider reads.
    def validate_filters!(options, config)
      validate_source_filter!(options, config)
      validate_secret_filter!(options, config)
      validate_context_filter!(options, config)
    end

    def validate_source_filter!(options, config)
      return unless options[:source]
      return if config.source_ids.any? { |id| Selector.matches_filter?(options[:source], id) }

      raise ConfigError, "no configured source matches --source #{options[:source].inspect}"
    end

    def validate_secret_filter!(options, config)
      return unless options[:secret]

      names = config.secrets.map { |secret| secret.fetch("name") }
      return if names.any? { |name| Selector.matches_filter?(options[:secret], name) }

      raise ConfigError, "no configured secret matches --secret #{options[:secret].inspect}"
    end

    def validate_context_filter!(options, config)
      return unless options[:context]

      contexts = configured_contexts(config, options[:source])
      return if contexts.any? { |context| Selector.matches_filter?(options[:context], context) }

      raise ConfigError, "no provider context matches --context #{options[:context].inspect}"
    end

    def configured_contexts(config, source_filter)
      config.source_ids.select { |source_id| Selector.matches_filter?(source_filter, source_id) }
            .flat_map do |source_id|
              adapter = Providers.adapter_for(config.source(source_id)["type"])
              adapter ? adapter::CONTEXTS : []
            end.uniq
    end

    def validate_repo_filter!(options, config, state)
      return unless options[:repo]

      sources = config.source_ids.select { |source_id| Selector.matches_filter?(options[:source], source_id) }
      matched = sources.any? do |source_id|
        state.selected_repositories(source_id).any? do |_name, repository|
          Selector.matches_any?([options[:repo]], repository)
        end
      end
      return if matched

      raise ConfigError, "no selected repository matches --repo #{options[:repo].inspect}"
    end

    def load_inventory(config, state, env_values, options)
      unless options[:offline]
        refresh_inventory(config, state, env_values, source_filter: options[:source],
                                                     context_filter: options[:context])
      end
      ensure_inventory!(config, state, source_filter: options[:source], context_filter: options[:context])
    end

    def refresh_inventory(config, state, env_values, source_filter: nil, context_filter: nil)
      refreshed = Inventory.new(config, state, env_values).refresh!(
        source_filter: source_filter,
        context_filter: context_filter
      )
      refreshed.each { |source_id| report_refreshed_source(config, state, source_id) }
      puts "No configured sources matched #{source_filter.inspect}." if refreshed.empty?
      puts "Inventory written to #{state.path}"
    end

    def report_refreshed_source(config, state, source_id)
      selected = state.selected_repositories(source_id).length
      total = state.data.dig("sources", source_id, "repositories")&.length || 0
      label = config.repositories_config(source_id)["include"].empty? ? "discovered" : "configured"
      truncated = state.data.dig("sources", source_id, "truncated") ? " (may be truncated at the provider limit)" : ""
      puts "#{source_id}: #{label} #{total} repositories; #{selected} selected#{truncated}"
    end

    def ensure_inventory!(config, state, source_filter: nil, context_filter: nil)
      expected = config.source_ids.select { |source_id| Selector.matches_filter?(source_filter, source_id) }
      missing = expected - state.data.fetch("sources", {}).keys
      raise StateError, "No cached inventory for #{missing.join(', ')}; run inventory first" unless missing.empty?

      expected.each do |source_id|
        ensure_source_inventory!(config, state, source_id, context_filter)
      end
    end

    def ensure_source_inventory!(config, state, source_id, context_filter)
      status = InventoryCheck.source_status(config, state, source_id)
      ensure_fresh_inventory!(source_id, status)
      ensure_context_coverage!(config, source_id, status, context_filter)
    end

    def ensure_fresh_inventory!(source_id, status)
      return unless status["state"] == "stale"

      raise StateError,
            "Cached inventory for #{source_id} is stale (#{status['reasons'].join('; ')}); " \
            "run inventory again before planning"
    end

    def ensure_context_coverage!(config, source_id, status, context_filter)
      needed = config.contexts_for_source(source_id)
      needed = needed.select { |context| Selector.matches_filter?(context_filter, context) } if context_filter
      uncovered = needed & status["missing_contexts"]
      return if uncovered.empty?

      covered = needed - uncovered
      raise StateError,
            "Cached inventory for #{source_id} does not cover #{uncovered.join(', ')}" \
            "#{" (covers #{covered.join(', ')})" unless covered.empty?}; run inventory again first"
    end

    def build_planner(config, state, env_values, options)
      Planner.new(
        config,
        state,
        env_values,
        source_filter: options[:source],
        repo_filter: options[:repo],
        secret_filter: options[:secret],
        context_filter: options[:context]
      )
    end

    def apply_blockers(plan, force)
      plan.select do |item|
        %w[missing_value pull_only].include?(item.action) ||
          (!force && %w[unverified_present remote_newer].include?(item.action))
      end
    end

    def apply_approval(options, target_count)
      return :approved if options[:yes]

      unless $stdin.tty?
        warn "apply requires --yes when stdin is not interactive"
        return :requires_yes
      end

      print "Apply #{target_count} planned secret update#{'s' unless target_count == 1}? [y/N] "
      $stdin.gets.to_s.strip.casecmp?("y") ? :approved : :declined
    end

    def scaffold_secrets(config, env_values, options)
      scaffolder = Scaffolder.new(config.path)
      only = options[:only]&.uniq
      targets = options[:targets].uniq
      ignored_names = options[:ignore] || []
      validate_scaffold_options!(options, only, targets)

      candidates = scaffolder.candidates(env_values, config)
      eligible = candidates - ignored_names
      names, target_scope, mode = resolve_scaffold_selection(
        scaffolder, config, eligible, only, targets,
        digests_only: options[:digests_only], action: config.scaffold_action
      )

      config, scaffolder, ignored = apply_scaffold_ignores(config, scaffolder, ignored_names)
      confirm_scaffold_selection(scaffolder, config, env_values, names, mode, target_scope)

      result = scaffolder.apply!(names, config, env_values, targets: target_scope, mode: mode)
      report_scaffold_result(result, config, ignored, eligible, mode)
    end

    # --ignore names are recorded before the import so the env file is
    # stable afterwards; new ignores change the config, so both it and
    # the scaffolder are reloaded.
    def apply_scaffold_ignores(config, scaffolder, ignored_names)
      ignored = scaffolder.ignore!(ignored_names)
      return [config, scaffolder, ignored] if ignored.empty?

      puts "Added #{ignored.length} name#{'s' unless ignored.length == 1} to ignored_env_names: #{ignored.join(', ')}"
      [Config.new(config.path), Scaffolder.new(config.path), ignored]
    end

    # Rechecks that the names resolved before the ignore-list update are
    # still importable candidates, then announces the planned additions.
    def confirm_scaffold_selection(scaffolder, config, env_values, names, mode, target_scope)
      return if names.empty?

      pending = scaffolder.candidates(env_values, config)
      unknown = names - pending
      raise ConfigError, "env names ceased to be eligible for import: #{unknown.join(', ')}" unless unknown.empty?

      announce_scaffold(mode, names, target_scope)
    end

    def validate_scaffold_options!(options, only, targets)
      return unless options[:digests_only] && (only || !targets.empty?)

      raise ConfigError, "--digests-only cannot be combined with --only or --target"
    end

    # scaffold_action decides what imports without --target do:
    # "default" keeps the list-only behaviour, "import" writes commented
    # draft entries, "auto" writes minimal active entries under the
    # token defaults. Explicit --target tuples always produce active
    # entries.
    def resolve_scaffold_selection(scaffolder, config, eligible, only, targets, digests_only:, action:)
      if only.nil?
        raise ConfigError, "--target requires --only so imported env names are explicit" unless targets.empty?

        return untargeted_scaffold_selection(eligible, digests_only: digests_only, action: action)
      end

      targeted_scaffold_selection(scaffolder, config, eligible, only, targets, action)
    end

    def targeted_scaffold_selection(scaffolder, config, eligible, only, targets, action)
      raise ConfigError, "--only requires at least one env name" if only.empty?

      unknown = only - eligible
      raise ConfigError, "env names are not eligible for import: #{unknown.join(', ')}" unless unknown.empty?

      return [only, scaffolder.validate_targets(config, targets), :targeted] unless targets.empty?
      raise ConfigError, "scaffold imports require at least one explicit --target" if action == "default"

      [warn_unimportable(only), [], action.to_sym]
    end

    # No --only names: list-only runs report the unimported env names,
    # import/auto actions import every eligible name under the action's
    # defaults, and --digests-only refreshes digests without importing.
    def untargeted_scaffold_selection(eligible, digests_only:, action:)
      unless digests_only || eligible.empty?
        return [warn_unimportable(eligible), [], action.to_sym] if action != "default"

        puts "Unimported env names: #{eligible.map { |name| annotate_unimportable(name) }.join(', ')}"
        puts "No active entries were added. Use --only NAMES and repeat --target 'SOURCE|CONTEXT|OWNER/REPO' per destination."
      end
      [[], [], :none]
    end

    # Bulk imports warn-and-skip names that can never become a managed
    # secret (reserved prefix, invalid charset, overlong) rather than
    # aborting every importable name alongside them.
    def warn_unimportable(names)
      names.select do |name|
        reason = Config.unimportable_secret_name_reason(name.upcase)
        warn "cred-align-flow: skipping env name #{name}: #{reason}" if reason
        reason.nil?
      end
    end

    def annotate_unimportable(name)
      reason = Config.unimportable_secret_name_reason(name.upcase)
      reason ? "#{name} (cannot be imported: #{reason})" : name
    end

    def announce_scaffold(mode, names, target_scope)
      announce_scaffold_mode(mode, names.length, target_scope)
      names.each { |name| puts "  #{name}" }
    end

    def announce_scaffold_mode(mode, count, target_scope)
      entries = "entr#{count == 1 ? 'y' : 'ies'}"
      case mode
      when :import
        puts "Will add #{count} commented scaffold draft #{entries} " \
             "(uncomment each entry to activate it):"
      when :auto
        puts "Will add #{count} minimal inactive secret #{entries} " \
             "(assigned nowhere until the config UI grants scope):"
      else
        puts "Will add #{count} active secret #{entries} for exact targets:"
        target_scope.each { |source, context, repository| puts "  #{source} #{context} #{repository}" }
      end
    end

    def report_scaffold_result(result, config, ignored, eligible, mode)
      added = result["added"]
      digests = result["digests"]
      skipped = result["skipped_digests"]
      if added.empty? && digests.empty? && skipped.empty? && ignored.empty? && eligible.empty?
        puts "No unmanaged env-file variables to scaffold into #{config.path}."
        return 0
      end

      report_scaffold_added(added, config, mode) unless added.empty?
      report_scaffold_digests(digests, skipped)
      report_scaffold_unimportable(result["unimportable"] || {})
      0
    end

    def report_scaffold_digests(digests, skipped)
      unless digests.empty?
        puts "Updated value digests for #{digests.length} secret#{'s' unless digests.length == 1}:"
        digests.each { |name| puts "  #{name}" }
      end
      return if skipped.empty?

      puts "Could not update digests for #{skipped.length} secret#{'s' unless skipped.length == 1} " \
           "(entry format not editable): #{skipped.join(', ')}"
    end

    def report_scaffold_added(added, config, mode)
      count = "#{added.length} secret entr#{added.length == 1 ? 'y' : 'ies'}"
      case mode
      when :import
        puts "Scaffolded #{count} as commented drafts into #{config.path}:"
        puts "Entries stay inactive until each draft block is uncommented."
      when :auto
        puts "Scaffolded #{count} inactive into #{config.path}; " \
             "assign scope in the config UI to enable."
      else
        puts "Scaffolded #{count} active into #{config.path}."
        puts "Entries are active only for the exact targets listed above."
      end
    end

    def report_scaffold_unimportable(unimportable)
      return if unimportable.empty?

      puts "Skipped unimportable env name#{'s' unless unimportable.length == 1}:"
      unimportable.each { |name, reason| puts "  #{name}: #{reason}" }
    end

    def doctor(config, env_values, verify: false)
      report_doctor_environment(config)

      missing_auth = missing_auth_sources(config, env_values)
      problems = report_missing_auth(config, missing_auth)
      problems += report_missing_values(config, env_values)
      problems += report_digest_status(config, env_values)
      config.source_ids.each do |source_id|
        problems += check_doctor_provider(config, env_values, source_id, missing_auth, verify)
      end
      problems.zero? ? 0 : 1
    end

    def report_doctor_environment(config)
      puts "Config: #{config.path}"
      puts "Env file: #{@env_path}#{' (not found)' unless File.exist?(@env_path)}"
      puts "State: #{config.state_file}"
      puts "Rules: #{config.rules_file}"
      puts "Sources: #{config.source_ids.join(', ')}"
      puts "Secrets configured: #{config.secrets.length}"
    end

    def missing_auth_sources(config, env_values)
      config.source_ids.select do |source_id|
        auth_ref = config.source(source_id)["auth_env"]
        auth_ref && env_values[auth_ref].to_s.empty? && CredAlignFlow.environment[auth_ref].to_s.empty?
      end
    end

    def report_missing_auth(config, missing_auth)
      return 0 if missing_auth.empty?

      puts "Authentication environment references not set:"
      missing_auth.each { |source_id| puts "  #{source_id}: #{config.source(source_id)['auth_env']}" }
      1
    end

    def report_missing_values(config, env_values)
      missing = config.secrets.select { |secret| config.value_for(secret, env_values).nil? }
      if missing.empty?
        puts "Secret value references: all configured values are available"
      else
        puts "Missing secret value references:"
        missing.each { |secret| puts "  #{secret.fetch('name')}: #{config.value_ref(secret)}" }
      end
      missing.empty? ? 0 : 1
    end

    def check_doctor_provider(config, env_values, source_id, missing_auth, verify)
      # Do not even probe a provider whose credential reference is unset.
      if missing_auth.include?(source_id)
        puts "#{source_id}: skipped (authentication reference is not set)"
        return 0
      end

      provider = Providers.build(config.source(source_id), env_values)
      puts doctor_provider_line(source_id, provider)
      problems = verify ? doctor_readiness_problems(provider) : 0
      config.secrets.each do |secret|
        next unless config.secret_applies_to_source?(secret, source_id)

        config.contexts_for(secret, source_id).each { |context| provider.validate_context!(context) }
      end
      problems
    end

    def doctor_provider_line(source_id, provider)
      line = "#{source_id}: #{provider.cli_version || 'provider CLI unavailable'}"
      return line if provider.writable?

      line + (provider.owner_scope_writable? ? " (pull-only for repositories; owner-scope writes enabled)" : " (pull-only)")
    end

    def doctor_readiness_problems(provider)
      readiness = provider.readiness
      puts "  readiness: #{readiness || 'probe unavailable'}"
      readiness.nil? || readiness.start_with?("not authenticated:", "gh unavailable:") ? 1 : 0
    end

    def report_digest_status(config, env_values)
      statuses = config.secrets.group_by { |secret| config.value_digest_status(secret, env_values) }
      puts digest_status_line(statuses)
      report_changed_digests(statuses.fetch(:changed, []))
      unverifiable = statuses.fetch(:unverifiable, [])
      unverifiable.each { |secret| puts "  unverifiable (fingerprint key unavailable): #{secret.fetch('name')}" }
      # Changed digests and missing values are warnings — `check` is the CI
      # gate; doctor fails only for structural problems. Missing values are
      # already counted in the missing-value section above.
      unverifiable.empty? ? 0 : 1
    end

    def digest_status_line(statuses)
      "Value digests: #{statuses.fetch(:current, []).length} current, " \
        "#{statuses.fetch(:changed, []).length} changed, " \
        "#{statuses.fetch(:missing, []).length} missing value, " \
        "#{statuses.fetch(:unverifiable, []).length} unverifiable, " \
        "#{statuses.fetch(:unrecorded, []).length} unrecorded"
    end

    def report_changed_digests(changed)
      return if changed.empty?

      puts "Values changed since the recorded digest (run apply to push, scaffold to re-record):"
      changed.each { |secret| puts "  #{secret.fetch('name')}" }
    end

    def report_outcomes(outcomes, blockers: [])
      applied = outcomes.select { |outcome| outcome.status == "applied" }
      skipped = outcomes.select { |outcome| outcome.status == "skipped" }
      failed = outcomes.select { |outcome| outcome.status == "failed" }
      puts
      print_outcome_lines(applied, blockers, skipped, failed)
      report_outcome_summary(applied.length, skipped.length + blockers.length, failed.length)
      blockers.empty? && skipped.empty? && failed.empty? ? 0 : 1
    end

    def print_outcome_lines(applied, blockers, skipped, failed)
      applied.each { |outcome| puts "applied #{outcome.item.source} #{outcome.item.repository} #{outcome.item.secret}" }
      blockers.each do |item|
        puts "blocked #{item.source} #{item.repository} #{item.secret}: #{item.detail}"
      end
      skipped.each { |outcome| puts "skipped #{outcome.item.repository} #{outcome.item.secret}: #{outcome.detail}" }
      failed.each { |outcome| puts "FAILED #{outcome.item.repository} #{outcome.item.secret}: #{outcome.detail}" }
    end

    def report_outcome_summary(applied_count, skipped_count, failed_count)
      puts "Applied #{applied_count} secret update#{'s' unless applied_count == 1}" \
           "#{"; #{skipped_count} blocked or skipped" unless skipped_count.zero?}" \
           "#{"; #{failed_count} failed" unless failed_count.zero?}."
      puts "No changes needed." if applied_count.zero? && skipped_count.zero? && failed_count.zero?
    end

    def print_items(items)
      if items.empty?
        puts "No managed targets selected."
        return
      end

      row_format = "%<action>-20s %<source>-22s %<repository>-34s %<context>-12s %<secret>-28s %<detail>s"
      puts format(row_format, action: "ACTION", source: "SOURCE", repository: "REPOSITORY",
                              context: "CONTEXT", secret: "SECRET", detail: "DETAIL")
      puts "-" * 132
      items.each { |item| print_item_row(row_format, item) }

      puts
      puts items.group_by(&:action).sort.map { |action, grouped| "#{action}: #{grouped.length}" }.join(", ")
    end

    def print_item_row(row_format, item)
      puts format(row_format, action: item.action, source: item.source, repository: item.repository,
                              context: item.context, secret: item.secret, detail: item.detail)
    end

    def help_text
      <<~HELP
        cred-align-flow #{VERSION}

        Usage:
          cred-align-flow doctor [options]
          cred-align-flow inventory [options]
          cred-align-flow pull [options]
          cred-align-flow plan [options]
          cred-align-flow diff [options]
          cred-align-flow check [options]
          cred-align-flow apply [options]
          cred-align-flow prune [options]
          cred-align-flow scaffold [options]
          cred-align-flow ui [options]

        Commands:
          doctor     Validate local configuration, values, and provider support
          inventory  Refresh repository and secret metadata
          pull       Alias for inventory
          plan       Show desired changes without writing remote secrets
          diff       Alias for plan
          check      Exit non-zero when expected secrets are missing or stale
          apply      Write missing or stale secrets
          prune      Delete remote secrets marked `delete` by repository rules
          scaffold   Add active secret entries for unmanaged env-file variables
          ui         Edit token defaults, presets, and repository rules in a local browser

        Common options:
          --config PATH     Configuration file
          --env-file PATH   Local secret-value environment file
          --state PATH      Inventory state file
          --port PORT       ui only: local server port (default: #{ConfigServer::DEFAULT_PORT})
          --stop            ui only: stop a running local config UI
          --verify          doctor only: probe provider authentication/connectivity

        Inventory/pull/plan/diff/check/apply options:
          --source PATTERN  Limit source names (supports glob patterns)

        Plan/diff/check/apply/prune options:
          --repo PATTERN    Limit repository names (supports glob patterns)
          --secret PATTERN  Limit secret names (supports glob patterns)
          --context PATTERN Limit provider contexts (supports glob patterns)
          --offline         plan/check only: use the existing inventory
          --strict          check only: unexpected remote secrets fail
          --dry-run         apply only: refresh and report without writing
          --force           apply only: overwrite unverified or remotely newer secrets
          --yes             apply only: approve the freshly printed plan in noninteractive use
                            prune: approve every printed deletion in noninteractive use

        Prune asks for one keypress per marked remote secret: y deletes,
        n skips, c (or any other key) stops the run. Marks come from the
        config UI's `delete` repository rule or YAML `repository_rules`.

        Scaffold options:
          --only NAMES      Import only these comma-separated env names
          --target TARGET   Exact SOURCE|CONTEXT|OWNER/REPO tuple; repeat per target
          --ignore NAMES    Add env names to ignored_env_names and skip them
          --digests-only    Refresh value digests without importing new names

        Without --target, the config's scaffold_action decides what an
        import does: "default" lists unimported names only, "import"
        writes commented full-field draft entries, "auto" writes
        minimal inactive entries that stay unassigned until the config
        UI grants scope.

        Default files:
          Config: cred-align.local.yml, config/cred-align.local.yml, config/config.yml,
                  or ~/.config/cred-align-flow/config.yml
          Values: .env.local, config/secrets.env, or ~/.config/cred-align-flow/secrets.env
          State:  ~/.local/state/cred-align-flow/inventory.json
                  (relative state_file/rules_file resolve against the config file's directory)
      HELP
    end
  end
end
