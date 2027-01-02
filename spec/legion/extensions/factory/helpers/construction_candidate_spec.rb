# frozen_string_literal: true

require 'spec_helper'

# Synthetic reader vectors for Developer ef90834's document shape. These are
# not native producer, committed receipt, or installed-graph qualification.
RSpec.describe Legion::Extensions::Factory::Helpers::ConstructionCandidate do
  let(:owner) do
    Module.new do
      def self.resolve_request(**); end
      def self.read_material(**); end
    end
  end
  let(:identity) { { project_ref: 'project-1', request_ref: 'request-1', request_revision: 1, request_digest: 'b' * 64, scope_ref: 'scope-1' } }
  let(:context) { { entry_binding: identity.slice(:request_revision, :request_digest), tenant_id: 'tenant-1' } }
  let(:request) do
    { source_manifest: { source_set_digest: 'c' * 64 },
      operations:      { build: { action: 'construct', outputs: { candidate: { reference: 'candidate-1', role: 'candidate' } } } } }
  end
  let(:source) { "raise 'must never execute candidate code'\n" }
  let(:candidate) do
    identity.merge(schema: 1, claim: 'project_candidate', operation_id: 'build', source_set_digest: 'c' * 64,
                   sources: { 'lib/example.rb' => source },
                   manifest: { 'lib/example.rb' => { byte_length: source.bytesize, sha256: Digest::SHA256.hexdigest(source) } })
  end
  let(:bytes) { Legion::JSON.dump(candidate) }
  let(:digest) { Digest::SHA256.hexdigest(bytes) }
  let(:assignment) { identity.merge(candidate_ref: 'candidate-1', candidate_digest: digest) }
  let(:arguments) { { scope_ref: 'scope-1', operation_id: 'receipt-1', assignment: assignment, task_context: context } }

  before do
    stub_const('Legion::Extensions::Developer::Helpers::ProjectRequest', owner)
    allow(owner).to receive(:resolve_request).with(project_ref: 'project-1', request_ref: 'request-1', task_context: context)
                                             .and_return(identity.merge(success: true, request: request))
    allow(owner).to receive(:read_material).with(scope_ref: 'scope-1', operation_id: 'receipt-1', reference: 'candidate-1',
                                                 digest: digest, role: 'candidate', task_context: context).and_return(success: true, material: bytes)
  end

  it 'reads exact declared candidate bytes and every manifest entry without execution or qualification' do
    expect(described_class.read(**arguments)).to include(success: true, candidate_ref: 'candidate-1', candidate_digest: digest)
  end

  it 'preserves owner refusals and refuses a changed admitted request before reading candidate material' do
    allow(owner).to receive(:resolve_request).and_return(success: false, reason: :tenant_scope_unavailable)
    expect(owner).not_to receive(:read_material)
    expect(described_class.read(**arguments)).to include(success: false, reason: :tenant_scope_unavailable)
    allow(owner).to receive(:resolve_request).and_return(identity.merge(success: true, request: request, request_revision: 2))
    expect(described_class.read(**arguments)).to include(success: false, reason: :request_revision_mismatch)
  end

  it 'does not substitute missing references or changed committed bytes' do
    expect(described_class.read(**arguments, assignment: identity)).to include(success: false, reason: :candidate_contract_unavailable)
    allow(owner).to receive(:read_material).and_return(success: true, material: "#{bytes}\n")
    expect(described_class.read(**arguments)).to include(success: false, reason: :digest_mismatch)
    allow(owner).to receive(:read_material).and_return(success: false, reason: :material_unavailable)
    expect(described_class.read(**arguments)).to include(success: false, reason: :material_unavailable)
  end

  it 'rejects another project, source set or undeclared constructor even with a valid material digest' do
    [{ project_ref: 'other' }, { source_set_digest: 'd' * 64 }, { operation_id: 'other' }, { claim: 'technical_result' }].each do |change|
      changed_bytes = Legion::JSON.dump(candidate.merge(change))
      allow(owner).to receive(:read_material).and_return(success: true, material: changed_bytes)
      changed_assignment = assignment.merge(candidate_digest: Digest::SHA256.hexdigest(changed_bytes))
      expect(described_class.read(**arguments, assignment: changed_assignment)).to include(success: false, reason: :candidate_identity_mismatch)
    end
  end

  it 'requires the full source and manifest sets and exact lengths and digests' do
    [{ 'lib/extra.rb' => { byte_length: 0, sha256: 'a' * 64 } },
     { 'lib/example.rb' => { byte_length: 0, sha256: Digest::SHA256.hexdigest(source) } },
     { 'lib/example.rb' => { byte_length: source.bytesize, sha256: 'a' * 64 } }].each do |manifest|
      changed_bytes = Legion::JSON.dump(candidate.merge(manifest: manifest))
      allow(owner).to receive(:read_material).and_return(success: true, material: changed_bytes)
      changed_assignment = assignment.merge(candidate_digest: Digest::SHA256.hexdigest(changed_bytes))
      expect(described_class.read(**arguments, assignment: changed_assignment)).to include(success: false, reason: :candidate_manifest_mismatch)
    end
  end

  it 'reports malformed JSON instead of crediting a valid byte commitment' do
    allow(owner).to receive(:read_material).and_return(success: true, material: '{')
    expect(described_class.read(**arguments, assignment: assignment.merge(candidate_digest: Digest::SHA256.hexdigest('{'))))
      .to include(success: false, reason: :invalid_candidate_material)
  end

  context 'with Developer local custody' do
    let(:context) { { task_id: 3, function_id: 7 } }
    let(:arguments) { super().merge(owner: owner) }

    before { stub_const('Legion::Extensions::Developer::Helpers::LocalProjectRequest', owner) }

    it 'uses the resolved immutable local request without inventing an entry binding or accepting another revision' do
      expect(described_class.read(**arguments)).to include(success: true, candidate_digest: digest)
      changed = assignment.merge(request_revision: 2)
      expect(described_class.read(**arguments, assignment: changed)).to include(success: false, reason: :request_revision_mismatch)
    end
  end
end
