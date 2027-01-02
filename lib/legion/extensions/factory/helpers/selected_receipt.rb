# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'

module Legion
  module Extensions
    module Factory
      module Helpers
        # Pure reporting over immutable custody material. No constructor, executor,
        # grader, checkout, publication or successor invocation belongs here.
        class SelectedReceipt
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          def initialize(scope_ref:, operation_id:, input_ref:, input_digest:, assignment:, task_context:,
                         owner: Legion::Extensions::Developer::Helpers::ProjectRequest, **)
            @arguments = { scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest }
            @assignment = assignment
            @context = task_context
            @owner = owner
            @local = Legion::Extensions::Factory::Helpers::SharedConstruction.local_owner?(owner: owner)
            @schema = Legion::Extensions::Developer::Helpers::ProjectSchema
          end

          def record(**)
            candidate = Legion::Extensions::Factory::Helpers::ConstructionCandidate.read(
              scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], assignment: @assignment,
              task_context: @context, owner: @owner
            )
            check(result: candidate)
            @candidate = candidate.fetch(:candidate)
            @request = candidate.fetch(:request)
            selection!
            output(role: 'project_report')
            output(role: 'factory_receipt')
            prepare_next
            @reports = selected_reports
            @coverage = coverage
            @report = identity.merge(schema: 1, claim: 'factory_project_report', coverage: @coverage, reports: @reports,
                                     quality: report_status, delivery: { status: 'not_requested' })
            @prior = @owner.effect(**scope, task_context: @context)
            check(result: @prior)
            @schema.reject!(reason: :effect_state_unavailable) unless %i[absent admitted submitted uncertain completed].include?(@prior[:state])
            transition(state: :admitted, acknowledgement: nil) if @prior[:state] == :absent
            report_ack = material(role: 'project_report', document: @report)
            receipt = identity.merge(schema: 1, claim: 'factory_receipt', coverage: @coverage,
                                     project_report_ref: report_ack[:reference], project_report_digest: report_ack[:digest], quality: report_status)
            acknowledgement = material(role: 'factory_receipt', document: receipt)
            unless @prior[:state] == :completed
              transition(state: :submitted, acknowledgement: acknowledgement) unless @prior[:state] == :submitted
              transition(state: :completed, acknowledgement: acknowledgement)
            end
            @schema.reject!(reason: :effect_conflict) unless @prior.dig(:receipt, :payload, :observed_result) == acknowledgement
            successor = commit_next(acknowledgement: acknowledgement)
            result = @arguments.merge(success: true, status: 'task.completed', outcome: :recorded, coverage: @coverage, quality: report_status,
                                      receipt_ref: acknowledgement[:reference], receipt_digest: acknowledgement[:digest], effect: @prior[:receipt],
                                      project_report_ref: report_ack[:reference], project_report_digest: report_ack[:digest])
                               .merge(@assignment.slice(:candidate_ref, :candidate_digest, :assessment_ref, :assessment_digest,
                                                        :terminal_selection, :terminal_selection_ref, :terminal_selection_digest).compact)
            successor ? result.merge(next: successor) : result
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            handle_exception(e, level: :warn, operation: :factory_selected_receipt)
            @arguments.merge(success: false, status: 'task.skipped', outcome: :unassessed, reason: e.reason)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :factory_selected_receipt)
            @arguments.merge(success: false, status: 'task.skipped', outcome: :unassessed, reason: :invalid_report_material)
          end

          private

          def scope(**)
            @arguments.slice(:scope_ref, :operation_id)
          end

          def check(result:, **)
            @schema.reject!(reason: result[:reason] || :material_unavailable) unless result[:success] == true
            result
          end

          def identity(**)
            @assignment.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref, :construction_policy,
                              :candidate_ref, :candidate_digest, :terminal_selection, :terminal_selection_ref, :terminal_selection_digest)
                       .merge(operation_id: @arguments[:operation_id], input_digest: @arguments[:input_digest],
                              source_set_digest: @candidate[:source_set_digest])
          end

          def read(reference:, digest:, role:, **)
            boundary = Legion::Extensions::Factory::Helpers::SharedConstruction
            @schema.reject!(reason: :report_contract_unavailable) unless boundary.reference?(value: reference) && boundary.digest?(value: digest)
            result = check(result: @owner.read_material(**scope, reference: reference, digest: digest, role: role, task_context: @context))
            bytes = result[:material]
            @schema.reject!(reason: :digest_mismatch) unless bytes.is_a?(String) && Digest::SHA256.hexdigest(bytes) == digest
            value = json_load(bytes)
            @schema.reject!(reason: :invalid_report_material) unless value.is_a?(Hash)
            value
          end

          def selection!(**)
            selection = read(reference: @assignment[:terminal_selection_ref], digest: @assignment[:terminal_selection_digest], role: 'terminal_selection')
            producer = @request.fetch(:operations)[@candidate[:operation_id].to_sym]
            declared = producer[:terminal_selection]
            expected = @assignment.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref, :construction_policy,
                                         :candidate_ref, :candidate_digest)
                                  .merge(schema: 1, claim: 'terminal_selection', target: 'factory_receipt', next_stage: producer[:next_stage])
            slot = producer.dig(:outputs, :terminal_selection)
            valid = @assignment[:terminal_selection] == 'factory_receipt' && declared.is_a?(Hash) && slot.is_a?(Hash) &&
                    slot[:role] == 'terminal_selection' && slot[:reference] == @assignment[:terminal_selection_ref] &&
                    declared[:target] == 'factory_receipt' && declared[:next_stage] == producer[:next_stage] &&
                    selected_receiver?(producer: producer) &&
                    %w[artifact_only independently_assessed].include?(@assignment[:construction_policy]) &&
                    @assignment[:construction_policy] == @request[:construction_policy] &&
                    expected.all? { |key, value| selection[key] == value } &&
                    %i[assessment_ref assessment_digest project_report_ref project_report_digest].all? do |key|
                      selection[key] == declared[key]
                    end
            @schema.reject!(reason: :terminal_selection_mismatch) unless valid
          end

          def selected_receiver?(producer:, **)
            stage = producer[:next_stage]
            operation = stage.is_a?(String) && @request.fetch(:operations)[stage.to_sym]
            return false unless operation.is_a?(Hash)

            # An immediate Factory selection names this operation, not any other
            # Factory operation in the same request. Intervening jobs retain
            # their existing evidence and native relationship checks.
            operation[:action] != 'factory_receipt' || stage == @arguments[:operation_id]
          end

          def selected_reports(**)
            selected = {}
            if @request[:required_checks].is_a?(Array) && @request[:required_checks].any? && !@assignment[:project_report_ref]
              @schema.reject!(reason: :report_contract_unavailable)
            end
            if @assignment[:construction_policy] == 'independently_assessed' || @assignment[:assessment_ref] || @assignment[:assessment_digest]
              selected[:assessment] = measured_report(reference: @assignment[:assessment_ref], digest: @assignment[:assessment_digest], role: 'assessment')
            end
            if @assignment[:project_report_ref] || @assignment[:project_report_digest]
              selected[:project_report] = measured_report(reference: @assignment[:project_report_ref], digest: @assignment[:project_report_digest],
                                                          role: 'project_measurement')
            end
            selected
          end

          def measured_report(reference:, digest:, role:, **)
            document = read(reference: reference, digest: digest, role: role)
            producers = @request.fetch(:operations).select do |_id, operation|
              operation[:outputs].values.any? { |slot| slot[:reference] == reference && slot[:role] == role }
            end
            @schema.reject!(reason: :report_producer_mismatch) unless producers.size == 1
            operation_id, producer = producers.first
            effect = check(result: @owner.effect(scope_ref: @arguments[:scope_ref], operation_id: operation_id.to_s, task_context: @context))
            payload = effect.dig(:receipt, :payload)
            verify_report_effect!(payload: payload, effect: effect, producer: producer, reference: reference, digest: digest)
            input = read(reference: producer[:input_ref], digest: payload.dig(:input, :digest), role: 'assignment')
            valid = input[:operation_id] == operation_id.to_s && input[:scope_ref] == @arguments[:scope_ref] &&
                    report_subject?(input: input, role: role) && document[:source_set_digest] == @candidate[:source_set_digest]
            @schema.reject!(reason: :report_identity_mismatch) unless valid
            status = measured_status(document: document, producer: producer, input: input, operation_id: operation_id.to_s, payload: payload, role: role)
            @schema.reject!(reason: :unsupported_report_contract) unless %w[passed failed unassessed].include?(status)
            { reference: reference, digest: digest, status: status, operation_id: operation_id.to_s, input_digest: payload.dig(:input, :digest) }
          end

          def verify_report_effect!(payload:, effect:, producer:, reference:, digest:, **)
            expected_request = effect_request
            valid = effect[:state] == :completed && payload.is_a?(Hash) && payload[:request] == expected_request &&
                    payload[:action] == producer[:action] && payload[:destination] == producer[:destination] &&
                    payload.dig(:input, :reference) == producer[:input_ref] &&
                    (@local || payload.dig(:effect, :root_task_id) == @context[:master_id]) &&
                    payload.dig(:observed_result,
                                :success) == true && payload.dig(:observed_result, :reference) == reference && payload.dig(:observed_result, :digest) == digest
            @schema.reject!(reason: :report_producer_mismatch) unless valid
          end

          def measured_status(document:, producer:, input:, operation_id:, payload:, role:, **)
            return unless document[:schema_version] == 2

            if role == 'assessment' && producer[:action] == 'grade'
              expected = { scope_ref: @arguments[:scope_ref], operation_id: operation_id, input_digest: payload.dig(:input, :digest),
                           implementation_ref: { reference: @assignment[:candidate_ref], digest: @assignment[:candidate_digest] } }
              return unless expected.all? { |key, value| document[key] == value }

              document[:assessment_status] == 'assessed' ? { 'pass' => 'passed', 'fail' => 'failed' }[document[:verdict]] : 'unassessed'
            elsif role == 'project_measurement' && producer[:action] == 'measure'
              validator_status(document: document, input: input)
            end
          end

          def validator_status(document:, input:, **)
            expected = input[:verification_expected]
            return unless expected.is_a?(Hash)

            identity = expected.slice(:implementation_ref, :source_set_digest, :check_contract_ref, :check_contract_digest, :execution_refs, :report_digest)
                               .merge(claim: 'project_verification', project_ref: @assignment[:project_ref],
                                      verification_ref: input[:verification_ref], verification_digest: input[:verification_digest],
                                      verification_operation_id: expected[:operation_id])
            return unless identity.all? { |key, value| document[key] == value }

            document[:status]
          end

          def report_subject?(input:, role:, **)
            if role == 'assessment'
              return input[:implementation_ref] == @assignment[:candidate_ref] && input[:implementation_digest] == @assignment[:candidate_digest]
            end

            expected = input[:verification_expected]
            expected.is_a?(Hash) && expected[:implementation_ref] == @assignment[:candidate_ref] &&
              expected[:source_set_digest] == @candidate[:source_set_digest]
          end

          def report_status(**)
            statuses = @reports.values.map { |report| report[:status] }
            return 'failed' if statuses.include?('failed')
            return 'unassessed' if statuses.empty? || statuses.include?('unassessed')

            'passed'
          end

          def coverage(**)
            requirements = @request[:requirements]
            return { status: 'unassessed', reason: 'requirements_not_declared', total: 0, covered: 0, items: [] } if requirements.nil?

            valid = requirements.is_a?(Array) && requirements.size <= 256 && requirements.all? do |item|
              coverage_requirement?(item: item)
            end
            @schema.reject!(reason: :unsupported_coverage_contract) unless valid && requirements.map { |item| item[:id] }.uniq.size == requirements.size
            items = requirements.map do |item|
              present = item[:paths].all? { |path| @candidate[:manifest].key?(path.to_sym) || @candidate[:manifest].key?(path) }
              { id: item[:id], paths: item[:paths], status: present ? 'present' : 'missing' }
            end
            { status: 'recorded', basis: 'declared_path_presence', total: items.size,
              covered: items.count { |item| item[:status] == 'present' }, items: items }
          end

          def coverage_requirement?(item:, **)
            item.is_a?(Hash) && item[:id].is_a?(String) && item[:paths].is_a?(Array) && item[:paths].any? && item[:paths].all?(String)
          end

          def output(role:, **)
            slots = @assignment.fetch(:outputs).values.select { |slot| slot[:role] == role }
            @schema.reject!(reason: :report_contract_unavailable) unless slots.size == 1 && slots.first[:expected_absence] == true
            slots.first
          end

          def material(role:, document:, **)
            slot = output(role: role)
            bytes = @schema.bytes(value: document)
            acknowledgement = { success: true, reference: slot[:reference], digest: Digest::SHA256.hexdigest(bytes), byte_length: bytes.bytesize }
            if @prior[:state] != :completed
              committed = check(result: @owner.commit_material(**scope, role: role, bytes: bytes, expected_absence: true, task_context: @context))
              @schema.reject!(reason: :digest_mismatch) unless committed.slice(*acknowledgement.keys) == acknowledgement
            end
            reopened = read(reference: acknowledgement[:reference], digest: acknowledgement[:digest], role: role)
            @schema.reject!(reason: :effect_conflict) unless @schema.bytes(value: reopened) == bytes
            acknowledgement
          end

          def transition(state:, acknowledgement:, **)
            effect = { kind: 'material', identity: acknowledgement && acknowledgement[:reference], task_id: @context[:task_id] }
            effect[:root_task_id] = @context[:master_id] unless @local
            payload = {
              schema: 1, action: @assignment[:action], destination: @assignment[:destination],
              request: effect_request,
              input: { reference: @arguments[:input_ref], digest: @arguments[:input_digest] },
              effect: effect, observed_result: acknowledgement || {}
            }
            @prior = check(result: @owner.commit_effect(**scope, input_digest: @arguments[:input_digest], expected_state: @prior[:state], state: state,
                                                                 payload: payload, task_context: @context, expected_generation: @prior[:generation],
                                                                 expected_receipt_digest: @prior[:transition_digest]))
          end

          def effect_request(**)
            request = @assignment.slice(:project_ref, :request_ref, :request_revision, :request_digest)
            @local ? request.merge(scope_ref: @arguments[:scope_ref]) : request.merge(tenant_id: @context[:tenant_id])
          end

          def prepare_next(**)
            stage = @assignment[:next_stage]
            return if stage.nil? && @assignment.dig(:outputs, :next_input).nil?

            @schema.reject!(reason: :local_fleet_handoff_forbidden) if @local
            slot = output(role: 'assignment')
            operation = stage.is_a?(String) && @request.fetch(:operations)[stage.to_sym]
            unless operation.is_a?(Hash) && operation[:action] == 'result' && stage != @arguments[:operation_id] && operation[:input_ref] == slot[:reference]
              @schema.reject!(reason: :invalid_manifest)
            end
            verify_next!(operation: operation)
            [stage, slot, operation]
          end

          def commit_next(acknowledgement:, **)
            prepared = prepare_next
            return unless prepared

            stage, slot, operation = prepared
            receipt = @prior.fetch(:receipt)
            assignment = operation.except(:input_ref, :materials).merge(
              @assignment.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref, :construction_policy,
                                :candidate_ref, :candidate_digest, :terminal_selection, :terminal_selection_ref, :terminal_selection_digest,
                                :assessment_ref, :assessment_digest).compact
            ).merge(schema: 1, operation_id: stage, output_scope: @arguments[:scope_ref],
                    predecessor_effect_ref: receipt[:reference], predecessor_effect_digest: receipt[:digest],
                    factory_receipt_ref: acknowledgement[:reference], factory_receipt_digest: acknowledgement[:digest])
            bytes = @schema.bytes(value: assignment)
            committed = check(result: @owner.commit_material(**scope, role: 'assignment', bytes: bytes, expected_absence: true, task_context: @context))
            @schema.reject!(reason: :digest_mismatch) unless committed[:reference] == slot[:reference] && committed[:digest] == Digest::SHA256.hexdigest(bytes)
            read(reference: committed[:reference], digest: committed[:digest], role: 'assignment')
            { scope_ref: @arguments[:scope_ref], operation_id: stage, input_ref: committed[:reference], input_digest: committed[:digest] }
          end

          def verify_next!(operation:, **)
            manager = next_manager
            @schema.reject!(reason: :next_binding_unavailable) unless manager
            proof = check(result: manager.next_assignment(task_id: @context[:task_id], function_id: operation.dig(:destination, :function_id)))
            valid = proof[:task_id] == @context[:task_id] && proof[:tenant_id] == @context[:tenant_id] && proof[:chain_id] == @context[:chain_id] &&
                    proof[:entry_binding] == @context[:entry_binding] && proof[:graph_revision] == @context.dig(:entry_binding, :graph_revision) &&
                    proof.dig(:relationship, :action_id) == operation.dig(:destination, :function_id) &&
                    proof.dig(:relationship, :trigger_id) == @context[:function_id] &&
                    proof.dig(:relationship, :transformation) == '$.results.next' && proof.dig(:relationship, :engine) == 'jsonpath'
            @schema.reject!(reason: :chain_binding_mismatch) unless valid
          end

          def next_manager(**)
            specification = Gem.loaded_specs['lex-tasker'] || Gem::Specification.find_all_by_name('lex-tasker', '>= 0.4.19').max_by(&:version)
            return unless specification && specification.version >= Gem::Version.new('0.4.19')

            require 'legion/extensions/tasker/runners/task_manager'
            Legion::Extensions::Tasker::Runners::TaskManager
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :factory_next_assignment)
            nil
          end
        end
      end
    end
  end
end
