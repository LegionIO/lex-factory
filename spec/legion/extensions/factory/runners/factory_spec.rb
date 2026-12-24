# frozen_string_literal: true

require 'legion/extensions/factory/runners/factory'

RSpec.describe Legion::Extensions::Factory::Runners::Factory do
  let(:tmp_dir) { Dir.mktmpdir('factory-', 'tmp') }
  let(:spec_path) { File.join(tmp_dir, 'spec.md') }

  before do
    File.write(spec_path, "# Test Feature\n\n## Requirements\n\n- Build feature A\n- Build feature B\n")
  end

  after { FileUtils.remove_entry(tmp_dir) }

  it 'keeps the two file-based operations local and private implementation out of registration' do
    expect(described_class.public_instance_methods(false)).to contain_exactly(:run_pipeline, :pipeline_status)
    expect(described_class.skip_routes).to contain_exactly(:run_pipeline, :pipeline_status)
    expect(described_class.methods(false)).not_to include(:skip_routes, :with_pipeline)
    expect(Legion::Extensions::Factory.remote_invocable?).to be(false)
    expect(Legion::Extensions::Factory.mcp_tools?).to be(false)
  end

  describe '.run_pipeline' do
    it 'reports an unassessed delivery if the host lacks Codegen' do
      result = described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir)
      expect(result).to include(success: false, status: :unassessed)
      expect(result[:gate_result]).to include(pass: false, reason: :codegen_unavailable)
      expect(result[:stages_completed]).to eq(4)
    end

    context 'with Codegen loaded' do
      include_context 'local codegen artifacts'
      include_context 'measured validator review'

      it 'accepts only an in-process review for the generated artifacts' do
        result = described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir, task_id: 10) do |artifacts:|
          expect(artifacts.map { |entry| entry[:generation_id] }).to eq(%w[gen_1 gen_2])
          review
        end
        expect(result).to include(success: true, status: :passed)
        expect(result[:gate_result]).to include(pass: true, aggregate: 0.9028)
        expect(described_class.pipeline_status(output_dir: tmp_dir)[:gate_result]).to eq(result[:gate_result])
      end

      it 'ignores a claimed review, counts and threshold in the request payload' do
        result = described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir, review_result: review,
                                              tasks_completed: 42, tasks_total: 42, threshold: 0)
        expect(result).to include(success: false, status: :unassessed)
        expect(result[:gate_result]).to include(pass: false, aggregate: nil, reason: :missing_checks)
      end
    end

    it 'returns error for missing spec' do
      result = described_class.run_pipeline(spec_path: '/nonexistent.md', output_dir: tmp_dir)
      expect(result[:success]).to be false
    end
  end

  describe '.pipeline_status' do
    it 'returns status after a run' do
      described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir)
      status = described_class.pipeline_status(output_dir: tmp_dir)
      expect(status[:success]).to be true
      expect(status[:completed_stages].size).to eq(4)
    end

    it 'returns empty status for fresh directory' do
      status = described_class.pipeline_status(output_dir: tmp_dir)
      expect(status[:success]).to be true
      expect(status[:completed_stages]).to eq([])
    end
  end
end
