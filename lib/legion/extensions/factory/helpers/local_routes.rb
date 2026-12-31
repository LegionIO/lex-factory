# frozen_string_literal: true

module Legion
  module Extensions
    module Factory
      module Helpers
        # Factory paths are local. Keep the route hook out of the runner registry.
        module LocalRoutes
          def skip_routes(**) = public_instance_methods(false)
        end
      end
    end
  end
end
