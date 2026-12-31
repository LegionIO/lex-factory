# frozen_string_literal: true

require 'legion/extensions/factory/helpers/quality_gate'

RSpec.describe Legion::Extensions::Factory::Helpers::QualityGate do
  describe '.measure' do
    include_context 'measured validator review'

    subject(:gate) { described_class.measure(tasks_completed: 2, tasks_total: 2, review_result: review) }

    it 'uses task coverage, actual passing examples and measured lint with no credit for an absent scan' do
      expect(gate).to include(pass: true, status: :passed, aggregate: 0.9028)
      expect(gate[:scores]).to eq(completeness: 1.0, correctness: 0.75, quality: 1.0, security: nil)
      expect(gate[:measured_dimensions]).to eq(%i[completeness correctness quality])
    end

    it 'measures selected native verification without inventing an approval or reviewers' do
      result = described_class.measure(tasks_completed: 2, tasks_total: 2, review_result: verification, required_checks: %i[rspec rubocop])
      expect(result).to include(pass: true, status: :passed, aggregate: 0.9028)
      expect(verification).not_to have_key(:verdict)
      expect(verification).not_to have_key(:status)
      expect(verification[:rspec]).not_to have_key(:status)
    end

    it 'requires every explicitly selected check and withholds interrupted raw verification' do
      [{ required_checks: %i[rspec rubocop security] }, { review_result: verification.merge(timeout: true) },
       { review_result: verification.merge(success: false) }].each do |options|
        result = described_class.measure(tasks_completed: 2, tasks_total: 2, review_result: verification,
                                         required_checks: %i[rspec rubocop], **options)
        expect(result).to include(pass: false, status: :unassessed, aggregate: nil)
      end
    end

    it 'retains the explicit review approval requirement separately from verification' do
      review.delete(:verdict)
      expect(gate).to include(pass: false, status: :failed, reason: :validation_failed)
    end

    it 'passes exact weighted ties without rounding a near miss into a displayed approval' do
      weights = { completeness: 0.05, correctness: 0.85, quality: 0.10, security: 0.0 }
      Legion::Settings.with_overlay(extensions: { factory: { score_weights: weights } }) do
        suite.merge!(examples: 17, pending: 4)
        tie = described_class.measure(tasks_completed: 1, tasks_total: 1, review_result: review)
        expect(tie).to include(status: :passed, pass: true, aggregate: 0.8)
        suite.merge!(examples: 20_400, pending: 4801)
        miss = described_class.measure(tasks_completed: 1, tasks_total: 1, review_result: review)
        expect(miss).to include(status: :failed, pass: false, reason: :below_threshold)
        expect(miss[:aggregate]).to be < 0.8
      end
    end

    it 'withholds an approval if the receipt or an individual check is incomplete' do
      checks = review[:checks]
      cases = [
        { timeout: true }, { skip_reason: 'waiting' }, { merged_feedback: ['Unsettled'] },
        { checks: checks.merge(rspec: checks[:rspec].merge(skipped: true)) },
        { checks: checks.merge(rubocop: checks[:rubocop].merge(truncated: true)) },
        { checks: checks.merge(review: { success: true, status: :passed, reviewers: 0 }) },
        { checks: checks.merge(review: { success: true, status: :passed, reviewers: 1, merged_feedback: ['Rejected'] }) }
      ]
      cases.each do |fields|
        result = described_class.measure(tasks_completed: 1, tasks_total: 1, review_result: review.merge(fields))
        expect(result).to include(pass: false, status: :unassessed, aggregate: nil, measured_dimensions: [:completeness])
      end
    end

    it 'keeps a measured review and withholds an unsupported failure' do
      review[:checks][:review] = { success: true, status: :passed, reviewers: 1 }
      expect(gate).to include(status: :passed, pass: true)
      rejected = { success: false, status: :failed, verdict: 'rejected' }
      result = described_class.measure(tasks_completed: 1, tasks_total: 1, review_result: rejected)
      expect(result).to include(status: :unassessed, pass: false, aggregate: nil)
    end

    it 'preserves errors outside examples when no test could run and lint never started' do
      suite.merge!(examples: 0, pending: 0, errors_outside_of_examples: 1, passed: false)
      review.merge!(status: :failed, success: false, verdict: 'rejected')
      review[:checks][:rspec].merge!(status: :failed, success: false, exit_code: 1)
      review[:checks].delete(:rubocop)
      expect(gate).to include(status: :failed, pass: false, reason: :validation_failed)
      expect(gate[:scores]).to include(correctness: 0.0, quality: nil)
    end

    it 'cannot infer a failure from only a successful partial check' do
      review.merge!(status: :failed, success: false, verdict: 'rejected')
      review[:checks].delete(:rubocop)
      expect(gate).to include(status: :unassessed, pass: false, aggregate: nil)
    end

    it 'reports missing weight independently from a below-threshold decision' do
      weights = { completeness: 0, correctness: 0, quality: 0, security: 1 }
      Legion::Settings.with_overlay(extensions: { factory: { score_weights: weights } }) do
        expect(gate).to include(status: :unassessed, pass: false, aggregate: nil, reason: :no_weighted_checks)
      end
    end

    it 'uses the extension threshold without treating approval as an override' do
      Legion::Settings.with_overlay(extensions: { factory: { satisfaction_threshold: 0.95 } }) do
        expect(gate).to include(pass: false, threshold: 0.95, reason: :below_threshold)
      end
    end

    it 'uses the configured weights only for observed dimensions' do
      weights = { completeness: 1, correctness: 2, quality: 1, security: 100 }
      Legion::Settings.with_overlay(extensions: { factory: { score_weights: weights } }) do
        expect(gate).to include(pass: true, aggregate: 0.875)
      end
    end

    it 'does not allow a score or verdict without checks to authorize delivery' do
      review.delete(:checks)
      expect(gate).to include(status: :unassessed, pass: false, aggregate: nil)
    end

    it 'does not pass on unverified checks at a low threshold' do
      review[:status] = :unassessed
      result = described_class.measure(tasks_completed: 2, tasks_total: 2, threshold: 0, review_result: review)
      expect(result).to include(status: :unassessed, pass: false, aggregate: nil)
    end

    it 'distinguishes a failed validation from missing checks' do
      review.merge!(success: false, verdict: 'rejected', status: :failed)
      review[:checks][:rspec].merge!(status: :failed, success: false, exit_code: 1)
      suite.merge!(failures: 1, passed: false)
      review[:checks][:rubocop] = { status: :unassessed, success: false }
      expect(gate).to include(status: :failed, pass: false, reason: :validation_failed)
      expect(gate[:scores]).to include(correctness: 0.5, quality: nil)
    end

    it 'never passes an incomplete batch even if the weighted score clears the threshold' do
      result = described_class.measure(tasks_completed: 9, tasks_total: 10, review_result: review)
      expect(result[:aggregate]).to be > result[:threshold]
      expect(result).to include(status: :failed, pass: false, reason: :incomplete_tasks)
    end

    it 'requires valid task counts' do
      [[0, 0], [3, 2], [-1, 2], ['2', 2], [nil, 1]].each do |completed, total|
        result = described_class.measure(tasks_completed: completed, tasks_total: total, review_result: review)
        expect(result).to include(status: :unassessed, pass: false, aggregate: nil)
      end
    end

    it 'rejects a failed check despite a contradictory approval' do
      review[:checks][:rspec][:exit_code] = 1
      expect(gate).to include(status: :failed, pass: false)
    end

    it 'requires a successful validation outcome' do
      review[:success] = false
      expect(gate).to include(status: :failed, pass: false)
    end

    it 'does not count an empty, pending-only or invalid report as measured correctness' do
      [0, 1, -1, nil].each do |total|
        suite[:examples] = total
        result = described_class.measure(tasks_completed: 1, tasks_total: 1, review_result: review)
        expect(result).to include(status: :unassessed, pass: false, aggregate: nil)
        expect(result[:scores][:correctness]).to be_nil
      end
    end

    it 'does not let an outside-example error hide behind a high pass rate' do
      suite[:errors_outside_of_examples] = 1
      expect(gate[:scores][:correctness]).to eq(0.0)
      expect(gate).to include(pass: false)
    end

    it 'does not treat zero inspected files as clean lint' do
      lint[:files] = 0
      expect(gate).to include(status: :unassessed, pass: false, aggregate: nil)
      expect(gate[:scores][:quality]).to be_nil
    end

    it 'does not score reported lint offenses as clean' do
      lint[:offenses] = 1
      expect(gate[:scores][:quality]).to eq(0.0)
      expect(gate).to include(pass: false)
    end

    it 'honors an actual security failure independently of the aggregate' do
      suite[:pending] = 0
      review[:checks][:security] = { success: false, status: :failed, files_scanned: 2, findings: [{ line: 3 }], clean: false }
      expect(gate[:scores][:security]).to eq(0.0)
      expect(gate).to include(pass: false, status: :failed, aggregate: 0.9)
    end

    it 'includes a completed security scan' do
      review[:checks][:security] = { success: true, status: :passed, files_scanned: 2, findings: [], clean: true }
      expect(gate[:measured_dimensions]).to include(:security)
      expect(gate[:scores][:security]).to eq(1.0)
    end

    it 'requires a nonempty scan when security was requested' do
      review[:checks][:security] = { success: true, status: :passed, files_scanned: 0, findings: [], clean: true }
      expect(gate).to include(pass: false, status: :unassessed)
      expect(gate[:scores][:security]).to be_nil
    end

    it 'records counts without forwarding tool output, file names or review text' do
      review[:issues] = ['review feedback']
      review[:checks][:rspec][:stdout] = 'process output'
      review[:checks][:security] = { success: false, status: :failed, files_scanned: 1, findings: [{ path: 'source.rb' }], clean: false }
      expect(gate).to include(pass: false, status: :failed)
      expect(gate[:evidence]).to eq(
        tasks_completed: 2, tasks_failed: 0, tasks_total: 2,
        rspec: { examples: 4, failures: 0, pending: 1, errors_outside_of_examples: 0 },
        rubocop: { files: 2, offenses: 0 },
        security: { files_scanned: 1, findings: 1 }
      )
    end
  end

  describe '.score' do
    it 'normalizes against observed scores and keeps an actual zero in the denominator' do
      missing = described_class.score(completeness: 1.0, correctness: nil, quality: 0.6, security: 1.0, threshold: 0.9)
      expect(missing).to include(pass: false, aggregate: 0.8769, scores: { completeness: 1.0, correctness: nil, quality: 0.6, security: 1.0 })
      zero = described_class.score(completeness: 1.0, correctness: 0.0, quality: 0.6, security: 1.0, threshold: 0.9)
      expect(zero).to include(pass: false, aggregate: 0.57)
    end

    it 'does not award an empty score even with a zero threshold' do
      result = described_class.score(completeness: nil, correctness: nil, quality: nil, security: nil, threshold: 0)
      expect(result).to include(pass: false, aggregate: nil)
    end

    it 'honors configured weights and exact ties on a partial observation' do
      weights = { completeness: 0, correctness: 8, quality: 3, security: 1 }
      Legion::Settings.with_overlay(extensions: { factory: { score_weights: weights } }) do
        result = described_class.score(completeness: 1.0, correctness: nil, quality: 0.6, security: 1.0, threshold: 0.7)
        expect(result).to include(pass: true, aggregate: 0.7)
        absent = described_class.score(completeness: 1.0, correctness: nil, quality: nil, security: nil)
        expect(absent).to include(pass: false, aggregate: nil)
      end
    end

    it 'returns a passing score for good results' do
      result = described_class.score(
        completeness: 1.0,
        correctness:  1.0,
        quality:      1.0,
        security:     1.0
      )
      expect(result[:pass]).to be true
      expect(result[:aggregate]).to be_within(0.01).of(1.0)
    end

    it 'returns a failing score below threshold' do
      result = described_class.score(
        completeness: 0.5,
        correctness:  0.5,
        quality:      0.5,
        security:     0.5
      )
      expect(result[:pass]).to be false
      expect(result[:aggregate]).to be_within(0.01).of(0.5)
    end

    it 'uses custom threshold' do
      result = described_class.score(
        completeness: 0.7,
        correctness:  0.7,
        quality:      0.7,
        security:     0.7,
        threshold:    0.6
      )
      expect(result[:pass]).to be true
    end

    it 'returns individual dimension scores' do
      result = described_class.score(
        completeness: 0.9,
        correctness:  1.0,
        quality:      0.8,
        security:     0.7
      )
      expect(result[:scores][:completeness]).to eq(0.9)
      expect(result[:scores][:correctness]).to eq(1.0)
    end

    it 'clamps scores to 0.0-1.0 range' do
      result = described_class.score(
        completeness: 1.5,
        correctness:  -0.1,
        quality:      0.8,
        security:     0.9
      )
      expect(result[:scores][:completeness]).to eq(1.0)
      expect(result[:scores][:correctness]).to eq(0.0)
    end
  end
end
