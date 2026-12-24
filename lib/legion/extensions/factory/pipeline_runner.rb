# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'timeout'
require 'legion/json'
require 'legion/logging'
require 'legion/extensions/factory/helpers/spec_parser'
require 'legion/extensions/factory/helpers/quality_gate'

module Legion
  module Extensions
    module Factory
      class PipelineRunner
        include Legion::JSON::Helper
        include Legion::Logging::Helper

        STATE_VERSION = 1

        attr_reader :spec_path, :output_dir

        def initialize(spec_path:, output_dir: nil, threshold: nil, max_retries: nil, **)
          config = Legion::Extensions::Factory.settings
          @spec_path   = spec_path
          @output_dir  = output_dir || config[:output_dir]
          @threshold   = threshold || config[:satisfaction_threshold]
          @max_retries = max_retries || config[:max_retries_per_stage]
          @context     = load_state
        end

        def run(**, &)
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
            output_dir:       @output_dir
          }
        rescue IOError, SystemCallError, Timeout::Error => e
          handle_exception(e, level: :error, operation: :run_pipeline, stage: @context[:current_stage])
          { success: false, error: e.message, last_stage: @context[:current_stage] }
        end

        def status(**)
          {
            spec_path:        @context.dig(:spec, :file_path) || @spec_path,
            output_dir:       @output_dir,
            current_stage:    @context[:current_stage],
            completed_stages: @context[:completed_stages],
            gate_result:      @context.dig(:deliver, :gate_result)
          }
        end

        private

        def prepare_run
          @context = default_context if @context[:spec] && (@context.dig(:spec, :file_path) != @spec_path || @context[:raw_spec] != ::File.read(@spec_path))
          # A saved score is historical, never proof for the next delivery.
          @context[:completed_stages].delete(:deliver)
          @context.delete(:deliver)
          @context[:completed_stages].delete(:develop) if @context.dig(:develop, :strategy).to_s == 'unavailable'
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
          ctx[:define] = {
            tasks:      requirements.map.with_index(1) { |req, i| { id: i, requirement: req, status: :pending } },
            task_count: requirements.size
          }
        end

        def stage_develop(ctx)
          tasks = ctx[:define][:tasks]
          artifacts = []
          available = codegen_available?
          tasks.each { |task| run_codegen_task(task, artifacts) } if available
          ctx[:develop] = {
            tasks_completed: artifacts.size,
            tasks_failed:    tasks.count { |task| task[:status] == :failed },
            strategy:        available ? :codegen : :unavailable,
            spec_title:      ctx[:discover][:title],
            spec_length:     ctx[:raw_spec].length,
            artifacts:       artifacts
          }
        end

        def stage_deliver(ctx)
          development = ctx[:develop]
          artifacts = development[:artifacts]
          total = ctx[:define][:tasks].size
          current = artifacts.select { |artifact| current_artifact?(artifact) }
          # Only trusted in-process callers can supply a review. Never execute
          # generated Ruby, specs or a command from the request.
          if block_given? && !current.empty? && current.size == total
            review = yield(artifacts: current.map { |artifact| artifact.transform_values(&:dup) })
            current = current.select { |artifact| current_artifact?(artifact) }
          end
          changed = artifacts.size - current.size
          gate = Legion::Extensions::Factory::Helpers::QualityGate.measure(
            tasks_completed: current.size,
            tasks_total:     total,
            tasks_failed:    development[:tasks_failed] + changed,
            review_result:   changed.zero? ? review : nil,
            threshold:       @threshold
          )
          gate[:reason] = :artifact_changed if changed.positive?
          gate[:reason] = :codegen_unavailable if total.positive? && development[:strategy].to_s == 'unavailable'

          ctx[:deliver] = {
            gate_result: gate,
            summary:     "#{current.size}/#{total} generated tasks, validation #{gate[:status]}"
          }
        end

        def codegen_available?
          # Codegen is an optional extension loaded by the host.
          defined?(Legion::Extensions::Codegen::Runners::FromGap) &&
            Legion::Extensions::Codegen::Runners::FromGap.respond_to?(:generate)
        end

        def run_codegen_task(task, artifacts)
          result = Legion::Extensions::Codegen::Runners::FromGap.generate(
            gap: { id: task[:id], type: :runner_method, intent: task[:requirement] }
          )
          return fail_task(task, :invalid_response) unless result.is_a?(Hash)
          return fail_task(task, result[:reason] || :generation_failed) unless result[:success] == true
          return fail_task(task, :invalid_response) if result.key?(:gap_id) && result[:gap_id] != task[:id]

          artifact = generated_artifact(result, artifacts)
          return fail_task(task, :invalid_artifact) unless artifact

          artifacts << artifact.merge(task_id: task[:id])
          task.merge!(status: :completed, generation_id: artifact[:generation_id], file_path: artifact[:file_path])
        rescue IOError, SystemCallError, RuntimeError => e
          handle_exception(e, level: :warn, operation: :run_codegen_task, task_id: task[:id])
          fail_task(task, :generation_error)
        end

        def fail_task(task, reason)
          task.merge!(status: :failed, reason: reason)
        end

        def generated_artifact(result, artifacts)
          id, path, spec = result.values_at(:generation_id, :file_path, :spec_path)
          return unless id.is_a?(String) && !id.strip.empty? && artifact_file?(path)
          return if artifacts.any? { |entry| entry[:generation_id] == id || ::File.identical?(entry[:file_path], path) }
          return unless spec.nil? || artifact_file?(spec)

          artifact = result.slice(:generation_id, :tier, :file_path, :spec_path)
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
          ::FileUtils.mkdir_p(@output_dir)
          ::File.write(state_file_path, json_dump(@context))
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
