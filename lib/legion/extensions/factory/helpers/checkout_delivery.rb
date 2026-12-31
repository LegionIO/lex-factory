# frozen_string_literal: true

require 'digest'
require 'shellwords'
require 'legion/logging'
require 'legion/extensions/factory/settings'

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
          extend Legion::Settings::Helper

          def checkout_identity(workspace:, base:, **)
            return identity_failure unless defined?(Legion::Extensions::Exec::Runners::Shell)

            root = ::File.realpath(workspace)
            top = git_value(workspace: root, arguments: %w[rev-parse --show-toplevel])
            return identity_failure unless top && ::File.realpath(top) == root

            git_dir = git_value(workspace: root, arguments: %w[rev-parse --absolute-git-dir])
            head = git_value(workspace: root, arguments: ['rev-parse', '--verify', '--end-of-options', 'HEAD^{commit}'])
            base_commit = git_value(workspace: root, arguments: ['rev-parse', '--verify', '--end-of-options', "#{base}^{commit}"])
            branch = git_value(workspace: root, arguments: %w[branch --show-current])
            return identity_failure unless git_dir && ::File.directory?(git_dir) && valid_commit?(head) && valid_commit?(base_commit) && branch

            { success: true, workspace_path: root, git_dir: ::File.realpath(git_dir), head: head,
              base: base, base_commit: base_commit, branch: branch }
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :checkout_identity)
            identity_failure
          end

          def verify_identity(identity:, branch:, head: nil, writes: [], files: true, **)
            return identity_failure unless identity.is_a?(Hash) && identity[:success] == true

            actual = checkout_identity(workspace: identity[:workspace_path], base: identity[:base])
            return actual unless actual[:success]
            return identity_failure unless actual.values_at(:workspace_path, :git_dir,
                                                            :base_commit) == identity.values_at(:workspace_path, :git_dir, :base_commit)
            return identity_failure unless actual[:head] == (head || identity[:head]) && actual[:branch] == branch
            return identity_failure if files && !source_files_match?(identity: identity, writes: writes)

            actual
          end

          def destination_matches?(workspace:, owner:, repo:, publication:, **)
            return true if publication.nil? || publication == false
            return false unless publication.is_a?(Hash) && publication[:provider].to_s == 'github' &&
                                publication[:remote].is_a?(String) && publication[:remote].match?(/\A[\w.-]+\z/)

            result = git(workspace, Shellwords.join(['git', 'remote', 'get-url', '--push', '--all', publication[:remote]]))
            return false unless result[:success] && result[:truncated] == false

            expected = %r{\A(?:https://(?:[^/@]+@)?github\.com/|ssh://git@github\.com/|git@github\.com:)#{Regexp.escape(owner)}/#{Regexp.escape(repo)}(?:\.git)?/?\z}i
            destinations = result[:stdout].to_s.lines.map(&:strip).reject(&:empty?)
            !destinations.empty? && destinations.all? { |destination| destination.match?(expected) }
          end

          def materialize(repo:, branch:, base:, checkout_root: nil, identity: nil, owner: nil, publication: nil, **)
            log.info 'operation=factory_checkout status=requested'
            location = resolve_workspace(repo: repo, checkout_root: checkout_root)
            return location unless location[:success]

            workspace = location[:workspace_path]
            expected = materialization_identity(workspace: workspace, base: base, identity: identity)
            return expected unless expected[:success]
            unless destination_matches?(workspace: workspace, owner: owner.to_s, repo: repo, publication: publication)
              return { success: false, reason: :remote_unavailable }
            end

            result = select_branch(workspace: workspace, branch: branch, identity: expected)
            return result unless result[:success]

            verified = verify_identity(identity: expected, branch: branch)
            return branch_verification_failed(verified, branch: branch) unless verified[:success]

            clean = git(workspace, 'git status --porcelain')
            return checkout_dirty(workspace: workspace, output: clean[:stdout]) unless clean[:success] && clean?(clean[:stdout])

            { success: true, workspace_path: workspace, branch: branch, original_branch: expected[:branch], identity: expected.merge(branch: branch) }
          end

          # A filename alone never establishes ownership of a later edit.
          def revert(workspace:, files:, branch:, original_branch: nil, writes: nil, identity: nil, **)
            return cleanup_conflict(reason: :missing_write_receipt) unless valid_writes?(files: files, writes: writes)
            return cleanup_conflict(reason: :checkout_missing) unless ::File.directory?(workspace)

            verified = verify_identity(identity: identity, branch: branch, files: false)
            return cleanup_conflict(reason: :checkout_identity_changed) unless verified[:success]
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

          def resolve_workspace(repo:, checkout_root:, **)
            root = checkout_root || settings[:checkout_root]
            unless root.is_a?(String) && ::File.directory?(root)
              return { success: false, reason: :checkout_unavailable, error: 'configure an existing extensions.factory.checkout_root' }
            end
            return identity_failure unless repo.is_a?(String) && repo.match?(/\A[\w.-]+\z/) && !%w[. ..].include?(repo)

            workspace = ::File.join(::File.realpath(root), repo)
            return checkout_missing(workspace: workspace) unless ::File.directory?(workspace)
            return identity_failure unless ::File.realpath(workspace) == workspace

            { success: true, workspace_path: workspace }
          end

          def materialization_identity(workspace:, base:, identity:, **)
            expected = identity || checkout_identity(workspace: workspace, base: base)
            return identity_failure unless expected.is_a?(Hash) && expected[:success] && expected[:workspace_path] == workspace &&
                                           expected[:base] == base && expected[:head] == expected[:base_commit]

            verified = verify_identity(identity: expected, branch: expected[:branch])
            verified[:success] ? expected : verified
          end

          def select_branch(workspace:, branch:, identity:, **)
            status = git(workspace, 'git status --porcelain')
            return checkout_not_repository(workspace: workspace) unless status[:success]
            return checkout_dirty(workspace: workspace, output: status[:stdout]) unless clean?(status[:stdout])

            listing = git(workspace, Shellwords.join(['git', 'branch', '-v', '--list', branch]))
            return branch_check_failed(listing) unless listing[:success]

            unless listing[:stdout].to_s.strip.empty?
              selected = git_value(workspace: workspace, arguments: ['rev-parse', '--verify', '--end-of-options', "#{branch}^{commit}"])
              return identity_failure unless selected == identity[:head]
            end
            ensure_branch(workspace: workspace, branch: branch, base: identity[:base_commit], branches: listing[:stdout].to_s.lines.map(&:strip))
          end

          def identity_failure
            log.warn 'operation=factory_checkout status=refused reason=identity_changed'
            { success: false, reason: :checkout_identity_changed, error: 'checkout identity or frozen source is unverified or changed' }
          end

          def valid_commit?(value)
            value.is_a?(String) && value.match?(/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/)
          end

          def git_value(workspace:, arguments:, **)
            result = git(workspace, Shellwords.join(['git', *arguments]))
            return unless result[:success] && result[:truncated] == false && result[:stdout].is_a?(String)

            value = result[:stdout].strip
            value unless value.empty?
          end

          def source_files_match?(identity:, writes:, **)
            return true unless identity[:files].is_a?(Hash) && !identity[:files].empty?
            return false unless defined?(Legion::Extensions::Exec::Runners::Git)

            identity[:files].all? do |relative, digest|
              relative = relative.to_s
              target = restore_target(workspace: identity[:workspace_path], relative: relative)
              next false unless target && ::File.file?(target) && !::File.symlink?(target)

              original = Legion::Extensions::Exec::Runners::Git.show(path: identity[:workspace_path], ref: "#{identity[:base_commit]}:#{relative}")
              next false unless original[:success] && original[:truncated] == false && original[:stdout].is_a?(String) &&
                                ::Digest::SHA256.hexdigest(original[:stdout]) == digest

              write = writes.find { |entry| entry[:path] == relative }
              write ? unchanged_write?(target: target, write: write) : ::Digest::SHA256.file(target).hexdigest == digest
            end
          end

          def valid_writes?(files:, writes:, **)
            writes.is_a?(Array) && writes.all?(Hash) && Array(files).all?(String) &&
              writes.all? { |write| write[:path].is_a?(String) } && Array(files).sort == writes.map { |write| write[:path] }.sort
          end

          def cleanup_conflict(reason:, paths: [], **)
            { success: false, status: :cleanup_conflict, reason: reason, paths: paths }
          end

          def current_branch?(workspace:, branch:, **)
            current = git(workspace, 'git branch --show-current')
            current[:success] && current[:stdout].to_s.strip == branch
          end

          def restore_branch(workspace:, branch:, original_branch:, **)
            status = git(workspace, 'git status --porcelain')
            return cleanup_conflict(reason: :checkout_dirty) unless status[:success] && clean?(status[:stdout])
            return cleanup_conflict(reason: :branch_changed) unless current_branch?(workspace: workspace, branch: branch)

            if original_branch && !original_branch.empty? && original_branch != branch
              restored = git(workspace, Shellwords.join(['git', 'checkout', original_branch]))
              return cleanup_conflict(reason: :branch_restore_failed) unless restored[:success]
            end
            { success: true, status: :restored }
          end

          def restore_target(workspace:, relative:, **)
            return unless relative.is_a?(String) && relative.match?(%r{\A(?:[\w.-]+/)*[\w.-]+\.rb\z}) &&
                          !relative.split('/').intersect?(%w[. ..])

            target = ::File.join(workspace, relative)
            parent = ::File.realpath(::File.dirname(target))
            root = ::File.realpath(workspace)
            target if parent == root || parent.start_with?("#{root}/")
          end

          def restore_write(workspace:, write:, **)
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

          def restore_existing(target:, write:, **)
            return false unless write[:before].is_a?(String) && write[:before_mode].is_a?(Integer)

            before = write[:before].unpack1('m')
            return false unless ::Digest::SHA256.hexdigest(before) == write[:before_sha256]
            return true if ::File.binread(target) == before && (::File.stat(target).mode & 0o7777) == write[:before_mode]
            return false unless unchanged_write?(target: target, write: write)

            ::File.binwrite(target, before)
            ::File.chmod(write[:before_mode], target)
            true
          end

          def unchanged_write?(target:, write:, **)
            ::Digest::SHA256.file(target).hexdigest == write[:written_sha256] &&
              (::File.stat(target).mode & 0o7777) == write[:written_mode]
          end

          def ensure_branch(workspace:, branch:, base:, branches:, **)
            return { success: true } if branches.include?("* #{branch}")

            command = if branches.empty?
                        Shellwords.join(['git', 'checkout', '-b', branch, base])
                      else
                        Shellwords.join(['git', 'checkout', branch])
                      end
            result = git(workspace, command)
            return { success: true } if result[:success]

            reason = branches.empty? ? :branch_creation_failed : :branch_switch_failed
            { success: false, reason: reason, error: git_error(result) }
          end

          def checkout_missing(workspace:, **)
            { success: false, reason: :checkout_missing, error: "local checkout missing: #{workspace}" }
          end

          def checkout_not_repository(workspace:, **)
            {
              success: false, reason: :checkout_not_repository,
              error: "local checkout is not a git repository: #{workspace}"
            }
          end

          def checkout_dirty(workspace:, output:, **)
            { success: false, reason: :checkout_dirty, error: dirty_error(workspace, output) }
          end

          def branch_check_failed(result)
            { success: false, reason: :branch_check_failed, error: git_error(result) }
          end

          def branch_verification_failed(result, branch:, **)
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
