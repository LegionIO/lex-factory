# frozen_string_literal: true

require 'legion/extensions/factory/version'
require 'legion/transport'
require 'legion/extensions/factory/settings'
require 'legion/extensions/factory/helpers/spec_parser'
require 'legion/extensions/factory/helpers/spec_writer'
require 'legion/extensions/factory/helpers/checkout_delivery'
require 'legion/extensions/factory/pipeline_runner'
require 'legion/extensions/factory/runners/factory'
require 'legion/extensions/factory/runners/receipt'

require 'legion/extensions/factory/transport/exchanges/factory'
require 'legion/extensions/factory/transport/queues/factory'

require 'legion/extensions/factory/actors/factory'
require 'legion/extensions/factory/actors/receipt'

module Legion
  module Extensions
    module Factory
      extend Legion::Extensions::Core if Legion::Extensions.const_defined?(:Core, false)

      class << self
        def data_required?
          settings[:receipt][:enabled] == true
        end

        def llm_required?
          false
        end

        def remote_invocable?
          false
        end

        def mcp_tools?(**) = false
      end
    end
  end
end
