# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Factory issue delivery' do
  include_context 'measured validator review'

  let(:tmp_dir) { Dir.mktmpdir('factory-delivery-', 'tmp') }
  let(:checkout_root) { File.join(tmp_dir, 'checkouts') }
  let(:workspace) { File.join(checkout_root, 'lex-exec') }
  let(:work_item) do
    {
      work_item_id: 'issue-42',
      source_ref:   'LegionIO/lex-exec#42',
      title:        'Fix sandbox timeout',
      description:  'Add timeout configuration. Update `lib/timeout.rb`.',
      repo:         { owner: 'LegionIO', name: 'lex-exec', default_branch: 'main' }
    }
  end
  let(:pr_calls) { [] }
  let(:commands) { [] }
  let(:publication) { { provider: :github, remote: 'origin' } }
  let(:codegen) do
    directory = tmp_dir
    Module.new do
      define_singleton_method(:generate) do |gap:|
        path = File.join(directory, "generated-#{gap[:id]}.rb")
        source = gap.fetch(:target_sources).first
        File.write(path, source.fetch(:source).sub('TIMEOUT = 1', 'TIMEOUT = 2'))
        { success: true, generation_id: "gen_#{gap[:id]}", tier: :existing_file, file_path: path, target_path: source.fetch(:path) }
      end
    end
  end
  let(:github_surface) do
    calls = pr_calls
    pull_requests = Module.new do
      define_singleton_method(:create_pull_request) do |**args|
        calls << args
        { result: { 'number' => 7, 'html_url' => 'https://github.com/LegionIO/lex-exec/pull/7' } }
      end
    end
    runners = Module.new
    runners.const_set(:PullRequests, pull_requests)
    github = Module.new
    github.const_set(:Runners, runners)
    github
  end
  let(:shell) do
    branch = 'main'
    command_log = commands
    Module.new do
      define_singleton_method(:execute) do |command:, cwd:|
        command_log << command
        case command
        when 'git status --porcelain', 'git add lib/timeout.rb', /\Agit commit -m /, 'git push origin factory/issue-42'
          { success: true, stdout: '' }
        when 'git branch -v --list factory/issue-42'
          { success: true, stdout: branch == 'factory/issue-42' ? "* #{branch}\n" : '' }
        when 'git branch --show-current'
          { success: true, stdout: "#{branch}\n" }
        when 'git checkout -b factory/issue-42 main'
          branch = 'factory/issue-42'
          { success: true, stdout: '' }
        when 'git checkout main'
          branch = 'main'
          { success: true, stdout: '' }
        when 'git remote get-url --push --all origin'
          { success: true, stdout: "git@github.com:LegionIO/lex-exec.git\n" }
        when 'git diff -- lib/timeout.rb'
          { success: true, stdout: File.read(File.join(cwd, 'lib/timeout.rb')) == "TIMEOUT = 2\n" ? 'diff' : '' }
        else
          raise "unexpected git command #{command.inspect} in #{cwd}"
        end
      end
    end
  end

  before do
    FileUtils.mkdir_p(File.join(workspace, 'lib'))
    File.write(File.join(workspace, 'lib/timeout.rb'), "TIMEOUT = 1\n")
    stub_const('Legion::Extensions::Codegen::Runners::FromGap', codegen)
    stub_const('Legion::Extensions::Github', github_surface)
    stub_const('Legion::Extensions::Exec', Module.new)
    stub_const('Legion::Extensions::Exec::Runners', Module.new)
    stub_const('Legion::Extensions::Exec::Runners::Shell', shell)
    stub_const('Legion::Extensions::Definitions', Module.new do
      def definition(*, **); end
    end)
    exec_path = Gem.loaded_specs.fetch('lex-exec').full_gem_path
    load File.join(exec_path, 'lib/legion/extensions/exec/helpers/result_parser.rb')
    load File.join(exec_path, 'lib/legion/extensions/exec/runners/git.rb')
    allow(Legion::Extensions::Factory).to receive(:settings).and_return(
      Legion::Extensions::Factory.default_settings.merge(checkout_root: checkout_root)
    )
  end

  after { FileUtils.remove_entry(tmp_dir) }

  it 'records an unavailable checkout before calling Codegen or Git' do
    allow(Legion::Extensions::Factory).to receive(:settings).and_return(Legion::Extensions::Factory.default_settings)
    expect(codegen).not_to receive(:generate)
    expect(Legion::Extensions::Exec::Runners::Shell).not_to receive(:execute)

    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(work_item: work_item, output_dir: tmp_dir)
    state = Legion::JSON.load(File.read(File.join(tmp_dir, 'pipeline_state.json')))

    expect(result[:success]).to be(false)
    expect(state[:define][:tasks].first[:reason]).to eq('checkout_unavailable')
    expect(pr_calls).to be_empty
  end

  it 'derives a work-item spec and creates one pull request after a passing gate' do
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item, publication: publication, task_id: 'task-42', output_dir: tmp_dir
    ) { review }

    expect(File.read(File.join(tmp_dir, 'spec.md'))).to include('# Fix sandbox timeout', '- Add timeout configuration.')
    expect(result[:gate_result][:status]).to eq(:passed)
    expect(result[:pull_request]).to include(number: 7, url: 'https://github.com/LegionIO/lex-exec/pull/7')
    expect(pr_calls.size).to eq(1)
    expect(commands).to include('git push origin factory/issue-42')
    expect(result[:delivery]).to include(status: :created)
    expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("TIMEOUT = 2\n")
    expect(Dir.glob(File.join(workspace, '*.rb'))).to be_empty
  end

  it 'does not deliver a pathless issue as a root-level generated runner' do
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item.merge(description: 'Add timeout configuration.'), task_id: 'task-42', output_dir: tmp_dir
    ) { review }

    expect(result[:gate_result][:status]).to eq(:failed)
    expect(pr_calls).to be_empty
  end

  it 'retains the requested proposals without reviewing or publishing before an issue probe' do
    Legion::Extensions::Factory.settings[:proposal_only] = true
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item, publication: publication, task_id: 'task-42', output_dir: tmp_dir
    ) { raise 'proposal-only runs may not authorize a delivery' }

    expect(result[:gate_result]).to include(pass: false, status: :unassessed)
    expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("TIMEOUT = 1\n")
    expect(File.read(File.join(tmp_dir, 'generated-1.rb'))).to eq("TIMEOUT = 2\n")
    expect(pr_calls).to be_empty
  end

  it 'rejects a generated file not addressed to the requested target before review' do
    allow(codegen).to receive(:generate).and_wrap_original do |original, **args|
      original.call(**args).merge(target_path: 'lib/wrong.rb')
    end
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item, publication: publication, task_id: 'task-42', output_dir: tmp_dir
    ) { raise 'mismatched targets should not reach review' }

    expect(result[:gate_result][:status]).to eq(:failed)
    expect(pr_calls).to be_empty
  end

  it 'reuses the persisted pull request reference on a later delivery' do
    runner = Legion::Extensions::Factory::Runners::Factory
    first = runner.run_pipeline(work_item: work_item, publication: publication, task_id: 'task-42', output_dir: tmp_dir) { review }
    second = runner.run_pipeline(work_item: work_item, publication: publication, task_id: 'task-42', output_dir: tmp_dir) { review }

    expect(first[:pull_request]).to eq(second[:pull_request])
    expect(pr_calls.size).to eq(1)
  end
  it 'obtains the trusted Validator closure for a task-chain invocation' do
    calls = []
    verification_seen = []
    suite_data = suite
    lint_data = lint
    test_runner = Module.new do
      define_singleton_method(:verify_project) do |worktree_path:|
        calls << worktree_path
        { success: true, rspec: { parsed: suite_data }, rubocop: { parsed: lint_data } }
      end
    end
    closure = review
    quality_gate = Module.new do
      define_singleton_method(:measure) do |verification:, security: nil|
        verification_seen << [verification, security]
        closure
      end
    end
    stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
    stub_const('Legion::Extensions::Validator::Helpers::QualityGate', quality_gate)

    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item.merge(config: { validation: { enabled: true } }), publication: publication, task_id: 'task-42', output_dir: tmp_dir
    )

    expect(verification_seen).to eq([[{ success: true, rspec: { parsed: suite_data }, rubocop: { parsed: lint_data } }, nil]])
    expect(result[:gate_result][:status]).to eq(:passed)
    expect(result[:pull_request]).to include(number: 7)
  end

  it 'keeps the supplied API review closure and does not invoke Validator again' do
    test_runner = Module.new do
      define_singleton_method(:verify_project) { |worktree_path:| { success: true, worktree_path: worktree_path } }
    end
    allow(test_runner).to receive(:verify_project)
    stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
    stub_const('Legion::Extensions::Validator::Helpers::QualityGate', Module.new)

    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item, publication: publication, task_id: 'task-42', output_dir: tmp_dir
    ) { review }

    expect(test_runner).not_to have_received(:verify_project)
    expect(result[:gate_result][:status]).to eq(:passed)
  end
  it 'does not create a pull request when branch creation fails' do
    shell = Legion::Extensions::Exec::Runners::Shell
    allow(shell).to receive(:execute).and_wrap_original do |original, command:, cwd:|
      next { success: false, stderr: 'branch creation failed' } if command == 'git checkout -b factory/issue-42 main'

      original.call(command: command, cwd: cwd)
    end

    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item, publication: publication, task_id: 'task-42', output_dir: tmp_dir
    ) { review }

    expect(result).to include(success: false, status: :delivery_failed)
    expect(result[:gate_result][:status]).to eq(:passed)
    expect(result[:delivery]).to include(reason: :branch_creation_failed)
    saved = Legion::Extensions::Factory::Runners::Factory.pipeline_status(output_dir: tmp_dir)
    expect(saved[:delivery]).to eq(result[:delivery])
    expect(result[:pull_request]).to be_nil
    expect(pr_calls).to be_empty
  end

  it 'keeps ordinary work items local with installed publication and Validator capabilities' do
    stub_const('Legion::Extensions::Validator::Helpers::TestRunner', Module.new)
    stub_const('Legion::Extensions::Validator::Helpers::QualityGate', Module.new)
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(work_item: work_item, output_dir: tmp_dir) { review }

    expect(result).to include(success: true, status: :passed, delivery: { status: :not_requested })
    expect(commands).to be_empty
    expect(pr_calls).to be_empty
    expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("TIMEOUT = 1\n")
  end

  it 'rejects an unsupported destination or an arbitrary remote without Git or PR effects' do
    [{ provider: :other, remote: 'origin' }, { provider: :github, remote: '/new/destination' }].each do |request|
      result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(work_item: work_item, publication: request, output_dir: tmp_dir) { review }
      expect(result).to include(success: false, status: :delivery_failed)
      expect(result[:gate_result][:status]).to eq(:passed)
    end
    expect(commands).to be_empty
    expect(pr_calls).to be_empty
  end

  it 'holds an uncertain push after restart instead of sending it again' do
    allow(shell).to receive(:execute).and_wrap_original do |original, **args|
      next { success: false, error: :timeout } if args[:command] == 'git push origin factory/issue-42'

      original.call(**args)
    end
    runner = Legion::Extensions::Factory::Runners::Factory
    first = runner.run_pipeline(work_item: work_item, publication: publication, output_dir: tmp_dir) { review }
    expect(first).to include(success: false, status: :delivery_unknown)
    expect(first[:gate_result][:status]).to eq(:passed)
    expect(shell).not_to receive(:execute)
    replay = runner.run_pipeline(work_item: work_item, publication: publication, output_dir: tmp_dir) { raise 'no repeated review' }
    expect(replay).to include(success: false, status: :delivery_unknown)
    expect(pr_calls).to be_empty
  end

  it 'cleans an interrupted selected review but preserves a later edit and its original failure' do
    test_runner = Module.new
    test_runner.define_singleton_method(:verify_project) do |worktree_path:|
      File.write(File.join(worktree_path, 'lib/timeout.rb'), "USER_EDIT = true\n")
      raise IOError, 'verification interrupted'
    end
    stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
    stub_const('Legion::Extensions::Validator::Helpers::QualityGate', Module.new)
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item.merge(config: { validation: { enabled: true } }), output_dir: tmp_dir
    )

    expect(result).to include(success: false, error: 'verification interrupted')
    expect(result[:cleanup]).to include(status: :cleanup_conflict, reason: :changed_files)
    expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("USER_EDIT = true\n")
    state = Legion::JSON.load(File.read(File.join(tmp_dir, 'pipeline_state.json')))
    expect(state[:prepared_workspace][:writes].first).to include(before_sha256: Digest::SHA256.hexdigest("TIMEOUT = 1\n"))
    expect(commands).not_to include('git checkout -- lib/timeout.rb', 'git checkout main')
  end

  it 'rejects a configured remote with another push destination before copying or pushing' do
    allow(shell).to receive(:execute).and_wrap_original do |original, **args|
      if args[:command] == 'git remote get-url --push --all origin'
        next { success: true, stdout: "git@github.com:LegionIO/lex-exec.git\ngit@github.com:other/project.git\n" }
      end

      original.call(**args)
    end
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item, publication: publication, output_dir: tmp_dir
    ) { review }

    expect(result).to include(success: false, status: :delivery_failed)
    expect(result[:delivery]).to include(reason: :remote_unavailable)
    expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("TIMEOUT = 1\n")
    expect(commands).not_to include('git push origin factory/issue-42')
    expect(pr_calls).to be_empty
  end
end
