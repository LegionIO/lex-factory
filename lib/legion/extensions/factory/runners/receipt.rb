# frozen_string_literal: true

require 'legion/settings/helper'
require 'legion/extensions/factory/helpers/shared_construction'
require 'legion/extensions/factory/helpers/construction_candidate'
require 'legion/extensions/factory/helpers/selected_receipt'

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
                       desc:    'Record selected construction coverage and a typed receipt; commit the assigned Results input.',
                       inputs:  {
                         scope_ref: { type: :string, required: true }, operation_id: { type: :string, required: true },
                         input_ref: { type: :string, required: true }, input_digest: { type: :string, required: true }
                       },
                       outputs: {
                         success: { type: :boolean }, status: { type: :string },
                         scope_ref: { type: :string }, operation_id: { type: :string }, input_ref: { type: :string }, input_digest: { type: :string },
                         candidate_ref: { type: :string }, candidate_digest: { type: :string },
                         assessment_ref: { type: :string }, assessment_digest: { type: :string }, effect: { type: :hash },
                         terminal_selection: { type: :string }, terminal_selection_ref: { type: :string }, terminal_selection_digest: { type: :string },
                         quality: { type: :string }, outcome: { type: :symbol }, reason: { type: :symbol }, coverage: { type: :hash },
                         receipt_ref: { type: :string }, receipt_digest: { type: :string },
                         project_report_ref: { type: :string }, project_report_digest: { type: :string }, next: { type: :hash }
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
                       context = boundary.task_context
                       owner = boundary.custody_owner(task_context: context)
                       resolved = owner.resolve_assignment(
                         scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest,
                         action: 'factory_receipt', task_context: context
                       )
                       if resolved[:success] == true
                         candidate = Legion::Extensions::Factory::Helpers::ConstructionCandidate.read(
                           scope_ref: scope_ref, operation_id: operation_id, assignment: resolved[:assignment], task_context: context, owner: owner
                         )
                         if candidate[:success] == true
                           result = Legion::Extensions::Factory::Helpers::SelectedReceipt.new(
                             scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest,
                             assignment: resolved[:assignment], task_context: context, owner: owner
                           ).record
                           return { **result }
                         end
                         candidate[:reason]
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
