# frozen_string_literal: true

require 'legion/extensions/factory/pipeline_runner'

RSpec.describe Legion::Extensions::Factory::PipelineRunner do
  subject(:runner) { described_class.new(spec_path: spec_path, output_dir: tmp_dir) }

  include_context 'measured validator review'

  let(:tmp_dir) { Dir.mktmpdir('factory-', 'tmp') }
  let(:spec_path) { File.join(tmp_dir, 'spec.md') }
  let(:state_path) { File.join(tmp_dir, 'pipeline_state.json') }
  let(:state) { Legion::JSON.load(File.read(state_path)) }

  before { File.write(spec_path, "# Test Feature\n\n## Requirements\n\n- Do something useful\n") }
  after { FileUtils.remove_entry(tmp_dir) }

  it 'starts with the requested path and no stage or result' do
    expect(runner.spec_path).to eq(spec_path)
    expect(runner.status).to include(current_stage: nil, completed_stages: [], gate_result: nil)
  end

  it 'distinguishes finishing four stages from passing delivery' do
    result = runner.run
    expect(result).to include(success: false, status: :unassessed, stages_completed: 4)
    expect(result[:gate_result]).to include(pass: false, reason: :codegen_unavailable, aggregate: nil)
    expect(state.dig(:develop, :strategy)).to eq('unavailable')
    expect(state[:develop]).to include(tasks_completed: 0, tasks_failed: 0, artifacts: [])
    expect(state.dig(:define, :tasks, 0, :status)).to eq('pending')
    expect(state.dig(:deliver, :gate_result, :scores)).to eq(completeness: 0.0, correctness: nil, quality: nil, security: nil)
  end

  it 'never accepts a stub pipeline from an older release as evidence' do
    previous = {
      completed_stages: %w[discover define develop deliver],
      develop:          { strategy: 'stub', tasks_completed: 1 },
      deliver:          { gate_result: { pass: true, aggregate: 1.0 } }
    }
    File.write(state_path, Legion::JSON.dump(previous))
    expect(runner.status[:gate_result]).to be_nil
    expect(runner.run).to include(success: false, status: :unassessed)
    expect(state.dig(:develop, :tasks_completed)).to eq(0)
  end

  it 'does not accept an empty specification even at a zero threshold' do
    File.write(spec_path, "# Nothing to do\n")
    result = described_class.new(spec_path: spec_path, output_dir: tmp_dir, threshold: 0.0).run
    expect(result[:gate_result]).to include(pass: false, reason: :no_tasks, aggregate: nil)
  end

  it 'reports unreadable specifications as failures before generation' do
    result = described_class.new(spec_path: File.join(tmp_dir, 'missing'), output_dir: tmp_dir).run
    expect(result).to include(success: false, last_stage: :discover)
  end

  context 'with the optional Codegen extension loaded' do
    include_context 'local codegen artifacts'

    it 'calls FromGap for every requirement and keeps generated files separate from verification' do
      File.write(spec_path, "# Test\n\n## Requirements\n\n- Build widget\n- Add tests\n")
      expect(codegen).to receive(:generate).twice.and_call_original
      expect(runner.run).to include(success: false, status: :unassessed, stages_completed: 4)
      expect(state[:develop]).to include(strategy: 'codegen', tasks_completed: 2, tasks_failed: 0)
      expect(state.dig(:develop, :artifacts).map { |artifact| artifact[:generation_id] }).to eq(%w[gen_1 gen_2])
      expect(state.dig(:deliver, :gate_result, :scores, :correctness)).to be_nil
    end

    it 'blocks failed generation even when a passed review is offered' do
      allow(codegen).to receive(:generate).and_return(success: false, reason: :llm_unavailable)
      result = runner.run { raise 'no reviewed artifact expected' }
      expect(result).to include(success: false, status: :failed, stages_completed: 4)
      expect(state[:develop]).to include(tasks_completed: 0, tasks_failed: 1)
      expect(state.dig(:define, :tasks, 0)).to include(status: 'failed', reason: 'llm_unavailable')
    end

    it 'continues after a per-task runtime error without persisting the exception message' do
      File.write(spec_path, "# Test\n## Work\n- First\n- Second\n")
      allow(codegen).to receive(:generate).and_wrap_original do |original, gap:|
        raise IOError, 'internal error details' if gap[:id] == 1

        original.call(gap: gap)
      end
      result = runner.run
      expect(result).to include(success: false, status: :failed, stages_completed: 4)
      expect(state[:develop]).to include(tasks_completed: 1, tasks_failed: 1)
      expect(state.dig(:define, :tasks, 0, :reason)).to eq('generation_error')
      expect(File.read(state_path)).not_to include('internal error details')
      expect(result[:gate_result][:scores][:completeness]).to eq(0.5)
    end

    it 'propagates programming errors' do
      allow(codegen).to receive(:generate).and_raise(NoMethodError)
      expect { runner.run }.to raise_error(NoMethodError)
    end

    it 'requires actual nonempty output, even on reported success' do
      path = File.join(tmp_dir, 'missing.rb')
      allow(codegen).to receive(:generate).and_return(success: true, file_path: path, generation_id: 'gen_1')
      expect(runner.run { review }).to include(success: false, status: :failed)
      expect(state[:develop]).to include(tasks_completed: 0, tasks_failed: 1)
      expect(state.dig(:define, :tasks, 0, :reason)).to eq('invalid_artifact')
    end

    it 'does not count the same artifact twice' do
      File.write(spec_path, "# Test\n## Work\n- First\n- Second\n")
      repeated = codegen.generate(gap: { id: 1 })
      allow(codegen).to receive(:generate).and_return(repeated)
      expect(runner.run { review }).to include(success: false, status: :failed)
      expect(state[:develop]).to include(tasks_completed: 1, tasks_failed: 1)
    end

    it 'rejects changes to a generated file during review' do
      result = runner.run do |artifacts:|
        File.write(artifacts.first[:file_path], 'changed')
        review
      end
      expect(result).to include(success: false, status: :failed)
      expect(result[:gate_result]).to include(reason: :artifact_changed, measured_dimensions: [:completeness])
      expect(result[:gate_result][:scores][:completeness]).to eq(0.0)
    end

    it 'checks a companion spec when resuming an earlier generated task' do
      path = File.join(tmp_dir, 'generated_spec.rb')
      File.write(path, "raise 'do not run'\n")
      allow(codegen).to receive(:generate).and_wrap_original do |original, gap:|
        original.call(gap: gap).merge(spec_path: path)
      end
      expect(runner.run { review }).to include(success: true)
      File.write(path, "raise 'changed'\n")
      result = described_class.new(spec_path: spec_path, output_dir: tmp_dir).run { raise 'stale review' }
      expect(result[:gate_result]).to include(pass: false, status: :failed, reason: :artifact_changed)
    end

    it 'does not count a generation associated with another task' do
      allow(codegen).to receive(:generate).and_wrap_original do |original, gap:|
        original.call(gap: gap).merge(gap_id: gap[:id] + 1)
      end
      expect(runner.run { review }).to include(success: false, status: :failed)
      expect(state[:develop]).to include(tasks_completed: 0, tasks_failed: 1)
    end

    it 'resumes generated artifacts without reusing a prior passing review' do
      expect(codegen).to receive(:generate).once.and_call_original
      expect(runner.run { review }).to include(success: true, status: :passed)
      resumed = described_class.new(spec_path: spec_path, output_dir: tmp_dir)
      expect(resumed.status[:completed_stages]).to eq(%i[discover define develop deliver])
      expect(resumed.status[:gate_result]).to include(pass: true)
      expect(resumed.run).to include(success: false, status: :unassessed)
    end

    it 'rediscovers changed requirements instead of returning an earlier success' do
      expect(codegen).to receive(:generate).exactly(3).times.and_call_original
      expect(runner.run { review }[:success]).to be true
      File.write(spec_path, "# Test\n## Requirements\n- New task\n- Next task\n")
      result = described_class.new(spec_path: spec_path, output_dir: tmp_dir).run
      expect(result[:success]).to be false
      expect(state.dig(:define, :task_count)).to eq(2)
    end
  end
end
