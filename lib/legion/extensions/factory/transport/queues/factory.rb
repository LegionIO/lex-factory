# frozen_string_literal: true

module Legion
  module Extensions
    module Factory
      module Transport
        module Queues
          class Factory < Legion::Transport::Queue
            def queue_name
              'lex.factory.runners.factory'
            end

            def queue_options
              { durable: true }
            end

            def routing_key
              'lex.factory.runners.factory.#'
            end

            def exchange
              Legion::Extensions::Factory::Transport::Exchanges::Factory
            end
          end
        end
      end
    end
  end
end
