# lex-factory

Factory turns Markdown requirements into generation tasks and reports whether the resulting artifacts passed review. Generated artifacts remain inert unless the work item explicitly enables host project validation; selected project checks execute through Validator and Exec.

## Setup

Use Ruby 3.4 or later. Add `gem 'lex-factory'` to the host's Gemfile and run `bundle install`. Load `lex-codegen` in the host for generation. For measured review, use a `lex-validator` version that provides `Helpers::QualityGate.measure` and local `Helpers::TestRunner.verify_project`. Published legacy 0.1.0 lacks those methods and stays unassessed; an available method's runtime exception remains visible.

## Pipeline

1. **Discover** parses the specification, including sections and code blocks.
2. **Define** turns bullet items under second-level headings into tasks.
3. **Develop** asks the optional `lex-codegen` extension to generate an artifact for each task. Missing Codegen leaves the tasks pending.
4. **Deliver** checks the artifacts and measures the results of a trusted local review.

```ruby
require 'legion/extensions/factory'

factory = Legion::Extensions::Factory::Runners::Factory
result = factory.run_pipeline(spec_path: 'feature.md', output_dir: 'tmp/factory')
status = factory.pipeline_status(output_dir: 'tmp/factory')
```

`result[:success]` requires a passing gate and, when publication was requested, confirmed delivery. `:gate_result` and `:delivery` report those outcomes separately. Finishing all four stages can still yield `:failed` or `:unassessed`. Without a review, generated files are available for inspection and the gate remains unassessed. The status call reports whether reading the saved state succeeded. Its `:gate_result` describes the last delivery.

When the job engine supplies a `task_id`, an unassessed delivery returns `status: 'task.skipped'` so missing evidence earns no credit or penalty. The standalone call keeps `status: :unassessed`. In both cases `result[:gate_result][:status]` stays `:unassessed`, with the reason preserved. Measured failures remain failures.

With Core 1.9.82, the function definition opts into `generation_failed`,
`validation_failed`, `incomplete_tasks` and `below_threshold` outcome codes.
The host publishes only that bounded identifier and its task reference, not the
gate body, output directory or specification. Tasker 0.4.11 and Learning 0.1.23
preserve the diagnostic through committed delivery and local learning.
Skipped, unassessed and reused attempts keep their existing status.

## Measuring a review

A trusted Ruby caller can supply a block. It receives an artifact list with task IDs, generation IDs, paths and SHA-256 digests. Return the review for those exact artifacts from `Legion::Extensions::Validator::Helpers::QualityGate.measure(verification:)` or from Validator's `work_item[:pipeline][:review_result]`. Use only previously reviewed projects and checks approved for local execution. Request fields such as `review_result` and `threshold` cannot approve a delivery.

```ruby
def reviewed_run(spec_path:, output_dir:, review_for:)
  Legion::Extensions::Factory::Runners::Factory.run_pipeline(spec_path: spec_path, output_dir: output_dir) do |artifacts:|
    review_for.call(artifacts: artifacts)
  end
end
```

To assess a separate project with an existing trusted Validator result, call `Legion::Extensions::Factory::Helpers::QualityGate.measure(tasks_completed:, tasks_total:, review_result:)`. This local helper consumes measured evidence without rerunning a project.

| Dimension | Evidence | Default weight |
| --- | --- | --- |
| Completeness | Completed tasks divided by planned tasks | 0.35 |
| Correctness | Passing RSpec examples divided by all examples, including pending examples | 0.35 |
| Quality | Successful RuboCop run inspecting at least one file with zero offenses | 0.20 |
| Security | Result of a requested scan over at least one file | 0.10 |

The gate requires a nonempty, complete task set, approved validation, executed examples and clean lint. It honors any additional checks Validator requested. An omitted scan has a `nil` score and contributes no weight. The gate normalizes the weights of measured dimensions. Inspect `:status`, `:pass`, `:reason`, `:scores`, `:measured_dimensions` and `:evidence`. An unassessed gate has a `nil` aggregate.

