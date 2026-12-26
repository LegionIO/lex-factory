# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Factory issue delivery' do
  include_context 'measured validator review'

  let(:tmp_dir) { Dir.mktmpdir('factory-delivery-', 'tmp') }
  let(:workspace) { File.join(tmp_dir, 'workspace') }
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
    workspace_path = workspace
    materializer = Module.new do
      define_singleton_method(:materialize) do |work_item:, credential_provider:| # rubocop:disable Lint/UnusedBlockArgument
        FileUtils.mkdir_p(workspace_path)
        { success: true, workspace_path: workspace_path, branch: work_item[:branch], repo_path: workspace_path }
      end
    end
    git = Module.new do
      define_singleton_method(:add) { |path:, files:| { success: true, path: path, files: files } }
      define_singleton_method(:commit) { |path:, message:| { success: true, path: path, message: message } }
      define_singleton_method(:push) { |path:, branch:| { success: true, path: path, branch: branch } }
    end
    helpers = Module.new
    helpers.const_set(:RepoMaterializer, materializer)
    runners = Module.new
    runners.const_set(:Git, git)
    exec = Module.new
    exec.const_set(:Helpers, helpers)
    exec.const_set(:Runners, runners)
    exec
  end

  before do
    stub_const('Legion::Extensions::Codegen::Runners::FromGap', codegen)
    stub_const('Legion::Extensions::Github', github_surface)
    stub_const('Legion::Extensions::Exec', exec_surface)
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
end
