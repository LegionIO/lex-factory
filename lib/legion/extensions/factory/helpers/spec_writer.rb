# frozen_string_literal: true

require 'fileutils'

module Legion
  module Extensions
    module Factory
      module Helpers
        # Renders a work item into the local specification format.
        # The first write wins; later runs reuse the stored specification.
        module SpecWriter
          SPEC_NAME = 'spec.md'

          module_function

          def write_for_work_item(work_item:, output_dir:, **)
            path = ::File.join(output_dir, SPEC_NAME)
            return path if ::File.file?(path)

            ::FileUtils.mkdir_p(output_dir)
            ::File.write(path, render(work_item: work_item))
            path
          end

          def render(work_item:, **)
            title = work_item[:title].to_s.strip
            requirements = requirement_lines(description: work_item[:description], fallback: title)

            lines = ["# #{title}", '', '## Requirements']
            lines += requirements.map { |line| "- #{line}" }
            "#{lines.join("\n")}\n"
          end

          def requirement_lines(description:, fallback:, **)
            lines = description.to_s.lines.map { |line| line.strip.sub(/\A[-*]\s+/, '') }.reject(&:empty?)
            lines.empty? ? [fallback] : lines
          end
        end
      end
    end
  end
end
