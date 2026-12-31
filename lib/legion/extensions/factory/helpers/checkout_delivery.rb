# frozen_string_literal: true

require 'digest'
require 'shellwords'
require 'legion/logging'

module Legion
  module Extensions
    module Factory
      module Helpers
        module CheckoutDelivery
          # Deliver into the existing local checkout of the target repository.
          # Never clones, creates worktrees, stashes, or forces: a missing, non-repository,
          # or dirty checkout fails the stage instead of being repaired.
          extend self
          extend Legion::Logging::Helper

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

          # A filename alone never establishes ownership of a later edit.
          def revert(workspace:, files:, branch:, original_branch: nil, writes: nil, **)
            return cleanup_conflict(reason: :missing_write_receipt) unless valid_writes?(files: files, writes: writes)
            return cleanup_conflict(reason: :checkout_missing) unless ::File.directory?(workspace)
            return cleanup_conflict(reason: :branch_changed) unless current_branch?(workspace: workspace, branch: branch)

            conflicts = writes.filter_map do |write|
              write[:path] unless restore_write(workspace: workspace, write: write)
            end
            return cleanup_conflict(reason: :changed_files, paths: conflicts) unless conflicts.empty?

            restore_branch(workspace: workspace, branch: branch, original_branch: original_branch)
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :restore_checkout)
            cleanup_conflict(reason: :restore_failed)
          end

          private

          def valid_writes?(files:, writes:)
            writes.is_a?(Array) && writes.all?(Hash) && Array(files).all?(String) &&
              writes.all? { |write| write[:path].is_a?(String) } && Array(files).sort == writes.map { |write| write[:path] }.sort
          end

          def cleanup_conflict(reason:, paths: [])
            { success: false, status: :cleanup_conflict, reason: reason, paths: paths }
          end

          def current_branch?(workspace:, branch:)
            current = git(workspace, 'git branch --show-current')
            current[:success] && current[:stdout].to_s.strip == branch
          end

          def restore_branch(workspace:, branch:, original_branch:)
            status = git(workspace, 'git status --porcelain')
            return cleanup_conflict(reason: :checkout_dirty) unless status[:success] && clean?(status[:stdout])
            return cleanup_conflict(reason: :branch_changed) unless current_branch?(workspace: workspace, branch: branch)

            if original_branch && !original_branch.empty? && original_branch != branch
              restored = git(workspace, "git checkout #{Shellwords.shellescape(original_branch)}")
              return cleanup_conflict(reason: :branch_restore_failed) unless restored[:success]
            end
            { success: true, status: :restored }
          end

          def restore_target(workspace:, relative:)
            return unless relative.is_a?(String) && relative.match?(%r{\A(?:[\w.-]+/)*[\w.-]+\.rb\z}) &&
                          !relative.split('/').intersect?(%w[. ..])

            target = ::File.join(workspace, relative)
            parent = ::File.realpath(::File.dirname(target))
            root = ::File.realpath(workspace)
            target if parent == root || parent.start_with?("#{root}/")
          end

          def restore_write(workspace:, write:)
            target = restore_target(workspace: workspace, relative: write[:path])
            return false unless target
            return false if ::File.symlink?(target)
            return !write[:existed] unless ::File.exist?(target)
            return false unless ::File.file?(target)
            return restore_existing(target: target, write: write) if write[:existed]
            return false unless unchanged_write?(target: target, write: write)

            ::File.delete(target)
            true
          end

          def restore_existing(target:, write:)
            return false unless write[:before].is_a?(String) && write[:before_mode].is_a?(Integer)

            before = write[:before].unpack1('m')
            return false unless ::Digest::SHA256.hexdigest(before) == write[:before_sha256]
            return true if ::File.binread(target) == before && (::File.stat(target).mode & 0o7777) == write[:before_mode]
            return false unless unchanged_write?(target: target, write: write)

            ::File.binwrite(target, before)
            ::File.chmod(write[:before_mode], target)
            true
          end

          def unchanged_write?(target:, write:)
            ::Digest::SHA256.file(target).hexdigest == write[:written_sha256] &&
              (::File.stat(target).mode & 0o7777) == write[:written_mode]
          end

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
