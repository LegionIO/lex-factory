# frozen_string_literal: true

require 'legion/settings'
require 'legion/extensions/factory/helpers/constants'

module Legion
  module Extensions
    module Factory
      extend Legion::Settings::Helper

      def self.default_settings(**)
        {
          output_dir:             Legion::Extensions::Factory::Helpers::Constants::DEFAULT_OUTPUT_DIR,
          score_weights:          Legion::Extensions::Factory::Helpers::Constants::SCORE_WEIGHTS,
          satisfaction_threshold: Legion::Extensions::Factory::Helpers::Constants::DEFAULT_SATISFACTION_THRESHOLD,
          max_retries_per_stage:  Legion::Extensions::Factory::Helpers::Constants::DEFAULT_MAX_RETRIES,
          proposal_only:          false,
          checkout_root:          nil,
          manifest_dir:           nil,
          receipt:                { enabled: false },
          runners:                { receipt: { remote_invocable: true } },
          codegen_chat:           {}
        }
      end
    end
  end
end

# The standalone client can load the gate before host discovery.
Legion::Settings.get.load_module_settings(extensions: { factory: Legion::Extensions::Factory.default_settings })
