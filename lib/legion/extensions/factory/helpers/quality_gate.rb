# frozen_string_literal: true

require 'legion/extensions/factory/settings'

module Legion
  module Extensions
    module Factory
      module Helpers
        module QualityGate
          module_function

          def score(completeness:, correctness:, quality:, security:,
                    threshold: Legion::Extensions::Factory.settings[:satisfaction_threshold], **)
            scores = {
              completeness: clamp(completeness),
              correctness:  clamp(correctness),
              quality:      clamp(quality),
              security:     clamp(security)
            }

            weighted_score(scores: scores, threshold: threshold)
          end

          # Accept the trusted local Validator result, never model text or runner kwargs.
          # Unobserved dimensions stay nil and carry no weight.
          def measure(tasks_completed:, tasks_total:, review_result: nil, tasks_failed: 0,
                      threshold: Legion::Extensions::Factory.settings[:satisfaction_threshold], **)
            review = review_result.is_a?(Hash) ? review_result : {}
            checks = review[:checks].is_a?(Hash) ? review[:checks] : {}
            scores = {
              completeness: completion_ratio(tasks_completed, tasks_total, tasks_failed),
              correctness:  pass_rate(checks[:rspec]),
              quality:      lint_quality(checks[:rubocop]),
              security:     security_score(checks[:security])
            }

            result = weighted_score(scores: scores, threshold: threshold)
            status, reason = assessment(result: result, checks: checks, review: review, tasks_failed: tasks_failed, complete: tasks_completed == tasks_total)
            result[:aggregate] = nil if status == :unassessed
            counts = { tasks_completed: tasks_completed, tasks_failed: tasks_failed, tasks_total: tasks_total }
            result.merge(pass: status == :passed, status: status, reason: reason, measured_dimensions: scores.compact.keys,
                         evidence: counts.merge(check_counts(checks)))
          end

          # Persist only the measured counts, never free-form review text or process output.
          def check_counts(checks)
            counts = {}
            if checks[:rspec] in { parsed: Hash => suite }
              counts[:rspec] = suite.slice(:examples, :failures, :pending, :errors_outside_of_examples)
            end
            if checks[:rubocop] in { parsed: Hash => lint }
              counts[:rubocop] = lint.slice(:files, :offenses)
            end
            if checks[:security] in { files_scanned: Integer => files, findings: Array => findings }
              counts[:security] = { files_scanned: files, findings: findings.size }
            end
            counts
          end

          def weighted_score(scores:, threshold:)
            weights = Legion::Extensions::Factory.settings[:score_weights].slice(*scores.compact.keys)
            total = weights.values.sum
            aggregate = weights.sum { |dimension, weight| scores[dimension] * weight }.fdiv(total) if total.positive?

            {
              pass:      !aggregate.nil? && aggregate >= threshold,
              aggregate: aggregate&.round(4),
              threshold: threshold,
              scores:    scores
            }
          end

          def assessment(result:, checks:, review:, tasks_failed:, complete:)
            scores = result[:scores]
            return %i[unassessed no_tasks] if scores[:completeness].nil?
            return %i[failed generation_failed] if tasks_failed.positive?
            return %i[failed validation_failed] if review[:status] == :failed
            return %i[unassessed missing_checks] if scores[:correctness].nil? || scores[:quality].nil?
            return %i[unassessed missing_checks] if checks.key?(:security) && scores[:security].nil?
            return %i[unassessed validation_unassessed] unless review[:status] == :passed
            return %i[failed incomplete_tasks] unless complete
            return %i[failed validation_failed] unless review[:success] == true && review[:verdict] == 'approved'
            return %i[failed validation_failed] unless checks_passed?(checks)
            return %i[failed below_threshold] unless result[:pass]

            [:passed, nil]
          end

          def checks_passed?(checks)
            return false unless checks[:rspec][:parsed] in { failures: 0, errors_outside_of_examples: 0, passed: true }
            return false unless checks[:rubocop][:parsed] in { offenses: 0, clean: true }
            return false unless checks.values.all? { |check| check.is_a?(Hash) && check[:status] == :passed && check[:success] == true }

            checks.values_at(:rspec, :rubocop).all? do |check|
              check[:exit_code].is_a?(Integer) && check[:exit_code].zero? && !check[:error] && !check[:timeout] && !check[:truncated]
            end
          end

          def completion_ratio(completed, total, failed = 0)
            return unless total.is_a?(Integer) && total.positive? && completed.is_a?(Integer) && completed.between?(0, total)
            return unless failed.is_a?(Integer) && failed.between?(0, total - completed)

            completed.fdiv(total)
          end

          def pass_rate(check)
            case check
            in { status: :passed | :failed, parsed: { examples: Integer => total, failures: Integer => failures,
                                                     pending: Integer => pending, errors_outside_of_examples: Integer => errors } }
              return if failures.negative? || pending.negative? || pending >= total || errors.negative?
              return 0.0 if errors.positive?

              completion_ratio(total - failures - pending, total)
            else
              nil
            end
          end

          def lint_quality(check)
            case check
            in { status: :passed | :failed, parsed: { files: Integer => files, offenses: Integer => offenses, clean: clean } }
              return unless files.positive? && !offenses.negative?

              check[:status] == :passed && clean == true && offenses.zero? ? 1.0 : 0.0
            else
              nil
            end
          end

          def security_score(check)
            case check
            in { status: :passed, success: true, files_scanned: Integer => files, findings: [], clean: true } if files.positive?
              1.0
            in { status: :failed, files_scanned: Integer => files, findings: Array } if files.positive?
              0.0
            else nil
            end
          end

          def clamp(value)
            value.to_f.clamp(0.0, 1.0)
          end

          private_class_method :weighted_score, :check_counts, :assessment, :checks_passed?, :completion_ratio, :pass_rate, :lint_quality, :security_score,
                               :clamp
        end
      end
    end
  end
end
