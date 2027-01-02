# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Factory::Helpers::SelectedReceipt do
  let(:arguments) { { scope_ref: 'scope-1', operation_id: 'factory-1', input_ref: 'factory-input', input_digest: 'a' * 64 } }
  let(:identity) do
    { project_ref: 'project-1', request_ref: 'request-1', request_revision: 1, request_digest: 'b' * 64, scope_ref: 'scope-1' }
  end
  let(:context) do
    { task_id: 3, parent_id: 2, master_id: 1, tenant_id: 'tenant-1', chain_id: 5, function_id: 7,
      entry_binding: { graph_revision: 'graph-1', request_revision: 1, request_digest: 'b' * 64 } }
  end
  let(:owner) do
    Module.new do
      def self.resolve_assignment(**); end
      def self.resolve_request(**); end
      def self.read_material(**); end
      def self.effect(**); end
      def self.commit_material(**); end
      def self.commit_effect(**); end
    end
  end
  let(:schema) do
    Module.new do
      def self.bytes(value:, **)
        Legion::JSON.dump(canonical(value))
      end

      def self.json_load(value)
        Legion::JSON.load(value)
      end

      def self.canonical(value)
        case value
        when Hash then value.sort_by { |key, _| key.to_s }.to_h.transform_values { |item| canonical(item) }
        when Array then value.map { |item| canonical(item) }
        else value
        end
      end

      def self.reject!(reason:, **)
        raise self::Invalid, reason
      end
    end
  end
  let(:selection) do
    identity.merge(schema: 1, claim: 'terminal_selection', target: 'factory_receipt', next_stage: 'factory-1',
                   construction_policy: 'artifact_only', candidate_ref: 'candidate-1', candidate_digest: 'c' * 64)
  end
  let(:materials) { {} }
  let(:commits) { [] }
  let(:effect_state) { { success: true, state: :absent } }
  let(:outputs) do
    { report: slot(reference: 'report-1', role: 'project_report'), receipt: slot(reference: 'receipt-1', role: 'factory_receipt'),
      next_input: slot(reference: 'result-input', role: 'assignment') }
  end
  let(:assignment) do
    identity.merge(action: 'factory_receipt', destination: { function_id: 7 }, outputs: outputs, next_stage: 'result-1',
                   construction_policy: 'artifact_only', candidate_ref: 'candidate-1', candidate_digest: 'c' * 64,
                   terminal_selection: 'factory_receipt', terminal_selection_ref: 'selection-1',
                   terminal_selection_digest: digest(value: selection))
  end
  let(:candidate) { identity.merge(operation_id: 'construct-1', source_set_digest: 'd' * 64, manifest: { 'lib/example.rb': {} }) }
  let(:request) do
    { construction_policy: 'artifact_only', requirements: [{ id: 'req-1', paths: ['lib/example.rb'] }, { id: 'req-2', paths: ['lib/missing.rb'] }],
      operations:   {
        'construct-1': { action: 'construct', next_stage: 'factory-1', terminal_selection: { target: 'factory_receipt', next_stage: 'factory-1' },
                         outputs: { terminal_selection: slot(reference: 'selection-1', role: 'terminal_selection') } },
        'factory-1':   { action: 'factory_receipt', input_ref: 'factory-input', destination: { function_id: 7 }, outputs: outputs,
                         effect_receipt_ref: 'factory-effect' },
        'result-1':    { action: 'result', destination: { function_id: 8 }, input_ref: 'result-input', outputs: {}, effect_receipt_ref: 'result-effect' }
      } }
  end
  let(:worker) { described_class.new(**arguments, assignment: assignment, task_context: context) }
  let(:manager) do
    Module.new do
      def self.next_assignment(**); end
    end
  end
  let(:proof) do
    { success: true, task_id: 3, tenant_id: 'tenant-1', chain_id: 5, function_id: 7, graph_revision: 'graph-1', entry_binding: context[:entry_binding],
      relationship: { action_id: 8, trigger_id: 7, transformation: '$.results.next', engine: 'jsonpath' } }
  end

  def slot(reference:, role:)
    { reference: reference, role: role, expected_absence: true, max_bytes: 100_000 }
  end

  def digest(value:)
    Digest::SHA256.hexdigest(schema.bytes(value: value))
  end

  def invoke
    described_class.new(**arguments, assignment: assignment, task_context: context).tap do |receiver|
      allow(receiver).to receive(:next_manager).and_return(manager)
    end.record
  end

  before do
    invalid = Class.new(StandardError) do
      attr_reader :reason

      def initialize(reason)
        @reason = reason
        super(reason.to_s)
      end
    end
    schema.const_set(:Invalid, invalid)
    stub_const('Legion::Extensions::Developer::Helpers::ProjectSchema', schema)
    stub_const('Legion::Extensions::Developer::Helpers::ProjectRequest', owner)
    allow(Legion::Extensions::Factory::Helpers::ConstructionCandidate).to receive(:read)
      .and_return(success: true, candidate: candidate, request: request)
    materials['selection-1'] = { role: 'terminal_selection', bytes: schema.bytes(value: selection) }
    allow(owner).to receive(:read_material) do |reference:, digest:, role:, **|
      stored = materials[reference]
      if stored && stored[:role] == role
        { success: true, material: stored[:bytes], digest: digest }
      else
        { success: false, reason: :material_unavailable }
      end
    end
    allow(owner).to receive(:effect) { effect_state.dup }
    allow(owner).to receive(:commit_material) do |role:, bytes:, **|
      commits << role
      reference = outputs.values.find { |output| output[:role] == role }.fetch(:reference)
      prior = materials[reference]
      if prior && prior != { role: role, bytes: bytes }
        { success: false, reason: :effect_conflict }
      else
        materials[reference] = { role: role, bytes: bytes }
        { success: true, reference: reference, digest: Digest::SHA256.hexdigest(bytes), byte_length: bytes.bytesize }
      end
    end
    allow(owner).to receive(:commit_effect) do |state:, payload:, **|
      effect_state.merge!(state: state, generation: (effect_state[:generation] || 0) + 1, transition_digest: 'e' * 64)
      effect_state[:receipt] = { reference: 'factory-effect', digest: digest(value: payload), payload: payload } if %i[submitted completed].include?(state)
      effect_state.dup
    end
    allow(manager).to receive(:next_assignment).with(task_id: 3, function_id: 8).and_return(proof)
  end

  it 'commits coverage, report and typed receipt before the distinct Results input, with stable replay' do
    result = invoke
    expect(result).to include(success: true, status: 'task.completed', outcome: :recorded, receipt_ref: 'receipt-1', project_report_ref: 'report-1')
    expect(result[:coverage]).to include(total: 2, covered: 1, basis: 'declared_path_presence')
    expect(result[:next]).to include(operation_id: 'result-1', input_ref: 'result-input')
    next_input = Legion::JSON.load(materials['result-input'][:bytes])
    expect(next_input).to include(factory_receipt_ref: 'receipt-1', terminal_selection_ref: 'selection-1', candidate_ref: 'candidate-1',
                                  predecessor_effect_digest: result[:effect][:digest])
    expect(result[:effect][:payload]).not_to have_key(:next)
    expect(commits).to eq(%w[project_report factory_receipt assignment])
    replay = invoke
    expect(replay).to eq(result)
    expect(commits).to eq(%w[project_report factory_receipt assignment assignment])
  end

  it 'recovers interruption after evidence commit without another report or receipt' do
    allow(owner).to receive(:commit_material).with(hash_including(role: 'assignment')).and_raise(IOError, 'interrupted')
    expect { invoke }.to raise_error(IOError, 'interrupted')
    original = effect_state[:receipt].dup
    expect(effect_state[:state]).to eq(:completed)
    allow(owner).to receive(:commit_material).with(hash_including(role: 'assignment')) do |bytes:, **|
      materials['result-input'] = { role: 'assignment', bytes: bytes }
      { success: true, reference: 'result-input', digest: Digest::SHA256.hexdigest(bytes), byte_length: bytes.bytesize }
    end
    result = invoke
    expect(result).to include(success: true, effect: original)
    expect(result[:next][:input_digest]).to eq(Digest::SHA256.hexdigest(materials['result-input'][:bytes]))
    expect(commits).to eq(%w[project_report factory_receipt])
  end

  context 'with Developer local custody' do
    let(:context) { { task_id: 3, function_id: 7 } }

    before { stub_const('Legion::Extensions::Developer::Helpers::LocalProjectRequest', owner) }

    it 'records and replays the local receipt with native local effect identity and no successor' do
      assignment.delete(:next_stage)
      outputs.delete(:next_input)
      expect(manager).not_to receive(:next_assignment)
      result = invoke
      expect(result).to include(success: true, quality: 'unassessed', receipt_ref: 'receipt-1')
      expect(result).not_to have_key(:next)
      payload = result[:effect][:payload]
      expect(payload[:request]).to eq(identity)
      expect(payload[:effect]).to eq(kind: 'material', identity: 'receipt-1', task_id: 3)
      expect(invoke).to eq(result)
      expect(commits).to eq(%w[project_report factory_receipt])
    end

    it 'holds an attempted fleet successor before any local material or effect write' do
      expect(owner).not_to receive(:commit_effect)
      expect(owner).not_to receive(:commit_material)
      expect(manager).not_to receive(:next_assignment)
      expect(invoke).to include(success: false, reason: :local_fleet_handoff_forbidden)
    end

    context 'through Receipt.record with an original artifact-only assignment' do
      let(:source) { "raise 'candidate must remain inert'\n" }
      let(:candidate) do
        super().merge(schema: 1, claim: 'project_candidate', sources: { 'lib/example.rb': source },
                      manifest: { 'lib/example.rb': { byte_length: source.bytesize, sha256: Digest::SHA256.hexdigest(source) } })
      end
      let(:selection) { super().merge(candidate_digest: digest(value: candidate)) }
      let(:assignment) do
        super().except(:next_stage).merge(schema: 1, operation_id: 'factory-1', output_scope: 'scope-1', effect_receipt_ref: 'factory-effect',
                                          candidate_digest: digest(value: candidate), predecessor_effect_ref: 'construct-effect',
                                          predecessor_effect_digest: 'e' * 64)
      end
      let(:outputs) { super().except(:next_input) }

      before do
        request[:source_manifest] = { source_set_digest: 'd' * 64 }
        request[:operations][:'construct-1'][:outputs][:candidate] = slot(reference: 'candidate-1', role: 'candidate')
        materials['candidate-1'] = { role: 'candidate', bytes: schema.bytes(value: candidate) }
        allow(Legion::Extensions::Factory::Helpers::ConstructionCandidate).to receive(:read).and_call_original
        boundary = Legion::Extensions::Factory::Helpers::SharedConstruction
        allow(boundary).to receive_messages(task_context: context, custody_available?: true, custody_owner: owner)
        allow(owner).to receive(:resolve_assignment).with(**arguments, action: 'factory_receipt', task_context: context)
                                                    .and_return(success: true, assignment: assignment)
        allow(owner).to receive(:resolve_request).and_return(identity.merge(success: true, request: request))
      end

      it 'records and replays the verified candidate and declared outputs without requesting any evaluator' do
        expect(manager).not_to receive(:next_assignment)
        expect(owner).not_to receive(:effect).with(hash_including(operation_id: 'grade-1'))
        result = Legion::Extensions::Factory::Runners::Receipt.record(**arguments)
        expect(result).to include(success: true, status: 'task.completed', quality: 'unassessed', candidate_digest: digest(value: candidate))
        expect(result).not_to have_key(:next)
        expect(Legion::JSON.load(materials['report-1'][:bytes])).to include(reports: {}, quality: 'unassessed', delivery: { status: 'not_requested' })
        expect(Legion::Extensions::Factory::Runners::Receipt.record(**arguments)).to eq(result)
        expect(commits).to eq(%w[project_report factory_receipt])
      end
    end
  end

  it 'refuses an immediate selection for another Factory operation before receipt effects' do
    expect(owner).not_to receive(:commit_effect)
    expect(owner).not_to receive(:commit_material)
    request[:operations][:'factory-other'] = request[:operations][:'factory-1'].merge(input_ref: 'other-input')
    request[:operations][:'construct-1'][:next_stage] = 'factory-other'
    request[:operations][:'construct-1'][:terminal_selection][:next_stage] = selection[:next_stage] = 'factory-other'
    materials['selection-1'][:bytes] = schema.bytes(value: selection)
    assignment[:terminal_selection_digest] = digest(value: selection)
    expect(invoke).to include(success: false, reason: :terminal_selection_mismatch)
  end

  it 'refuses a missing, tampered, direct-Results or differently bound selection before an effect' do
    expect(owner).not_to receive(:commit_effect)
    materials.delete('selection-1')
    expect(invoke).to include(success: false, reason: :material_unavailable)
    materials['selection-1'] = { role: 'terminal_selection', bytes: schema.bytes(value: selection.merge(target: 'results')) }
    expect(invoke).to include(success: false, reason: :digest_mismatch)
    assignment[:terminal_selection_digest] = Digest::SHA256.hexdigest(materials['selection-1'][:bytes])
    expect(invoke).to include(success: false, reason: :terminal_selection_mismatch)
  end

  it 'refuses a changed declared target, stage or unsupported request policy before writes' do
    expect(owner).not_to receive(:commit_effect)
    declared = request[:operations][:'construct-1'][:terminal_selection]
    declared[:target] = 'results'
    expect(invoke).to include(success: false, reason: :terminal_selection_mismatch)
    declared[:target] = 'factory_receipt'
    declared[:next_stage] = 'another-stage'
    expect(invoke).to include(success: false, reason: :terminal_selection_mismatch)
    declared[:next_stage] = 'factory-1'
    request[:construction_policy] = assignment[:construction_policy] = selection[:construction_policy] = 'eval_selected'
    materials['selection-1'][:bytes] = schema.bytes(value: selection)
    assignment[:terminal_selection_digest] = digest(value: selection)
    expect(invoke).to include(success: false, reason: :terminal_selection_mismatch)
  end

  it 'records an absent requirement declaration honestly and emits no successor when none was assigned' do
    request.delete(:requirements)
    assignment.delete(:next_stage)
    outputs.delete(:next_input)
    expect(manager).not_to receive(:next_assignment)
    result = invoke
    expect(result).to include(success: true, coverage: include(status: 'unassessed', reason: 'requirements_not_declared'))
    expect(result).not_to have_key(:next)
    expect(Legion::JSON.load(materials['report-1'][:bytes])).to include(quality: 'unassessed', delivery: { status: 'not_requested' })
  end

  it 'holds a changed graph or missing relationship without current completion or next' do
    allow(manager).to receive(:next_assignment).and_return(proof.merge(graph_revision: 'changed'))
    result = invoke
    expect(result).to include(success: false, status: 'task.skipped', reason: :chain_binding_mismatch)
    expect(result).not_to have_key(:next)
    expect(materials).not_to have_key('result-input')
    allow(manager).to receive(:next_assignment).and_return(success: false, reason: :next_assignment_unavailable)
    expect(invoke).to include(success: false, reason: :next_assignment_unavailable)
  end

  it 'holds missing selected assessment rather than manufacturing a passing check' do
    request[:construction_policy] = assignment[:construction_policy] = selection[:construction_policy] = 'independently_assessed'
    materials['selection-1'][:bytes] = schema.bytes(value: selection)
    assignment[:terminal_selection_digest] = digest(value: selection)
    expect(owner).not_to receive(:commit_effect)
    expect(invoke).to include(success: false, reason: :report_contract_unavailable)
  end
  context 'with an actual committed assessment shape and producer effect' do
    let(:assessment_input) do
      identity.merge(schema: 1, operation_id: 'grade-1', implementation_ref: 'candidate-1', implementation_digest: 'c' * 64)
    end
    let(:assessment) do
      { schema_version: 2, scope_ref: 'scope-1', operation_id: 'grade-1', input_digest: digest(value: assessment_input),
        implementation_ref: { reference: 'candidate-1', digest: 'c' * 64 }, source_set_digest: 'd' * 64,
        assessment_status: 'assessed', verdict: 'pass' }
    end
    let(:assignment) { super().merge(assessment_ref: 'assessment-1', assessment_digest: digest(value: assessment)) }
    let(:assessment_effect) do
      { success: true, state: :completed, receipt: { payload: {
        action: 'grade', destination: { function_id: 9 }, request: identity.except(:scope_ref).merge(tenant_id: 'tenant-1'),
        input: { reference: 'grade-input', digest: digest(value: assessment_input) },
        effect: { root_task_id: 1 }, observed_result: { success: true, reference: 'assessment-1', digest: digest(value: assessment) }
      } } }
    end

    before do
      request[:operations][:'grade-1'] = {
        action: 'grade', destination: { function_id: 9 }, input_ref: 'grade-input',
        outputs: { assessment: slot(reference: 'assessment-1', role: 'assessment') }
      }
      materials['assessment-1'] = { role: 'assessment', bytes: schema.bytes(value: assessment) }
      materials['grade-input'] = { role: 'assignment', bytes: schema.bytes(value: assessment_input) }
      allow(owner).to receive(:effect).with(scope_ref: 'scope-1', operation_id: 'grade-1', task_context: context).and_return(assessment_effect)
    end

    it 'preserves measured pass and failure without a new grade or approval fields' do
      result = invoke
      expect(result).to include(success: true, assessment_ref: 'assessment-1')
      expect(Legion::JSON.load(materials['report-1'][:bytes])).to include(quality: 'passed')
    end

    it 'accepts post-grade provenance without future digests in the immutable pre-grade selection' do
      request[:construction_policy] = assignment[:construction_policy] = selection[:construction_policy] = 'independently_assessed'
      request[:operations][:'construct-1'][:next_stage] = 'grade-1'
      request[:operations][:'construct-1'][:terminal_selection][:next_stage] = selection[:next_stage] = 'grade-1'
      materials['selection-1'][:bytes] = schema.bytes(value: selection)
      assignment[:terminal_selection_digest] = digest(value: selection)
      original = materials['selection-1'][:bytes].dup.freeze
      expect(selection).not_to have_key(:assessment_digest)
      expect(request[:operations][:'construct-1'][:terminal_selection]).not_to have_key(:assessment_digest)
      result = invoke
      expect(result).to include(success: true, quality: 'passed', terminal_selection_digest: Digest::SHA256.hexdigest(original))
      expect(materials['selection-1'][:bytes]).to eq(original)
      expect(invoke).to eq(result)
    end

    it 'refuses a post-grade policy substitution even with matching selection bytes' do
      assignment[:construction_policy] = selection[:construction_policy] = 'independently_assessed'
      materials['selection-1'][:bytes] = schema.bytes(value: selection)
      assignment[:terminal_selection_digest] = digest(value: selection)
      expect(owner).not_to receive(:commit_effect)
      expect(invoke).to include(success: false, reason: :terminal_selection_mismatch)
    end

    it 'refuses changed candidate or policy commitments in the post-grade assignment' do
      expect(owner).not_to receive(:commit_effect)
      assignment[:candidate_digest] = 'f' * 64
      expect(invoke).to include(success: false, reason: :terminal_selection_mismatch)
      assignment[:candidate_digest] = 'c' * 64
      assignment[:construction_policy] = 'independently_assessed'
      expect(invoke).to include(success: false, reason: :terminal_selection_mismatch)
    end

    it 'refuses changed assessment bytes, missing pairs and another candidate without writing evidence' do
      expect(owner).not_to receive(:commit_effect)
      assignment.delete(:assessment_digest)
      expect(invoke).to include(success: false, reason: :report_contract_unavailable)
      assignment[:assessment_digest] = 'f' * 64
      expect(invoke).to include(success: false, reason: :digest_mismatch)
      assessment_input[:implementation_digest] = 'f' * 64
      materials['grade-input'][:bytes] = schema.bytes(value: assessment_input)
      assessment_effect[:receipt][:payload][:input][:digest] = digest(value: assessment_input)
      assignment[:assessment_digest] = digest(value: assessment)
      expect(invoke).to include(success: false, reason: :report_identity_mismatch)
    end

    it 'preserves an unassessed Eval result without fabricating a pass' do
      assessment[:assessment_status] = 'unassessed'
      assignment[:assessment_digest] = digest(value: assessment)
      assessment_effect[:receipt][:payload][:observed_result][:digest] = digest(value: assessment)
      materials['assessment-1'][:bytes] = schema.bytes(value: assessment)
      expect(invoke).to include(success: true, quality: 'unassessed')
    end

    it 'records a failed selected measurement as failed' do
      assessment[:verdict] = 'fail'
      assessment_effect[:receipt][:payload][:observed_result][:digest] = digest(value: assessment)
      assignment[:assessment_digest] = digest(value: assessment)
      materials['assessment-1'][:bytes] = schema.bytes(value: assessment)
      expect(invoke).to include(success: true)
      expect(Legion::JSON.load(materials['report-1'][:bytes])).to include(quality: 'failed')
    end

    it 'refuses field-only evidence with no completed effect, another root, or changed producer input' do
      expect(owner).not_to receive(:commit_effect)
      assessment_effect[:state] = :admitted
      expect(invoke).to include(success: false, reason: :report_producer_mismatch)
      assessment_effect[:state] = :completed
      assessment_effect[:receipt][:payload][:effect][:root_task_id] = 99
      expect(invoke).to include(success: false, reason: :report_producer_mismatch)
      assessment_effect[:receipt][:payload][:effect][:root_task_id] = 1
      materials['grade-input'][:bytes] += ' '
      expect(invoke).to include(success: false, reason: :digest_mismatch)
    end
  end
  context 'with a selected Validator project measurement' do
    let(:measurement_input) do
      identity.merge(schema: 1, operation_id: 'measure-1', verification_ref: 'verification-1', verification_digest: 'e' * 64,
                     verification_expected: { implementation_ref: 'candidate-1', source_set_digest: 'd' * 64, operation_id: 'verify-1',
                                              check_contract_ref: 'checks-1', check_contract_digest: 'f' * 64,
                                              execution_refs: ['exec-1'], report_digest: 'e' * 64 })
    end
    let(:measurement) do
      measurement_input[:verification_expected].except(:operation_id).merge(
        schema_version: 2, claim: 'project_verification', project_ref: 'project-1', verification_ref: 'verification-1',
        verification_digest: 'e' * 64, verification_operation_id: 'verify-1', status: 'passed'
      )
    end
    let(:assignment) { super().merge(project_report_ref: 'measurement-1', project_report_digest: digest(value: measurement)) }
    let(:measurement_effect) do
      { success: true, state: :completed, receipt: { payload: {
        action: 'measure', destination: { function_id: 10 }, request: identity.except(:scope_ref).merge(tenant_id: 'tenant-1'),
        input: { reference: 'measure-input', digest: digest(value: measurement_input) }, effect: { root_task_id: 1 },
        observed_result: { success: true, reference: 'measurement-1', digest: digest(value: measurement) }
      } } }
    end

    before do
      request[:operations][:'measure-1'] = {
        action: 'measure', destination: { function_id: 10 }, input_ref: 'measure-input',
        outputs: { measurement: slot(reference: 'measurement-1', role: 'project_measurement') }
      }
      materials['measurement-1'] = { role: 'project_measurement', bytes: schema.bytes(value: measurement) }
      materials['measure-input'] = { role: 'assignment', bytes: schema.bytes(value: measurement_input) }
      allow(owner).to receive(:effect).with(scope_ref: 'scope-1', operation_id: 'measure-1', task_context: context).and_return(measurement_effect)
    end

    it 'consumes the committed measurement through its actual role and preserves the Factory report as a distinct output' do
      expect(invoke).to include(success: true, quality: 'passed', project_report_ref: 'report-1')
      report = Legion::JSON.load(materials['report-1'][:bytes])
      expect(report[:reports][:project_report]).to include(reference: 'measurement-1', status: 'passed')
    end

    it 'refuses a selected measurement with changed bytes before any effect' do
      materials['measurement-1'][:bytes] += ' '
      expect(owner).not_to receive(:commit_effect)
      expect(invoke).to include(success: false, reason: :digest_mismatch)
    end
  end

  # Optional full-suite source-contract qualification against an exact git-show
  # export. No sibling checkout or uninstalled dependency is assumed by CI.
  if ENV['FACTORY_DEVELOPER_CONTRACT_ROOT']
    context 'against the exported Developer04 source' do
      before do
        lex = Module.new do
          include Legion::Logging::Helper
          include Legion::JSON::Helper
        end
        stub_const('Legion::Extensions::Helpers::Lex', lex)
        stub_const('Legion::Extensions::Developer::Build', Module.new)
        root = ENV.fetch('FACTORY_DEVELOPER_CONTRACT_ROOT')
        load File.join(root, 'construction.rb')
        load File.join(root, 'results.rb')
        allow(owner).to receive(:commit_material).with(hash_including(role: 'terminal_selection')) do |bytes:, **|
          materials['selection-1'] = { role: 'terminal_selection', bytes: bytes }
          { success: true, reference: 'selection-1', digest: Digest::SHA256.hexdigest(bytes), byte_length: bytes.bytesize }
        end
      end

      it 'consumes the real Construction selection and preserves its Factory lineage with the real Results reader' do
        constructor = Legion::Extensions::Developer::Build::Helpers::Construction.new(**arguments)
        producer = request[:operations][:'construct-1']
        constructor.instance_variable_set(:@assignment, identity.merge(producer).merge(construction_policy: 'artifact_only'))
        constructor.instance_variable_set(:@owner, owner)
        constructor.instance_variable_set(:@task_context, context)
        selected = constructor.commit_terminal_selection(acknowledgement: { reference: 'candidate-1', digest: 'c' * 64 })
        expect(selected).to include(reference: 'selection-1', digest: assignment[:terminal_selection_digest])
        result = invoke
        expect(result).to include(success: true)
        input = Legion::JSON.load(materials['result-input'][:bytes])
        consumer = Legion::Extensions::Developer::Build::Helpers::Results.new(**result[:next])
        consumer.instance_variable_set(:@assignment, input)
        consumer.instance_variable_set(:@owner, owner)
        consumer.instance_variable_set(:@task_context, context)
        consumer.instance_variable_set(:@candidate, reference: 'candidate-1', digest: 'c' * 64)
        lineage = consumer.factory_lineage
        expect(lineage).to include(factory_receipt_ref: result[:receipt_ref], factory_receipt_digest: result[:receipt_digest],
                                   terminal_selection_digest: selected[:digest], coverage: result[:coverage],
                                   project_report_ref: result[:project_report_ref], project_report_digest: result[:project_report_digest])
      end
    end
  end
end
