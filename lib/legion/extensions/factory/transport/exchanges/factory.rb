# frozen_string_literal: true

module Legion
  module Extensions
    module Factory
      module Transport
        module Exchanges
          class Factory < Legion::Transport::Exchange
            def exchange_name
              'lex.factory'
            end

            def exchange_options
              { type: 'topic', durable: true }
            end
          end
        end
      end
    end
  end
end
