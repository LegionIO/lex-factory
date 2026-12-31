# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/factory/helpers/checkout_delivery'

RSpec.describe Legion::Extensions::Factory::Helpers::CheckoutDelivery do
  include_context 'native checkout observations'
  let(:root) { File.realpath(Dir.mktmpdir('factory-checkout-', 'tmp')) }
  let(:workspace) { File.join(root, 'lex-exec') }
  let(:branch) { 'factory/issue-42' }
  let(:commands) { [] }
  let(:current_branch) { 'main' }
  let(:branch_exists) { false }
  let(:shell) do
    command_log = commands
    observation = method(:checkout_observation)
    branch_name = branch
    current = current_branch
    exists = branch_exists
    Module.new do
      define_singleton_method(:execute) do |command:, cwd:, **|
        command_log << command
        result = observation.call(command: command, cwd: cwd, head: 'a' * 40, branch: current)
        next result if result

        case command
        when 'git status --porcelain'
          { success: true, truncated: false, stdout: '' }
        when "git branch -v --list #{branch_name}"
          { success: true, truncated: false, stdout: exists ? "  #{branch_name}\n" : '' }
        when 'git branch --show-current'
          { success: true, truncated: false, stdout: "#{current}\n" }
        when "git checkout -b #{branch_name} #{'a' * 40}"
          current = branch_name
          exists = true
          { success: true, truncated: false, stdout: '' }
        when 'git checkout main'
          current = 'main'
          { success: true, truncated: false, stdout: '' }
        when "git checkout #{branch_name}"
          current = branch_name
          { success: true, truncated: false, stdout: '' }
        else
          raise "unexpected command #{command.inspect} in #{cwd}"
        end
      end
    end
  end

  before do
    FileUtils.mkdir_p(File.join(workspace, '.git'))
    stub_const('Legion::Extensions::Exec::Runners::Shell', shell)
  end

  after { FileUtils.remove_entry(root) }

  it 'resolves a clean checkout, creates the work branch, and verifies it' do
    result = described_class.materialize(repo: 'lex-exec', branch: branch, base: 'main', checkout_root: root)

    expect(result).to include(success: true, workspace_path: workspace, branch: branch, original_branch: 'main')
    expect(commands).to include("git checkout -b #{branch} #{'a' * 40}", 'git branch --show-current')
  end

  context 'with an existing branch' do
    let(:branch_exists) { true }

    it 'reuses an existing branch without creating it again' do
      result = described_class.materialize(repo: 'lex-exec', branch: branch, base: 'main', checkout_root: root)

      expect(result[:success]).to be true
      expect(commands).to include("git checkout #{branch}")
      expect(commands).not_to include("git checkout -b #{branch} #{'a' * 40}")
    end
  end

  it 'fails clearly when the checkout is dirty' do
    allow(shell).to receive(:execute).and_wrap_original do |original, command:, cwd:|
      next { success: true, stdout: " M lib/file.rb\n?? tmp.txt\n" } if command == 'git status --porcelain'

      original.call(command: command, cwd: cwd)
    end

    result = described_class.materialize(repo: 'lex-exec', branch: branch, base: 'main', checkout_root: root)

    expect(result).to include(success: false, reason: :checkout_dirty)
    expect(result[:error]).to include('2 changed path(s)')
  end

  it 'fails when the checkout is missing' do
    result = described_class.materialize(repo: 'missing', branch: branch, base: 'main', checkout_root: root)

    expect(result).to include(success: false, reason: :checkout_missing)
  end

  it 'holds an unconfigured or unavailable checkout root before invoking Git' do
    [nil, '', File.join(root, 'missing')].each do |checkout_root|
      result = described_class.materialize(repo: 'lex-exec', branch: branch, base: 'main', checkout_root: checkout_root, task_id: 'task-42')

      expect(result).to include(success: false, reason: :checkout_unavailable)
    end
    expect(commands).to be_empty
  end

  it 'fails when the target is not a git repository' do
    allow(shell).to receive(:execute).and_wrap_original do |original, command:, cwd:|
      next { success: false, stderr: 'not a git repository' } if command == 'git status --porcelain'

      original.call(command: command, cwd: cwd)
    end

    result = described_class.materialize(repo: 'lex-exec', branch: branch, base: 'main', checkout_root: root)

    expect(result).to include(success: false, reason: :checkout_not_repository)
  end

  it 'fails when branch creation fails' do
    allow(shell).to receive(:execute).and_wrap_original do |original, command:, cwd:|
      next { success: false, stderr: 'branch creation failed' } if command == "git checkout -b #{branch} #{'a' * 40}"

      original.call(command: command, cwd: cwd)
    end

    result = described_class.materialize(repo: 'lex-exec', branch: branch, base: 'main', checkout_root: root)

    expect(result).to include(success: false, reason: :branch_creation_failed, error: 'branch creation failed')
  end

  it 'fails when the created branch cannot be verified' do
    allow(shell).to receive(:execute).and_wrap_original do |original, command:, cwd:|
      next { success: true, truncated: false, stdout: "main\n" } if command == 'git branch --show-current'

      original.call(command: command, cwd: cwd)
    end

    result = described_class.materialize(repo: 'lex-exec', branch: branch, base: 'main', checkout_root: root)

    expect(result).to include(success: false, reason: :branch_verification_failed)
  end

  it 'restores unchanged owned bytes and modes and removes only owned new files' do
    prepared = described_class.materialize(repo: 'lex-exec', branch: branch, base: 'main', checkout_root: root)
    FileUtils.mkdir_p(File.join(workspace, 'lib'))
    original = File.join(workspace, 'lib/original.rb')
    File.write(original, "ORIGINAL = true\n")
    File.chmod(0o640, original)
    candidate = File.join(root, 'candidate.rb')
    File.write(candidate, "CANDIDATE = true\n")
    runner = Legion::Extensions::Factory::PipelineRunner.new(spec_path: '', output_dir: root)
    runner.send(:remember_workspace, prepared: prepared)
    runner.send(:copy_artifacts, workspace: workspace, artifacts: [
                  { file_path: candidate, sha256: Digest::SHA256.file(candidate).hexdigest, target_path: 'lib/original.rb' }, { file_path: candidate, sha256: Digest::SHA256.file(candidate).hexdigest, target_path: 'lib/new.rb' }
                ])

    expect(runner.send(:cleanup_prepared_workspace)).to include(success: true, status: :restored)
    expect(File.read(original)).to eq("ORIGINAL = true\n")
    expect(File.stat(original).mode & 0o7777).to eq(0o640)
    expect(File).not_to exist(File.join(workspace, 'lib/new.rb'))
    expect(commands).to include('git checkout main')
    expect(commands).not_to include('git checkout -- lib/original.rb lib/new.rb')
  end

  it 'holds filename-only cleanup without changing a file or branch' do
    target = File.join(workspace, 'original.rb')
    File.write(target, "USER_EDIT = true\n")
    result = described_class.revert(workspace: workspace, files: ['original.rb'], branch: branch, original_branch: 'main')

    expect(result).to include(success: false, status: :cleanup_conflict, reason: :missing_write_receipt)
    expect(File.read(target)).to eq("USER_EDIT = true\n")
    expect(commands).to be_empty
  end
end
