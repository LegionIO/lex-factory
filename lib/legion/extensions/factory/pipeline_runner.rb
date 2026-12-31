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

        STATE_VERSION = 1
        ACTIVE_OUTPUTS = Concurrent::Map.new
        private_constant :ACTIVE_OUTPUTS

        attr_reader :spec_path, :output_dir

        def initialize(spec_path:, output_dir: nil, threshold: nil, max_retries: nil, **)
          config = Legion::Extensions::Factory.settings
          @spec_path   = spec_path
          @output_dir  = output_dir || config[:output_dir]
          @threshold   = threshold || config[:satisfaction_threshold]
          @max_retries = max_retries || config[:max_retries_per_stage]
          @context     = default_context
        end

        def run(task_id: nil, work_item: nil, **, &)
          ::FileUtils.mkdir_p(@output_dir)
          directory = ::File.realpath(@output_dir)
          # Never queue a second run behind a generator or review in this process.
          token = ::Object.new
          return busy if ACTIVE_OUTPUTS.put_if_absent(directory, token)

          @context = load_state
          @task_id = task_id
          @work_item = work_item
          @prepared_workspace = nil
          @generation_attempts = 0
          @generation_failures = 0
          prepare_run
          Legion::Extensions::Factory::Helpers::Constants::STAGES.each do |stage|
            next if @context[:completed_stages].include?(stage)

            @context[:current_stage] = stage
            save_state
            send(:"stage_#{stage}", @context, &)
            @context[:completed_stages] << stage
            @context[:current_stage] = nil
            save_state
          end

          gate = @context.dig(:deliver, :gate_result)
          {
            success:          gate[:pass],
            status:           gate[:status],
            gate_result:      gate,
            stages_completed: @context[:completed_stages].size,
            output_dir:       @output_dir,
            pull_request:     @context[:pull_request]
          }
        rescue IOError, SystemCallError, Timeout::Error => e
          handle_exception(e, level: :error, operation: :run_pipeline, stage: @context[:current_stage])
          { success: false, error: e.message, last_stage: @context[:current_stage] }
        ensure
          ACTIVE_OUTPUTS.delete_pair(directory, token) if token
        end

        def status(**)
          state = load_state
          {
            spec_path:        state.dig(:spec, :file_path) || @spec_path,
            output_dir:       @output_dir,
            current_stage:    state[:current_stage],
            completed_stages: state[:completed_stages],
            gate_result:      state.dig(:deliver, :gate_result)
          }
        end

        private

        def busy
          gate = Legion::Extensions::Factory::Helpers::QualityGate.measure(tasks_completed: 0, tasks_total: 0, threshold: @threshold)
          gate[:reason] = :already_running
          gate[:evidence].merge!(generation_attempts: 0, generation_failures: 0)
          { success: false, status: :unassessed, gate_result: gate, stages_completed: 0, output_dir: @output_dir }
        end

        def prepare_run
          @context = default_context if @context[:spec] && (@context.dig(:spec, :file_path) != @spec_path || @context[:raw_spec] != ::File.read(@spec_path))
          @context[:work_item] = @work_item if @work_item.is_a?(Hash) && !@context[:work_item]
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

        def restore_attempt(task:)
          case task[:status].to_s
          when 'started'
            task[:status] = :interrupted
            task[:attempts].last[:status] = :interrupted
          when 'failed'
            # An earlier checkpoint without attempt history spent its initial call.
            task[:attempts] ||= [task.slice(:status, :reason)]
          end
        end

        def ready_to_generate?(task:)
          state = task[:status].to_s
          return true if state == 'pending'
          return false unless %w[failed interrupted].include?(state)
          return false if state == 'failed' && !%w[llm_unavailable llm_empty_response generation_failed generation_error
                                                   cross_file_api_mismatch invalid_ruby].include?(task[:reason].to_s)

          attempts = task[:attempts]
          return false unless @max_retries.is_a?(Integer) && attempts.size.between?(1, @max_retries)

          @task_id.nil? || attempts.none? { |row| row[:task_id].to_s == @task_id.to_s }
        end

        def attempt_generation(task:, artifacts:)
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
          # A host requiring an issue-specific probe must inspect proposals before any checkout or PR.
          review_proc = review_block || host_review_proc unless Legion::Extensions::Factory.settings[:proposal_only] == true
          review, current = review_artifacts(current: current, total: total, review: review_proc)
          changed = artifacts.size - current.size
          gate = delivery_gate(development: development, current: current, total: total, changed: changed, review: review)
          cleanup_prepared_workspace unless gate[:status] == :passed
          delivery = create_pull_request(ctx: ctx, gate: gate, artifacts: current) if gate[:status] == :passed
          ctx[:pull_request] = delivery if delivery&.dig(:number)
          ctx[:deliver] = {
            gate_result: gate,
            delivery:    delivery,
            summary:     "#{current.size}/#{total} generated tasks, validation #{gate[:status]}"
          }
        end

        def review_artifacts(current:, total:, review:)
          return [nil, current] unless review && !current.empty? && current.size == total

          result = review.call(artifacts: current.map { |artifact| artifact.transform_values(&:dup) })
          [result, current.select { |artifact| current_artifact?(artifact) }]
        end

        def delivery_gate(development:, current:, total:, changed:, review:)
          gate = Legion::Extensions::Factory::Helpers::QualityGate.measure(
            tasks_completed: current.size,
            tasks_total:     total,
            tasks_failed:    development[:tasks_failed] + changed,
            review_result:   changed.zero? ? review : nil,
            threshold:       @threshold
          )
          gate[:reason] = :artifact_changed if changed.positive?
          gate[:evidence].merge!(generation_attempts: @generation_attempts, generation_failures: @generation_failures)
          if gate[:status] == :unassessed
            gate[:reason] = :codegen_unavailable if total.positive? && development[:strategy].to_s == 'unavailable'
            gate[:reason] = :generation_interrupted if @context[:define][:tasks].any? { |task| task[:status].to_s == 'interrupted' }
          end
          gate
        end

        def create_pull_request(ctx:, gate:, artifacts:)
          existing = ctx[:pull_request]
          return existing if existing.is_a?(Hash) && existing[:number]

          details = prepare_delivery(ctx: ctx, artifacts: artifacts)
          return details unless details[:status] == :ready

          response = Legion::Extensions::Github::Runners::PullRequests.create_pull_request(
            owner: details[:owner], repo: details[:repo], base: details[:base], head: details[:branch],
            title: "factory: #{details[:title]}", body: "Factory gate: #{gate[:status]}", draft: true
          )
          pull_request_reference(response: response, details: details)
        rescue IOError, SystemCallError, RuntimeError => e
          handle_exception(e, level: :error, operation: :create_pull_request)
          { status: :failed, reason: :delivery_error, error: e.message }
        end

        def prepare_delivery(ctx:, artifacts:)
          return { status: :skipped, reason: :no_work_item } unless ctx[:work_item].is_a?(Hash)
          return { status: :skipped, reason: :delivery_unavailable } unless delivery_available?

          work_item = ctx[:work_item]
          owner = work_item.dig(:repo, :owner).to_s
          repo = work_item.dig(:repo, :name).to_s
          return { status: :skipped, reason: :repo_missing } if owner.empty? || repo.empty?

          branch = "factory/#{work_item[:work_item_id]}"
          base = work_item.dig(:repo, :default_branch).to_s
          base = 'main' if base.empty?
          materialized = prepared_workspace_for(branch: branch) ||
                         Legion::Extensions::Factory::Helpers::CheckoutDelivery.materialize(repo: repo, branch: branch, base: base)
          return materialization_failure(materialized) unless materialized[:success]

          workspace = materialized[:workspace_path]
          files = copy_artifacts(artifacts: artifacts, workspace: workspace)
          return { status: :failed, reason: :no_artifacts } if files.empty?

          git = Legion::Extensions::Exec::Runners::Git
          target_error = verify_target_artifacts(artifacts: artifacts, files: files, workspace: workspace, git: git)
          return { status: :failed, reason: target_error } if target_error

          git.add(path: workspace, files: files)

          committed = git.commit(path: workspace, message: "factory: #{work_item[:title]}")
          unless committed[:success] || committed[:stderr].to_s.include?('nothing to commit')
            return { status: :failed, reason: :commit_failed, error: git_error(committed) }
          end

          status = git.status(path: workspace)
          status_clean = status[:success] && status[:stdout].to_s.strip.empty?
          return { status: :failed, reason: :commit_verification_failed, error: git_error(status) } unless status_clean

          pushed = git.push(path: workspace, branch: branch)
          return { status: :failed, reason: :push_failed, error: git_error(pushed) } unless pushed[:success]

          { status: :ready, owner: owner, repo: repo, base: base, branch: branch, title: work_item[:title] }
        end

        def prepared_workspace_for(branch:)
          prepared = @prepared_workspace
          return unless prepared.is_a?(Hash) && prepared[:branch] == branch && ::File.directory?(prepared[:workspace_path])

          prepared.slice(:workspace_path, :branch, :original_branch).merge(success: true)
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
          defined?(Legion::Extensions::Validator::Helpers::TestRunner) &&
            defined?(Legion::Extensions::Validator::Helpers::QualityGate)
        end

        def host_review(artifacts:)
          work_item = @work_item.is_a?(Hash) ? @work_item : {}
          owner = work_item.dig(:repo, :owner).to_s
          repo = work_item.dig(:repo, :name).to_s
          return unless owner != '' && repo != ''

          branch = "factory/#{work_item[:work_item_id]}"
          base = work_item.dig(:repo, :default_branch).to_s
          base = 'main' if base.empty?
          prepared = Legion::Extensions::Factory::Helpers::CheckoutDelivery.materialize(repo: repo, branch: branch, base: base)
          raise IOError, prepared[:error] unless prepared[:success]

          workspace = prepared[:workspace_path]
          files = copy_artifacts(artifacts: artifacts, workspace: workspace)
          raise IOError, 'no deliverable artifacts remain for review' if files.empty?

          @prepared_workspace = prepared.merge(files: files)
          verification = Legion::Extensions::Validator::Helpers::TestRunner.verify_project(worktree_path: workspace)
          security = host_security_scan(work_item: work_item, workspace: workspace, files: files)
          Legion::Extensions::Validator::Helpers::QualityGate.measure(verification: verification, security: security)
        end

        def host_security_scan(work_item:, workspace:, files:)
          return unless work_item.dig(:config, :validation, :security_scan) == true

          Legion::Extensions::Validator::Helpers::TestRunner.run_security_scan(
            file_paths: files, worktree_path: workspace
          )
        end

        def cleanup_prepared_workspace
          prepared = @prepared_workspace
          return unless prepared

          @prepared_workspace = nil
          Legion::Extensions::Factory::Helpers::CheckoutDelivery.revert(
            workspace: prepared[:workspace_path], files: prepared[:files],
            branch: prepared[:branch], original_branch: prepared[:original_branch]
          )
        end

        def pull_request_reference(response:, details:)
          body = response.is_a?(Hash) ? (response[:result] || response) : {}
          # GitHub HTTP responses use string keys; they are not Legion::JSON payloads.
          number = body['number'] || body[:number] # rubocop:disable Legion/Framework/ApiStringKeys
          return { status: :failed, reason: :pull_request_failed } unless number

          {
            status: :created, number: number,
            url: body['html_url'] || body[:html_url], # rubocop:disable Legion/Framework/ApiStringKeys
            branch: details[:branch], base: details[:base]
          }
        end

        def delivery_available?
          defined?(Legion::Extensions::Github::Runners::PullRequests) &&
            defined?(Legion::Extensions::Exec::Runners::Shell) &&
            defined?(Legion::Extensions::Exec::Runners::Git)
        end

        def copy_artifacts(artifacts:, workspace:)
          return [] unless workspace.is_a?(String) && ::File.directory?(workspace)

          artifacts.filter_map do |artifact|
            path = artifact[:file_path]
            relative = artifact[:target_path] || ::File.basename(path.to_s)
            next unless artifact_file?(path) && relative.is_a?(String) &&
                        relative.match?(%r{\A(?:[\w.-]+/)*[\w.-]+\.rb\z})

            target = ::File.join(workspace, relative)
            ::FileUtils.mkdir_p(::File.dirname(target))
            ::FileUtils.cp(path, target)
            relative
          end.uniq
        end

        def verify_target_artifacts(artifacts:, files:, workspace:, git:)
          targets = artifacts.filter_map { |artifact| artifact[:target_path] }.uniq
          return if targets.empty?
          return :target_not_copied unless (targets - files).empty?

          diff = git.diff(path: workspace, files: targets)
          :target_not_changed unless diff[:success] && !diff[:stdout].to_s.strip.empty?
        end

        def issue_target_paths
          return unless @work_item.is_a?(Hash)

          manifest_dir = Legion::Extensions::Factory.settings[:manifest_dir]
          manifest_name = "#{@work_item[:source_ref].to_s.gsub(%r{\A[^/]+/}, '').tr('#', '-')}.json"
          manifest_path = ::File.join(manifest_dir.to_s, manifest_name) if manifest_dir
          if manifest_path && ::File.file?(manifest_path)
            manifest = json_load(::File.read(manifest_path))
            return manifest[:targets] if manifest.is_a?(Hash) && manifest[:targets].is_a?(Array)
          end

          description = @work_item[:description].to_s

          candidates = description.scan(%r{(?:^|[\s`/(])((?:lib|spec)/[\w./-]+\.rb)(?::\d+)?}).flatten
          paths = candidates.map { |path| path.sub(/:\d+\z/, '') }

          paths.grep(%r{\A(?:lib|spec)/[\w.-]+(?:/[\w.-]+)*\.rb\z})
        end

        def codegen_available?
          # Codegen is an optional extension loaded by the host.
          defined?(Legion::Extensions::Codegen::Runners::FromGap) &&
            Legion::Extensions::Codegen::Runners::FromGap.respond_to?(:generate)
        end

        def issue_codegen_gap(task:, artifacts: [])
          return unless @work_item.is_a?(Hash)

          relative = task[:target_path]
          return unless relative.is_a?(String) &&
                        relative.match?(%r{\A(?:lib|spec)/[\w.-]+(?:/[\w.-]+)*\.rb\z})

          checkout_root = Legion::Extensions::Factory.settings[:checkout_root]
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
          issue_sibling_target_paths(relative).each do |sibling|
            disk = issue_target_source(root: root, relative: sibling)
            next unless disk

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

          gap = {
            id: task[:id], type: :existing_file, intent: task[:requirement],
            repro: @work_item[:description].to_s, target_sources: sources, target_paths: [relative]
          }
          feedback = issue_repair_feedback(task: task)
          gap[:repair_feedback] = feedback unless feedback.empty?
          gap
        end

        def issue_repair_feedback(task:)
          Array(task[:attempts]).each_with_index.filter_map do |attempt, index|
            next unless attempt.is_a?(Hash) && attempt[:status].to_s == 'failed'

            diagnostics = bounded_repair_diagnostics(evidence: attempt)
            next unless diagnostics[:reason]

            { attempt: index + 1, status: 'failed', **diagnostics }
          end.last(3)
        end

        def bounded_repair_diagnostics(evidence:)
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

        def issue_target_source(root:, relative:)
          absolute = ::File.join(root, relative)
          return unless ::File.file?(absolute) && ::File.realpath(absolute).start_with?("#{::File.realpath(root)}/")

          { path: relative, source: ::File.read(absolute) }
        end

        def proposed_target_source(artifacts:, relative:)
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
          text.scan(/^ *m?attr_(?:read|write|accessor)s? +(.*)$/).each do |decl|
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
          opts = Legion::Extensions::Factory.settings[:codegen_chat]
          return {} unless opts.is_a?(Hash) && !opts.empty? && codegen_available?

          opts.slice(*Legion::Extensions::Codegen::Runners::FromGap::CHAT_OPTIONS)
        end

        def run_codegen_task(task, artifacts)
          gap = issue_codegen_gap(task: task, artifacts: artifacts)
          return fail_task(task, :checkout_unavailable) if gap in { reason: :checkout_unavailable }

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
        rescue IOError, SystemCallError, RuntimeError => e
          handle_exception(e, level: :warn, operation: :run_codegen_task, task_id: task[:id])
          fail_task(task, :generation_error)
        end

        def record_generation_evidence(task:, result:)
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
          if (pull_request = data[:pull_request]).is_a?(Hash)
            data[:pull_request] = pull_request.transform_keys(&:to_sym)
            data[:pull_request][:status] = data[:pull_request][:status].to_sym if data[:pull_request][:status]
          end
          data
        rescue Legion::JSON::ParseError => e
          handle_exception(e, level: :warn, operation: :load_state)
          default_context
        end

        def default_context
          { schema_version: STATE_VERSION, completed_stages: [], current_stage: nil }
        end
      end
    end
  end
end
