# frozen_string_literal: true

require 'legion/extensions/factory/pipeline_runner'

RSpec.describe Legion::Extensions::Factory::PipelineRunner do
  subject(:runner) { described_class.new(spec_path: spec_path, output_dir: tmp_dir) }

  include_context 'measured validator review'
  include_context 'issue checkout fixtures'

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

  it 'builds an existing-file proposal for issue work instead of a runner artifact' do
    runner.instance_variable_set(
      :@work_item,
      {
        repo:        { name: 'legion-data' },
        description: 'Fix the startup path in `lib/legion/data.rb`.'
      }
    )

    gap = runner.send(:issue_codegen_gap, task: { id: 1, target_path: 'lib/legion/data.rb', requirement: 'Fix fresh Lite startup.' })

    expect(gap).to include(type: :existing_file, target_paths: ['lib/legion/data.rb'])
    expect(gap[:target_sources].first[:source]).to include('module Legion')
  end

  it 'includes sibling issue targets in the gap sources, preferring an earlier proposal' do
    runner.instance_variable_set(
      :@work_item,
      {
        repo:        { name: 'legion-data' },
        description: 'Edit `lib/legion/data.rb` and `lib/legion/data/connection.rb`.'
      }
    )
    proposal = File.join(tmp_dir, 'proposed_data.rb')
    File.write(proposal, "# frozen_string_literal: true\n# PROPOSED-CONTRACT\n")

    gap = runner.send(
      :issue_codegen_gap,
      task:      { id: 2, target_path: 'lib/legion/data/connection.rb', requirement: 'Second' },
      artifacts: [{ generation_id: 'gen_1', file_path: proposal, target_path: 'lib/legion/data.rb' }]
    )

    expect(gap[:target_sources].map { |source| source[:path] }).to eq(
      ['lib/legion/data/connection.rb', 'lib/legion/data.rb']
    )
    expect(gap[:target_sources].last[:source]).to include('PROPOSED-CONTRACT')
  end

  it 'falls back to on-disk sibling sources when no proposal exists' do
    runner.instance_variable_set(
      :@work_item,
      {
        repo:        { name: 'legion-data' },
        description: 'Edit `lib/legion/data.rb` and `lib/legion/data/connection.rb`.'
      }
    )

    gap = runner.send(
      :issue_codegen_gap,
      task:      { id: 2, target_path: 'lib/legion/data/connection.rb', requirement: 'Second' },
      artifacts: []
    )

    expect(gap[:target_sources].map { |source| source[:path] }).to eq(
      ['lib/legion/data/connection.rb', 'lib/legion/data.rb']
    )
    expect(gap[:target_sources].last[:source]).to include('module Legion')
  end

  it 'annotates a sibling proposal with the API it removed from and added to disk' do
    runner.instance_variable_set(
      :@work_item,
      {
        repo:        { name: 'legion-data' },
        description: 'Edit `lib/legion/data.rb` and `lib/legion/data/connection.rb`.'
      }
    )
    root = Legion::Extensions::Factory.settings[:checkout_root].to_s
    disk_source = File.read(File.join(root, 'legion-data', 'lib', 'legion', 'data.rb'))
    removed = disk_source.scan(/^ *def (?:self\.)?([a-z_]\w*[?!]?)/).flatten.first
    proposal = File.join(tmp_dir, 'proposed_data.rb')
    File.write(
      proposal,
      "#{disk_source.lines.reject { |line| line.start_with?(/^ *def (?:self\.)?#{removed}/) }.join}def factory_delta_probe\nend\n"
    )

    gap = runner.send(
      :issue_codegen_gap,
      task:      { id: 2, target_path: 'lib/legion/data/connection.rb', requirement: 'Second' },
      artifacts: [{ generation_id: 'gen_1', file_path: proposal, target_path: 'lib/legion/data.rb' }]
    )

    sibling = gap[:target_sources].find { |source| source[:path] == 'lib/legion/data.rb' }
    expect(sibling[:api_removed]).to include(removed)
    expect(sibling[:api_added]).to include('factory_delta_probe')
  end

  it 'slices host-configured codegen chat options from settings' do
    from_gap = Module.new do
      def self.generate(**)
        { success: false }
      end
    end
    from_gap.const_set(:CHAT_OPTIONS, %i[provider instance model maximum_attempts max_tokens].freeze)
    stub_const('Legion::Extensions::Codegen', Module.new)
    stub_const('Legion::Extensions::Codegen::Runners', Module.new)
    stub_const('Legion::Extensions::Codegen::Runners::FromGap', from_gap)
    Legion::Settings.with_overlay(extensions: { factory: { codegen_chat: { max_tokens: 123, provider: 'vllm', bogus: 1 } } }) do
      expect(runner.codegen_chat_options).to eq(max_tokens: 123, provider: 'vllm')
    end
  end

  it 'passes no codegen chat options when the host configures none' do
    Legion::Settings.with_overlay(extensions: { factory: { codegen_chat: {} } }) do
      expect(runner.codegen_chat_options).to eq({})
    end
  end

  it 'preserves the target path in a generated artifact' do
    path = File.join(tmp_dir, 'generated.rb')
    File.write(path, "# frozen_string_literal: true\n")

    artifact = runner.send(
      :generated_artifact,
      { generation_id: 'gen_1', tier: :existing_file, file_path: path, target_path: 'lib/legion/data.rb' },
      []
    )

    expect(artifact[:target_path]).to eq('lib/legion/data.rb')
  end

  it 'assigns distinct target files to the first issue requirements' do
    runner.instance_variable_set(
      :@work_item,
      {
        repo:        { name: 'legion-data' },
        description: 'Edit `lib/legion/data.rb` and `lib/legion/data/connection.rb`.'
      }
    )
    codegen = Module.new
    gaps = []
    codegen.define_singleton_method(:generate) { |gap:, **| gap }
    stub_const('Legion::Extensions::Codegen', Module.new)
    stub_const('Legion::Extensions::Codegen::Runners', Module.new)
    stub_const('Legion::Extensions::Codegen::Runners::FromGap', codegen)
    allow(codegen).to receive(:generate) do |gap:, **|
      gaps << gap
      { success: false, reason: :llm_unavailable }
    end

    runner.send(:run_codegen_task, { id: 1, target_path: 'lib/legion/data.rb', requirement: 'First' }, [])
    runner.send(:run_codegen_task, { id: 2, target_path: 'lib/legion/data/connection.rb', requirement: 'Second' }, [])

    expect(gaps.map { |gap| gap[:target_paths].first }).to eq(
      ['lib/legion/data.rb', 'lib/legion/data/connection.rb']
    )
  end

  it 'copies an existing-file artifact to its target path, not the generated basename' do
    source = File.join(tmp_dir, 'gen_edit.rb')
    workspace = Dir.mktmpdir('workspace-', 'tmp')
    File.write(source, "# frozen_string_literal: true\n")

    files = runner.send(
      :copy_artifacts,
      artifacts: [{ file_path: source, sha256: Digest::SHA256.file(source).hexdigest, target_path: 'lib/legion/data.rb' }],
      workspace: workspace
    )

    expect(files).to eq(['lib/legion/data.rb'])
    expect(File).to exist(File.join(workspace, 'lib/legion/data.rb'))
    expect(File).not_to exist(File.join(workspace, 'gen_edit.rb'))
  ensure
    FileUtils.remove_entry(workspace) if workspace && File.directory?(workspace)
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
      expect(runner.run).to include(success: true, status: :completed, stages_completed: 4)
      expect(state[:develop]).to include(strategy: 'codegen', tasks_completed: 2, tasks_failed: 0)
      expect(state.dig(:develop, :artifacts).map { |artifact| artifact[:generation_id] }).to eq(%w[gen_1 gen_2])
      expect(state.dig(:deliver, :gate_result, :scores, :correctness)).to be_nil
      expect(state.dig(:deliver, :gate_result)).to include(pass: false, status: 'unassessed', aggregate: nil)
    end

    it 'retries only a transient failure on the next run and preserves successful output in task order' do
      File.write(spec_path, "# Test\n## Requirements\n- First\n- Second\n")
      calls = []
      allow(codegen).to receive(:generate).and_wrap_original do |original, gap:|
        calls << gap[:id]
        next { success: false, reason: :llm_unavailable } if calls.one?

        original.call(gap: gap)
      end

      expect(runner.run[:status]).to eq(:failed)
      saved = Legion::JSON.load(File.read(state_path))
      previous = saved.dig(:develop, :artifacts, 0)
      expect(previous[:task_id]).to eq(2)

      resumed = described_class.new(spec_path: spec_path, output_dir: tmp_dir)
      result = resumed.run do |artifacts:|
        expect(artifacts.map { |artifact| artifact[:task_id] }).to eq([1, 2])
        expect(artifacts.last[:sha256]).to eq(previous[:sha256])
        review
      end
      expect(calls).to eq([1, 2, 1])
      expect(result).to include(success: true, status: :passed)
      expect(state.dig(:develop, :tasks_failed)).to eq(0)
      task = state.dig(:define, :tasks, 0)
      expect(task).not_to have_key(:reason)
      expect(task[:attempts]).to eq([{ status: 'failed', reason: 'llm_unavailable' }, { status: 'completed' }])
    end

    it 'preserves bounded failure diagnostics across a restart without attributing them to a later attempt' do
      responses = [{ success: false, reason: :cross_file_api_mismatch, missing_methods: ['lease_limit', 'x' * 129] },
                   { success: false, reason: :invalid_ruby, error: 'syntax error' }]
      allow(codegen).to receive(:generate).and_return(*responses)
      expect(runner.run[:status]).to eq(:failed)
      resumed = described_class.new(spec_path: spec_path, output_dir: tmp_dir, max_retries: 1)
      expect(resumed.run[:status]).to eq(:failed)
      task = state.dig(:define, :tasks, 0)
      expect(task[:attempts]).to eq([{ status: 'failed', reason: 'cross_file_api_mismatch', missing_methods: ['lease_limit'] },
                                     { status: 'failed', reason: 'invalid_ruby', error: 'syntax error' }])
      expect(task).not_to have_key(:missing_methods)
      evidence_key = :"#{task[:id]}_1"
      expect(state.dig(:raw_generation_evidence, evidence_key)).to include(missing_methods: ['lease_limit'])
    end

    it 'resumes an older recorded failure without a new retry allowance' do
      expect(codegen).to receive(:generate).twice.and_return(success: false, reason: :llm_empty_response)
      expect(runner.run[:status]).to eq(:failed)
      legacy = Legion::JSON.load(File.read(state_path))
      legacy.dig(:define, :tasks, 0).delete(:attempts)
      File.write(state_path, Legion::JSON.dump(legacy))

      2.times do
        resumed = described_class.new(spec_path: spec_path, output_dir: tmp_dir, max_retries: 1)
        expect(resumed.run[:status]).to eq(:failed)
      end
      expect(state.dig(:define, :tasks, 0, :attempts)).to eq(Array.new(2, { status: 'failed', reason: 'llm_empty_response' }))
    end

    it 'retains the previous checkpoint when writing the next one fails' do
      allow(codegen).to receive(:generate).and_return(success: false, reason: :generation_failed)
      expect(runner.run[:status]).to eq(:failed)
      previous = File.read(state_path)
      allow(File).to receive(:rename).and_raise(IOError, 'checkpoint unavailable')
      result = described_class.new(spec_path: spec_path, output_dir: tmp_dir).run
      expect(result).to include(success: false, error: 'checkpoint unavailable')
      expect(File.read(state_path)).to eq(previous)
      expect(codegen).to have_received(:generate).once
    end

    it 'keeps the first artifact through an interruption and requires a fresh attempt for the unfinished task' do
      File.write(spec_path, "# Test\n## Requirements\n- First\n- Second\n")
      calls = []
      allow(codegen).to receive(:generate).and_wrap_original do |original, gap:|
        calls << gap[:id]
        raise Interrupt if calls.length == 2

        original.call(gap: gap)
      end
      expect { runner.run(task_id: 91) }.to raise_error(Interrupt)
      hold = described_class.new(spec_path: spec_path, output_dir: tmp_dir).run(task_id: 91)
      expect(hold[:gate_result]).to include(status: :unassessed, reason: :generation_interrupted)
      expect(calls).to eq([1, 2])

      resumed = described_class.new(spec_path: spec_path, output_dir: tmp_dir)
      expect(resumed.run(task_id: 92) { review }[:status]).to eq(:passed)
      expect(calls).to eq([1, 2, 2])
      expect(state.dig(:define, :tasks, 1, :attempts).map { |row| row[:status] }).to eq(%w[interrupted completed])
    end

    it 'does not generate against a changed artifact when another task is eligible for retry' do
      File.write(spec_path, "# Test\n## Requirements\n- First\n- Second\n")
      allow(codegen).to receive(:generate).and_wrap_original do |original, gap:|
        next { success: false, reason: :generation_failed } if gap[:id] == 2

        original.call(gap: gap)
      end
      expect(runner.run[:status]).to eq(:failed)
      File.write(state.dig(:develop, :artifacts, 0, :file_path), 'changed')
      resumed = described_class.new(spec_path: spec_path, output_dir: tmp_dir)
      expect(resumed.run[:gate_result]).to include(status: :failed, reason: :artifact_changed)
      expect(codegen).to have_received(:generate).twice
    end

    it 'rechecks saved state when two clients were initialized before a failed generation' do
      earlier = described_class.new(spec_path: spec_path, output_dir: tmp_dir)
      expect(codegen).to receive(:generate).once.and_return(success: false, reason: :llm_unavailable)
      expect(runner.run(task_id: 13)[:status]).to eq(:failed)
      replay = earlier.run(task_id: '13')
      expect(replay.dig(:gate_result, :evidence)).to include(generation_attempts: 0, generation_failures: 0)
    end

    it 'retains an interruption as unassessed if the retry limit is zero' do
      expect(codegen).to receive(:generate).once.and_raise(Interrupt)
      expect { runner.run(task_id: 71) }.to raise_error(Interrupt)
      resumed = described_class.new(spec_path: spec_path, output_dir: tmp_dir, max_retries: 0)
      expect(resumed.run(task_id: 72)[:gate_result]).to include(status: :unassessed, reason: :generation_interrupted)
      expect(state.dig(:define, :tasks, 0, :attempts)).to eq([{ task_id: 71, status: 'interrupted' }])
    end

    [{}, { success: 'true' }, { success: false, gap_id: 90, reason: :llm_unavailable }].each do |response|
      it "does not retry a malformed or unrelated response #{response.inspect}" do
        expect(codegen).to receive(:generate).once.and_return(response)
        2.times { expect(runner.run[:status]).to eq(:failed) }
        expect(state.dig(:define, :tasks, 0, :reason)).to eq('invalid_response')
      end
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
      [NoMethodError, FrozenError, ArgumentError].each do |error|
        allow(codegen).to receive(:generate).and_raise(error)
        expect { runner.run }.to raise_error(error)
      end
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
      expect(result).to include(success: true, status: :completed)
      expect(state.dig(:define, :task_count)).to eq(2)
    end

    it 'retains a selected missing review across interruption and omission on retry' do
      expect { runner.run { raise NoMethodError, 'review unavailable' } }.to raise_error(NoMethodError)
      result = described_class.new(spec_path: spec_path, output_dir: tmp_dir).run
      expect(result).to include(success: false, status: :unassessed)
      expect(result[:gate_result]).to include(pass: false, reason: :missing_checks)
    end

    it 'retains requested review when generation fails before the review stage' do
      allow(codegen).to receive(:generate).and_raise(IOError, 'generation interrupted')
      expect(runner.run { review }).to include(success: false)
      allow(codegen).to receive(:generate).and_call_original
      result = described_class.new(spec_path: spec_path, output_dir: tmp_dir).run
      expect(state[:develop]).to include(tasks_completed: 1, tasks_failed: 0)
      expect(result).to include(success: false, status: :unassessed)
      expect(result[:gate_result]).to include(pass: false, reason: :missing_checks)
    end

    it 'does not infer an opt-out for an older unshipped assessed checkpoint' do
      runner.run { review }
      previous = Legion::JSON.load(File.read(state_path))
      previous.delete(:review_required)
      previous[:deliver].delete(:success)
      previous[:deliver].delete(:status)
      File.write(state_path, Legion::JSON.dump(previous))
      expect(described_class.new(spec_path: spec_path, output_dir: tmp_dir).run).to include(success: false, status: :unassessed)
    end
  end

  it 'defines all reviewed issue targets instead of just the path in the description' do
    targets = %w[lib/legion/data.rb lib/legion/data/migration.rb spec/legion/data_spec.rb]
    issue = 'LegionIO/legion-data#92'
    manifest = { issue: issue, targets: targets, requirements: { schema_initialization: targets.first(2), fresh_lite_sqlite_regression: [targets.last] } }
    File.write(File.join(tmp_dir, 'legion-data-92.json'), Legion::JSON.dump(manifest))
    work_item = { source_ref: issue, repo: { name: 'legion-data' }, description: 'Fix `lib/legion/data.rb` in the fresh Lite startup path.' }

    Legion::Settings.with_overlay(extensions: { factory: { manifest_dir: tmp_dir } }) do
      runner.run(work_item: work_item)
    end

    expect(state.dig(:define, :tasks).map { |task| task[:target_path] }).to eq(targets)
  end

  it 'handles captured attribute declarations while computing a sibling API delta' do
    expect(runner.send(:defined_api_names, "attr_accessor :first, :second\n")).to contain_exactly('first', 'second')
  end

  it 'defines one task for repeated automatic references and rejects duplicate reviewed targets' do
    work_item = { repo: { name: 'legion-data' }, source_ref: 'example/legion-data#1',
                  description: 'Edit `lib/legion/data.rb` and verify `lib/legion/data.rb`.' }
    runner.run(work_item: work_item)
    expect(state[:define][:tasks].map { |task| task[:target_path] }).to eq(['lib/legion/data.rb'])
    manifest = File.join(tmp_dir, 'legion-data-1.json')
    File.symlink('data.rb', File.join(checkout_root_dir, 'legion-data/lib/legion/alias.rb'))
    [['lib/legion/data.rb', 'lib/legion/data.rb'], ['lib/legion/data.rb', 'lib/legion/alias.rb']].each_with_index do |targets, index|
      File.write(manifest, Legion::JSON.dump({ targets: targets }))
      second = File.join(tmp_dir, "reviewed-#{index}")
      Legion::Settings.with_overlay(extensions: { factory: { manifest_dir: tmp_dir } }) do
        result = described_class.new(spec_path: spec_path, output_dir: second).run(work_item: work_item)
        expect(result[:gate_result]).to include(status: :unassessed, reason: :invalid_targets)
        expect(result[:gate_result][:evidence]).to include(generation_attempts: 0)
      end
    end
  end
end
