# Runtime contract notes

Detailed behaviour of Core, grouped by topic. [README.md](README.md) introduces the project, and [SPEC.md](SPEC.md) is the normative specification. Deploy matching Core, SDK, API and CLI builds when a note says that a contract spans them.

## Supported contracts

Workflow admission acknowledges redundant ledger-generated failure triggers when
a parent's output has already started the fallback step. Either arrival order
uses one attempt; replay preserves its context and unrelated deliveries are rejected.

Only current runtime contracts are supported. Admission snapshots require schema 3; older reservations and pre-policy request fingerprints are rejected without migration. Native resource cleanup uses its ownership registry. Old runner names, including `HostLocal` and `OpenShell`, are unsupported; refresh a saved job from its blueprint. Configure the context engine with `MN_CONTEXT_ADDR`.

Backward compatibility and automatic migration of obsolete state are unsupported.

## Nodes and federation

Node removal through CLI or REST succeeds for an idle node without a separate
manual drain. Active reservations, queued/deferred work and native requests
block removal; jobs and runtime processes remain intact. Reciprocal removal
must be acknowledged before success. Periodic federation advertisements only
refresh existing members, and membership/state updates serialize together so a
removed node stays absent through refresh and restart. Explicit node addition
joins it again. Upgrade Core on both computers and the SDK together.

Authoritative model inventory reads use authenticated
`GetNodeRuntimeStatus(node_name, version=1)` through the connected Core. Core
reads its own or a direct cluster node's store, or forwards once using its
private federation credential. Peer connection setup and the status RPC share
a five-second budget. This read never acknowledges status events. Both Cores
must support this RPC, with matching SDK/CLI builds; older Cores produce an
upgrade-required diagnostic. Model preparation and gateway commands also pass
through Core, retaining their selected owner and operation deadlines.

Owner-forwarded Job creation and executable-bundle replacement allow up to two
minutes to persist payloads and initialize Job data. Metadata-only updates,
ordinary reads, and connection setup keep the usual 15-second deadline. The
SDK allows 130 seconds for the corresponding definition submission, including
the owner's reply, and does not retry creation automatically.

Federated unary calls reuse authenticated HTTP/2 connections. Concurrent setup
is coalesced per peer, local identity, endpoint, and credential digest; the pool
holds at most 64 connections and 1,024 active or waiting requests. Idle channels
expire after five minutes. Credential or endpoint changes and transport failures
retire a channel after its current requests finish. Failed requests are never
replayed by the pool, and operation deadlines and durable review checks remain
unchanged. Streaming calls and independent peer probes retain their own channels.

Federated peer status uses an authenticated gRPC reachability check every five
seconds. Three consecutive failed checks mark a peer unavailable. One successful
check restores healthy status. Inbound advertisements preserve the receiving
Core's reachability result. Failed Job and Run refreshes mark cached summaries
stale.

Managed desktop Core requires its configured node identity at startup. The CLI
persists that identity independently of the network address and reports an
unnamed or mismatched Core as unready. After Wi-Fi changes, `mn runtime reconnect`
refreshes endpoint advertisements without restarting healthy Core processes.
Direct distributed-Erlang deployments retain their existing naming policy.

## Native SDK connections

Native SDK resource commands, including WIT callbacks, share a supervised
HTTP/2 connection to the configured SDK. Each call releases its lease when it
finishes. The pool retires failed connections and closes idle connections.
Other native SDK unary calls close their connections after each command.
If retirement of a previous definition's native resources
fails after a replacement commits, the replacement response retains its saved
revision and reports `resource_cleanup_errors`. These bounded records contain
the owned identities and `native_resource_cleanup_failed`, without raw command
diagnostics. The existing resource cleanup lifecycle can retry retirement.

## Services, recovery and archive

Retry-safe auxiliary services retain the same run during bounded delivery retries.
Exhaustion is durably reported before discarding the delivery. The owner commits a failed Run,
stops its workers and deregisters its services through normal finalization.
A discarded service command must not leave the Run advertised as running.
Late exhaustion notifications cannot revive paused or terminal work.

