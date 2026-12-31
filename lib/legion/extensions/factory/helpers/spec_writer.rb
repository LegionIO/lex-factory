# frozen_string_literal: true

require 'fileutils'
require 'legion/logging'
require 'legion/extensions/factory/settings'

module Legion
  module Extensions
    module Factory
      module Helpers
        # Renders a work item into the local specification format.
        # The first write wins; later runs reuse the stored specification.
        module SpecWriter
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          SPEC_NAME = 'spec.md'

          extend self

          def resolve_inputs(spec_path:, output_dir:, work_item:, **)
            return { spec_path: spec_path, output_dir: output_dir } if spec_path.is_a?(String) && !spec_path.strip.empty?
            return { spec_path: spec_path, output_dir: output_dir } unless work_item.is_a?(Hash)

            base = output_dir || ::File.join(settings[:output_dir], work_item[:work_item_id].to_s)
            path = write_for_work_item(work_item: work_item, output_dir: base)
            { spec_path: path, output_dir: base }
          end

          def write_for_work_item(work_item:, output_dir:, **)
            path = ::File.join(output_dir, SPEC_NAME)
            return path if ::File.file?(path)

            ::FileUtils.mkdir_p(output_dir)
            ::File.write(path, render(work_item: work_item))
            log.info "operation=factory_spec status=created bytes=#{::File.size(path)}"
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
