# frozen_string_literal: true

return unless defined?(Legion::Extensions::Actors::Subscription)

module Legion
  module Extensions
    module Factory
      module Actor
        # Consumes factory pipeline tasks from the task chain.
        #
        # Queue: lex.factory.runners.factory
        # Routing key: lex.factory.runners.factory.#
        class Factory < Legion::Extensions::Actors::Subscription
          def runner_function
            'run_pipeline'
          end

          def check_subtask?
            true
          end

          def generate_task?
            false
          end
        end
      end
    end
  end
end