A service command that returns a failure without explicit `safe_to_retry: true`
finalizes its Run as failed through the same cleanup and persistence boundary.
This applies during startup, serving and resume, including auxiliary services
outside the workflow ledger. A known command failure must not become an automatic
whole-run clean restart. If a durable workflow loses its owner, the returning
owner verifies its latest checkpoint, takes a new lease and resumes the
interrupted step within the same Run and attempt. Core requests a final
checkpoint on orderly shutdown. Retry-safe command failures retain their
bounded durable delivery retries.

Checkpoint recovery also starts auxiliary entrypoints outside the workflow
ledger, so long-running services reconnect while completed workflow steps
remain preserved. A paused orphan releases its stale ownership lease before
an explicit resume acquires a new fenced lease.

Archive pauses schedules and durably cancels every active Run under the Job
start gate, including runs whose coordinator is no longer present. It waits for
terminal cancellation and retires registered definition resources on their recorded
execution owners before reporting `archived`. Cleanup failure leaves the change
unconfirmed and retryable; repeated archive reconciles remaining resources.
Terminal Run cleanup releases admission reservations before archive succeeds;
Job data, configuration and Run history remain available. Compose activation
preserves the definition Job/submission identity, and a failed prepare still
cleans the recorded project. Archive uses the same bounded five-minute owner
budget as deletion; surface timeouts leave room for that receipt.

Native Docker Compose service attempts report typed startup observations through
the existing worker-activity bridge. Serving requires a successful native project
health check and never completes a workflow step. The SDK binds manual-stop
projects to startup/service/shutdown phases during definition preparation; deploy
the matching SDK and Core together and prepare idle definitions again. Pause,
cancel and failure invalidate readiness, while exact project cleanup retains its
existing ownership contract.

## Jobs and run identity

Public Run list and detail projections expose `blueprint_id` from the retained
manifest metadata, or its graph identity when no explicit blueprint is declared,
matching Job identity rules. This applies to retained runs without rewriting
history and does not expose the manifest.

New generated run IDs use the job's initials and a fresh eight-character hex
suffix, for example `job_cv-baa84224` → `run_cv-a1b2c3d4`. Idempotent starts
persist that compact ID separately from their full internal request hash.
Existing IDs and explicitly supplied run IDs keep their original values.

Child plans (execute and stop) are limited to 128 KiB of compact UTF-8 JSON,
including task metadata and immutable artifact references. This accommodates
the admitted 128-step ceiling; large inputs and results remain in shared files
replicated by Syncthing. Older Core builds enforce 32 KiB, so deploy the matching
Core before submitting larger plans. Task and round limits are unchanged.

Child-round plan nodes accept an optional non-empty `label` of at most 1,024 UTF-8 bytes. Core persists it on the child instance and includes it in public topology events; omitted labels retain the template label or instance ID. Labels do not alter task identity, dependencies or execution.

Manifest-declared live-input commands retain entrypoint queue admission while
remaining independent of downstream model backpressure. Core verifies the input
ID, entrypoint, message class/type and payload schema against the active run's
immutable contract before applying this rule. Ordinary external messages still
check all downstream queues. This lets prompt and supervision controls remain
available while analysis or retrieval is busy; it does not grant model capacity
or bypass authentication, message limits, delivery or lifecycle checks.

When a suite coordinator sends a mailbox assignment, the recipient owner starts its prepared Job for that message. The normal resource queue applies. Supervisors can inspect the assignment in the inbox and the resulting execution in run history.

Verified event publications also maintain a portable
public-file inventory for SDK/API downloads. Terminal shared runs request a
Syncthing scan of their own committed output subtree so Docker writes replicate
promptly. Use matching Core and SDK sources for this delivery contract.
The public inventory remains readable to the host sync process under Core's
restrictive umask; private handoff receipt permissions are unchanged.

## Shared-file gRPC responses

