# frozen_string_literal: true

module Legion
  module Extensions
    module Factory
      module Helpers
        # Availability checks only. Developer owns request, material and effect custody.
        module SharedConstruction
          extend self

          def task_context(**)
            # The host is optional for standalone Factory clients.
            defined?(Legion::Context) ? (Legion::Context.current_task_context || {}) : {}
          end

          def bound?(task_id: nil, **)
            context = task_context
            return true if context.key?(:entry_binding)
            return false unless defined?(Legion::Runner::Status)

            Legion::Runner::Status.managed_task?(task_id: context[:task_id] || task_id) == true
          end

          def custody_available?(**)
            # Optional component discovery is confined to managed work; standalone
            # startup never requires Developer or its Data models.
            return false if Gem::Specification.find_all_by_name('lex-developer').empty?

            require 'legion/extensions/developer'
            true
          end

          def custody_owner(task_context:, **)
            fleet = Legion::Extensions::Developer::Helpers::ProjectRequest
            dependency = Gem.loaded_specs['lex-developer']
            # Developer 0.1.12 introduced the optional daemon-local custody API.
            return fleet unless dependency && dependency.version >= Gem::Version.new('0.1.12')

            require 'legion/extensions/developer/helpers/local_project_request'
            local = Legion::Extensions::Developer::Helpers::LocalProjectRequest
            local.local_candidate?(task_context: task_context) ? local : fleet
          end

          def local_owner?(owner:, **)
            defined?(Legion::Extensions::Developer::Helpers::LocalProjectRequest) &&
              owner.equal?(Legion::Extensions::Developer::Helpers::LocalProjectRequest)
          end

          def valid_context?(scope_ref:, **)
            context = task_context
            return false unless %i[task_id function_id].all? { |key| context[key].is_a?(Integer) && context[key].positive? }

            binding = context[:entry_binding]
            return %i[tenant_id parent_id master_id chain_id relationship_id].all? { |key| context[key].nil? } if binding.nil?

            binding.is_a?(Hash) && binding[:scope_ref] == scope_ref &&
              binding[:tenant_id] == context[:tenant_id] &&
              binding[:request_revision].is_a?(Integer) && binding[:request_revision].positive? &&
              digest?(value: binding[:request_digest]) && reference?(value: binding[:graph_revision]) &&
              %i[task_id parent_id master_id function_id chain_id relationship_id].all? do |key|
                context[key].is_a?(Integer) && context[key].positive?
              end
          end

          def reference?(value:, **)
            value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, 255) && !value.include?("\0")
          end

          def digest?(value:, **)
            value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
          end
        end
      end
    end
  end
end
