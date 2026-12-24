# frozen_string_literal: true

require 'legion/extensions/factory/version'
require 'legion/extensions/factory/settings'
require 'legion/extensions/factory/helpers/spec_parser'
require 'legion/extensions/factory/helpers/quality_gate'
require 'legion/extensions/factory/pipeline_runner'
require 'legion/extensions/factory/runners/factory'

module Legion
  module Extensions
    module Factory
      extend Legion::Extensions::Core if Legion::Extensions.const_defined?(:Core, false)

      class << self
        def data_required?
          false
        end

        def llm_required?
          true
        end

        def remote_invocable?
          false
        end

        def mcp_tools?(**) = false
      end
    end
  end
end
