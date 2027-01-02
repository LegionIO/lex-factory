# frozen_string_literal: true

return unless defined?(Legion::Extensions::Actors::Subscription)

# Literal actor: the extension disables automatic subscriptions.
module Legion
  module Extensions
    module Factory
      module Actor
        class Receipt < Legion::Extensions::Actors::Subscription
          extend Legion::Settings::Helper

          # Base#enabled? reads this native class setting at each check.
          def self.enabled(**)
            settings[:receipt][:enabled] == true
          end

          def generate_task?(**)
            false
          end

          def check_subtask?(**)
            true
          end
        end
      end
    end
  end
end
