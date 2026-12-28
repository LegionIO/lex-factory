# frozen_string_literal: true

require 'bundler/setup'
require 'fileutils'
require 'tmpdir'
require 'legion/logging'

ENV['LEGION_DNS_BOOTSTRAP'] = 'false'
Legion::Logging.setup(level: 'fatal', async: false)
require 'legion/extensions/factory'

FileUtils.mkdir_p('tmp')

RSpec.shared_context 'measured validator review' do
  # Matches Validator::Helpers::QualityGate.measure(verification:) for Exec's
  # full RSpec and RuboCop reports. A security scan was not requested.
  let(:suite) { { examples: 4, pending: 1, failures: 0, errors_outside_of_examples: 0, passed: true } }
  let(:lint) { { files: 2, offenses: 0, clean: true } }
  let(:review) do
    {
      success:             true,
      status:              :passed,
      verdict:             'approved',
      checks:              {
        rspec:   { success: true, status: :passed, exit_code: 0, parsed: suite },
        rubocop: { success: true, status: :passed, exit_code: 0, parsed: lint }
      },
      score:               { completeness: 0.75, correctness: 1.0, quality: nil, security: nil, aggregate: 0.875 },
      measured_dimensions: %i[completeness correctness]
    }
  end
end

RSpec.shared_context 'local codegen artifacts' do
  let(:codegen) do
    directory = tmp_dir
    Module.new do
      define_singleton_method(:generate) do |gap:|
        id = "gen_#{gap[:id]}"
        path = File.join(directory, "#{id}.rb")
        File.write(path, "raise 'Factory must never execute generated code'\n")
        { success: true, generation_id: id, tier: :simple, file_path: path }
      end
    end
  end

  before { stub_const('Legion::Extensions::Codegen::Runners::FromGap', codegen) }
end

RSpec.shared_context 'issue checkout fixtures' do
  let(:checkout_root_dir) { Dir.mktmpdir('factory-checkout-', 'tmp') }

  before do
    repo_dir = File.join(checkout_root_dir, 'legion-data')
    data_dir = File.join(repo_dir, 'lib', 'legion', 'data')
    FileUtils.mkdir_p(data_dir)
    File.write(File.join(repo_dir, 'lib', 'legion', 'data.rb'), <<~RUBY)
      # frozen_string_literal: true

      module Legion
        module Data
          def self.connect
            # establish connection
          end

          def self.disconnect
            # close connection
          end
        end
      end
    RUBY
    File.write(File.join(data_dir, 'connection.rb'), <<~RUBY)
      # frozen_string_literal: true

      module Legion
        module Data
          class Connection
            def initialize
              # init
            end
          end
        end
      end
    RUBY
    root = checkout_root_dir
    allow(Legion::Extensions::Factory).to receive(:settings).and_wrap_original do |original, **args|
      original.call(**args).merge(checkout_root: root)
    end
  end

  after { FileUtils.remove_entry(checkout_root_dir) }
end

RSpec.configure do |config|
  config.expect_with :rspec do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end
  config.mock_with :rspec do |mocks|
    mocks.verify_partial_doubles = true
  end
  config.order = :random
end
