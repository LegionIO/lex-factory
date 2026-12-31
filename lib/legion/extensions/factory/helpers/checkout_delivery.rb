# frozen_string_literal: true

require 'shellwords'

module Legion
  module Extensions
    module Factory
      module Helpers
        module CheckoutDelivery
          # Deliver into the existing local checkout of the target repository.
          # Never clones, creates worktrees, stashes, or forces: a missing, non-repository,
          # or dirty checkout fails the stage instead of being repaired.
          extend self

          def materialize(repo:, branch:, base:, checkout_root: nil, **)
            root = checkout_root || Legion::Extensions::Factory.settings[:checkout_root]
            unless root.is_a?(String) && ::File.directory?(root)
              return { success: false, reason: :checkout_unavailable, error: 'configure an existing extensions.factory.checkout_root' }
            end

            workspace = ::File.join(root, repo)
            return checkout_missing(workspace: workspace) unless ::File.directory?(workspace)

            status = git(workspace, 'git status --porcelain')
            return checkout_not_repository(workspace: workspace) unless status[:success]
            return checkout_dirty(workspace: workspace, output: status[:stdout]) unless clean?(status[:stdout])

            listing = git(workspace, "git branch -v --list #{Shellwords.shellescape(branch)}")
            return branch_check_failed(listing) unless listing[:success]

            current = git(workspace, 'git branch --show-current')
            return branch_check_failed(current) unless current[:success]

            original_branch = current[:stdout].to_s.strip
            result = ensure_branch(
              workspace: workspace, branch: branch, base: base,
              branches: listing[:stdout].to_s.lines.map(&:strip)
            )
            return result unless result[:success]

            verified = git(workspace, 'git branch --show-current')
            verified_branch = verified[:stdout].to_s.strip
            verified_ok = verified[:success] && verified_branch == branch
            return branch_verification_failed(verified, branch: branch) unless verified_ok

            clean = git(workspace, 'git status --porcelain')
            clean_ok = clean[:success] && clean?(clean[:stdout])
            return checkout_dirty(workspace: workspace, output: clean[:stdout]) unless clean_ok

            { success: true, workspace_path: workspace, branch: branch, original_branch: original_branch }
          end

          # Restore a checkout after a review or gate failure: return the copied files
          # to their recorded state and switch back to the branch the run found.
          def revert(workspace:, files:, branch:, original_branch: nil, **)
            return unless ::File.directory?(workspace)

            copied = Array(files).uniq
            paths = copied.map { |file| Shellwords.shellescape(file) }
            git(workspace, "git checkout -- #{paths.join(' ')}") if paths.any?

            status = git(workspace, 'git status --porcelain')
            return unless status[:success]

            status[:stdout].to_s.lines.each do |line|
              path = line[3..].to_s
              target = ::File.join(workspace, path)
              ::File.delete(target) if copied.include?(path) && ::File.file?(target)
            end

            git(workspace, "git checkout #{Shellwords.shellescape(original_branch)}") if original_branch && original_branch != branch
          end

          private

          def ensure_branch(workspace:, branch:, base:, branches:)
            return { success: true } if branches.include?("* #{branch}")

            command = if branches.empty?
                        "git checkout -b #{Shellwords.shellescape(branch)} #{Shellwords.shellescape(base)}"
                      else
                        "git checkout #{Shellwords.shellescape(branch)}"
                      end
            result = git(workspace, command)
            return { success: true } if result[:success]

            reason = branches.empty? ? :branch_creation_failed : :branch_switch_failed
            { success: false, reason: reason, error: git_error(result) }
          end

          def checkout_missing(workspace:)
            { success: false, reason: :checkout_missing, error: "local checkout missing: #{workspace}" }
          end

          def checkout_not_repository(workspace:)
            {
              success: false, reason: :checkout_not_repository,
              error: "local checkout is not a git repository: #{workspace}"
            }
          end

          def checkout_dirty(workspace:, output:)
            { success: false, reason: :checkout_dirty, error: dirty_error(workspace, output) }
          end

          def branch_check_failed(result)
            { success: false, reason: :branch_check_failed, error: git_error(result) }
          end

          def branch_verification_failed(result, branch:)
            error = result[:success] ? "current branch is not #{branch}" : git_error(result)
            { success: false, reason: :branch_verification_failed, error: error }
          end

          def git(workspace, command)
            result = Legion::Extensions::Exec::Runners::Shell.execute(command: command, cwd: workspace)
            result.is_a?(Hash) ? result : { success: false, error: :shell_unavailable }
          end

          def clean?(output)
            output.to_s.lines.none? { |line| !line.strip.empty? }
          end

          def dirty_error(workspace, output)
            count = output.to_s.lines.count { |line| !line.strip.empty? }
            "local checkout is dirty (#{count} changed path(s)): #{workspace}"
          end

          def git_error(result)
            stderr = result[:stderr].to_s.strip
            return stderr unless stderr.empty?

            error = result[:error].to_s.strip
            error.empty? ? 'git command failed' : error
          end
        end
      end
    end
  end
end
