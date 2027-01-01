# frozen_string_literal: true

require 'legion/settings/helper'
require 'legion/extensions/factory/helpers/shared_construction'
require 'legion/extensions/factory/helpers/construction_candidate'

module Legion
  module Extensions
    module Factory
      module Runners
        module Receipt
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          extend self

          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :record,
                       desc:    'Receive a committed construction assignment; hold until the selected report contract is available.',
                       inputs:  {
                         scope_ref: { type: :string, required: true }, operation_id: { type: :string, required: true },
                         input_ref: { type: :string, required: true }, input_digest: { type: :string, required: true }
                       },
                       outputs: {
                         success: { type: :boolean }, status: { type: :string },
                         outcome: { type: :symbol }, reason: { type: :symbol }
                       }
          end

          def record(scope_ref:, operation_id:, input_ref:, input_digest:, **)
            boundary = Legion::Extensions::Factory::Helpers::SharedConstruction
            reason = if ![scope_ref, operation_id, input_ref].all? { |value| boundary.reference?(value: value) } ||
                        !boundary.digest?(value: input_digest)
                       :invalid_reference
                     elsif settings[:receipt][:enabled] != true
                       :receipt_disabled
                     elsif !boundary.valid_context?(scope_ref: scope_ref)
                       :native_binding_unavailable
                     elsif !boundary.custody_available?
                       :custody_unavailable
                     else
                       resolved = Legion::Extensions::Developer::Helpers::ProjectRequest.resolve_assignment(
                         scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest,
                         action: 'factory_receipt', task_context: boundary.task_context
                       )
                       if resolved[:success] == true
                         candidate = Legion::Extensions::Factory::Helpers::ConstructionCandidate.read(
                           scope_ref: scope_ref, operation_id: operation_id, assignment: resolved[:assignment], task_context: boundary.task_context
                         )
                         # Developer04 supplies candidate bytes, but not the committed
                         # optional-edge selection/coverage contract. Integrity alone
                         # cannot authorize a receipt or select a successor.
                         candidate[:success] == true ? :report_contract_unavailable : candidate[:reason]
                       else
                         resolved[:reason]
                       end
                     end
            log.debug "Factory receipt held reason=#{reason}"
            { success: false, status: 'task.skipped', outcome: :unassessed, reason: reason }
          end
        end
      end
    end
  end
end
