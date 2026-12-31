# frozen_string_literal: true

require 'concurrent/map'
require 'digest'
require 'fileutils'
require 'tempfile'
require 'timeout'
require 'legion/json'
require 'legion/logging'
require 'legion/extensions/factory/helpers/spec_parser'
require 'legion/extensions/factory/helpers/checkout_delivery'
require 'legion/extensions/factory/helpers/quality_gate'

module Legion
  module Extensions
    module Factory
      class PipelineRunner
        include Legion::JSON::Helper
        include Legion::Logging::Helper
        include Legion::Settings::Helper

        STATE_VERSION = 1
        @active_outputs = Concurrent::Map.new
        class << self
          attr_reader :active_outputs
        end

        attr_reader :spec_path, :output_dir

        # Native Settings::Helper hook: this class belongs to the Factory gem.
        def segments(**) = %i[factory]

        def initialize(spec_path:, output_dir: nil, threshold: nil, max_retries: nil, **)
          config = settings
          @spec_path   = spec_path
          @output_dir  = output_dir || config[:output_dir]
          @threshold   = threshold || config[:satisfaction_threshold]
          @max_retries = max_retries || config[:max_retries_per_stage]
          @context     = default_context
        end

        def run(task_id: nil, work_item: nil, publication: nil, **, &)
          log.info "operation=factory_pipeline status=started task_id=#{task_id}"
          ::FileUtils.mkdir_p(@output_dir)
          directory = ::File.realpath(@output_dir)
          # Never queue a second run behind a generator or review in this process.
          token = ::Object.new
          return busy if Legion::Extensions::Factory::PipelineRunner.active_outputs.put_if_absent(directory, token)

          @context = load_state
          @task_id = task_id
          @work_item = work_item
          @publication = publication.is_a?(Hash) ? publication.slice(:provider, :remote).merge(provider: publication[:provider].to_s) : publication
          @prepared_workspace = @context[:prepared_workspace]
          @cleanup = nil
          held = resume_hold
          return held if held

          @generation_attempts = 0
          @generation_failures = 0
          prepare_run
          @context[:review_required] = @context[:review_required] == true || block_given?
          Legion::Extensions::Factory::Helpers::Constants::STAGES.each do |stage|
            next if @context[:completed_stages].include?(stage)

            @context[:current_stage] = stage
            log.debug { "operation=factory_stage stage=#{stage} status=started task_id=#{@task_id}" }
            save_state
            send(:"stage_#{stage}", @context, &)
            @context[:completed_stages] << stage
            log.debug { "operation=factory_stage stage=#{stage} status=completed task_id=#{@task_id}" }
            @context[:current_stage] = nil
            save_state
          end

          run_result
        rescue IOError, SystemCallError, Timeout::Error => e
          handle_exception(e, level: :error, operation: :run_pipeline, stage: @context[:current_stage])
          cleanup = cleanup_prepared_workspace if @prepared_workspace && @context.dig(:publication_result, :status).to_s != 'unknown'
          delivery = @context[:publication_result]
          { success: false, status: delivery&.dig(:status).to_s == 'unknown' ? :delivery_unknown : :failed,
            error: e.message, last_stage: @context[:current_stage], cleanup: cleanup,
            delivery: delivery, gate_result: @context.dig(:deliver, :gate_result), pull_request: @context[:pull_request] }
        ensure
          Legion::Extensions::Factory::PipelineRunner.active_outputs.delete_pair(directory, token) if token
        end

        def status(**)
          state = load_state
          {
            spec_path:        state.dig(:spec, :file_path) || @spec_path,
            output_dir:       @output_dir,
            current_stage:    state[:current_stage],
            completed_stages: state[:completed_stages],
            gate_result:      state.dig(:deliver, :gate_result),
            delivery:         state.dig(:deliver, :delivery) || state[:publication_result],
            cleanup:          state[:cleanup]
          }
        end

        def resume_hold
          if @context.dig(:publication_result, :status).to_s == 'unknown'
            log.warn "operation=factory_resume status=held reason=publication_unknown task_id=#{@task_id}"
            return { success: false, status: :delivery_unknown, delivery: @context[:publication_result],
                     gate_result: @context.dig(:deliver, :gate_result), output_dir: @output_dir }
          end
          if @context[:work_item] && @work_item.is_a?(Hash) && @context[:work_item] != json_load(json_dump(@work_item))
            log.warn "operation=factory_resume status=held reason=work_item_changed task_id=#{@task_id}"
            return { success: false, status: :unassessed, error: 'work item changed for saved pipeline', output_dir: @output_dir }
          end
          return unless @prepared_workspace

          cleanup = cleanup_prepared_workspace
          { success: false, status: :cleanup_conflict, cleanup: cleanup } unless cleanup[:success]
        end

        def run_result
          completed = @context.dig(:deliver, :success) == true
          gate = @context.dig(:deliver, :gate_result)
          delivery = @context.dig(:deliver, :delivery)
          delivery_failed = %w[failed unknown].include?(delivery[:status].to_s)
          result = {
            success:          completed && %w[created not_requested].include?(delivery[:status].to_s) && @cleanup&.dig(:success) != false,
            status:           if @cleanup&.dig(:success) == false
                                :cleanup_conflict
                              elsif delivery_failed
                                :"delivery_#{delivery[:status]}"
                              else
                                delivery[:status].to_s == 'blocked' ? gate[:status] : @context[:deliver][:status]
                              end,
            delivery:         delivery,
            cleanup:          @cleanup,
            gate_result:      gate,
            stages_completed: @context[:completed_stages].size,
            output_dir:       @output_dir,
            pull_request:     @context[:pull_request]
          }
          if result[:success]
            log.info "operation=factory_pipeline status=completed gate=#{gate[:status]} delivery=#{delivery[:status]} task_id=#{@task_id}"
          else
            log.warn "operation=factory_pipeline status=#{result[:status]} gate_reason=#{gate[:reason]} " \
                     "delivery_reason=#{delivery[:reason]} task_id=#{@task_id}"
          end
          result
        end

        def busy
          log.warn "operation=factory_pipeline status=held reason=already_running task_id=#{@task_id}"
          gate = Legion::Extensions::Factory::Helpers::QualityGate.measure(tasks_completed: 0, tasks_total: 0, threshold: @threshold)
          gate[:reason] = :already_running
          gate[:evidence].merge!(generation_attempts: 0, generation_failures: 0)
          { success: false, status: :unassessed, gate_result: gate, stages_completed: 0, output_dir: @output_dir }
        end

        def prepare_run
          @context = default_context if @context[:spec] && (@context.dig(:spec, :file_path) != @spec_path || @context[:raw_spec] != ::File.read(@spec_path))
          @context[:work_item] = json_load(json_dump(@work_item)) if @work_item.is_a?(Hash) && !@context[:work_item]
          prior_delivery = @context[:deliver]
          @context[:review_required] = true if prior_delivery.is_a?(Hash) && !prior_delivery.key?(:success)
          @context[:review_required] = true if @context[:current_stage] == :deliver && !@context.key?(:review_required)
          # A saved score is historical, never proof for the next delivery.
          @context[:completed_stages].delete(:deliver)
          @context.delete(:deliver)
          tasks = @context.dig(:define, :tasks) || []
          @context[:completed_stages].delete(:develop) if tasks.any? { |task| task[:status].to_s != 'completed' }
        end

        def stage_discover(ctx)
          parsed = Legion::Extensions::Factory::Helpers::SpecParser.parse(file_path: @spec_path)
          raise IOError, parsed[:error] unless parsed[:success]

          ctx[:spec]     = parsed
          ctx[:raw_spec] = parsed[:raw]
          ctx[:discover] = {
            title:        parsed[:title],
            sections:     parsed[:sections],
            code_blocks:  parsed[:code_blocks],
            requirements: parsed[:sections].flat_map { |section| section[:items] }.reject(&:empty?)
          }
        end

        def stage_define(ctx)
          requirements = ctx[:discover][:requirements]
          target_paths = issue_target_paths
          if target_paths.is_a?(Hash)
            ctx[:define] = { tasks: [], task_count: 0, reason: target_paths[:reason] }
            return
          end
          if target_paths&.any?
            intent = requirements.join("\n")
            requirements = target_paths.map { |path| { requirement: intent, target_path: path } }
          end
          ctx[:define] = {
            tasks:      requirements.map.with_index(1) do |requirement, i|
              if requirement.is_a?(Hash)
                { id: i, requirement: requirement[:requirement], target_path: requirement[:target_path], status: :pending }
              else
                { id: i, requirement: requirement, status: :pending }
              end
            end,
            task_count: requirements.size
          }
        end

        def stage_develop(ctx)
          tasks = ctx[:define][:tasks]
          artifacts = ctx.dig(:develop, :artifacts) || []
          available = codegen_available?
          ctx[:develop] = {
            tasks_completed: artifacts.size,
            tasks_failed:    tasks.count { |task| task[:status].to_s == 'failed' },
            strategy:        available ? :codegen : :unavailable,
            spec_title:      ctx[:discover][:title],
            spec_length:     ctx[:raw_spec].length,
            artifacts:       artifacts
          }
          tasks.each { |task| restore_attempt(task: task) }
          return unless available && artifacts.all? { |artifact| current_artifact?(artifact) }

          tasks.each do |task|
            next unless ready_to_generate?(task: task)

            attempt_generation(task: task, artifacts: artifacts)
          end
          artifacts.sort_by! { |artifact| artifact[:task_id] }
        end

        def restore_attempt(task:, **)
          case task[:status].to_s
          when 'started'
            task[:status] = :interrupted
            task[:attempts].last[:status] = :interrupted
          when 'failed'
            # An earlier checkpoint without attempt history spent its initial call.
            task[:attempts] ||= [task.slice(:status, :reason)]
          end
        end

        def ready_to_generate?(task:, **)
          state = task[:status].to_s
          return true if state == 'pending'
          return false unless %w[failed interrupted].include?(state)
          return false if state == 'failed' && !%w[llm_unavailable llm_empty_response generation_failed generation_error
                                                   cross_file_api_mismatch invalid_ruby].include?(task[:reason].to_s)

          attempts = task[:attempts]
          return false unless @max_retries.is_a?(Integer) && attempts.size.between?(1, @max_retries)

          @task_id.nil? || attempts.none? { |row| row[:task_id].to_s == @task_id.to_s }
        end

        def attempt_generation(task:, artifacts:, **)
          history = task[:attempts] ||= []
          task.delete(:reason)
          task.delete(:error)
          task.delete(:missing_methods)
          task[:status] = :started
          # Claim the attempt before calling Codegen. An interruption must still spend that call.
          history << { task_id: @task_id, status: :started }.compact
          checkpoint
          @generation_attempts += 1
          log.debug { "operation=factory_generation task_id=#{@task_id} requirement=#{task[:id]} attempt=#{history.size}" }
          run_codegen_task(task, artifacts)
          history.last.merge!(task.slice(:status), bounded_repair_diagnostics(evidence: task))
          @generation_failures += 1 if task[:status] == :failed
          checkpoint
        end

        def checkpoint
          stage = @context[:develop]
          stage[:tasks_completed] = stage[:artifacts].size
          stage[:tasks_failed] = @context[:define][:tasks].count { |task| task[:status].to_s == 'failed' }
          save_state
        end

        def stage_deliver(ctx, &review_block)
          development = ctx[:develop]
          artifacts = development[:artifacts]
          total = ctx[:define][:tasks].size
          current = artifacts.select { |artifact| current_artifact?(artifact) }
          preflight = publication_preflight(artifacts: current)
          # The request's review requirement survives a later invocation without its block.
          required_checks = required_verification_checks(ctx: ctx)
          assessment_required = ctx[:review_required] == true || !required_checks.nil?
          # A host requiring an issue-specific probe must inspect proposals before any checkout or PR.
          review_proc = review_block || (host_review_proc if required_checks) unless
            preflight || settings[:proposal_only] == true
          review, current = review_artifacts(current: current, total: total, review: review_proc)
          changed = artifacts.size - current.size
          gate = delivery_gate(development: development, current: current, total: total, changed: changed, review: review,
                               required_checks: required_checks)
          complete = total.positive? && current.size == total && gate.dig(:evidence, :tasks_failed).zero?
          success = complete && (!assessment_required || gate[:pass])
          status = success && !assessment_required ? :completed : gate[:status]
          ctx[:deliver] = { gate_result: gate, success: success, status: status }
          save_state
          delivery = deliver_artifacts(ctx: ctx, gate: gate, artifacts: current, success: success, preflight: preflight)
          ctx[:deliver] = {
            gate_result: gate,
            success:     success,
            status:      status,
            delivery:    delivery,
            summary:     "#{current.size}/#{total} generated tasks, validation #{gate[:status]}"
          }
        end

        def required_verification_checks(ctx:, **)
          return if ctx[:review_required] == true

          validation = ctx.dig(:work_item, :config, :validation) || @work_item&.dig(:config, :validation)
          return unless validation&.dig(:enabled) == true

          checks = %i[rspec rubocop]
          checks << :security if validation[:security_scan] == true
          checks
        end

        def deliver_artifacts(ctx:, gate:, artifacts:, success:, preflight:, **)
          delivery = preflight || publication_request
          if success && settings[:proposal_only] != true && delivery[:status] == :requested
            delivery = create_pull_request(ctx: ctx, gate: gate, artifacts: artifacts)
          elsif delivery[:status] == :requested
            delivery = { status: :blocked, reason: :gate_not_passed }
          end
          cleanup_prepared_workspace if @prepared_workspace && ctx.dig(:publication_result, :status).to_s != 'unknown'
          ctx[:pull_request] = delivery if delivery&.dig(:number)
          delivery
        end

        def publication_preflight(artifacts:, **)
          return unless artifacts.size == @context[:define][:tasks].size
          return unless publication_request[:status] == :requested

          source = @context[:source_identity]
          return unless source.is_a?(Hash) && source[:success] == true && source[:files].is_a?(Hash)

          originals = source[:files].transform_keys(&:to_s)
          unchanged = artifacts.any? do |artifact|
            original = originals[artifact[:target_path]]
            original.is_a?(String) && original == artifact[:sha256]
          end
          { status: :failed, reason: :target_not_changed } if unchanged
        end

        def review_artifacts(current:, total:, review:, **)
          return [nil, current] unless review && !current.empty? && current.size == total

          result = review.call(artifacts: current.map { |artifact| artifact.transform_values(&:dup) })
          [result, current.select { |artifact| current_artifact?(artifact) }]
        end

        def delivery_gate(development:, current:, total:, changed:, review:, required_checks: nil, **)
          gate = Legion::Extensions::Factory::Helpers::QualityGate.measure(
            tasks_completed: current.size,
            tasks_total:     total,
            tasks_failed:    development[:tasks_failed] + changed,
            review_result:   changed.zero? ? review : nil,
            required_checks: required_checks,
            threshold:       @threshold
          )
          gate[:reason] = @context[:define][:reason] if @context[:define][:reason]
          gate[:reason] = review[:reason] if review.is_a?(Hash) && review[:status] == :unassessed && review[:reason]
          gate[:reason] = :artifact_changed if changed.positive?
          gate[:evidence].merge!(generation_attempts: @generation_attempts, generation_failures: @generation_failures)
          if gate[:status] == :unassessed
            gate[:reason] = :codegen_unavailable if total.positive? && development[:strategy].to_s == 'unavailable'
            gate[:reason] = :generation_interrupted if @context[:define][:tasks].any? { |task| task[:status].to_s == 'interrupted' }
          end
          gate
        end

        def publication_request
          return { status: :not_requested } if @publication.nil? || @publication == false
          return { status: :failed, reason: :unsupported_publication } unless @publication.is_a?(Hash) && @publication[:provider].to_s == 'github'
          return { status: :failed, reason: :remote_required } unless @publication[:remote].is_a?(String) &&
                                                                      @publication[:remote].match?(/\A[\w.-]+\z/)

          { status: :requested }
        end

        def create_pull_request(ctx:, gate:, artifacts:, **)
          request = publication_request
          return request unless request[:status] == :requested

          return { status: :failed, reason: :publication_changed } if ctx[:publication] && ctx[:publication] != @publication

          existing = ctx[:pull_request]
          return existing if existing.is_a?(Hash) && existing[:number]

          prior = ctx[:publication_result]
          return prior if prior.is_a?(Hash) && %w[unknown created].include?(prior[:status].to_s)

          ctx[:publication] = @publication
          details = prepare_delivery(ctx: ctx, artifacts: artifacts)
          return details unless details[:status] == :ready

          response = Legion::Extensions::Github::Runners::PullRequests.create_pull_request(
            owner: details[:owner], repo: details[:repo], base: details[:base], head: details[:branch],
            title: "factory: #{details[:title]}", body: "Factory gate: #{gate[:status]}", draft: true
          )
          ctx[:publication_result] = pull_request_reference(response: response, details: details)
          ctx[:pull_request] = ctx[:publication_result] if ctx[:publication_result][:number]
          save_state
          ctx[:publication_result]
        rescue ::FrozenError => e
          handle_exception(e, level: :error, handled: false, operation: :create_pull_request)
          raise
        rescue IOError, SystemCallError, RuntimeError => e
          handle_exception(e, level: :error, operation: :create_pull_request)
          { status: ctx.dig(:publication_result, :status)&.to_sym == :unknown ? :unknown : :failed, reason: :delivery_error, error: e.message }
        end

        def prepare_delivery(ctx:, artifacts:, **)
          request = publication_request
          return request unless request[:status] == :requested
          return { status: :failed, reason: :no_work_item } unless ctx[:work_item].is_a?(Hash)
          return { status: :failed, reason: :delivery_unavailable } unless delivery_available?

          work_item = ctx[:work_item]
          owner = work_item.dig(:repo, :owner).to_s
          repo = work_item.dig(:repo, :name).to_s
          return { status: :failed, reason: :repo_missing } if owner.empty? || repo.empty?

          source = ctx[:source_identity]
          return { status: :failed, reason: :source_identity_unverified } unless verified_source?(source: source)

          branch = "factory/#{work_item[:work_item_id]}"
          base = work_item.dig(:repo, :default_branch).to_s
          base = 'main' if base.empty?
          materialized = prepared_workspace_for(branch: branch) ||
                         Legion::Extensions::Factory::Helpers::CheckoutDelivery.materialize(
                           repo: repo, branch: branch, base: base, identity: source, owner: owner, publication: @publication
                         )
          return materialization_failure(materialized) unless materialized[:success]

          remember_workspace(prepared: materialized)
          workspace = materialized[:workspace_path]
          return { status: :failed, reason: :remote_unavailable } unless configured_remote?(workspace: workspace, owner: owner, repo: repo)

          files = copy_artifacts(artifacts: artifacts, workspace: workspace)
          return { status: :failed, reason: :no_artifacts } if files.empty?

          git = Legion::Extensions::Exec::Runners::Git
          target_error = verify_target_artifacts(artifacts: artifacts, files: files, workspace: workspace, git: git)
          return { status: :failed, reason: target_error } if target_error

          result = commit_and_push(ctx: ctx, workspace: workspace, files: files, branch: branch)
          return result if result

          { status: :ready, owner: owner, repo: repo, base: base, branch: branch, title: work_item[:title] }
        end

        def verified_source?(source:, **)
          return false unless @context[:work_item] == json_load(json_dump(@work_item)) && @context[:raw_spec] == ::File.read(@spec_path)
          return false unless source.is_a?(Hash) && source[:success] == true && source[:files].is_a?(Hash) && !source[:files].empty?

          targets = @context[:define][:tasks].map { |task| task[:target_path] }
          selected = issue_target_paths
          selected.is_a?(Array) && selected == targets && source[:files].keys.map(&:to_s).sort == targets.sort
        end

        def configured_remote?(workspace:, owner:, repo:, **)
          Legion::Extensions::Factory::Helpers::CheckoutDelivery.destination_matches?(
            workspace: workspace, owner: owner, repo: repo, publication: @publication
          )
        end

        def commit_and_push(ctx:, workspace:, files:, branch:, **)
          git = Legion::Extensions::Exec::Runners::Git
          prepared = @prepared_workspace
          verified = prepared_workspace_for(branch: branch)
          return materialization_failure(verified) unless verified[:success]
          return { status: :failed, reason: :checkout_changed } unless allowed_changes?(workspace: workspace, files: files)

          added = git.add(path: workspace, files: files)
          return { status: :failed, reason: :stage_failed, error: git_error(added) } unless added[:success]

          return { status: :failed, reason: :index_changed } unless staged_files_match?(workspace: workspace, writes: prepared[:writes])

          ctx[:publication_result] = { status: :unknown, reason: :commit_in_progress }
          save_state
          committed = git.commit(path: workspace, message: "factory: #{ctx[:work_item][:title]}")
          unless committed[:success] || committed[:stderr].to_s.include?('nothing to commit')
            return { status: :unknown, reason: :commit_failed, error: git_error(committed) }
          end

          @prepared_workspace = nil
          ctx.delete(:prepared_workspace)
          save_state
          status = git.status(path: workspace)
          status_clean = status[:success] && status[:stdout].to_s.strip.empty?
          return { status: :unknown, reason: :commit_verification_failed, error: git_error(status) } unless status_clean

          committed_identity = Legion::Extensions::Factory::Helpers::CheckoutDelivery.checkout_identity(workspace: workspace, base: prepared[:identity][:base])
          verified = Legion::Extensions::Factory::Helpers::CheckoutDelivery.verify_identity(
            identity: prepared[:identity], branch: branch, head: committed_identity[:head], writes: prepared[:writes]
          )
          work_item = ctx[:work_item]
          unless committed_identity[:success] && verified[:success] && committed_tree_matches?(workspace: workspace, identity: prepared[:identity],
                                                                                               files: files) &&
                 configured_remote?(workspace: workspace, owner: work_item.dig(:repo, :owner), repo: work_item.dig(:repo, :name))
            return { status: :unknown, reason: :checkout_changed }
          end

          ctx[:publication_commit] = committed_identity[:head]
          ctx[:publication_result] = { status: :unknown, reason: :push_in_progress }
          save_state
          pushed = git.push(path: workspace, remote: @publication[:remote], branch: branch)
          return { status: :unknown, reason: :push_failed, error: git_error(pushed) } unless pushed[:success]

          ctx[:publication_result] = { status: :unknown, reason: :pull_request_in_progress }
          save_state

          nil
        end

        def allowed_changes?(workspace:, files:, **)
          status = Legion::Extensions::Exec::Runners::Git.status(path: workspace)
          codes = ['??', ' M']
          status[:success] && status[:truncated] == false && status[:stdout].to_s.lines.all? do |line|
            codes.include?(line[0, 2]) && files.include?(line.chomp[3..])
          end
        end

        def staged_files_match?(workspace:, writes:, **)
          status = Legion::Extensions::Exec::Runners::Git.status(path: workspace)
          return false unless status[:success] && status[:truncated] == false && status[:stdout].to_s.lines.all? do |line|
            writes.any? do |write|
              write[:path] == line.chomp[3..]
            end
          end

          writes.all? do |write|
            result = Legion::Extensions::Exec::Runners::Git.show(path: workspace, ref: ":#{write[:path]}")
            result[:success] && result[:truncated] == false && ::Digest::SHA256.hexdigest(result[:stdout]) == write[:written_sha256]
          end
        end

        def committed_tree_matches?(workspace:, identity:, files:, **)
          shell = Legion::Extensions::Exec::Runners::Shell
          parent = shell.execute(command: Shellwords.join(['git', 'rev-parse', '--verify', '--end-of-options', 'HEAD^']), cwd: workspace)
          return false unless parent[:success] && parent[:truncated] == false && parent[:stdout].to_s.strip == identity[:head]

          changes = shell.execute(command: Shellwords.join(['git', 'diff', '--name-only', '--no-renames', identity[:base_commit], 'HEAD']), cwd: workspace)
          changes[:success] && changes[:truncated] == false && changes[:stdout].to_s.lines.map(&:strip).sort == files.sort
        end

        def prepared_workspace_for(branch:, **)
          prepared = @prepared_workspace
          return unless prepared.is_a?(Hash) && prepared[:branch] == branch && ::File.directory?(prepared[:workspace_path])

          verified = Legion::Extensions::Factory::Helpers::CheckoutDelivery.verify_identity(
            identity: prepared[:identity], branch: branch, writes: prepared[:writes]
          )
          return verified unless verified[:success]
          unless configured_remote?(workspace: prepared[:workspace_path], owner: @work_item.dig(:repo, :owner), repo: @work_item.dig(:repo, :name))
            return { success: false, reason: :remote_unavailable }
          end

          prepared.slice(:workspace_path, :branch, :original_branch, :identity).merge(success: true)
        end

        def materialization_failure(result)
          { status: :failed, reason: result[:reason] || :materialization_failed, error: result[:error] }
        end

        def git_error(result)
          stderr = result[:stderr].to_s.strip
          return stderr unless stderr.empty?

          error = result[:error].to_s.strip
          error.empty? ? 'git command failed' : error
        end

        def host_review_proc
          return unless trusted_validator_available?

          proc { |artifacts:| host_review(artifacts: artifacts) }
        end

        def trusted_validator_available?
          # Optional verification APIs are absent from the published legacy 0.1.0 SDK.
          defined?(Legion::Extensions::Validator::Helpers::TestRunner) &&
            Legion::Extensions::Validator::Helpers::TestRunner.respond_to?(:verify_project) &&
            (@work_item&.dig(:config, :validation, :security_scan) != true ||
              Legion::Extensions::Validator::Helpers::TestRunner.respond_to?(:run_security_scan))
        end

        def host_review(artifacts:, **)
          work_item = @work_item.is_a?(Hash) ? @work_item : {}
          owner = work_item.dig(:repo, :owner).to_s
          repo = work_item.dig(:repo, :name).to_s
          return unless owner != '' && repo != ''

          branch = "factory/#{work_item[:work_item_id]}"
          base = work_item.dig(:repo, :default_branch).to_s
          base = 'main' if base.empty?
          source = @context[:source_identity]
          return { success: false, status: :unassessed, reason: :source_identity_unverified } unless verified_source?(source: source)

          prepared = Legion::Extensions::Factory::Helpers::CheckoutDelivery.materialize(
            repo: repo, branch: branch, base: base, identity: source, owner: owner, publication: @publication
          )
          raise IOError, prepared[:error] unless prepared[:success]

          remember_workspace(prepared: prepared)
          workspace = prepared[:workspace_path]
          files = copy_artifacts(artifacts: artifacts, workspace: workspace)
          raise IOError, 'no deliverable artifacts remain for review' if files.empty?

          verification = Legion::Extensions::Validator::Helpers::TestRunner.verify_project(worktree_path: workspace)
          security = host_security_scan(work_item: work_item, workspace: workspace, files: files)
          security ? verification.merge(security: security) : verification
        end

        def host_security_scan(work_item:, workspace:, files:, **)
          return unless work_item.dig(:config, :validation, :security_scan) == true

          Legion::Extensions::Validator::Helpers::TestRunner.run_security_scan(
            file_paths: files, worktree_path: workspace
          )
        end

        def remember_workspace(prepared:, **)
          return if @prepared_workspace

          @prepared_workspace = prepared.merge(files: [], writes: [])
          @context[:prepared_workspace] = @prepared_workspace
          save_state
        end

        def cleanup_prepared_workspace
          prepared = @prepared_workspace
          return unless prepared

          @cleanup = Legion::Extensions::Factory::Helpers::CheckoutDelivery.revert(
            workspace: prepared[:workspace_path], files: prepared[:files], writes: prepared[:writes], identity: prepared[:identity],
            branch: prepared[:branch], original_branch: prepared[:original_branch]
          )
          @context[:cleanup] = @cleanup
          log.debug { "operation=factory_cleanup status=#{@cleanup[:status]} reason=#{@cleanup[:reason]} task_id=#{@task_id}" }
          if @cleanup[:success]
            @prepared_workspace = nil
            @context.delete(:prepared_workspace)
          end
          save_state
          @cleanup
        rescue IOError, SystemCallError => e
          handle_exception(e, level: :warn, operation: :cleanup_checkpoint)
          @cleanup = { success: false, status: :cleanup_conflict, reason: :checkpoint_unavailable }
        end

        def pull_request_reference(response:, details:, **)
          body = response.is_a?(Hash) ? (response[:result] || response) : {}
          # Native GitHub responses may use string keys; normalize that boundary once.
          body = body.is_a?(Hash) ? body.transform_keys(&:to_sym) : {}
          number = body[:number]
          return { status: :unknown, reason: :pull_request_unconfirmed } unless number

          {
            status: :created, number: number,
            url: body[:html_url],
            branch: details[:branch], base: details[:base]
          }
        end

        def delivery_available?
          defined?(Legion::Extensions::Github::Runners::PullRequests) &&
            defined?(Legion::Extensions::Exec::Runners::Shell) &&
            defined?(Legion::Extensions::Exec::Runners::Git)
        end

        def copy_artifacts(artifacts:, workspace:, **)
          return [] unless workspace.is_a?(String) && ::File.directory?(workspace)

          artifacts.filter_map do |artifact|
            path = artifact[:file_path]
            relative = artifact[:target_path] || ::File.basename(path.to_s)
            next unless artifact_file?(path) && relative.is_a?(String) &&
                        relative.match?(%r{\A(?:[\w.-]+/)*[\w.-]+\.rb\z}) && !relative.split('/').intersect?(%w[. ..])

            raise IOError, 'artifact_changed' unless current_artifact?(artifact)

            target = ::File.join(workspace, relative)
            ::FileUtils.mkdir_p(::File.dirname(target))
            parent = ::File.realpath(::File.dirname(target))
            root = ::File.realpath(workspace)
            raise IOError, 'target leaves workspace' unless parent == root || parent.start_with?("#{root}/")

            copy_artifact(source: path, target: target, relative: relative, expected_sha256: artifact[:sha256])
            raise IOError, 'artifact_changed' unless current_artifact?(artifact)

            relative
          end.uniq
        end

        def copy_artifact(source:, target:, relative:, expected_sha256:, **)
          raise IOError, 'artifact_changed' unless current_artifact?({ file_path: source, sha256: expected_sha256 })
          raise IOError, 'target is a symlink' if ::File.symlink?(target)

          writes = @prepared_workspace && @prepared_workspace[:writes]
          existing = writes&.find { |write| write[:path] == relative }
          if existing
            raise IOError, 'copied target changed' unless existing[:written_sha256] == expected_sha256 &&
                                                          current_artifact?({ file_path: target, sha256: expected_sha256 }) &&
                                                          (::File.stat(target).mode & 0o7777) == existing[:written_mode]

            return
          end
          write = artifact_write(target: target, relative: relative, expected_sha256: expected_sha256)
          if writes
            writes << write
            @prepared_workspace[:files] << relative
            save_state
          end
          ::FileUtils.cp(source, target)
          write[:written_mode] = ::File.stat(target).mode & 0o7777
          save_state if writes
          return if current_artifact?({ file_path: source, sha256: expected_sha256 }) && current_artifact?({ file_path: target, sha256: expected_sha256 })

          raise IOError, 'artifact_changed'
        end

        def artifact_write(target:, relative:, expected_sha256:, **)
          before = ::File.binread(target) if ::File.file?(target)
          original = @context.dig(:source_identity, :files)&.transform_keys(&:to_s)&.[](relative)
          raise IOError, 'copied target changed' if original && (before.nil? || ::Digest::SHA256.hexdigest(before) != original)

          {
            path: relative, existed: !before.nil?, before: before && [before].pack('m0'),
            before_sha256: before && ::Digest::SHA256.hexdigest(before),
            before_mode: before && (::File.stat(target).mode & 0o7777),
            written_sha256: expected_sha256
          }
        end

        def verify_target_artifacts(artifacts:, files:, workspace:, git:, **)
          targets = artifacts.filter_map { |artifact| artifact[:target_path] }.uniq
          return if targets.empty?
          return :target_not_copied unless (targets - files).empty?

          changed = targets.all? do |target|
            diff = git.diff(path: workspace, files: [target])
            diff[:success] && !diff[:stdout].to_s.strip.empty?
          end
          :target_not_changed unless changed
        end

        def issue_target_paths
          return unless @work_item.is_a?(Hash)

          manifest_dir = settings[:manifest_dir]
          manifest_name = "#{@work_item[:source_ref].to_s.gsub(%r{\A[^/]+/}, '').tr('#', '-')}.json"
          manifest_path = ::File.join(manifest_dir.to_s, manifest_name) if manifest_dir
          if manifest_path && ::File.file?(manifest_path)
            manifest = json_load(::File.read(manifest_path))
            return validate_target_paths(paths: manifest[:targets], reviewed: true) if manifest.is_a?(Hash) && manifest[:targets].is_a?(Array)
          end

          description = @work_item[:description].to_s

          candidates = description.scan(%r{(?:^|[\s`/(])((?:lib|spec)/[\w./-]+\.rb)(?::\d+)?}).flatten
          paths = candidates.map { |path| path.sub(/:\d+\z/, '') }

          validate_target_paths(paths: paths, reviewed: false)
        end

        def validate_target_paths(paths:, reviewed:, **)
          invalid = { success: false, reason: :invalid_targets }
          return invalid unless paths.all? do |path|
            path.is_a?(String) && path.match?(%r{\A(?:lib|spec)/[\w.-]+(?:/[\w.-]+)*\.rb\z}) && !path.split('/').intersect?(%w[. ..])
          end
          return invalid if reviewed && paths.uniq.size != paths.size

          unique = paths.uniq
          root = settings[:checkout_root]
          if root.is_a?(String) && @work_item.dig(:repo, :name).is_a?(String)
            source = ::File.join(root, @work_item[:repo][:name])
            resolved = unique.map do |path|
              target = ::File.join(source, path)
              ::File.exist?(target) ? ::File.realpath(target) : ::File.expand_path(target)
            end
            return invalid if resolved.uniq.size != unique.size
          end
          unique
        end

        def codegen_available?
          # Codegen is an optional extension loaded by the host.
          !defined?(Legion::Extensions::Codegen::Runners::FromGap).nil?
        end

        def issue_codegen_gap(task:, artifacts: [], **)
          return unless @work_item.is_a?(Hash)

          relative = task[:target_path]
          return unless relative.is_a?(String) &&
                        relative.match?(%r{\A(?:lib|spec)/[\w.-]+(?:/[\w.-]+)*\.rb\z})

          checkout_root = settings[:checkout_root]
          unless checkout_root.is_a?(String) && !checkout_root.strip.empty? && ::File.directory?(checkout_root)
            return { success: false, reason: :checkout_unavailable }
          end

          root = ::File.join(checkout_root, @work_item.dig(:repo, :name).to_s)
          return { success: false, reason: :checkout_unavailable } unless ::File.directory?(root)

          primary = issue_target_source(root: root, relative: relative)
          return unless primary

          # Sibling targets are visible to every task so a cross-file edit can call
          # the APIs the sibling files actually define; an earlier task's proposal
          # replaces the on-disk sibling source when one exists, annotated with the
          # API names its rewrite removed from and added to the on-disk file.
          sources = [primary]
          disk_sources = [primary]
          issue_sibling_target_paths(relative).each do |sibling|
            disk = issue_target_source(root: root, relative: sibling)
            next unless disk

            disk_sources << disk
            proposed = proposed_target_source(artifacts: artifacts, relative: sibling)
            if proposed
              delta = sibling_api_delta(disk[:source], proposed[:source])
              proposed[:api_removed] = delta[:removed] if delta[:removed].any?
              proposed[:api_added] = delta[:added] if delta[:added].any?
              sources << proposed
            else
              sources << disk
            end
          end

          captured = capture_source_identity(root: root, sources: disk_sources)
          return captured unless captured[:success]

          issue_gap_payload(task: task, sources: sources)
        end

        def issue_gap_payload(task:, sources:, **)
          gap = {
            id: task[:id], type: :existing_file, intent: task[:requirement],
            repro: @work_item[:description].to_s, target_sources: sources, target_paths: [task[:target_path]]
          }
          feedback = issue_repair_feedback(task: task)
          gap[:repair_feedback] = feedback unless feedback.empty?
          gap
        end

        def capture_source_identity(root:, sources:, **)
          files = sources.to_h { |source| [source[:path], ::Digest::SHA256.hexdigest(source[:source])] }
          canonical = ::File.realpath(root)
          saved = @context[:source_identity]
          if saved
            return { success: false, reason: :source_changed } unless saved[:workspace_path] == canonical && saved[:files].transform_keys(&:to_s) == files

            return { success: true }
          end
          base = @work_item.dig(:repo, :default_branch).to_s
          base = 'main' if base.empty?
          identity = if defined?(Legion::Extensions::Exec::Runners::Shell) && defined?(Legion::Extensions::Exec::Runners::Git)
                       Legion::Extensions::Factory::Helpers::CheckoutDelivery.checkout_identity(workspace: canonical, base: base)
                     else
                       { success: false, workspace_path: canonical, base: base }
                     end
          identity[:files] = files
          if identity[:success]
            verified = Legion::Extensions::Factory::Helpers::CheckoutDelivery.verify_identity(identity: identity, branch: identity[:branch])
            return { success: false, reason: :source_changed } unless verified[:success] && identity[:head] == identity[:base_commit]
          elsif defined?(Legion::Extensions::Exec::Runners::Shell) && defined?(Legion::Extensions::Exec::Runners::Git)
            return { success: false, reason: :source_identity_unverified }
          end
          @context[:source_identity] = identity
          save_state
          { success: true }
        end

        def issue_repair_feedback(task:, **)
          Array(task[:attempts]).each_with_index.filter_map do |attempt, index|
            next unless attempt.is_a?(Hash) && attempt[:status].to_s == 'failed'

            diagnostics = bounded_repair_diagnostics(evidence: attempt)
            next unless diagnostics[:reason]

            { attempt: index + 1, status: 'failed', **diagnostics }
          end.last(3)
        end

        def bounded_repair_diagnostics(evidence:, **)
          diagnostics = {}
          reason = evidence[:reason]
          if reason.is_a?(String) || reason.is_a?(Symbol)
            reason = reason.to_s
            diagnostics[:reason] = reason if reason.valid_encoding? && reason.bytesize.between?(1, 128)
          end
          error = evidence[:error]
          diagnostics[:error] = error.byteslice(0, 4096).scrub('') if error.is_a?(String) && error.valid_encoding?
          missing = evidence[:missing_methods]
          if missing.is_a?(Array)
            diagnostics[:missing_methods] = missing.select do |name|
              name.is_a?(String) && name.valid_encoding? && name.bytesize.between?(1, 128)
            end.first(16)
          end
          diagnostics
        end

        def issue_sibling_target_paths(primary)
          siblings = issue_target_paths
          return [] unless siblings.is_a?(Array)

          siblings.uniq.select { |path| path.is_a?(String) && path != primary }
        end

        def issue_target_source(root:, relative:, **)
          absolute = ::File.join(root, relative)
          return unless ::File.file?(absolute) && ::File.realpath(absolute).start_with?("#{::File.realpath(root)}/")

          { path: relative, source: ::File.read(absolute) }
        end

        def proposed_target_source(artifacts:, relative:, **)
          artifact = Array(artifacts).reverse.find do |entry|
            entry.is_a?(Hash) && entry[:target_path] == relative && artifact_file?(entry[:file_path])
          end
          return unless artifact

          { path: relative, source: ::File.read(artifact[:file_path]) }
        end

        # Mirrors lex-codegen's FromGap#defined_method_names: the public API names a
        # file defines (def lines + attr accessors), for annotating sibling proposals.
        def defined_api_names(source)
          text = source.to_s
          names = text.scan(/^ *def (?:self\.)?([a-z_]\w*[?!]?)/).flatten
          text.scan(/^ *m?attr_(?:read|write|accessor)s? +(.*)$/).flatten.each do |decl|
            decl.split(',').each do |name|
              candidate = name.strip.delete_prefix(':')
              names << candidate if candidate.match?(/\A[a-z_]\w*[?!]?\z/)
            end
          end
          names.uniq
        end

        def sibling_api_delta(disk_source, proposed_source)
          disk = defined_api_names(disk_source)
          proposed = defined_api_names(proposed_source)

          { added: (proposed - disk), removed: (disk - proposed) }
        end

        # Host-configured chat options for issue codegen (e.g. an output-token budget
        # sized for full-file rewrites); the router keeps choosing the model when unset.
        def codegen_chat_options
          opts = settings[:codegen_chat]
          return {} unless opts.is_a?(Hash) && !opts.empty? && codegen_available?

          opts.slice(*Legion::Extensions::Codegen::Runners::FromGap::CHAT_OPTIONS)
        end

        def run_codegen_task(task, artifacts)
          gap = issue_codegen_gap(task: task, artifacts: artifacts)
          return fail_task(task, gap[:reason]) if gap in { success: false }

          gap ||= { id: task[:id], type: :runner_method, intent: task[:requirement] } unless @work_item.is_a?(Hash)
          return fail_task(task, :target_path_missing) unless gap

          result = Legion::Extensions::Codegen::Runners::FromGap.generate(gap: gap, **codegen_chat_options)
          return fail_task(task, :invalid_response) unless result in Hash[success: true | false]
          return fail_task(task, :invalid_response) if result.key?(:gap_id) && result[:gap_id] != task[:id]

          diagnostics = record_generation_evidence(task: task, result: result)
          task.merge!(diagnostics.slice(:error, :missing_methods)) unless result[:success]
          return fail_task(task, result[:reason] || :generation_failed) unless result[:success]
          return fail_task(task, :target_path_mismatch) if task[:target_path] && result[:target_path] != task[:target_path]

          artifact = generated_artifact(result, artifacts)
          return fail_task(task, :invalid_artifact) unless artifact

          artifacts << artifact.merge(task_id: task[:id])
          task.merge!(status: :completed, generation_id: artifact[:generation_id], file_path: artifact[:file_path])
        rescue ::FrozenError => e
          handle_exception(e, level: :error, handled: false, operation: :run_codegen_task)
          raise
        rescue IOError, SystemCallError, RuntimeError => e
          handle_exception(e, level: :warn, operation: :run_codegen_task, task_id: task[:id])
          fail_task(task, :generation_error)
        end

        def record_generation_evidence(task:, result:, **)
          evidence_key = "#{task[:id]}_#{Array(task[:attempts]).size}"
          @context[:raw_generation_evidence] ||= {}
          @context[:raw_generation_evidence][evidence_key] = result.slice(:success).merge(bounded_repair_diagnostics(evidence: result))
        end

        def fail_task(task, reason)
          task.merge!(status: :failed, reason: reason)
        end

        def generated_artifact(result, artifacts)
          id, path, spec = result.values_at(:generation_id, :file_path, :spec_path)
          return unless id.is_a?(String) && !id.strip.empty? && artifact_file?(path)
          return if artifacts.any? { |entry| entry[:generation_id] == id || ::File.identical?(entry[:file_path], path) }
          return unless spec.nil? || artifact_file?(spec)

          artifact = result.slice(:generation_id, :tier, :file_path, :spec_path, :target_path)
          artifact[:sha256] = ::Digest::SHA256.file(path).hexdigest
          artifact[:spec_sha256] = ::Digest::SHA256.file(spec).hexdigest if spec
          artifact
        end

        def current_artifact?(artifact)
          path, spec = artifact.values_at(:file_path, :spec_path)
          return false unless artifact_file?(path) && artifact[:sha256] == ::Digest::SHA256.file(path).hexdigest

          spec.nil? || (artifact_file?(spec) && artifact[:spec_sha256] == ::Digest::SHA256.file(spec).hexdigest)
        end

        def artifact_file?(path)
          path.is_a?(String) && !path.include?("\0") && !::File.symlink?(path) && ::File.file?(path) && ::File.size(path).positive?
        end

        def state_file_path
          ::File.join(@output_dir, 'pipeline_state.json')
        end

        def save_state
          ::Tempfile.create('.pipeline_state', @output_dir) do |file|
            file.write(json_dump(@context))
            file.close
            ::File.rename(file.path, state_file_path)
            log.debug { "operation=factory_checkpoint status=saved stage=#{@context[:current_stage]} task_id=#{@task_id}" }
          end
        end

        def load_state
          return default_context unless ::File.file?(state_file_path)

          data = json_load(::File.read(state_file_path))
          # State from the stub implementation cannot establish completion.
          return default_context unless data.is_a?(Hash) && data[:schema_version] == STATE_VERSION

          data[:completed_stages] = data[:completed_stages].map(&:to_sym)
          data[:current_stage] = data[:current_stage]&.to_sym
          if (gate = data.dig(:deliver, :gate_result))
            gate[:status] = gate[:status].to_sym
            gate[:reason] = gate[:reason]&.to_sym
            gate[:measured_dimensions] = gate[:measured_dimensions].map(&:to_sym)
          end
          restore_delivery_receipts(data: data)
          if (pull_request = data[:pull_request]).is_a?(Hash)
            data[:pull_request] = pull_request.transform_keys(&:to_sym)
            data[:pull_request][:status] = data[:pull_request][:status].to_sym if data[:pull_request][:status]
          end
          data
        rescue Legion::JSON::ParseError => e
          handle_exception(e, level: :warn, operation: :load_state)
          default_context
        end

        def restore_delivery_receipts(data:, **)
          [data.dig(:deliver, :delivery), data[:publication_result], data[:cleanup]].grep(Hash).each do |receipt|
            receipt[:status] = receipt[:status].to_sym if receipt[:status]
            receipt[:reason] = receipt[:reason].to_sym if receipt[:reason]
          end
        end

        def default_context
          { schema_version: STATE_VERSION, completed_stages: [], current_stage: nil }
        end
      end
    end
  end
end