Install Factory 0.1.9 or later before deploying Eval 0.3.27 with a required
quality gate. For preflight reviews, `QualityGate.score` accepts `nil` for
an unmeasured dimension. A measured zero retains its configured weight.
If no observed dimension has positive weight the result has `aggregate: nil`
and `pass: false`. Preflight scoring does not authorize delivery.

An exact tie meets the threshold. The aggregate normally uses four decimal places. It carries more digits when rounding would put the score on the wrong side of the threshold. If every measured dimension has zero weight, the gate stays unassessed with `:no_weighted_checks`.

An approval with missing reviewers, outstanding issues or interrupted checks cannot authorize delivery. Confirmed check failures still count when another check did not run. For example, an RSpec error before the first example is a failure even when lint never started.

Use a separate output directory per specification. Factory saves progress in `pipeline_state.json`. New runs can reuse generated artifacts for an unchanged specification. Each delivery needs a fresh review. Older state from releases with simulated completion is ignored.

## Explicit publication and cleanup

A work-item Hash, repository metadata, a passing gate and installed GitHub/Exec do not request publication. Ordinary runs return `delivery: { status: :not_requested }` and leave artifacts local. A trusted caller can explicitly select the existing GitHub destination on the same operation:

```ruby
factory.run_pipeline(work_item: work_item, output_dir: 'tmp/factory/issue-42',
                     publication: { provider: :github, remote: 'origin' }) do |artifacts:|
  review_for.call(artifacts: artifacts)
end
```

The remote must be a named, already configured Git remote for the work item's owner/repository. URLs and filesystem destinations are not remote names. Unsupported providers and unavailable/mismatched remotes return a failed delivery without push or PR creation. There is no inferred remote or alternate publication implementation.

Before publication review or checkout, every target must differ from its frozen source. A mixed batch with any unchanged target is rejected without creating a commit. Copy checks and staged receipts retain the original reviewed artifact digest; changing bytes cannot establish a new baseline. Conflicting destination edits remain intact on refusal.

Requested publication failures return `success: false, status: :delivery_failed`; an uncertain commit, push or PR response returns `:delivery_unknown`. The passing gate remains available. Saved uncertain effects stay held across restart instead of repeating publication; reconcile the actual effect before resubmitting. A confirmed PR reference is retained on replay. `pipeline_status` exposes delivery and cleanup alongside the last gate.

Automatic local host verification requires the existing work-item `config.validation.enabled: true`; loading Validator alone does not run suites. An explicit review block retains its existing behavior. The current measured review adapter remains the documented Ruby/Validator contract.

Factory records each copied path's prior bytes, mode and digest and its exact write in pipeline state before copying. Rejected or interrupted review restores only unchanged owned writes. A later edit or branch change stays intact and yields `cleanup_conflict` beside the original failure. Old filename-only state cannot authorize cleanup. No file checkout or directory-wide deletion is used for restoration.

## Checkout and source identity

Issue proposals keep the canonical source location and original file digests in existing pipeline state. When the native Exec Git helpers are available during capture, Factory also binds the repository top-level, Git directory, requested base commit, source HEAD and branch. Source bytes must match that immutable base. Read-only inspection uses the existing Exec APIs; no checkout is repaired or silently redirected.

Before selected project verification or publication touches a checkout, Factory verifies those saved inputs, the unchanged request/specification, current target selection and branch. It verifies the prepared checkout again before staging, the staged bytes before commit, and the committed parent/file set and declared GitHub destination before push. A wrong root, moved base, changed source, old unverified proposal or conflicting bytes yields a refusal. Existing files and prior references remain available; a retry cannot silently adopt new input.

Standalone specification generation and state reads need no Git checkout. Existing inert work-item proposal generation can still run without Exec, but its unverified identity cannot authorize a later checkout or publication. Start a separately identified request with native verification for such work rather than editing historical proof. The existing publication implementation targets GitHub's default public endpoint; a same-suffix remote on another service is refused before materialization.

