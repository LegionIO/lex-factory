# frozen_string_literal: true

require 'legion/extensions/factory/pipeline_runner'
require 'legion/extensions/factory/helpers/spec_writer'
require 'legion/extensions/factory/helpers/local_routes'
require 'legion/extensions/factory/helpers/shared_construction'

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
                       desc: 'Generate artifacts from a local specification or work item and report the delivery gate.',
                       remote_invocable: false, mcp_exposed: false,
                       outcome_code: {
                         path:   %i[gate_result reason],
                         values: %w[generation_failed validation_failed incomplete_tasks below_threshold]
                       },
                       inputs: {
                         spec_path:   { type: :string, required: false },
                         output_dir:  { type: :string, required: false },
                         work_item:   { type: :hash, required: false },
                         publication: { type: :hash, required: false }
                       },
                       outputs: {
                         success: { type: :boolean }, status: { type: %i[symbol string] }, gate_result: { type: :hash },
                         stages_completed: { type: :integer }, output_dir: { type: :string },
                         error: { type: :string }, last_stage: { type: :symbol }, pull_request: { type: :hash },
                         delivery: { type: :hash }, cleanup: { type: :hash }
                       }

            definition :pipeline_status,
                       desc: 'Read the most recent pipeline state in a local directory.',
                       remote_invocable: false, mcp_exposed: false, idempotent: true,
                       inputs: { output_dir: { type: :string, required: true } },
                       outputs: {
                         success: { type: :boolean }, spec_path: { type: :string }, output_dir: { type: :string },
                         current_stage: { type: :symbol }, completed_stages: { type: :array },
                         gate_result: { type: :hash }, error: { type: :string }, delivery: { type: :hash }, cleanup: { type: :hash }
                       }
          end

          def run_pipeline(spec_path: nil, output_dir: nil, task_id: nil, work_item: nil, publication: nil, **, &review)
            if Legion::Extensions::Factory::Helpers::SharedConstruction.bound?(task_id: task_id)
              return { success: false, status: 'task.skipped', reason: :construction_required }
            end

            inputs = Legion::Extensions::Factory::Helpers::SpecWriter.resolve_inputs(
              spec_path: spec_path, output_dir: output_dir, work_item: work_item
            )
            spec_path = inputs[:spec_path]
            output_dir = inputs[:output_dir]
            return { success: false, error: 'spec file not found' } unless spec_path.is_a?(String) && ::File.file?(spec_path)

            runner = Legion::Extensions::Factory::PipelineRunner.new(spec_path: spec_path, output_dir: output_dir)
            result = runner.run(task_id: task_id, work_item: work_item, publication: publication, &review)
            # A retained generation failure is not a second observation.
            gate = result[:gate_result]
            reused = gate && gate[:reason] == :generation_failed && gate.dig(:evidence, :generation_failures).zero?
            task_id && (result[:status] == :unassessed || reused) ? result.merge(status: 'task.skipped') : result
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :error, operation: :run_pipeline)
            { success: false, error: e.message }
          end

          def pipeline_status(output_dir:, **)
            runner = Legion::Extensions::Factory::PipelineRunner.new(spec_path: '', output_dir: output_dir)
            { success: true, **runner.status }
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :error, operation: :pipeline_status)
            { success: false, error: e.message }
          end
        end
      end
    end
  end
end
