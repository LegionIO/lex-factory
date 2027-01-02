# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Factory::Runners::Receipt do
  let(:arguments) { { scope_ref: 'scope-1', operation_id: 'receipt-1', input_ref: 'input-1', input_digest: 'a' * 64 } }
  let(:boundary) { Legion::Extensions::Factory::Helpers::SharedConstruction }
  let(:binding) do
    { scope_ref: 'scope-1', tenant_id: 'tenant-1', request_revision: 1, request_digest: 'b' * 64, graph_revision: 'graph-1' }
  end
  let(:context) do
    { task_id: 3, parent_id: 2, master_id: 1, function_id: 4, chain_id: 5, relationship_id: 6,
      tenant_id: 'tenant-1', entry_binding: binding }
  end

  it 'declares exactly the four portable inputs and no helper operations' do
    expect(described_class.public_instance_methods(false)).to eq([:record])
    expect(described_class.definition_for(:record)[:inputs].keys).to match_array(arguments.keys)
  end

  it 'honors explicit false without loading Developer and validates malformed references first' do
    expect(boundary).not_to receive(:custody_available?)
    Legion::Settings.with_overlay(extensions: { factory: { receipt: { enabled: false } } }) do
      expect(described_class.record(**arguments)).to include(success: false, status: 'task.skipped', reason: :receipt_disabled)
      expect(described_class.record(**arguments, input_digest: 'wrong')).to include(reason: :invalid_reference)
      expect(Legion::Extensions::Factory.data_required?).to be(false)
    end
    expect(Legion::Extensions::Factory.data_required?).to be(true)
    expect(Legion::Extensions::Factory.llm_required?).to be(false)
  end

  context 'when selected' do
    around do |example|
      Legion::Settings.with_overlay(extensions: { factory: { receipt: { enabled: true } } }) { example.run }
    end

    before { allow(boundary).to receive(:task_context).and_return(context) }

    it 'requires Data and rejects missing or mismatched native lineage without loading custody' do
      expect(Legion::Extensions::Factory.data_required?).to be(true)
      expect(boundary).not_to receive(:custody_available?)
      [context.except(:entry_binding), context.merge(relationship_id: nil), context.merge(entry_binding: binding.merge(scope_ref: 'other'))].each do |value|
        allow(boundary).to receive(:task_context).and_return(value)
        expect(described_class.record(**arguments)).to include(reason: :native_binding_unavailable)
      end
    end

    it 'holds unavailable custody without emitting next or receipt references' do
      allow(boundary).to receive(:custody_available?).and_return(false)
      expect(described_class.record(**arguments)).to eq(success: false, status: 'task.skipped', outcome: :unassessed, reason: :custody_unavailable)
    end

    it 'passes only native context to custody and preserves refusal or the missing candidate contract' do
      custody = Module.new do
        def self.resolve_assignment(**); end
      end
      stub_const('Legion::Extensions::Developer::Helpers::ProjectRequest', custody)
      allow(boundary).to receive(:custody_available?).and_return(true)
      expect(custody).to receive(:resolve_assignment).with(**arguments, action: 'factory_receipt', task_context: context)
                                                     .and_return({ success: false, reason: :digest_mismatch }, { success: true, assignment: {} })
      expect(described_class.record(**arguments, task_context: { tenant_id: 'other' })).to include(reason: :digest_mismatch)
      reader = Legion::Extensions::Factory::Helpers::ConstructionCandidate
      expect(reader).to receive(:read).with(scope_ref: 'scope-1', operation_id: 'receipt-1', assignment: {}, task_context: context, owner: custody)
                                      .and_return(success: false, reason: :candidate_contract_unavailable)
      expect(described_class.record(**arguments)).to eq(success: false, status: 'task.skipped', outcome: :unassessed, reason: :candidate_contract_unavailable)
    end

    it 'keeps verified candidate integrity separate from receipt and selection success' do
      custody = Module.new do
        def self.resolve_assignment(**); end
      end
      stub_const('Legion::Extensions::Developer::Helpers::ProjectRequest', custody)
      allow(boundary).to receive(:custody_available?).and_return(true)
      allow(custody).to receive(:resolve_assignment).and_return(success: true, assignment: {})
      allow(Legion::Extensions::Factory::Helpers::ConstructionCandidate).to receive(:read).and_return(success: true)
      held = { success: false, status: 'task.skipped', outcome: :unassessed, reason: :report_contract_unavailable }
      allow(Legion::Extensions::Factory::Helpers::SelectedReceipt).to receive(:new).and_return(double(record: held))
      result = described_class.record(**arguments)
      expect(result).to eq(success: false, status: 'task.skipped', outcome: :unassessed, reason: :report_contract_unavailable)
      expect(result.keys).not_to include(:next, :receipt_ref, :receipt_digest, :coverage)
    end

    context 'with tracked daemon-local work' do
      let(:context) { { task_id: 3, function_id: 4, operation_owner: 'process', principal_source: :process } }
      let(:local) do
        Module.new do
          def self.local_candidate?(**); end
          def self.resolve_assignment(**); end
        end
      end

      before do
        stub_const('Legion::Extensions::Developer::Helpers::ProjectRequest', Module.new)
        stub_const('Legion::Extensions::Developer::Helpers::LocalProjectRequest', local)
        dependency = Gem::Specification.new do |spec|
          spec.name = 'lex-developer'
          spec.version = '0.1.12'
        end
        allow(Gem).to receive(:loaded_specs).and_return(Gem.loaded_specs.merge('lex-developer' => dependency))
        allow(boundary).to receive(:custody_available?).and_return(true)
        allow(boundary).to receive(:require).with('legion/extensions/developer/helpers/local_project_request').and_return(true)
        allow(local).to receive(:local_candidate?).with(task_context: context).and_return(true)
      end

      it 'uses the existing local owner and preserves its owner-scope refusal without receipt effects' do
        expect(local).to receive(:resolve_assignment).with(**arguments, action: 'factory_receipt', task_context: context)
                                                     .and_return(success: false, reason: :owner_scope_unavailable)
        expect(Legion::Extensions::Factory::Helpers::SelectedReceipt).not_to receive(:new)
        expect(described_class.record(**arguments)).to include(success: false, reason: :owner_scope_unavailable)
      end

      it 'retains the resolved local owner through candidate and receipt processing' do
        allow(local).to receive(:resolve_assignment).and_return(success: true, assignment: {})
        expect(Legion::Extensions::Factory::Helpers::ConstructionCandidate).to receive(:read)
          .with(scope_ref: 'scope-1', operation_id: 'receipt-1', assignment: {}, task_context: context, owner: local).and_return(success: true)
        recorded = { success: true, status: 'task.completed', receipt_ref: 'receipt-1' }
        expect(Legion::Extensions::Factory::Helpers::SelectedReceipt).to receive(:new)
          .with(**arguments, assignment: {}, task_context: context, owner: local).and_return(double(record: recorded))
        expect(described_class.record(**arguments, task_context: { tenant_id: 'other' })).to eq(recorded)
      end

      it 'refuses untracked or mixed local and fleet context before custody discovery' do
        expect(boundary).not_to receive(:custody_available?)
        [context.except(:task_id), context.merge(tenant_id: 'tenant-1'), context.merge(parent_id: 2)].each do |value|
          allow(boundary).to receive(:task_context).and_return(value)
          expect(described_class.record(**arguments)).to include(success: false, reason: :native_binding_unavailable)
        end
      end
    end
  end
end
