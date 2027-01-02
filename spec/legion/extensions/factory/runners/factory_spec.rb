# frozen_string_literal: true

require 'legion/extensions/factory/runners/factory'

RSpec.describe Legion::Extensions::Factory::Runners::Factory do
  let(:tmp_dir) { Dir.mktmpdir('factory-', 'tmp') }
  let(:spec_path) { File.join(tmp_dir, 'spec.md') }

  before do
    File.write(spec_path, "# Test Feature\n\n## Requirements\n\n- Build feature A\n- Build feature B\n")
  end

  after { FileUtils.remove_entry(tmp_dir) }

  it 'keeps exactly two local operations and helper implementation outside runner registration' do
    expect(described_class.public_instance_methods(false)).to contain_exactly(:run_pipeline, :pipeline_status)
    expect(described_class.skip_routes).to contain_exactly(:run_pipeline, :pipeline_status)
    expect(described_class.methods(false)).not_to include(:skip_routes, :with_pipeline)
    expect(Legion::Extensions::Factory.remote_invocable?).to be(false)
    expect(Legion::Extensions::Factory.mcp_tools?).to be(false)
  end

  it 'uses native definitions without exposing helper work as runner operations' do
    expect(described_class.definitions.keys).to contain_exactly(:run_pipeline, :pipeline_status)
    owners = [described_class, Legion::Extensions::Factory::PipelineRunner,
              Legion::Extensions::Factory::Helpers::SpecParser, Legion::Extensions::Factory::Helpers::SpecWriter,
              Legion::Extensions::Factory::Helpers::QualityGate, Legion::Extensions::Factory::Helpers::CheckoutDelivery]
    owners.each do |owner|
      expect(owner.private_instance_methods(false) - [:initialize]).to be_empty
      expect(owner.protected_instance_methods(false)).to be_empty
      owner.public_instance_methods(false).each do |name|
        parameters = owner.instance_method(name).parameters
        expect(parameters.any? { |kind, _| kind == :keyrest }).to be(true) if parameters.any? { |kind, _| %i[key keyreq].include?(kind) }
      end
    end
  end

  describe '.run_pipeline' do
    it 'holds native shared work before any specification or generation effect despite omitted caller markers' do
      allow(Legion::Extensions::Factory::Helpers::SharedConstruction).to receive(:task_context).and_return(entry_binding: {})
      expect(Legion::Extensions::Factory::Helpers::SpecWriter).not_to receive(:resolve_inputs)
      expect(Legion::Extensions::Factory::PipelineRunner).not_to receive(:new)
      expect(described_class.run_pipeline(work_item: { title: 'Build' }, shared: false))
        .to include(success: false, status: 'task.skipped', reason: :construction_required)
    end

    it 'recovers managed identity from the native task owner when context omits the binding' do
      status = Module.new do
        def self.managed_task?(task_id:); end
      end
      stub_const('Legion::Runner::Status', status)
      allow(Legion::Extensions::Factory::Helpers::SharedConstruction).to receive(:task_context).and_return({})
      expect(status).to receive(:managed_task?).with(task_id: 17).and_return(true)
      expect(Legion::Extensions::Factory::Helpers::SpecWriter).not_to receive(:resolve_inputs)
      expect(described_class.run_pipeline(task_id: 17)).to include(reason: :construction_required)
    end

    it 'reports an unassessed delivery if the host lacks Codegen' do
      result = described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir)
      expect(result).to include(success: false, status: :unassessed)
      expect(result[:gate_result]).to include(pass: false, reason: :codegen_unavailable)
      expect(result[:stages_completed]).to eq(4)
    end

    it 'skips an unassessed tracked delivery and preserves the stored reason' do
      result = described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir, task_id: 22)
      expect(result).to include(success: false, status: 'task.skipped')
      expect(result[:gate_result]).to include(status: :unassessed, pass: false, aggregate: nil, reason: :codegen_unavailable)
      expect(described_class.pipeline_status(output_dir: tmp_dir)[:gate_result]).to eq(result[:gate_result])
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

      it 'charges only genuine generation failures across task replays and budget exhaustion' do
        File.write(spec_path, "# Test\n## Requirements\n- First\n")
        expect(codegen).to receive(:generate).exactly(3).times.and_return(success: false, reason: :llm_unavailable)
        args = { spec_path: spec_path, output_dir: tmp_dir, max_retries: 20 }
        Legion::Settings.with_overlay(extensions: { factory: { max_retries_per_stage: 2 } }) do
          events = [21, 21, 22, 21, 22, 23, 24].map { |task_id| described_class.run_pipeline(**args, task_id: task_id) }
          expect(events.map { |row| row[:status] }).to eq([:failed, 'task.skipped', :failed, 'task.skipped', 'task.skipped', :failed, 'task.skipped'])
          expect(events.map { |row| row.dig(:gate_result, :evidence, :generation_attempts) }).to eq([1, 0, 1, 0, 0, 1, 0])
          expect(events.map { |row| row[:gate_result] }).to all(include(status: :failed, reason: :generation_failed))
        end
      end

      it 'holds a previous generation failure when retries are disabled' do
        File.write(spec_path, "# Test\n## Requirements\n- First\n")
        expect(codegen).to receive(:generate).once.and_return(success: false, reason: :generation_error)
        Legion::Settings.with_overlay(extensions: { factory: { max_retries_per_stage: 0 } }) do
          expect(described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir, task_id: 1)[:status]).to eq(:failed)
          expect(described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir, task_id: 2)[:status]).to eq('task.skipped')
          expect(described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir)[:status]).to eq(:failed)
        end
      end

      it 'does not repeat a terminal generator rejection' do
        File.write(spec_path, "# Test\n## Requirements\n- First\n")
        expect(codegen).to receive(:generate).once.and_return(success: false, reason: :invalid_artifact)
        expect(described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir, task_id: 14)[:status]).to eq(:failed)
        repeated = described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir, task_id: 15)
        expect(repeated).to include(success: false, status: 'task.skipped')
        expect(repeated[:gate_result]).to include(reason: :generation_failed, status: :failed)
      end

      it 'skips a busy output directory without blocking an independent one' do
        File.write(spec_path, "# Test\n## Requirements\n- First\n")
        calls = 0
        overlapping = []
        allow(codegen).to receive(:generate) do
          calls += 1
          if calls == 1
            %w[. . other].each_with_index do |folder, index|
              overlapping << described_class.run_pipeline(spec_path: spec_path, output_dir: File.join(tmp_dir, folder), task_id: 40 + index)
            end
          end
          { success: false, reason: :llm_unavailable }
        end

        expect(described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir, task_id: 30)[:status]).to eq(:failed)
        expect(overlapping.map { |row| row[:status] }).to eq(['task.skipped', 'task.skipped', :failed])
        expect(overlapping[0].dig(:gate_result, :reason)).to eq(:already_running)
        expect(calls).to eq(2)
      end

      it 'does not count a retained terminal failure again after a different task succeeds' do
        calls = []
        allow(codegen).to receive(:generate).and_wrap_original do |original, gap:|
          calls << gap[:id]
          next { success: false, reason: :invalid_artifact } if gap[:id] == 1
          next { success: false, reason: :llm_empty_response } if calls.length == 2

          original.call(gap: gap)
        end

        expect(described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir, task_id: 71)[:status]).to eq(:failed)
        result = described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir, task_id: 72)
        expect(result[:status]).to eq('task.skipped')
        expect(calls).to eq([1, 2, 2])
        expect(result.dig(:gate_result, :evidence)).to include(tasks_completed: 1, tasks_failed: 1, generation_attempts: 1, generation_failures: 0)
      end

      it 'ignores a claimed review, counts and threshold in the request payload' do
        result = described_class.run_pipeline(spec_path: spec_path, output_dir: tmp_dir, review_result: review,
                                              tasks_completed: 42, tasks_total: 42, threshold: 0)
        expect(result).to include(success: true, status: :completed)
        expect(result[:gate_result]).to include(pass: false, aggregate: nil, reason: :missing_checks)
      end

      it 'distinguishes a withheld assessment from measured failure on the same tracked artifacts' do
        args = { spec_path: spec_path, output_dir: tmp_dir, task_id: 23 }
        held = described_class.run_pipeline(**args) { review.merge(status: :unassessed, success: false, verdict: 'rejected') }
        expect(held).to include(success: false, status: 'task.skipped')
        expect(held[:gate_result]).to include(status: :unassessed, reason: :validation_unassessed, aggregate: nil)

        rejected = described_class.run_pipeline(**args) { review.merge(status: :failed, success: false, verdict: 'rejected') }
        expect(rejected).to include(success: false, status: :failed)
        expect(rejected[:gate_result]).to include(status: :failed, reason: :validation_failed)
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