Repeated automatic references produce one task per target in first-occurrence order. Duplicate or aliased reviewed manifest targets are invalid before generation. The sibling API-delta parser now handles captured attribute declarations without crashing; its existing limited attribute semantics are otherwise unchanged. No new language parser or Codegen private API is used.

## Resume a failed generation

Run the same specification again with the same output directory. Each invocation makes at most one call for each eligible requirement. There is no timer or automatic retry loop. The initial call and two retries are available by default. Set `extensions.factory.max_retries_per_stage` to `0` to disable retries.

- A fresh run can retry `llm_unavailable`, `llm_empty_response`, `generation_failed` or `generation_error`. Malformed responses, mismatched tasks and invalid artifacts stay failed. Pending requirements wait for Codegen without spending attempts.
- Factory saves each attempt in `pipeline_state.json` under `define.tasks[].attempts`. A call interrupted before its result was saved spends an attempt and remains unassessed. A fresh job can retry it within the same limit. A saved failure from an older release counts as the initial attempt.
- Successful artifacts stay in task order. A change to the file or its companion spec blocks further generation and delivery. A full set of current files still requires a fresh review.

For tracked work, use a fresh task ID for a new attempt. Replaying an earlier ID cannot spend another generation attempt on that requirement. The nested gate retains the historical decision. When no new generation failed, a retained failure returns `task.skipped` to the engine. The gate’s `:evidence` reports `:generation_attempts` and `:generation_failures` from the current invocation alongside the overall task counts.

Use one process per output directory. Within one process, an overlapping run for that directory immediately returns an unassessed gate with `:already_running`. Other directories remain independent.

## Configuration

Factory reads the native `extensions.factory` settings. Move any previous top-level `factory` options under `extensions`.

For issue work, `manifest_dir` can point to reviewed `<repo>-<issue>.json` files. The `targets` array lists the existing Ruby files to edit, overriding paths parsed from the issue. For example, `legion-data-92.json` can include both the startup file and its regression spec even when the issue mentions only the startup file.

Set `extensions.factory.checkout_root` to an existing directory containing the project's repository checkout before requesting issue source inspection or checkout delivery. There is no machine-specific default. An unset or unavailable root records `checkout_unavailable` on the affected task before Codegen or Git is called; checkout materialization returns that reason directly. Standalone specification generation and saved-state inspection need no checkout root.

Set `proposal_only: true` to retain generated artifacts in pipeline state without running review, touching a checkout or opening a PR. The gate stays unassessed for complete but unreviewed proposals. Run the issue-specific probe and review the diff before authorizing delivery.

```yaml
extensions:
  factory:
    satisfaction_threshold: 0.8
    max_retries_per_stage: 2
    output_dir: tmp/factory
    score_weights:
      completeness: 0.35
      correctness: 0.35
      quality: 0.20
      security: 0.10
```

## Operations and diagnostics

The callable runner surface remains `run_pipeline` and `pipeline_status`, both local for file-based work. The existing explicit internal pipeline subscription retains its policy; helper visibility does not create runner, HTTP, MCP or fleet operations. Library helper methods are public local implementations. Existing positional helper/callback contracts and Ruby constructor semantics are retained; keyword APIs accept additional context.

At info level, Factory reports pipeline starts/completion and local material creation. Warnings identify held/rejected work, unknown publication and unavailable identity; actual I/O failures use native structured exception handling. Debug adds stage, checkpoint, generation-attempt and assessment counts so an operator can follow background progress. Specification bodies, generated code and credentials are not added to those logs.

Factory reads its native `extensions.factory` settings through the framework helper. Standalone defaults remain at the same owner. Process-local admission still uses one thread-safe map and no distributed or database claim is implied. Native Exec is a separately selected capability; this package does not replace published inputs or invent a Data/queue handoff.

## License

MIT
