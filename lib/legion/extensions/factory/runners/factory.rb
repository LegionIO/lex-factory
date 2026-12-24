# frozen_string_literal: true

require 'legion/extensions/factory/pipeline_runner'
require 'legion/extensions/factory/helpers/local_routes'

module Legion
  module Extensions
    module Factory
      module Runners
        module Factory
          include Legion::Logging::Helper

          extend self
          extend Legion::Extensions::Factory::Helpers::LocalRoutes

          # Standalone callers do not load the host's definition DSL.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :run_pipeline,
                       desc: 'Generate artifacts from a local specification and report the delivery gate.',
                       remote_invocable: false, mcp_exposed: false,
                       inputs: { spec_path: { type: :string, required: true }, output_dir: { type: :string, required: false } },
                       outputs: {
                         success: { type: :boolean }, status: { type: %i[symbol string] }, gate_result: { type: :hash },
                         stages_completed: { type: :integer }, output_dir: { type: :string },
                         error: { type: :string }, last_stage: { type: :symbol }
                       }

            definition :pipeline_status,
                       desc: 'Read the most recent pipeline state in a local directory.',
                       remote_invocable: false, mcp_exposed: false, idempotent: true,
                       inputs: { output_dir: { type: :string, required: true } },
                       outputs: {
                         success: { type: :boolean }, spec_path: { type: :string }, output_dir: { type: :string },
                         current_stage: { type: :symbol }, completed_stages: { type: :array },
                         gate_result: { type: :hash }, error: { type: :string }
                       }
          end

          def run_pipeline(spec_path:, output_dir: nil, task_id: nil, **, &review)
            return { success: false, error: 'spec file not found' } unless ::File.file?(spec_path)

            result = with_pipeline(spec_path: spec_path, output_dir: output_dir, operation: :run_pipeline) do |runner|
              runner.run(task_id: task_id, &review)
            end
            # A retained generation failure is not a second observation.
            gate = result[:gate_result]
            reused = gate && gate[:reason] == :generation_failed && gate.dig(:evidence, :generation_failures).zero?
            task_id && (result[:status] == :unassessed || reused) ? result.merge(status: 'task.skipped') : result
          end

          def pipeline_status(output_dir:, **)
            with_pipeline(spec_path: '', output_dir: output_dir, operation: :pipeline_status) { |runner| { success: true, **runner.status } }
          end

          private

          def with_pipeline(spec_path:, output_dir:, operation:)
            yield Legion::Extensions::Factory::PipelineRunner.new(spec_path: spec_path, output_dir: output_dir)
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :error, operation: operation)
            { success: false, error: e.message }
          end
        end
      end
    end
  end
end
