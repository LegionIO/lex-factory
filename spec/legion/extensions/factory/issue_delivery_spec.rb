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
      description:  'Add timeout configuration.',
      repo:         { owner: 'LegionIO', name: 'lex-exec', default_branch: 'main' }
    }
  end
  let(:pr_calls) { [] }
  let(:codegen) do
    directory = tmp_dir
    Module.new do
      define_singleton_method(:generate) do |gap:|
        path = File.join(directory, "generated-#{gap[:id]}.rb")
        File.write(path, "module Generated\nend\n")
        { success: true, generation_id: "gen_#{gap[:id]}", tier: :simple, file_path: path }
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
  let(:exec_surface) do
    branch = 'main'
    shell = Module.new do
      define_singleton_method(:execute) do |command:, cwd:|
        case command
        when 'git status --porcelain'
          { success: true, stdout: '' }
        when 'git branch -v --list factory/issue-42'
          { success: true, stdout: branch == 'factory/issue-42' ? "* #{branch}\n" : '' }
        when 'git branch --show-current'
          { success: true, stdout: "#{branch}\n" }
        when 'git checkout -b factory/issue-42 main'
          branch = 'factory/issue-42'
          { success: true, stdout: '' }
        else
          raise "unexpected git command #{command.inspect} in #{cwd}"
        end
      end
    end
    git = Module.new do
      define_singleton_method(:add) { |path:, files:| { success: true, path: path, files: files } }
      define_singleton_method(:commit) { |path:, message:| { success: true, path: path, message: message } }
      define_singleton_method(:status) { |path:| { success: true, path: path, stdout: '' } }
      define_singleton_method(:push) { |path:, branch:| { success: true, path: path, branch: branch } }
    end
    runners = Module.new
    runners.const_set(:Git, git)
    runners.const_set(:Shell, shell)
    exec = Module.new
    exec.const_set(:Runners, runners)
    exec
  end

  before do
    FileUtils.mkdir_p(workspace)
    stub_const('Legion::Extensions::Codegen::Runners::FromGap', codegen)
    stub_const('Legion::Extensions::Github', github_surface)
    stub_const('Legion::Extensions::Exec', exec_surface)
    allow(Legion::Extensions::Factory).to receive(:settings).and_return(
      Legion::Extensions::Factory.default_settings.merge(checkout_root: checkout_root)
    )
  end

  after { FileUtils.remove_entry(tmp_dir) }

  it 'derives a work-item spec and creates one pull request after a passing gate' do
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item, task_id: 'task-42', output_dir: tmp_dir
    ) { review }

    expect(File.read(File.join(tmp_dir, 'spec.md'))).to include('# Fix sandbox timeout', '- Add timeout configuration.')
    expect(result[:gate_result][:status]).to eq(:passed)
    expect(result[:pull_request]).to include(number: 7, url: 'https://github.com/LegionIO/lex-exec/pull/7')
    expect(pr_calls.size).to eq(1)
  end

  it 'reuses the persisted pull request reference on a later delivery' do
    runner = Legion::Extensions::Factory::Runners::Factory
    first = runner.run_pipeline(work_item: work_item, task_id: 'task-42', output_dir: tmp_dir) { review }
    second = runner.run_pipeline(work_item: work_item, task_id: 'task-42', output_dir: tmp_dir) { review }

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
      work_item: work_item, task_id: 'task-42', output_dir: tmp_dir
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
      work_item: work_item, task_id: 'task-42', output_dir: tmp_dir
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
      work_item: work_item, task_id: 'task-42', output_dir: tmp_dir
    ) { review }

    expect(result[:pull_request]).to be_nil
    expect(pr_calls).to be_empty
  end
end