Core and SDK peers with a shared Syncthing root negotiate automatic file
delivery for individual protobuf replies over 4 MiB, including stream frames.
The receiver verifies and decrypts the replicated file, then decodes the
ordinary service reply. Older clients retain inline delivery. See the wire
format and retention rules in [SPEC.md](SPEC.md#shared-file-grpc-responses).

Core authenticates private model, worker and resource calls to the node's
configured `MN_NATIVE_SDK_GRPC_TARGET` with its runtime-control credential.
This applies to inline and shared-file replies.

## Workflow preparation progress

Active preparation is reported as `mn.preparation.v1` receipts in
`preparations` on workflow snapshots, public steps and agents. Receipts contain
an opaque ID, step/agent/attempt identity, kind, generic purpose, phase, status,
nullable percent (0–100) and safe message. Model names, repositories, artifacts,
endpoints and raw backend messages are excluded from preparation presentation.
Download percentages reflect measurements; unknown loading progress remains
indeterminate and is separate from workflow completion.

`runtime_preparation_started`, `runtime_preparation_progress` and
`runtime_preparation_finished` share one identity and fixed timeout. Progress
never renews that timeout. The owner ledger retains safe progress for reconnects;
completion, cancellation and retries retire the active preparation.
`runtime_model_wait_started` and `runtime_model_wait_finished` describe gateway
requests whose loading and inference cannot be separated. Their durable wait
receipts never extend execution budgets and have no percentage. Upgrade Core,
SDK/common, API, CLI and desktop together to consume this contract.

## Job timeouts

Workflow step limits use asynchronous inspection at their soft deadline (300
seconds by default). Healthy SDK progress or a bounded external wait extends the
same attempt; liveness alone does not. Lazy platform preparation is excluded
from workflow and runner execution time, with its own bounded watchdog.
Native, Wasm and Docker runners stream this evidence live. Cancellation and explicit operation budgets remain enforced.

See [Job timeout ownership](JOB_TIMEOUTS.md) for the reviewed timeout
boundaries, event contract, dead-step detection, recovery and deployment.

Runner execution and cleanup share the adapter contract described in [Runner adapters and worker state](SPEC.md#runner-adapters-and-worker-state).

Every runner relays structured SDK activity live. Explicit workflow heartbeat controls remain authoritative, and the
declared step timeout triggers asynchronous ownership/progress inspection for
both fixed and child tasks.

## Activity-supervised workflows

`workflow.execution.supervision: "activity"` uses live SDK progress and process
heartbeats instead of an implicit batch elapsed deadline. Core requires Native runner
executor nodes with enabled, required agent beacons; buffered runners are rejected.
Step and command `timeout_seconds` values use the shared soft inspection and
inactivity contract. Explicit domain/tool/block operation budgets remain independent.

A step may run for any total duration while its progress sequence advances.
Automatic process/runtime beacons only establish liveness. Core tracks progress
per physical worker, rejects duplicate counters, and fails a step after five
minutes without progress with `workflow.step.progress_timeout`. Missing heartbeats
retain their existing failure and cleanup behavior. A bounded SDK external wait
carries a stable identity and allowance (at most one day); repeated beacons cannot
extend that wait. Pause excludes paused time from the progress clock. Progress,
wait identity and expiry survive persisted-ledger recovery. Only the owning step
boundary can commit completion; late heartbeats cannot revive terminal work.

Deploy matching Core, SDK and common components on every execution owner, then
reprepare saved Job definitions before launching new work. Existing failed or
running definitions and retained retry checkpoints are not rewritten.

## Workflow invocation identity

Before a workflow handler executes, Core admits its source delivery through the
owning ledger and returns the authoritative attempt context. Deliveries waiting
for dependencies are retried without running the handler.

Workflow messages keep attempt context between workers in the same logical step.
Docker and Native runners provide a stable
`MN_WORKFLOW_IDEMPOTENCY_KEY` per worker delivery; parallel specialists have
distinct keys. The original ledger key is available as
`MN_WORKFLOW_STEP_IDEMPOTENCY_KEY`. New logical steps receive their own attempt
through normal ledger admission.
Generated step sources collect multiple upstream deliveries under one attempt.
An upstream step can be a single worker with no step sink of its own; the source
then identifies the delivery by its workflow step or sending node.
Child-workflow workers keep the child instance's attempt across source, worker,
join and sink boundaries; the template identity does not replace the instance.

Coordinator progress and completion reports use a separate receipt for each
workflow attempt and runtime lease epoch. A pending source delivery readmitted
after a failed attempt can report its new context without colliding with the
previous acknowledged report. Replaying that same attempt stays idempotent,
and changed report bodies still fail validation. Deploy the updated Core on
each execution owner; a desktop-only update cannot change this runtime behavior.

Native runner auxiliary services receive `MN_WORKFLOW_RUN_ID` from the owning
runtime even when their initial message has no workflow headers. Runtime
workflow fields override definition-time environment values, matching the
Docker runner contract. This physical identity can differ from
the `MN_RUN_ID` execution identity and identifies the shared run-output folder.

## Workflow action allowances

Compiled `policies.workflow_budgets` declare named action limits for an actual
workflow run. The SDK's `RunActionBudget` uses authenticated resource commands;
the job coordinator owns atomic admission and persists reservations before
granting work. Core resolves the owner by the stable Job ID and actual workflow
run ID supplied by workers, independently of the execution's coordinator ID.
Isolated workers share that owner rather than copied local
counters. Duplicate requests/completions are idempotent; changed requests,
foreign scopes and stale runs reject. Unknown starts stay charged. The allowance
survives checkpoint recovery and resets only for an explicitly new workflow run.
Provider effects still need their native journals. Deploy the matching dev30
SDK/blocks and Core support together; offline tests do not qualify a live rollout.

Public workflow definitions retain the SDK's service startup/shutdown metadata
so clients can finish startup progress when a live service begins serving.
The actual service step remains running until its owning lifecycle ends.

## Resource availability and waiting for a busy PC

Resource node reports include `cpu_load_average_1m` from the native hardware
snapshot. Missing samples are null. This is one-minute CPU load, distinct from
CPU utilization and reserved capacity.

Federation synchronization republishes the owner's current hardware snapshot
on every successful refresh, including container installations without a host
`node-identity.json` file. Connected peers therefore observe memory released by
unloaded models. Native sampling runs every 30 seconds and peer refresh normally
runs every five seconds.

Run detail (`GetRun`) includes `placement.owner_node`, `placement.node_label`,
and `placement.reservation`. The reservation reports `state` (`reserved`,
`queued`, `unreserved`, or `unavailable`), allocation `mode`, and numeric
`cpu_cores`, `memory_mb`, `disk_mb`, `gpu_count`, and `gpu_memory_mb` when known.
These quantities come from the owner's current admission claim, including
paused runs and terminal cleanup; they are not measured utilization. Private
device, model, volume, and cleanup metadata are excluded. Collection projections
remain compact and do not perform a reservation read for every listed run.

A run reserves its declared CPU, RAM, disk and compatible GPU capacity. Compatible
shared runs can use the same PC; a definition without a resource profile retains
whole-PC exclusivity. Manual starts check availability first and require an
explicit queue choice when busy. Queued work starts after verified cleanup frees
enough capacity. `paused` retains the reservation. Read
`admission` on the Run and inspect its `queue_<run_id>` schedule; cancelling that
schedule cannot stop a run that has already begun. Core and native SDK peers must
advertise `resource_admission_v2`. See [Run resource allocation](docs/resource-allocation.md).
Federation refreshes carry each PC's reservations and queue into node/resource
reports. Existing prepared Jobs keep their owner until an explicit idle Job move
transfers the definition and data; refreshing capacity does not move them.
Admission ownership overrides historical execution placements, so a remotely
owned run cannot create a phantom local reservation. Verified cleanup resumes
queued work automatically, including after the admission service restarts.
Keyed starts retain Redis-backed request identities and receipts across Core
restart, including reconciliation after an interrupted receipt write. Queue
schedule revisions advance on mutation so stale cancel/reschedule controls fail.

After admission, SDK-staged inputs may still be replicating to the owner PC.
The job coordinator keeps the run `pending`, publishes `submission_storage_waiting`,
and starts work automatically after its inventory and every file pass verification.
Both immediate and queued starts use this same gate. Incomplete replication
does not request human review or fail admission; invalid metadata and the existing
`MN_SHARED_STORAGE_READY_TIMEOUT_SECONDS` deadline still fail before any input is
delivered. Cancelling while waiting prevents a later start.
`tests/e2e/submission_readiness_test.exs` covers delayed inventory/files, partial
and corrupt copies, queue dispatch, cancellation, timeout and invalid metadata
through stable Job launches with an isolated Redis namespace and temporary files.

## Runtime delivery flows

Runs use `delivery_version: 2`; version 1 delivery and outbox bypasses are
unsupported. Deploy Core, native SDK (including the job-response component),
API, and monitor together. Distributed agent startup rejects workers that cannot
serve the recorded version. Federation forwards channel, cursor, receipt identity,
and overload information; an owner that ignores protected channels is rejected.
Do not downgrade an owner while v2 runs or their retry checkpoints remain active.

See [SPEC.md](SPEC.md) for queue guarantees, correlation, replay, and compatibility details.

## Ordered run controls

`PauseRun`, `ResumeRun` and `CancelRun` accept an optional `request_id` and return
an accepted command receipt, not a promise that the physical transition has
finished. `GetRunControl(run_id, request_id)` reads that exact receipt through
the same authenticated owner routing. Omitted IDs are generated by Core;
clients that need to recover a lost response must supply and retain an ID.
`GetRun` includes the latest 16 control receipts for diagnostics. Start retains
its existing `RunStartRequest` admission and idempotency contract.

Each run has one durable FIFO queue, at most 16 pending commands and 128 recent
receipts. Retired receipt identities remain queryable for seven days; terminal
history also expires seven days after the queue empties. IDs cannot be reused
with a different action or queued-only precondition. Stop supersedes pending
pause/resume commands. Other runs advance independently. A persisted claim
precedes dispatch; a restarted observer follows the original effect rather than
replaying a mutation. Missing execution proof after 30 seconds or an unfinished
transition after 30 minutes produces a failed receipt requiring review, without
claiming that uncertain work was stopped. These are runtime transition budgets,
not client connection deadlines.

Phases distinguish `queued`, `dispatching`, `waiting_for_previous_transition`,
`waiting_for_cleanup`, `waiting_for_readiness`, `completed`, `needs_review` and
`superseded`. Pause completes only after owned commands stop. Resume follows
successful cleanup and completes only after all required services report
`serving` for the new `control_generation`. Late receipts from an earlier pause/
resume cannot establish readiness. Stop uses the durable cancellation fence.
The command receipt completes after Core acknowledges owned worker and native
resource cleanup and drains the run's native requests. A queued-only stop keeps
the admission race guard and records a failed receipt if the run has started.
Service readiness failures produce a terminal control receipt.

Runner adapters expose `control_profile/1`: `restart_after_stop` and `readiness`.
Native runner and DockerWorker recognize the shared SDK `monitored_service` entrypoint
and permit its one-use resume token after proven cleanup. DockerCompose supplies
the same readiness contract natively. Ordinary batch invocations retain their
existing uncertain-effect protection. No blueprint identity
participates in control selection.

Deploy matching Core and SDK/native/MCP components on ingress and execution
nodes. Pre-journal MCP transition records have no correlated completion proof;
they resolve to `control_receipt_unavailable` and require a fresh explicit action.
They are never inferred successful from a later run status or automatically
replayed.

## Retry failed runs

`PlanRunRetry` verifies recovery eligibility; `RetryRun` submits the verified
attempt/checkpoint selection with an idempotency key. These commands recover a
failed run under its existing run and stable job IDs, with a new attempt and
fenced lease epoch. `ResumeRun` continues paused work; it does not retry failures.
The CLI and OtterDesk use these same Core commands.

Logical checkpoints retain completed outputs, unfinished inputs, child-workflow
state and dynamic graph revisions. Recovery restores the ledger rather than
seeding the entire workflow or restoring process memory. Missing inputs, changed
bundles, corrupt artifacts, reset job data, active cleanup and uncertain external
effects block dispatch with a reason. Executor/module replay requires a declared
idempotency contract or a verified artifact handoff receipt; uncertain dispatches
remain blocked. Logical effect keys survive retry while delivery IDs change.
Dependency skips caused by a failed predecessor reopen on retry. Their reasons
are read from verified checkpoint output artifacts as well as inline outputs;
intentional branch skips and mapped-work placeholders remain preserved.
Unstarted downstream steps may obtain their first input when an unfinished
predecessor completes. Retry planning uses the saved graph edges to distinguish
them from entrypoints and already-dispatched steps, which require retained input.

Only explicitly supplied fields declared in manifest metadata
`run_retry.configuration_fields` may change. Fields declare `type: integer`
with `minimum`/`maximum`, or `type: string` with `allowed_values`. Original inputs,
workflow topology and result-defining configuration remain immutable. SDK contexts
receive `MN_RUN_RETRY_JSON` with effective overrides and preserved active usage.
An allowance of 60 minutes after 20 minutes of execution leaves 40 minutes;
queued, paused and failed intervals do not add to the durable run clock.
Executor invocations refresh their retry context from the fenced Core record
after queue admission, so preparation and paused intervals are not charged by a
stale startup context. A missing running lease blocks external invocation.

Failed control records, checkpoints and referenced bundles/artifacts are retained
until explicit run/job deletion or job-data reset. Logs and delivery history keep
their bounded retention. Resource status reports `retry_checkpoint_storage`.
Historical files alone do not establish eligibility: planning must verify the
remaining Core record and supported checkpoint. Run retry is manual only.
Artifact capture and retry verification have a bounded 60-second helper deadline.
Repeated immutable descriptors are checked once within each verification; every
new verification still checks the retained bytes and rejects changed hashes.

Oversized prompts use Membrane CPU preparation first, then optional original-ID
selection on the existing LiteLLM `default` route. No dedicated compressor model
is prepared. Managed SDK turns also retain source-backed working checkpoints.

## Job backup transport

`ExportJobBackup(JobRequest)` streams bounded `JobBackupChunk` files from a
quiescent stable job. `RestoreJobBackup(stream JobBackupChunk)` checks the complete
`mn.backup.v3` inventory and creates a fresh job definition with copied data.
Both RPCs require v1 requests, client identity, and runtime identity, and are
denied in network-only mode. Export follows the authoritative federated owner.

Snapshots include the archived bundle, persistent job data, retained run/event
history, artifacts, payload blobs, current staging and retained historical
staging. Start/resume is serialized with export. Source executions are preserved
as evidence under `.mn-restore/<source-job-id>` rather than replayed; schedules
receive fresh identities and remain paused. Restoring never overwrites an existing
job. The SDK owns ZIP64 transport, full offline wheels/images/models, host
compatibility and hardware preflight, and fresh native resource preparation.

The file protocol bounds chunks to 1 MiB, entries to 100,000 and uncompressed
content to 128 GiB; path, symlink, duplicate, inventory and checksum failures reject
restore. Earlier internal `mn.backup.v2` snapshots are not accepted by these RPCs.
Upgrade the generated SDK bindings and API/CLI adapters with Core.

Native runner wheel capture and platform inspection use the existing native
`PrepareRuntimeModel` transport with `purpose=job_backup`. Core forwards these
Python requests without selecting a default model; the native SDK/CLI owns
execution-platform wheel builds and fresh offline virtual environments.

## Native event executors

A static service whose workflow phases each bind one native event executor is
supervised as a live event graph. Both omitted dynamic configuration and the
compiler's explicit `dynamic: {enabled: false}` form are static. These phases do
not enter the finite DAG
ledger: completing one scene must not suppress the next delivery. Core retains
the physical output-run identity across callbacks and pause/resume. Durable
delivery, event-state transitions, publication replay and per-callback runner
limits still apply. Batch jobs, mixed services, dynamic DAGs and child workflows
retain finite-step admission. Updating Core does not recover events an older
runtime already acknowledged without execution; a stalled service needs an
explicit new run after the update, preserving its previous evidence.

Native SDK event blocks use `mn.block_events/v1`. Core advertises the supported
protocol to runners, validates the declared port/observation contract and applies
state only against the exact previous reference (or the same next reference on
replay). Stale transitions cannot overwrite later state. Emission idempotency keys
remain stable across retries. The SDK's process hook supplies logical-port values;
Core keeps routing, delivery and logical completion. This is source work requiring matching
SDK/blocks dev27 for the base event contract. CCTV v5.1 now uses native ingress
with the dev32 additions below; its three downstream workers remain pending.

Matching dev32 source adds event file publication. The SDK verifies
`outputs.published_files` without copying public names. Core accepts the event's
state transition first, then verifies every receipt/file and materializes outputs
under the physical run and configured submission output directory. Stale events
cannot overwrite later reports. Same-next replay repairs delivery after sandbox
cleanup without another domain invocation. Required copy errors retry; optional
copy failures produce `block_publication_warning` events. Integrity, path and
policy failures reject. Core advertises the publication protocol to runners;
the new SDK rejects missing support before hooks execute. The offline tests use
synthetic transports and do not qualify live CCTV hardware.

Child workflow start, plan-commit and round-complete events publish bounded
`topology_delta` step/edge metadata for the newly active planner or task DAG.
The projection excludes task inputs, outputs and artifact contents, allowing live
monitors to discover runtime-created steps without transferring large blobs.

## Running-time measurements

Run persistence maintains `running_time` (`accumulated_ms`, `active_since`,
`complete`) in durable records and live projections. Co-worker analysis exposes
these fields through the existing run JSON contract. Queue and pause intervals
are excluded; an interrupted coordinator session retains observed time and marks
unobserved recovery gaps incomplete. Historical records are not backfilled with
wall-clock estimates. No new gRPC method or protobuf fields are required.
Run projections expose `run_data_ref` with only the prepared submission ID,
physical workflow run ID and `syncthing` storage identity. This binds numeric
usage to the public execution while it is active, without exposing manifests,
host paths, inputs or output content. Missing/invalid identities omit the
reference; consumers must verify replicated run identity before reading usage.

## Runtime activity

Runtime events use the shared [`mn.runtime.event.v1` contract](SPEC.md#standard-runtime-activity),
including level, blueprint owner, UTC timestamp and actor attribution.
The SDK selects meaningful activity for the CLI, API, desktop and web monitors;
raw events remain available for diagnostics.

## Runners

DockerWorker starts a stopped prepared container in place when a run uses it
after runtime shutdown. It leaves running containers untouched and fails before
dispatch when the prepared container is missing or paused; image preparation
and replacement remain owned by the SDK.

### Service binding on the execution node

DockerWorker binds Membrane endpoint, authentication, observability and serving
counter settings from the execution node as one service configuration before
launch. A submitter's credential cannot authenticate a different node's service.
Missing execution-node endpoint/authentication fails before dispatch. Secrets
stay in the trusted runner environment and are excluded from diagnostic output.

Run placement failures expose bounded measured resource blockers to the SDK.
With updated Core and SDK services, callers receive the existing problem codes
(for example `MN_GPU_MEMORY_UNAVAILABLE` / `2001`), a friendly PC name, free
memory versus required memory, and safe remediation. Admission requirements are
unchanged. See [SPEC.md](SPEC.md) for the versioned admission detail contract.

### Runtime and surface separation

Core exposes the authenticated `RuntimeControlService` gRPC gateway. Host lifecycle,
blueprint preparation and native execution services belong to `mirrorneuron-runtime`
(`mn_runtime`), while CLI/API use the same SDK connection locally and remotely.
Runtime-only installations need no application surface. See the
[role and connection contract](../mn-deploy/docs/installation-roles.md).

DockerWorker binds its ordinary SDK and model-control Core target together with
the execution owner's Core credential for each invocation. Saved submitter
addresses and credentials cannot override that binding, and administrator or
surface-control credentials are not forwarded to workers. The target uses the
owner's Docker host bridge and advertised gRPC port, or the owner's explicit
`MN_RUNTIME_MODEL_CONTROL_TARGET`. Credential rotation and existing Job definitions
therefore take effect on the next invocation, without a blueprint workaround.

### Blueprint diagnostics from Native

Native runner supplies invocation-owned `MN_BUNDLE_ROOT` and
`MN_BLUEPRINT_MANIFEST_PATH` bindings so installed SDK handlers can load the
staged blueprint descriptor. A source manifest lookup must not depend on the
handler's `site-packages` directory. Deploy the updated Core on execution nodes;
a desktop-only update cannot repair this runner contract.

Command failures preserve their `mn.error.v1` code, exit status, runner, attempt
count and sanitized diagnostic tail through workflow failure and run completion.
The summary uses the last diagnostic line; long traceback prefixes cannot hide
the final exception. Existing shortened historical errors remain shortened.

### WASI 0.3 workers

Wasmtime is the default sandbox. Set `wasm_component` to a
bundle-relative component binary built for `wasm32-wasip3`. The Core image
includes Wasmtime 51 and the run-service embedder. On a native executor,
install the Wasmtime CLI and build `native/wasmtime-runner` with
`cargo build --release --locked`. Put both executables on the executor's
path or set `MN_WASMTIME_BIN` and `MN_WASMTIME_HOST_BIN`. The submission
host uses `wac` to compose the declared WIT skills. Read mapped inputs from
`/job/mirror_neuron_input.json` and return a JSON step result on stdout.

WIT knowledge queries and model calls can prepare weights on first use. Core
polls the native SDK while the guest waits. A pinned GGUF download can exceed
the step timeout while bytes advance. Deploy the matching Core and native SDK
on the nodes serving those calls.

## Response tool descriptions

Bounded response-agent tools accept an optional non-empty `description` of at
most 1,200 Unicode code points after trimming. Core preserves this planner
guidance without changing effects, argument validation, or execution authority.
Deploy this validator with the matching SDK common and job-response packages
before loading description-bearing blueprint declarations.
Core also accepts the SDK-derived manual (at most 64 KiB), standard Job activity
watch, bounded blueprint input schemas for user tools, and schema-checked fixed
polling arguments. Existing scalar tool declarations remain valid. The SDK owns
validation of individual tool values against the blueprint-authored schema.

## Model gateway and residency

The Core image pins LiteLLM 1.100.1 with a reviewed build-time usage
normalization correction. Streaming provider counts, including reasoning and
cache details, survive gateway forwarding without extra counting requests.
The build verifies the upstream source hash and exercises real streaming
parsing against a local synthetic server. Rebuild the gateway image after
upgrading Core source; source sync alone does not change its installed library.

`Dockerfile.litellm` builds a gateway image with LiteLLM 1.108.4, which supports
context-window escalation in configured complexity routers. It uses the existing
Core image as its base and runs the same streaming usage tests. Configure a
master key and gateway client credentials before switching the live proxy to
this image.

Checkpoint retries retain their run ID and use `MN_ATTEMPT_ID` for managed-model
ownership. Preparation, gateway requests, native records, and terminal cleanup
carry the same attempt identity. Finishing an attempt closes only its model
references; a later attempt can prepare the model without reopening the old
attempt. Delayed cleanup and garbage collection cannot release a later
attempt's model. Unversioned callers keep their existing run-scoped fences.
Upgrade Core, the native SDK, gateway callbacks, and prepared worker SDKs
together; saved worker images keep the SDK version with which they were built.

The LiteLLM gateway defaults to five concurrent completion calls and five
concurrent embedding calls per model group. Its private model-owner routes
also use `max_parallel_requests: 5`. Set `MN_LITELLM_MAX_CONCURRENT_REQUESTS`
and `MN_LITELLM_MAX_CONCURRENT_EMBEDDINGS` to apply lower per-group limits;
queue size and timeout settings remain independent.

## Context engine

Membrane keeps complete runtime text and durable receipts as Markdown, with
one disposable DuckDB index per job. It does not schedule tools or change the workflow DAG.
The development Compose template also publishes authenticated Membrane gRPC
on `127.0.0.1:${MN_CONTEXT_HOST_PORT:-50052}` for host-native SDK responders;
Docker clients retain the internal service address.
Read [Context memory and compression](https://github.com/MirrorNeuronLab/mn-docs/blob/HEAD/context-memory.md)
for that contract.

## Regenerate the protobuf bindings

Both scripts need `protoc` and `uv`.

Regenerate the cluster contract and Python bindings with
`bash scripts/generate_cluster_proto.sh ../mn-sdk/python` (requires protoc and uv).

Regenerate the Job wire bindings in Core and the sibling SDK with
`bash scripts/generate_job_proto.sh ../mn-sdk/python` (requires protoc and uv).
