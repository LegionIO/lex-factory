# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/json/helper'
require 'legion/extensions/factory/helpers/shared_construction'

module Legion
  module Extensions
    module Factory
      module Helpers
        # Reader for Developer04's committed project_candidate document. This is
        # material integrity, not requirements coverage or a qualification claim.
        module ConstructionCandidate
          extend Legion::Logging::Helper
          extend Legion::JSON::Helper
          extend self

          def read(scope_ref:, operation_id:, assignment:, task_context:, owner: Legion::Extensions::Developer::Helpers::ProjectRequest, **)
            return { success: false, reason: :candidate_contract_unavailable } unless assignment.is_a?(Hash)

            original = owner.resolve_request(project_ref: assignment[:project_ref], request_ref: assignment[:request_ref], task_context: task_context)
            return original unless original[:success] == true
            return { success: false, reason: :request_revision_mismatch } unless same_request?(assignment: assignment, original: original,
                                                                                               scope_ref: scope_ref, task_context: task_context, owner: owner)

            reference = assignment[:candidate_ref]
            digest = assignment[:candidate_digest]
            boundary = Legion::Extensions::Factory::Helpers::SharedConstruction
            return { success: false, reason: :candidate_contract_unavailable } unless boundary.reference?(value: reference) && boundary.digest?(value: digest)

            material = owner.read_material(scope_ref: scope_ref, operation_id: operation_id, reference: reference, digest: digest,
                                           role: 'candidate', task_context: task_context)
            return material unless material[:success] == true

            bytes = material[:material]
            return { success: false, reason: :digest_mismatch } unless bytes.is_a?(String) && Digest::SHA256.hexdigest(bytes) == digest

            candidate = json_load(bytes)
            unless candidate.is_a?(Hash) && candidate[:schema] == 1 && candidate[:claim] == 'project_candidate' &&
                   candidate_identity?(candidate: candidate, original: original, reference: reference)
              return { success: false, reason: :candidate_identity_mismatch }
            end
            return { success: false, reason: :candidate_manifest_mismatch } unless manifest_matches?(candidate: candidate)

            result = { success: true, candidate_ref: reference, candidate_digest: digest }
            result.merge(candidate: candidate, request: original[:request])
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :factory_candidate_read)
            { success: false, reason: :invalid_candidate_material }
          end

          def same_request?(assignment:, original:, scope_ref:, task_context:, owner:, **)
            binding = task_context[:entry_binding]
            admitted = Legion::Extensions::Factory::Helpers::SharedConstruction.local_owner?(owner: owner) ||
                       (binding.is_a?(Hash) && original[:request_revision] == binding[:request_revision] &&
                         original[:request_digest] == binding[:request_digest])
            original[:request].is_a?(Hash) && original[:scope_ref] == scope_ref &&
              admitted &&
              %i[project_ref request_ref request_revision request_digest scope_ref].all? { |key| assignment[key] == original[key] }
          end

          def candidate_identity?(candidate:, original:, reference:, **)
            return false unless %i[project_ref request_ref request_revision request_digest scope_ref].all? { |key| candidate[key] == original[key] }

            request = original[:request]
            source = request[:source_manifest]
            return false unless source.is_a?(Hash) && source[:source_set_digest].is_a?(String) &&
                                candidate[:source_set_digest] == source[:source_set_digest]

            operation_id = candidate[:operation_id]
            operations = request[:operations]
            return false unless operation_id.is_a?(String) && operations.is_a?(Hash)

            producer = operations[operation_id.to_sym]
            producer.is_a?(Hash) && producer[:action] == 'construct' && producer[:outputs].is_a?(Hash) &&
              producer[:outputs][:candidate].is_a?(Hash) &&
              producer[:outputs][:candidate].slice(:reference, :role) == { reference: reference, role: 'candidate' }
          end

          def manifest_matches?(candidate:, **)
            sources = candidate[:sources]
            manifest = candidate[:manifest]
            return false unless sources.is_a?(Hash) && sources.any? && manifest.is_a?(Hash) && sources.keys.sort == manifest.keys.sort

            sources.all? do |path, bytes|
              entry = manifest[path]
              bytes.is_a?(String) && entry.is_a?(Hash) && entry[:byte_length] == bytes.bytesize &&
                entry[:sha256] == Digest::SHA256.hexdigest(bytes)
            end
          end
        end
      end
    end
  end
end
