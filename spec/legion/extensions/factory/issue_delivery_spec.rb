# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Factory issue delivery' do
  include_context 'measured validator review'
  include_context 'native checkout observations'

  let(:tmp_dir) { File.realpath(Dir.mktmpdir('factory-delivery-', 'tmp')) }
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
  let(:project_sources) { { 'lib/timeout.rb' => "TIMEOUT = 1\n" } }
  let(:codegen) do
    directory = tmp_dir
    Module.new do
      define_singleton_method(:generate) do |gap:, **|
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
    head = 'a' * 40
    command_log = commands
    observation = method(:checkout_observation)
    sources = project_sources
    Module.new do
      define_singleton_method(:execute) do |command:, cwd:, **|
        command_log << command
        result = observation.call(command: command, cwd: cwd, head: head, branch: branch, sources: sources)
        next result if result

        case command
        when 'git status --porcelain', 'git add lib/timeout.rb', 'git add -- lib/timeout.rb', 'git push origin factory/issue-42'
          { success: true, truncated: false, stdout: '' }
        when 'git branch -v --list factory/issue-42'
          { success: true, truncated: false, stdout: branch == 'factory/issue-42' ? "* #{branch}\n" : '' }
        when 'git branch --show-current'
          { success: true, truncated: false, stdout: "#{branch}\n" }
        when /\Agit commit -m /
          head = 'b' * 40
          { success: true, truncated: false, stdout: '' }
        when "git checkout -b factory/issue-42 #{'a' * 40}"
          branch = 'factory/issue-42'
          { success: true, truncated: false, stdout: '' }
        when 'git checkout main'
          branch = 'main'
          { success: true, truncated: false, stdout: '' }
        when 'git remote get-url --push --all origin'
          { success: true, truncated: false, stdout: "git@github.com:LegionIO/lex-exec.git\n" }
        when 'git diff -- lib/timeout.rb'
          { success: true, truncated: false, stdout: File.read(File.join(cwd, 'lib/timeout.rb')) == "TIMEOUT = 2\n" ? 'diff' : '' }
        else
          raise "unexpected git command #{command.inspect} in #{cwd}"
        end
      end
    end
  end

  before do
    FileUtils.mkdir_p(File.join(workspace, 'lib'))
    FileUtils.mkdir_p(File.join(workspace, '.git'))
    project_sources.each { |path, bytes| File.write(File.join(workspace, path), bytes) }
    stub_const('Legion::Extensions::Codegen::Runners::FromGap', codegen)
    stub_const('Legion::Extensions::Github', github_surface)
    stub_const('Legion::Extensions::Exec', Module.new)
    stub_const('Legion::Extensions::Exec::Runners', Module.new)
    stub_const('Legion::Extensions::Exec::Runners::Shell', shell)
    exec_path = Gem.loaded_specs.fetch('lex-exec').full_gem_path
    load File.join(exec_path, 'lib/legion/extensions/exec/helpers/result_parser.rb')
    load File.join(exec_path, 'lib/legion/extensions/exec/runners/git.rb')
  end

  around do |example|
    Legion::Settings.with_overlay(extensions: { factory: { checkout_root: checkout_root } }) { example.run }
  end

  after { FileUtils.remove_entry(tmp_dir) }

  it 'records an unavailable checkout before calling Codegen or Git' do
    expect(codegen).not_to receive(:generate)
    expect(Legion::Extensions::Exec::Runners::Shell).not_to receive(:execute)

    result = Legion::Settings.with_overlay(extensions: { factory: { checkout_root: nil } }) do
      Legion::Extensions::Factory::Runners::Factory.run_pipeline(work_item: work_item, output_dir: tmp_dir)
    end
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
    result = Legion::Settings.with_overlay(extensions: { factory: { proposal_only: true } }) do
      Legion::Extensions::Factory::Runners::Factory.run_pipeline(
        work_item: work_item, publication: publication, task_id: 'task-42', output_dir: tmp_dir
      ) { raise 'proposal-only runs may not authorize a delivery' }
    end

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
  it 'uses selected native verification without requesting scoring or independent approval' do
    calls = []
    native_verification = verification
    test_runner = Module.new do
      define_singleton_method(:verify_project) do |worktree_path:, **|
        calls << worktree_path
        native_verification
      end
    end
    quality_gate = Module.new do
      define_singleton_method(:measure) { |**| raise 'verification does not request scoring or review' }
    end
    stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
    stub_const('Legion::Extensions::Validator::Helpers::QualityGate', quality_gate)

    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item.merge(config: { validation: { enabled: true } }), publication: publication, task_id: 'task-42', output_dir: tmp_dir
    )

    expect(calls).to eq([workspace])
    expect(result[:gate_result][:status]).to eq(:passed)
    expect(result[:pull_request]).to include(number: 7)
  end

  it 'completes unassessed ordinary artifacts without selecting verification or publication' do
    test_runner = Module.new
    test_runner.define_singleton_method(:verify_project) { |**| raise 'unrequested project execution' }
    stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(work_item: work_item, task_id: 'ordinary', output_dir: tmp_dir)

    expect(result).to include(success: true, status: :completed, delivery: { status: :not_requested })
    expect(result[:gate_result]).to include(pass: false, status: :unassessed, aggregate: nil)
    expect(commands.grep(/\Agit (?:checkout|add|commit|push) /)).to be_empty
    expect(pr_calls).to be_empty
    expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("TIMEOUT = 1\n")
  end

  it 'keeps explicit publication separate from unrequested assessment' do
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item, publication: publication, output_dir: tmp_dir
    )
    expect(result).to include(success: true, status: :completed, delivery: include(status: :created))
    expect(result[:gate_result]).to include(pass: false, status: :unassessed, aggregate: nil)
    expect(commands).to include('git push origin factory/issue-42')
    expect(pr_calls.size).to eq(1)
  end

  %i[rspec_failed rubocop_failed rspec_missing rubocop_missing unknown].each do |outcome|
    it "withholds selected #{outcome} verification and retains its requirement on retry" do
      native_verification = verification
      case outcome
      when :rspec_failed
        native_verification[:success] = false
        native_verification[:rspec].merge!(success: false, exit_code: 1,
                                           parsed: suite.merge(failures: 1, passed: false))
        native_verification.delete(:rubocop)
      when :rubocop_failed
        native_verification[:success] = false
        native_verification[:rubocop].merge!(success: false, exit_code: 1, parsed: lint.merge(offenses: 1, clean: false))
      when :rspec_missing then native_verification.delete(:rspec)
      when :rubocop_missing then native_verification.delete(:rubocop)
      when :unknown then native_verification = { success: false, error: :unavailable }
      end
      test_runner = Module.new
      test_runner.define_singleton_method(:verify_project) { |**| native_verification }
      stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
      result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
        work_item: work_item.merge(config: { validation: { enabled: true } }), publication: publication, output_dir: tmp_dir
      )
      expect(result[:success]).to be(false)
      expect(result[:gate_result][:status]).to eq(outcome.to_s.end_with?('failed') ? :failed : :unassessed)
      expect(result[:delivery]).to include(status: :blocked)
      expect(commands.grep(/\Agit (?:add|commit|push) /)).to be_empty
      expect(pr_calls).to be_empty
      expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("TIMEOUT = 1\n")
      retry_result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(output_dir: tmp_dir, spec_path: File.join(tmp_dir, 'spec.md'))
      expect(retry_result).to include(success: false)
    end
  end

  it 'does not omit a selected security scan when its optional public method is unavailable' do
    test_runner = Module.new
    test_runner.define_singleton_method(:verify_project) { |**| raise 'all selected methods must be available first' }
    stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item.merge(config: { validation: { enabled: true, security_scan: true } }), publication: publication, output_dir: tmp_dir
    )
    expect(result).to include(success: false)
    expect(result[:gate_result]).to include(status: :unassessed, reason: :missing_checks)
    expect(commands.grep(/\Agit (?:checkout|add|commit|push) /)).to be_empty
    expect(pr_calls).to be_empty
  end

  it 'keeps an invoked but missing selected security result unassessed' do
    native_verification = verification
    test_runner = Module.new
    test_runner.define_singleton_method(:verify_project) { |**| native_verification }
    test_runner.define_singleton_method(:run_security_scan) { |**| nil }
    stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item.merge(config: { validation: { enabled: true, security_scan: true } }), publication: publication, output_dir: tmp_dir
    )
    expect(result).to include(success: false)
    expect(result[:gate_result]).to include(status: :unassessed, reason: :missing_checks)
    expect(commands.grep(/\Agit (?:add|commit|push) /)).to be_empty
    expect(pr_calls).to be_empty
    expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("TIMEOUT = 1\n")
  end

  [true, false].each do |clean|
    it "honors selected native security scan clean=#{clean} without requiring a review" do
      native_verification = verification
      scan = { success: clean, status: clean ? :passed : :failed, clean: clean, files_scanned: 1,
               findings: clean ? [] : [{ path: 'lib/timeout.rb', line: 1, pattern: 'controlled' }] }
      test_runner = Module.new
      test_runner.define_singleton_method(:verify_project) { |**| native_verification }
      test_runner.define_singleton_method(:run_security_scan) { |**| scan }
      stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
      result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
        work_item: work_item.merge(config: { validation: { enabled: true, security_scan: true } }), output_dir: tmp_dir
      )
      expect(result[:success]).to be(clean)
      expect(result[:gate_result]).to include(pass: clean, status: clean ? :passed : :failed)
      expect(result[:gate_result][:scores][:security]).to eq(clean ? 1.0 : 0.0)
      expect(commands.grep(/\Agit (?:add|commit|push) /)).to be_empty
      expect(pr_calls).to be_empty
      expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("TIMEOUT = 1\n")
    end
  end

  it 'retains a proposal-only publication hold without inventing a selected quality check' do
    result = Legion::Settings.with_overlay(extensions: { factory: { proposal_only: true } }) do
      Legion::Extensions::Factory::Runners::Factory.run_pipeline(work_item: work_item, publication: publication, output_dir: tmp_dir)
    end
    expect(result).to include(success: false, status: :unassessed, delivery: include(status: :blocked))
    expect(commands.grep(/\Agit (?:checkout|add|commit|push) /)).to be_empty
    expect(pr_calls).to be_empty
  end

  it 'keeps the supplied API review closure and does not invoke Validator again' do
    test_runner = Module.new do
      define_singleton_method(:verify_project) { |worktree_path:, **| { success: true, worktree_path: worktree_path } }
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
      next { success: false, stderr: 'branch creation failed' } if command == "git checkout -b factory/issue-42 #{'a' * 40}"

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
    expect(commands.grep(/\Agit (?:checkout|add|commit|push) /)).to be_empty
    expect(pr_calls).to be_empty
    expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("TIMEOUT = 1\n")
  end

  it 'rejects an unsupported destination or an arbitrary remote without Git or PR effects' do
    [{ provider: :other, remote: 'origin' }, { provider: :github, remote: '/new/destination' }].each do |request|
      result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(work_item: work_item, publication: request, output_dir: tmp_dir) { review }
      expect(result).to include(success: false, status: :delivery_failed)
      expect(result[:gate_result][:status]).to eq(:passed)
    end
    expect(commands.grep(/\Agit (?:checkout|add|commit|push) /)).to be_empty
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
    test_runner.define_singleton_method(:verify_project) do |worktree_path:, **|
      File.write(File.join(worktree_path, 'lib/timeout.rb'), "USER_EDIT = true\n")
      raise IOError, 'verification interrupted'
    end
    stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
    quality_gate = Module.new
    quality_gate.define_singleton_method(:measure) { |**| raise 'measurement must not run after an interrupted verifier' }
    stub_const('Legion::Extensions::Validator::Helpers::QualityGate', quality_gate)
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
        next { success: true, truncated: false, stdout: "git@github.com:LegionIO/lex-exec.git\ngit@github.com:other/project.git\n" }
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

  it 'holds a wrong top-level, moved base or changed source before mutation and on retry' do
    runner = Legion::Extensions::Factory::Runners::Factory
    drift = nil
    changed = false
    allow(shell).to receive(:execute).and_wrap_original do |original, **args|
      query = Shellwords.split(args[:command])
      next { success: true, truncated: false, stdout: File.dirname(workspace) } if changed && drift == :top_level && query == %w[git rev-parse --show-toplevel]
      next { success: true, truncated: false, stdout: 'c' * 40 } if changed && drift == :base && query.last == 'main^{commit}'

      original.call(**args)
    end
    %i[top_level base source].each do |scenario|
      drift = scenario
      changed = false
      output = File.join(tmp_dir, drift.to_s)
      result = runner.run_pipeline(work_item: work_item, publication: publication, output_dir: output) do
        changed = true
        File.write(File.join(workspace, 'lib/timeout.rb'), "USER_EDIT = true\n") if drift == :source
        review
      end
      expect(result).to include(success: false, status: :delivery_failed)
      expect(result[:delivery]).to include(reason: :checkout_identity_changed)
      expected = drift == :source ? "USER_EDIT = true\n" : "TIMEOUT = 1\n"
      expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq(expected)
      expect(runner.run_pipeline(work_item: work_item, publication: publication, output_dir: output) { review }[:success]).to be(false)
      expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq(expected)
    end
    expect(commands.grep(/\Agit (?:checkout|add|commit|push) /)).to be_empty
    expect(pr_calls).to be_empty
  end

  it 'rejects a same-suffix non-GitHub remote before materialization' do
    allow(shell).to receive(:execute).and_wrap_original do |original, **args|
      if args[:command] == 'git remote get-url --push --all origin'
        next { success: true, truncated: false, stdout: 'ssh://git@other.example/LegionIO/lex-exec.git' }
      end

      original.call(**args)
    end
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(work_item: work_item, publication: publication, output_dir: tmp_dir) { review }
    expect(result).to include(success: false, status: :delivery_failed)
    expect(result[:delivery]).to include(reason: :remote_unavailable)
    expect(commands.grep(/\Agit (?:checkout|add|commit|push) /)).to be_empty
    expect(pr_calls).to be_empty
  end

  it 'holds a prepared checkout changed by review before staging and preserves the conflicting bytes' do
    native_verification = verification
    test_runner = Module.new
    test_runner.define_singleton_method(:verify_project) do |worktree_path:, **|
      File.write(File.join(worktree_path, 'lib/timeout.rb'), "USER_EDIT = true\n")
      native_verification
    end
    closure = review
    quality_gate = Module.new
    quality_gate.define_singleton_method(:measure) { |**| closure }
    stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
    stub_const('Legion::Extensions::Validator::Helpers::QualityGate', quality_gate)
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item.merge(config: { validation: { enabled: true } }), publication: publication, output_dir: tmp_dir
    )

    expect(result[:success]).to be(false)
    expect(result[:gate_result][:status]).to eq(:passed)
    expect(result[:cleanup]).to include(status: :cleanup_conflict)
    expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("USER_EDIT = true\n")
    expect(commands.grep(/\Agit (?:add|commit|push) /)).to be_empty
    expect(pr_calls).to be_empty
  end

  %i[specification work_item].each do |changed_input|
    it "refuses changed #{changed_input} input before checkout effects" do
      result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
        work_item: work_item, publication: publication, output_dir: tmp_dir
      ) do
        if changed_input == :specification
          File.write(File.join(tmp_dir, 'spec.md'), "# Changed request\n## Requirements\n- Different task\n")
        else
          work_item[:title] = 'Changed request'
        end
        review
      end
      expect(result).to include(success: false, status: :delivery_failed)
      expect(result[:delivery]).to include(reason: :source_identity_unverified)
      expect(File.read(File.join(workspace, 'lib/timeout.rb'))).to eq("TIMEOUT = 1\n")
      expect(commands.grep(/\Agit (?:checkout|add|commit|push) /)).to be_empty
      expect(pr_calls).to be_empty
    end
  end

  it 'keeps an old proposal without verified source identity from entering checkout effects' do
    runner = Legion::Extensions::Factory::Runners::Factory
    runner.run_pipeline(work_item: work_item, output_dir: tmp_dir) { review }
    path = File.join(tmp_dir, 'pipeline_state.json')
    state = Legion::JSON.load(File.read(path))
    state.delete(:source_identity)
    File.write(path, Legion::JSON.dump(state))
    commands.clear
    expect(codegen).not_to receive(:generate)

    result = runner.run_pipeline(work_item: work_item, publication: publication, output_dir: tmp_dir) { review }
    expect(result).to include(success: false, status: :delivery_failed)
    expect(result[:delivery]).to include(reason: :source_identity_unverified)
    expect(commands).to be_empty
    expect(pr_calls).to be_empty
  end

  it 'holds an unexpected committed path without pushing or discarding unrelated bytes' do
    unrelated = File.join(workspace, 'lib/unrelated.rb')
    File.write(unrelated, "USER_WORK = true\n")
    allow(shell).to receive(:execute).and_wrap_original do |original, **args|
      if Shellwords.split(args[:command]).first(4) == %w[git diff --name-only --no-renames]
        next { success: true, truncated: false, stdout: "lib/timeout.rb\nlib/unrelated.rb\n" }
      end

      original.call(**args)
    end
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(work_item: work_item, publication: publication, output_dir: tmp_dir) { review }

    expect(result).to include(success: false, status: :delivery_unknown)
    expect(result[:delivery]).to include(reason: :checkout_changed)
    expect(File.read(unrelated)).to eq("USER_WORK = true\n")
    expect(commands).not_to include('git push origin factory/issue-42')
    expect(pr_calls).to be_empty
  end

  %i[before_copy after_copy destination_edit].each do |phase|
    it "refuses #{phase} drift without replacing the reviewed digest or losing unrelated edits" do
      target = File.join(workspace, 'lib/timeout.rb')
      generated = File.join(tmp_dir, 'generated-1.rb')
      unrelated = File.join(workspace, 'lib/unrelated.rb')
      File.write(unrelated, "USER_WORK = true\n")
      frozen_digest = Digest::SHA256.hexdigest("TIMEOUT = 2\n")
      receipts = []
      reviewed = false
      altered = false
      allow(shell).to receive(:execute).and_wrap_original do |original, **args|
        if phase == :before_copy && reviewed && !altered && args[:command] == 'git remote get-url --push --all origin'
          File.write(generated, "TIMEOUT = 99\n")
          altered = true
        end
        next { success: true, truncated: false, stdout: 'diff' } if args[:command] == 'git diff -- lib/timeout.rb'

        original.call(**args)
      end
      allow(FileUtils).to receive(:cp).and_wrap_original do |original, *args, **kwargs|
        result = original.call(*args, **kwargs)
        if args.first == generated
          state = Legion::JSON.load(File.read(File.join(tmp_dir, 'pipeline_state.json')))
          receipts << state[:prepared_workspace][:writes].first[:written_sha256]
          File.write(generated, "TIMEOUT = 99\n") if phase == :after_copy
          File.write(target, "LATER_USER_EDIT = true\n") if phase == :destination_edit
        end
        result
      end
      result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
        work_item: work_item, publication: publication, output_dir: tmp_dir
      ) do
        reviewed = true
        review
      end

      expect(result[:success]).to be(false)
      expect(result[:gate_result][:status]).to eq(:passed)
      expect(result[:delivery]).to include(status: :failed, error: 'artifact_changed')
      expected = phase == :destination_edit ? "LATER_USER_EDIT = true\n" : "TIMEOUT = 1\n"
      expect(File.read(target)).to eq(expected)
      expect(File.read(unrelated)).to eq("USER_WORK = true\n")
      expect(receipts).to eq(phase == :before_copy ? [] : [frozen_digest])
      expect(commands.grep(/\Agit (?:add|commit|push) /)).to be_empty
      expect(pr_calls).to be_empty
    end
  end

  %i[all_no_op mixed].each do |batch|
    it "rejects a #{batch} publication batch before review or checkout while retaining local-only use" do
      request = work_item
      if batch == :mixed
        project_sources['lib/unchanged.rb'] = "UNCHANGED = true\n"
        File.write(File.join(workspace, 'lib/unchanged.rb'), project_sources['lib/unchanged.rb'])
        request = work_item.merge(description: 'Edit `lib/timeout.rb` and `lib/unchanged.rb`.')
      else
        allow(codegen).to receive(:generate).and_wrap_original do |original, gap:|
          result = original.call(gap: gap)
          File.write(result[:file_path], gap[:target_sources].first[:source])
          result
        end
      end
      runner = Legion::Extensions::Factory::Runners::Factory
      result = runner.run_pipeline(work_item: request, publication: publication, output_dir: tmp_dir) { raise 'no-op preflight must precede review' }

      expect(result).to include(success: false, status: :delivery_failed)
      expect(result[:delivery]).to include(reason: :target_not_changed)
      project_sources.each { |path, bytes| expect(File.read(File.join(workspace, path))).to eq(bytes) }
      expect(commands.grep(/\Agit (?:checkout|add|commit|push) /)).to be_empty
      expect(pr_calls).to be_empty
      local = runner.run_pipeline(work_item: request, output_dir: tmp_dir) { review }
      expect(local).to include(success: true, delivery: { status: :not_requested })
    end
  end

  it 'keeps the released missing-method Validator shape unassessed without checkout effects' do
    # Published 0.1.0 defines these modules but neither required measured method.
    stub_const('Legion::Extensions::Validator::Helpers::TestRunner', Module.new)
    stub_const('Legion::Extensions::Validator::Helpers::QualityGate', Module.new)
    result = Legion::Extensions::Factory::Runners::Factory.run_pipeline(
      work_item: work_item.merge(config: { validation: { enabled: true } }), task_id: 'legacy-validator', output_dir: tmp_dir
    )

    expect(result).to include(success: false, status: 'task.skipped')
    expect(result[:gate_result]).to include(status: :unassessed, reason: :missing_checks)
    expect(commands.grep(/\Agit (?:checkout|add|commit|push) /)).to be_empty
    expect(pr_calls).to be_empty
  end

  [RuntimeError, NoMethodError].each do |error_class|
    it "preserves #{error_class} raised inside an available Validator method" do
      test_runner = Module.new
      test_runner.define_singleton_method(:verify_project) { |**| raise error_class, 'available validator failed' }
      quality_gate = Module.new
      quality_gate.define_singleton_method(:measure) { |**| raise 'measurement must not run after a verifier error' }
      stub_const('Legion::Extensions::Validator::Helpers::TestRunner', test_runner)
      stub_const('Legion::Extensions::Validator::Helpers::QualityGate', quality_gate)

      expect do
        Legion::Extensions::Factory::Runners::Factory.run_pipeline(
          work_item: work_item.merge(config: { validation: { enabled: true } }), output_dir: tmp_dir
        )
      end.to raise_error(error_class, 'available validator failed')
      expect(commands.grep(/\Agit (?:add|commit|push) /)).to be_empty
      expect(pr_calls).to be_empty
    end
  end
end
