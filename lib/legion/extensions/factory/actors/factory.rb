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

          # The runner remains local-only for external API invocation, but its
          # native task-chain subscription must consume internal Task messages.
          def remote_invocable?
            true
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
