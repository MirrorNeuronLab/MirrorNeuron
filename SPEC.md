# MirrorNeuron Core Specification

Retry-safe auxiliary services retain the same run during bounded delivery retries.
Exhaustion is durably reported before discarding the delivery. The owner commits a failed Run,
stops its workers and deregisters its services through normal finalization.
A discarded service command must not leave the Run advertised as running.
Late exhaustion notifications cannot revive paused or terminal work.

A service command that returns a failure without explicit `safe_to_retry: true`
finalizes its Run as failed through the same cleanup and persistence boundary.
This applies during startup, serving and resume, including auxiliary services
outside the workflow ledger. A known command failure must not become an automatic
whole-run clean restart. On owner loss, a durable workflow resumes its last
verified checkpoint. Retry-safe command failures retain their bounded durable delivery retries.

Checkpoint recovery seeds auxiliary entrypoints outside the workflow ledger.
Completed workflow entrypoints are preserved and unfinished steps resume through
the ledger. Paused orphan recovery releases the recorded lease before manual
resume acquires a new fenced lease; it does not automatically unpause the Run.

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

Public Run list and detail projections expose `blueprint_id` from the retained
manifest metadata, or its graph identity when no explicit blueprint is declared,
matching Job identity rules. This applies to retained runs without rewriting
history and does not expose the manifest.

Public Job and Run projections, in lists and in details, expose the boolean
`air_gapped`. The SDK records it as `mn_air_gapped` in the manifest metadata when it
prepares a definition, and blocks internet access to match. It is `false` for
definitions without that value. A Run reports the value of its own retained manifest.

## Workflow preparation progress

Active preparation is reported as `mn.preparation.v1` receipts in
`preparations` on workflow snapshots, public steps and agents. Receipts contain
an opaque ID, step/agent/attempt identity, kind, generic purpose, phase, status,
nullable percent (0–100) and safe message. Model names, repositories, artifacts,
endpoints and raw backend messages are excluded from preparation presentation.
Download percentages reflect measurements; unknown loading progress remains
indeterminate and is separate from workflow completion.

`runtime_preparation_started`, `runtime_preparation_progress` and
`runtime_preparation_finished` share one identity and timeout. Ordinary setup
has a fixed deadline. A host-observed WIT model download can declare
`timeout_policy: "download_inactivity"`. Only a new high-water mark in
downloaded bytes renews its inactivity allowance. The owner ledger retains safe
progress for reconnects. Completion, cancellation and retries retire the active
preparation.

A client that prepares a model through Core polls `GetResource` with the
`x-mn-preparation-id` and `x-mn-preparation-node` headers. Core requires a client
or peer identity, reads the progress from that node's native SDK, directly or
through one federation hop, and returns only the requested preparation. This
stays a read, so a Core or host that does not know the headers reports no
progress and never starts work.

`runtime_model_wait_started` and `runtime_model_wait_finished` describe gateway
requests whose loading and inference cannot be separated. Their durable wait
receipts never extend execution budgets and have no percentage. Upgrade Core,
SDK/common, API, CLI and desktop together to consume this contract.

## Current contracts

Only current runtime contracts are supported. Admission snapshots require schema 3; older reservations and pre-policy request fingerprints are rejected without migration. Native resource cleanup uses its ownership registry. Old runner names, including `HostLocal` and `OpenShell`, are unsupported; refresh a saved job from its blueprint. Configure the context engine with `MN_CONTEXT_ADDR`.

Backward compatibility and automatic migration of obsolete state are unsupported.

Malformed manifest containers, resource entries, input rules, and dynamic workflow
patches produce validation errors before execution. Invalid regular expressions
and values that cannot be represented as JSON must not crash validation or become
empty objects. Bounded diagnostic strings preserve UTF-8 boundaries. Unknown
runner event names remain strings rather than creating runtime atoms.

Persistence success requires every required Redis transaction result to succeed,
including retention writes. A recovery evaluation must persist its running state
before dispatch. Readiness requires a running deployment at the deadline;
an unfinished start is not readiness. Federation registry mutations serialize
per registry file with distinct lock ownership for each calling process.

## Job timeouts

Workflow step limits use asynchronous inspection at their soft deadline (300
seconds by default). Healthy SDK progress or a bounded external wait extends the
same attempt; liveness alone does not. Lazy platform preparation is excluded
from workflow and runner execution time, with its own bounded watchdog.
Native, Wasm and Docker runners stream this evidence live. Cancellation and explicit operation budgets remain enforced.

See [Job timeout ownership](JOB_TIMEOUTS.md) for the reviewed timeout
boundaries, event contract, dead-step detection, recovery and deployment.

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

Resource node projections preserve the native hardware snapshot's optional
`cpu.load_average_1m` as `cpu_load_average_1m`. Missing samples remain null.
This is measured one-minute load, not a reservation or CPU utilization ratio;
clients must label it accordingly and avoid treating unknown nodes as idle.

Each federation synchronization publishes the current owner hardware and admission
snapshot before synchronizing job inventory. This authenticated refresh uses the
running node identity and existing peer credential; it does not depend on a
host-side `node-identity.json` file being present inside the Core container.
Three failed authenticated probes retire any blocked inventory synchronization.
Offline peers receive health probes without inventory requests. A successful
recovery probe starts a fresh synchronization immediately, preserving stale
projections until the owner supplies current summaries.

Child-round plan nodes accept an optional non-empty `label` of at most 1,024 UTF-8 bytes. Core persists it on the child instance and includes it in public topology events; omitted labels retain the template label or instance ID. Labels do not alter task identity, dependencies or execution.

## Managed model residency

Managed llama.cpp models are retained by physical run identity on the native owner node.
Completion, failure, cancellation and deletion release those references. The last
reference stops the native model server after active requests drain. The host
retains the downloaded weights and model configuration.
Concurrent runs (including runs of the same definition) keep independent
references. Paused runs retain their models. SDK-managed gateway requests also
retain the actual serving owner, including fallback routes.

Terminal run markers reject late preparation or requests. Failed unloads retain
retryable ownership records; the native resource reconciler retries when Core
confirms a terminal run, and preserves ambiguous ownership. Existing untracked
or interactive models are not automatically swept. Workers, native SDK/gateway,
and Core must be upgraded together for automatic terminal cleanup; changing
source does not update an installed binary runtime.

## Purpose

Native SDK `SetResource` callbacks lease a supervised HTTP/2 channel to the
configured endpoint. Authentication is per RPC. Each attempt releases its
lease on return or exception. The pool drains retired channels and closes idle
channels after five minutes. Other native SDK unary commands close their owned
channel on return or exception. Connection cleanup never replays a command.
A committed Job bundle replacement remains committed when retirement of its
previous native resources fails. Its response reports JSON-safe `resource_cleanup_errors` with
the exact owned resource identities and `reason: native_resource_cleanup_failed`;
raw native command diagnostics are excluded. Ownership records remain available
for the existing cleanup retry path.

Docker workers receive the stable `MN_JOB_ID`, like Native workers. Artifact receipts
and lease checks retain the physical execution identity; crossing a runner boundary
does not change the Job identity seen by SDK handlers.

A Docker worker's sandbox mounts its own job storage, so outputs need no transfer.
The mount excludes other jobs and the runtime home.

MirrorNeuron Core is the Elixir/OTP execution runtime for durable,
message-driven workflows. It loads executable manifests and job bundles,
supervises long-lived runtime nodes, schedules work across local or clustered
resources, persists lifecycle state, and exposes control and observability over
gRPC.
For SDK-staged shared submissions, terminal runs publish `outputs/runs/<run-id>/.mn_completion.json`
with the final status and an inventory of durable regular files. The submitting
host uses this receipt to wait for replication before copying declared outputs.
Before publishing the receipt, Core gives the shared volume's owner read access
to the inventoried output files and traversal access to their directories.
Private output modes are preserved. The execution journal stays with its runner.
Core never writes to a submitter-only host path on a remote worker node.
After committing that receipt, an enabled Syncthing integration requests a scan
of the owning submission's output subtree. The request uses the configured local
advertise host, GUI port, folder ID and API key, with a bounded timeout and no
redirects. This publishes Docker bind-mount writes promptly without waiting for
the periodic folder rescan.

Accepted event publications and explicitly enabled isolated exports maintain
`.mn-published-files.json` (`mn.published_outputs/v1`) after verified file delivery.
The portable inventory contains only declared public names, kinds, byte sizes and
SHA-256 values; private handoff records are excluded. Local process locking and
atomic replacement merge up to 10,000 entries / 8 MiB without losing concurrent
publishers or reordering existing entries. Isolated exports retain a copy in the
physical run as well as the configured destination. Matching SDK download
projection verifies these files without relying on domain result JSON fields.
The public inventory is atomically published with mode `0644`, independently of
Core's umask, so the host Syncthing process can read root-owned metadata. Private
handoff receipts retain their existing permissions.

This specification covers only Core. Source-manifest compilation, terminal and
HTTP adapters, domain blueprints, reusable Python agents/skills, context memory,
and desktop presentation are separate contracts consumed by Core.

## Public Surfaces

Scheduling admission reads durable execution records to account for active and
paused resource reservations. Compact monitoring summaries omit placements and
must not be used to decide which ports, devices, or capacity are available.

- `MirrorNeuron`: in-process job, deployment, schedule, cluster, inspection,
  backup, and control facade.
- `lib/mirror_neuron/grpc/` with `proto/*.proto`: remote control,
  observability, job, cluster, and durable operation services.
- executable job manifests and bundles accepted by `JobBundle`/`Manifest`.
- Redis-backed job, cancellation, operation/event, delivery, schedule,
  deployment, and snapshot records.
- structured runtime events, error envelopes, artifacts, and runner results.

Exact function and RPC definitions are authoritative. Changes to these surfaces
are compatibility-sensitive.

### Shared-file gRPC responses

Core, the native runtime and their clients negotiate this response-only format
with `x-mn-shared-response: v1`. The limit is the serialized size of each
protobuf message, including streaming frames. Messages up to and including
4,194,304 bytes are inline. Older clients continue receiving ordinary protobuf.

An oversized message produces a 78-byte frame containing the six bytes
`00 4d 4e 47 52 01`, an unsigned 64-bit big-endian plaintext length, a
32-byte SHA-256 digest and a random 32-byte AES key, in that order. A protobuf
message cannot begin with field zero. The corresponding file at the shared
root is `grpc-response-v1-<lowercase hex digest>.bin`. It contains a 12-byte
nonce, AES-256-GCM ciphertext, and a 16-byte tag. The protobuf descriptor's
full name is the authenticated additional data. The digest covers the complete
file. Each publisher atomically renames a complete ciphertext file before sending
the reference. Paths and keys of other artifacts are never accepted as locators.

Readers allow up to 60 seconds for Syncthing replication and verify the file
before decoding. A missing or corrupt file fails delivery of the completed RPC.
Multiple readers can retrieve the same reference. Published files older than
24 hours are eligible for hourly cleanup on subsequent publications.

## Runtime Model

For keyed Job and schedule creation on one Core, a reservation serializes
overlapping matching requests. A different payload conflicts. If the owner
process exits without returning, the retained outcome is unknown and the
gRPC request fails with a failed precondition on replay. Ordinary raised
exceptions release the reservation. Receipts are process-local, expire after
24 hours and may be evicted at 10,000 entries. Reconcile authoritative state
before retrying an uncertain external effect.

A stable job definition owns a validated bundle, resolved configuration,
schedules, storage declarations, owner node, lifecycle state, data generation,
and persistent `job_id`. Batch jobs retain one-to-many execution history and
each intentional execution creates a distinct `run_id`. An executable manifest
whose authoritative `type` is `service` instead retains at most one attached
run; pause and resume preserve that run identity. Retry and recovery attempts
retain their run and use an independent attempt identity. Public stable-job responses are bounded projections: they
carry a durable bundle reference and lifecycle/configuration metadata, never
the embedded expanded manifest, private runtime paths, or the full run-ID
history. The detail projection includes only the sanitized native-resource
ownership identity needed to distinguish a durable prepared definition from an
abandoned node-local preparation; it never exposes cleanup commands or paths. A submitted bundle is loaded, normalized, validated, checked
for services and requirements, admitted to resources, and started under
per-run supervision.

Automatically generated run IDs use `run_<job-initials>-<8 hex characters>`;
standard `job_<initials>-<8 hex characters>` IDs retain their initials, while
operator-defined job names supply word initials. Keyed starts persist the chosen
compact run ID before dispatch and retain the full request digest separately for
idempotency. Previously persisted and explicitly supplied run IDs are unchanged.

Before a workflow handler executes, Core admits its source delivery through the
owning ledger and returns the authoritative attempt context. Deliveries waiting
for dependencies are retried without running the handler. When the last awaited
parent completes, the ledger redelivers the blocked step in the same transition.
That redelivery ends the deferral hold, so the step starts without waiting for a
delivery poll or a health check. Both remain the fallback for a lost wake-up.
Scattered items are likewise dispatched as soon as their source completes.
Each deferred delivery retains its own retry deadline. Reclaiming or acknowledging
one delivery cannot postpone other pending retries until the normal lease scan.
Generated step sources and declared stream or collector entry agents admit every
upstream delivery into the same owning attempt. An upstream step may be one worker
without a step sink; the source then identifies the delivery by its workflow step
or sending node. A root worker with `stage_run_inputs: true` stores the run inputs
as an artifact, so that later step sources can resolve them.
A direct collector opts in with
`workflow_complete_step: false`; ordinary single-delivery workers retain their
message-specific attempt fence. This permission belongs only
to those declared entry agents; other handlers cannot borrow a different
delivery's attempt. Child instances are admitted by their instance step ID,
and routing within their compiled template retains that instance's context.
Targets following child work consume the final ledger-owned parent output;
the parent sink's preliminary notification cannot start those targets.
For a single-delivery step with several parents, later triggers from declared
upstream edges are acknowledged as redundant while its owning attempt runs.
They neither execute another handler nor fail the run. Unrelated deliveries
remain rejected by the message-specific fence.
The same rule applies when a ledger-generated failure trigger races the parent's
output: either can open the fallback attempt, and the later trigger is ignored.

Static services whose declared phases each bind exactly one native
`mn.block_events/v1` executor use event delivery rather than finite DAG admission.
Core does not gate subsequent callbacks on an earlier callback's logical
completion. The compiler's explicit `dynamic: {enabled: false}` form is
static for this classification, just like an omitted dynamic configuration.
Their physical output-run identity remains stable across callbacks
and pause/resume; delivery ACK/retry, event-state fencing, publication replay and
explicit per-callback runner limits remain authoritative. Mixed services, batch
jobs, dynamic DAGs and child workflows retain ledger admission. This does not
replay an event already acknowledged and skipped by an older Core; recovery of
that stalled service requires an explicitly new run with the updated runtime.

Routing within one logical step retains its attempt, deadlines, graph identity
and step idempotency key. Crossing a logical-step boundary clears that context
for the destination's ledger admission. Runner `MN_WORKFLOW_IDEMPOTENCY_KEY`
identifies the individual worker delivery, derived from the step key, target
agent and stable message ID. It survives transport replay and retries of the
same logical input. A retry carries the original effect identity down the same
route, so completed workers can recover their own receipts. Different inputs,
parallel branches and distinct output routes retain independent identities.
`MN_WORKFLOW_STEP_IDEMPOTENCY_KEY` retains the current attempt's ledger key;
completion and stale-attempt fencing continue using the original message headers.
An admitted handler records its failure through the same durable outbox as a
successful result. The ledger owns the next attempt. Redelivery of the failure
report does not execute the failed handler a second time.

Native runner binds `MN_BUNDLE_ROOT` to its staged invocation copy and
`MN_BLUEPRINT_MANIFEST_PATH` to that copy's `runtime/manifest.json`, overriding
inherited or definition-time paths. Installed SDK handlers use this binding;
their package location is not the blueprint location.

Runner command failures retain a structured `mn.error.v1` receipt through the
workflow ledger and terminal run action. `runtime.command.failed` carries the
exit code, runner and attempt count, a concise final diagnostic line, and a
secret-redacted bounded output tail so Python's final exception survives long
tracebacks. Raw stdout/result payload copies are excluded from this receipt.
Retry events publish the same readable description and structured error.

Native runner uses the same runtime workflow-environment projection as Docker
runner. Auxiliary messages without workflow headers receive the owning
physical workflow run ID from runner options. Runtime workflow values outrank
definition-time environment values; `MN_RUN_ID` retains the execution identity.

The service workflow entrypoint has no implicit batch deadline or beacon
deadline. An explicit entrypoint `timeout_seconds` and optional
`beacon_timeout_ms` remain authoritative; downstream and batch steps retain
their bounded defaults.
An inactive stable job may atomically replace its executable bundle only when
the graph and blueprint identities are unchanged. Replacement preserves job
data, schedules, and run history. Run preparation rewrites only run/attempt
identity and run-output locations; submission IDs, containers, input roots,
and definition-owned resources remain immutable until a later bundle
replacement retires them.
For SDK-staged local inputs, Core verifies the versioned
`mn_storage.inputs.readiness` inventory on the owner node before it seeds a
workflow entrypoint. The run remains `pending` while Syncthing catches up,
emitting rate-limited `submission_storage_waiting` events, then emits
`submission_storage_ready` and dispatches automatically. A non-ready tree
fails before any source message after the configured
`MN_SHARED_STORAGE_READY_TIMEOUT_SECONDS` inactivity interval (default 1800) with a
`submission_storage_timeout` event. Verification runs asynchronously; observed
byte growth or newly verified files renews the inactivity allowance, and repeated
snapshots do not. Legacy submissions without an inventory
remain immediate. Fresh and FIFO-queued starts both delegate staged-input
readiness to this coordinator gate after admission. An inventory or file still
replicating is not a terminal admission failure or a human-review request;
malformed inventory metadata remains a terminal validation failure. Cancelling a
pending run prevents later readiness timers from dispatching its inputs.
Only maps explicitly tagged with `type: blob_ref` are content-addressed payload
references. Integrity descriptors such as input-readiness inventories may carry
a `sha256` field without being materialized from the blob store.
Ordinary service starts fail with the stable `service_run_exists` conflict when
any run is attached. Explicit replacement requires a fresh run ID, validates
before cleanup, durably cancels active work, permanently clears every old
run-scoped record and artifact, and then attaches one fresh run. Job data,
configuration, schedules, and definition identity remain intact. Retried
replacement with the already-attached fresh ID returns that run.
An executable manifest may opt into one definition-scoped response service with
the singular top-level `response_service` declaration. A declaration may be the
literal `{"enabled": true}` or include one validated bounded MCP agent. That
agent may declare an optional live read preflight for selected effects; the
preflight must name a declared read tool, match its arguments exactly, and
require only scalar result fields.
SDK-derived response declarations retain their bounded UTF-8 manual, standard
Job activity watch, blueprint-owned user tool input schemas, and fixed
operation-poll arguments. User tool schemas are closed JSON objects bounded to
12 KiB per tool. Core validates their envelope and any request-ID mapping.
Persisted scalar user tool declarations remain valid. Internal polling arguments
retain scalar and enum validation.
Fixed arguments must match the declared poll-tool schema and cannot replace its
correlation identity. Core validates these existing MCP projections before Job
creation; the native response engine remains their execution owner.
Operations may correlate any declared user tool, including asynchronous reads,
with a declared internal polling tool. Read operations retain their read effect;
polling arguments, intervals, and deadlines remain validated and bounded.
Core starts it asynchronously on the owner node, routes bounded unary queries
to that owner, retries failed or degraded warm-ups with bounded backoff, and
stops it for archive, reset, deletion, and definition replacement. Response
command failures also re-warm the same definition with one pending retry per
Job, recovering engines lost during native responder restarts. Failed queries
and their effects are not replayed; the caller may explicitly retry after
recovery. Successful degraded semantic answers do not trigger this recovery.
Response queries never create Runs. Archive and confirmed deletion force-detach a
responder when its native shutdown is stalled, allowing the lifecycle change to
complete while native cleanup continues in the background. Reset retains strict
shutdown behavior because it immediately reuses the same job data.
Federated job and run controls resolve an owner on demand when a projection has
not yet synchronized, so any connected Core can operate a remote durable
definition or run. If a known remote owner is unavailable during archive, the
submitting Core durably records an archive tombstone, projects the stale remote
definition with status `archive_pending`, and replays the archive when that peer
reconnects. An offline confirmed deletion similarly records a delete tombstone,
hides the stale definition and run projections from normal lists, returns
`delete_pending`, and replays owner cleanup when that peer reconnects. Until the
owner confirms it, deletion is accepted but its remote data and runtime
resources are not yet removed. The tombstone is cleared after any reachable
owner response, preventing later implicit retries of a rejected archive or
deletion. A confirmed archive immediately updates the submitting Core's
projection instead of waiting for the next federation sync.
When a previously unavailable peer answers a health check, Core immediately
refreshes its owner projections. An earlier failed sync can still be in backoff
when connectivity returns.
Owner-forwarded Job creation and bundle replacement use a bounded two-minute
request deadline for payload persistence and Job data initialization. Ordinary
reads and metadata-only updates keep the 15-second deadline; connection setup
is also unchanged. This preserves the same durable definition contract on
local and remote owners without retrying submission after a timeout.
Owner-forwarded job and run deletion use a bounded five-minute request deadline
instead of the ordinary 15-second federation request deadline. Connection
establishment remains bounded by the ordinary deadline, while confirmed cleanup
has time to cancel runs and retire each owned runtime resource.
Federated unary calls share a supervised, bounded authenticated connection pool
on worker and control nodes. Connection identity includes the remote peer,
local peer identity, endpoint, and a digest of the current peer credential.
Concurrent setup is coalesced, with at most 64 retained connections and 1,024
active or pending leases; excess callers receive an availability error. Caller
exit or checkout timeout releases its lease. Idle connections expire after five
minutes; an idle connection may be evicted for a new peer. Credential or endpoint
changes and transport/authentication failures retire channels without closing
other active requests. The pool never replays a failed command, changes an
operation deadline, or omits a durable interaction/review check. Streaming
operations and independent reachability probes retain their existing lifecycle.
Connection credentials are omitted from pool process status and crash diagnostics.
The observability event stream resolves the same run owner. A non-owner Core
proxies the owner's replay and live server stream in one federation hop, so
clients see workflow transitions without sharing Redis identities or polling a
Syncthing replica. Event payloads are relayed unchanged; local and legacy
streams continue to read the node-local event store and EventBus.
Stable-job lookup and lifecycle atoms map to semantic gRPC statuses (`NOT_FOUND`,
`ALREADY_EXISTS`, `FAILED_PRECONDITION`, or `INVALID_ARGUMENT`); a missing
resource on one peer must not surface as `INTERNAL` or abort owner discovery.
Stable-job detail includes a source-facing workflow projection with
logical steps, edges, and declared agent identities. It omits the executable
manifest, worker environment, payloads, and host paths so API clients can read
the saved shape without starting a run.
Federated runtime-model and LiteLLM route controls honor their requested
`node` owner through the same scoped Core-to-Core forwarding path, so SDK and
CLI callers use any joined Core as a secure ingress rather than peer tokens.
Runtime nodes are long-lived OTP processes. Generic built-ins and templates
route messages and invoke configured runner behavior.

Logical workflow steps are bounded by generated step-source/join/sink controls.
Internal worker communication does not independently complete a logical step.
The workflow ledger and persisted job status are the durable account of
progress; events are the observable account of transitions.

The fenced running summary exposes each step's first start, final outcome and
current attempt. A terminal run uses its immutable workflow ledger. The
authenticated `activity` channel on `StreamEvents` pages through the owner's
retained event journal. Redis assigns sequence numbers at append time. If a
resume cursor has expired, the observer refreshes the workflow snapshot and
continues from the retained window.

`MirrorNeuron.Runner.DockerCompose` hosts a blueprint's Compose microservice on the
native node, from a declared, payload-relative Compose source tree. Core communicates with the selected
node's SDK through prepare, status, and cleanup gRPC calls; the native service
runs Docker only with the returned project record. It must never reuse the
MirrorNeuron runtime Compose file or DockerWorker's generated worker project.

Native Compose attempts publish `mn.service.lifecycle.v1` through the existing
durable worker-activity callback: starting before preparation, serving only after
native project status reports ready, and failed on preparation, status or health
failure. Receipts carry the stable Job, execution, physical workflow run, logical
step, deployed worker and attempt identities with a fresh generation and
increasing sequence. Runtime workflow headers override definition-time values.
Repeated healthy polls do not republish serving. Pause/cancel/failure events
invalidate readiness; resume requires a new attempt. Exact project cleanup and
workflow-ledger completion remain independent of observed serving. The matching
SDK adds native phase metadata during definition preparation; deploy both and
prepare idle definitions again.

## Delivery Contract

Messages have explicit identity, sender/recipient information, payload,
attempt/lease state, and bounded lifetime. Delivery enforces configured queue
limits, backpressure, claim/lease, ACK, retry, deduplication, and dead-letter
behavior. A message is not considered successfully handled until the owning
delivery/lifecycle boundary records that outcome.

Manifest-declared live-input commands retain entrypoint queue admission while
remaining independent of downstream model backpressure. Core verifies the input
ID, entrypoint, message class/type and payload schema against the active run's
immutable contract before applying this rule. Ordinary external messages still
check all downstream queues. This lets prompt and supervision controls remain
available while analysis or retrieval is busy; it does not grant model capacity
or bypass authentication, message limits, delivery or lifecycle checks.

Durable coordinator reports bind their identity to the source message, reporting
agent, report kind/action, workflow attempt and runtime lease epoch. Readmitting
the same source delivery into a new workflow attempt creates a new report receipt;
transport replay within that attempt reuses its receipt. Conflicting report bodies
within one attempt remain rejected. Deploy matching Core on execution owners;
changing desktop code does not update running Core containers.

Retries preserve identity and must not cause duplicate logical completion or
unbounded side effects. Expired, exhausted, invalid, or permanently failed
messages follow the declared failure/dead-letter path.

## Lifecycle and Persistence

Updating an archived stable job with `status: active` restores the same definition
under the existing revision and start gate. Its owner, data generation, bundle,
configuration and run history remain intact. Reactivation reconciles its response
service without starting a run or reenabling paused schedules. Archiving continues
to require the dedicated archive operation; generic updates cannot bypass it.

Stable-job, run, and agent lifecycle transitions are validated and persisted.
Persistent shared data is derived as `$MN_HOME/job-data/<job-id>` and is never
owned by run retention or cleanup. Run state, submissions, sandboxes, logs, and
artifacts are run-scoped. Archive retains job data; reset advances the data
generation; confirmed job deletion durably cancels and clears all active runs
before removing the definition and data. Confirmed run deletion likewise
durably cancels and clears an active run before detaching it from its definition.
Terminal run
states are completed, failed, or cancelled. `cancelling` is a fenced,
non-recoverable transition: durable cancellation intent revokes the old lease,
rejects stale coordinator/agent writes, and prevents recovery, resume,
scheduling, and drain migration until locally owned cleanup is acknowledged.
Terminal-run clearing removes job-owned Native processes, DockerWorker and
Compose microservices, their sandboxes, services, staged storage, artifacts, leases,
delivery state, and Redis records on every recorded runtime node before the run
is reported as cleared. A durably fenced `cancelling` run is the exception:
public state and global artifacts may be cleared while an internal cancellation
tombstone retains pending runtime nodes and the write fence. Rejoining nodes
finish local cleanup by run ID, and the final acknowledgement releases the
fence without recreating public job or event records. Confirmed stable-job
deletion removes schedules and applies that cleanup to every historical run before removing
definition-owned resources,
job data, and the definition.
Cancellation reconciliation scans a pending-only Redis index in one server-side
operation. Acknowledgement removes the index entry but retains the durable
cancellation record for audit.
Pause, resume, cancel, backup, restore, deployment, and schedule operations
preserve event/status coherence.
A worker lost while an attempt is starting is handled like one found missing
later: the Run takes a clean restart under its restart policy and recovery
safety rules. This covers a worker killed during initialization and a started
worker that is not registered when the readiness wait ends. A worker that
returns an error or crashes during initialization still fails the Run. So does a
startup loss in an attempt restored from a checkpoint or resumed by an operator,
because no restart budget bounds those attempts.
Paused workflows preserve remaining step, child-workflow, heartbeat, and retry
time budgets. Pause cancels pending recovery work; recovery and deployment
requests cannot start agents while paused. Pause and resume wait for interrupted
Native runner and DockerWorker commands to relinquish their owned processes.
DockerWorker uses Python 3 in its prepared worker image to supervise a separate
process group per invocation. Owner loss, timeout and cancellation reap that
group and its invocation workspace; they never remove or restart the shared
prepared container. Failed command cleanup retains live ownership for retry.
Before dispatch, DockerWorker verifies the exact definition-owned prepared
container. A container stopped by runtime shutdown is started in place; a
running container is left untouched. Missing, paused, or otherwise unavailable
containers fail before command execution. Core never rebuilds or replaces a
prepared container during this check.
Idempotency records are owned by a supervised runtime process rather than an
individual gRPC request process. An identical keyed Job, Run, or schedule
request therefore replays the original result after its first request handler
has exited; reusing the key with a different payload is rejected.
Service schedules are lifecycle schedules: an occurrence starts when no run is
attached, resumes a paused run, no-ops when it is already pending/running,
replaces terminal history, and blocks while cancellation or ambiguous
active history remains. A window end pauses rather than cancels; overlapping
windows pause only when the last window for that job/run closes. Dispatch audit
records retain the action, old/new run IDs, and deferred cleanup state.
Pausing a service terminates its owned Native commands and sandboxes while
retaining resumable workflow state. A retry-safe auxiliary service-agent
failure reuses durable command redelivery while its healthy supervising agent
stays alive, so unrelated effectful workflow steps are not replayed and the
live job does not enter operator review solely because an auxiliary endpoint
restarted.
Portable durable-job backup and restore use `mn.backup.v3`. Core owns streamed
job snapshots; SDK adapters capture verified payload models, wheels and Docker
images for air-gapped transport. Historical internal `mn.backup.v2` snapshots
are separate from these portable durable-job capsules.

Fixed server-defined group-operation kinds persist their immutable target
snapshot, item states, counters, errors, timestamps, and replayable progress
events in Redis. OTP-supervised runners apply bounded unordered concurrency;
unfinished work is resumed after a Core restart. A request is successful when
durable cancellation intent has been committed even when remote cleanup remains
pending.

Redis is the sole durable coordination store. Shared artifact storage retains
declared artifacts, but local disk checkpoints are not a recovery source.
Recovery verifies runtime identity, bundle compatibility, ownership, and
manifest-declared retry safety before starting a clean job attempt.
Automatic node reconciliation and orphan sweeps treat `paused_for_review` as a
stable operator-owned state: they do not create a new recovery evaluation or
republish the same pause event on each scan.
Periodic local recovery makes the same decision from compact job summaries and
also skips jobs whose runner is live before loading their full state.
If Redis reports a failure during startup index repair, the next periodic scan
retries the repair so retained runs can be rediscovered.
Idle work does not grow with saved history. The scripts that write a run's
status also maintain the `jobs:unfinished` index, and startup repair rebuilds it
from the saved runs. Admission, placement, recovery, orphan sweeps, drains and the
reliability observer read only runs in this index. Admission and placement still
read the full durable record of each active run. Every write of a run or Job
definition also replaces its version token. Retention, definition reconcilers
and the job and run listings that peers poll keep the few fields they need in
memory and read a saved record again only after its token changes. Every Core
that shares a Redis namespace must maintain the index and the tokens.
Compact monitoring reads separately persisted agent projections containing only
liveness, queue pressure, error, lease, and sandbox fields; local agent state,
inflight payloads, pending payload copies, and recovery encodings are never
persisted. Active lease, cancellation, and retention decisions use a compact
per-job guard. A job control record retains its manifest, status, bundle
reference, attempt, retry budget, lease epoch, and terminal result. Agent,
coordinator, node, or host loss advances the fenced lease epoch. For a durable
workflow the returning owner verifies the checkpoint, bundle, and committed
artifacts, preserves the run and attempt identities and completed steps, and
reconciles unfinished work. Before a generated multi-parent source dispatches
downstream work, the owner checkpoints the input that determined its effect
identity. Recovery rebuilds the join from committed parent outputs and preserves
the worker's invocation key while issuing a fresh transport delivery.
Verification follows nested SDK committed JSON and byte
references as well as Core handoff receipts. If the checkpoint cannot be verified or a pending
effect cannot safely be repeated, the run pauses for operator review. An orderly
Core shutdown requests a final bounded checkpoint while persistence is available.
After a crash the last acknowledged boundary remains the recovery point.
Event-only jobs keep the existing recovery policy and retry-safety checks.
Terminal recovery evaluations receive
their TTL once when they become terminal.
Retention removes only eligible terminal/history data according to configured
policy, prunes expired indexes server-side, and never renews terminal TTLs.
The node-local LiteLLM gateway admits inference through a bounded shared FIFO
queue so parallel worker containers cannot start enough simultaneous local
model decoders to starve Core lease and coordination work. Queue admission,
wait, release, timeout, and saturation are emitted as structured events.
Completion and embedding lanes each default to five concurrent calls per model
group. Private owner routes also admit at most five calls per lane; an explicitly
lower configured concurrency limit remains authoritative.

## Cluster and Resources

Runtime node removal checks the owner's authoritative admission ledger and
active-run records. An idle node needs no prior manual drain. The owner-local
admission mutation gate holds through reciprocal detach, preventing a new
reservation from racing the idle check. Busy, paused, queued/deferred work and
native requests fail closed without cancellation or membership changes. Removal
preserves runtime processes, durable definitions and Run history. Every peer
must acknowledge removal; unconfirmed responses remain errors.

`RegisterFederatedPeerRequest.refresh_only` distinguishes periodic advertisements
from explicit joins. Refresh requires an existing matching registration under
the registry mutation lock. Registration, availability and removal publish their
node projections under that same lock; delayed refreshes/probes cannot restore
removed members. The optional wire field preserves explicit registration's
existing default. All participating Cores must be upgraded to send refresh-only
advertisements; the SDK protobuf bindings are regenerated from the same source.

Core uses OTP distribution, `libcluster`, and Horde-based runtime coordination
for clustered operation. Membership, leader/control forwarding, node state,
draining, reconciliation, and network-only nodes are explicit. A control-node
call must preserve the public result of the same local operation.

Scheduling and admission consider declared CPU, memory, GPU, services, models,
node state, and execution profiles. Lack of an admissible placement returns an
actionable failure; it does not bypass requirements.
Placement rejection details append `\nmn_admission_v1:` followed by bounded JSON
with at most 100 measured blockers and a `truncated` boolean when capped. Each blocker contains a symbolic SDK code,
one-based snapshot node index, optional validated friendly `node_label`, and
when known `resource`, `available`, `required`, `unit`, and comparison `operator`.
Free GPU memory is measured on otherwise compatible, unreserved devices using
the same scheduler matching predicate. CPU/GPU reservations are capacity errors;
missing hardware retains its hardware error identity. Core supplies facts; the
SDK owns numeric problem codes, safe messages, and remediation hints. The
existing rejection prefix and protobuf shapes remain compatible, and admission
never lowers a requirement to produce better diagnostics.
Federation handshakes advertise the owner's complete hardware profile. Resource
reports preserve both direct scheduler eligibility and the separate federated
owner eligibility facts, so submitters can validate a remote owner without
making that owner a member of their local scheduler.
Resource reports preserve the hardware snapshot's optional `platform.os_name`
alongside the machine-readable `platform.os`.
Authenticated federation advertisements and refreshes also preserve the owner's
current admission capability, reservation maps, FIFO and generation
through node inspection and resource reports. Private native request claims are
excluded. New definition placement can prefer an idle compatible PC over a busy
peer; only the owner-local atomic claim authorizes execution. Prepared definitions
retain their existing owner and are not migrated by an inventory refresh.
Federated peer availability is based on authenticated gRPC reachability probes
at five-second intervals. Three consecutive failures mark a peer unavailable.
The first successful probe restores healthy status. Inbound advertisements
refresh peer metadata while preserving this local reachability result. Job and
run projection refresh failures mark cached summaries stale.
Service discovery aggregates each authenticated federated owner's local
registry in one hop, preserving the normal service filters without recursively
forwarding a peer request.

`GetNodeRuntimeStatus(GetNodeRuntimeStatusRequest {node_name, version: 1})`
requires client identity and returns exactly one public node snapshot in
`GetResourceResponse.resource_json`. Local and direct shared-store nodes read
`NodeState`; registered federation peers use `FederationClient` with the local
identity and peer-scoped credential. Unknown nodes return `NOT_FOUND`. Forwarded
requests can only read their destination; another hop fails with
`MN_FEDERATION_LOOP`. Returned owner identities and snapshot shapes are checked.
Connection checkout, setup and peer status retrieval share a five-second budget.
Authentication rejection remains `UNAUTHENTICATED`; deadlines remain
`DEADLINE_EXCEEDED`, without reflecting remote diagnostic text or credentials.
This RPC does not consume or acknowledge runtime status events. Model prepare
requires identity and retains a 20-minute forwarding deadline; gateway sync and
route removal retain their two-minute owner deadlines. Matching Core support on
both nodes is required; clients must report an upgrade requirement on
`UNIMPLEMENTED` rather than contacting a peer with local credentials.
Model publications require a `models` list. Snapshot readers restore this typed
list when Redis Lua cjson has encoded an empty array as an empty object, so an
explicit empty publication remains authoritative in aggregate and owner reads.

Declared inbound ports may be fixed integers or request runtime allocation with
`"auto"`. The scheduler makes automatic ports exclusive per active placement
on a target node, persists the resolved integer in the scheduler plan, exports
it through `MN_PORT_<LABEL>`, and resolves agent service templates from that
same allocation. Runtime nodes may constrain the allocatable range with
`MN_AUTO_PORT_START` and `MN_AUTO_PORT_END` when their container or firewall
publishes only a bounded port range.
Response-enabled Jobs use the owner-node, definition-scoped response
supervisor. The MCP transport at `/api/v1/jobs/{job_id}/mcp` is owned by
`mn-api`; it projects stable Core state and dispatches response questions
through the bounded Core RPC without extending a Run.
Every Redis namespace carries an opaque coordination-store identity. Runtime
nodes advertise that identity, Redis role, and writable-primary status.
If Redis is still loading or its status cannot be read, self-advertisement
fails without persisting a cordoned node so the supervised monitor retries.
Scheduling excludes nodes that do not match the submitting Core's writable
primary and reports `coordination_store_mismatch` before a run enters
`running`. A manifest declaring `runtime.placement.mode=single_node` is rejected
if its final lowered plan spans more than one node.

## Execution and Isolation

Blueprint steps have three runners, and each one is a sandbox:

| Runner                                      | Runs                                           | Enforced by                                       |
| ------------------------------------------- | ---------------------------------------------- | ------------------------------------------------- |
| Native                                      | Commands on the node, including Python workers | Anthropic sandbox-runtime                         |
| Wasm (`MirrorNeuron.Runner.Wasmtime`)       | WASI components                                | Anthropic sandbox-runtime around the host process |
| Docker (`MirrorNeuron.Runner.DockerWorker`) | Commands in the worker's image, through Podman | NVIDIA OpenShell                                  |

The SDK renders a worker's `policy` (`mn.sandbox.policy/v1`) for its runner during
preparation and stamps the result on the node as `sandbox`. Core adds only the paths
and addresses of the invocation. A Native or Wasm node without a stamp gets the
strict default: its workspace, its job storage and Core. A node whose policy was not
prepared, or a Docker node without a prepared sandbox, is rejected. No runner falls
back to an unsandboxed command.

`Runner.Sandbox` starts sandbox-runtime through `native/sandbox-launcher`. A worker
cannot read the runtime home, credentials, the Podman socket, home directories or
other invocations. Its network goes through a proxy that admits only the declared
hosts. Core's own container cannot mount a fresh `/proc`, so these sandboxes use
sandbox-runtime's weaker nested mode. The Wasm host process also needs Unix sockets
for its channel to Core. On macOS and Windows the native SDK service starts Native
and Wasm host processes and applies the same settings there.

The SDK builds a Docker worker's image and creates its stopped OpenShell sandbox.
Core starts it, runs commands with `openshell sandbox exec`, forwards the ports that
the scheduler reserved, and stops it. The gateway serves only blueprint workers. Core
and the runtime's service containers run on plain Podman.

`MirrorNeuron.Runner.DockerCompose` is not a step runner. It hosts the Compose
microservice that a blueprint declares, on plain Podman. Microservices are trusted
code outside the sandboxes, and a step reaches one only if its policy names it.

The executable manifest/profile selects the runner. Core stages bounded inputs, passes explicit
environment/config, captures a structured result, registers durable artifacts,
and cleans up only owned resources. Native commands run in an owned process
group when the host supports it; cancellation, owner termination, timeout, and
missed-beacon failure terminate that command before releasing the runner.
Every runner removes `MN_AUTH_TOKEN`, `MN_GRPC_ADMIN_TOKEN`,
`MN_RUNTIME_CONTROL_TOKEN` and their `_FILE` forms from every worker's
environment, whether inherited, set in `environment` or named in `pass_env`.
`MN_GRPC_AUTH_TOKEN` is not affected. A worker does not inherit Core's environment:
it gets an allowlist, the runtime bindings, and what its manifest sets or names in
`pass_env`.
The published Core image provides Python 3.12 for Native runner blueprint commands.
When a prepared `python_environment` is attached, Native runner resolves console
script entrypoints from that environment's `bin` directory before the Core
process path.
Its build fails if `python3` does not resolve to Python 3.12. The Elixir and
Python stages are pinned by Debian release and multi-architecture digest;
the Python stage supplies CPython independently of Debian's system Python.
The source build names the registry for every base image, independent of
Podman's short-name search configuration.
The Core Dockerfile accepts `DEBIAN_MIRROR` for its system package repositories.
The mirror must serve `/debian` and `/debian-security`; APT verifies the signed
repository indexes and the build fails if any index cannot be downloaded.
Native runner selects Python 3.12 when preparing dependency environments, and
recognizes `python`, `python3`, and `python3.12` commands and console scripts.
Native commands receive an `MN_GRPC_TARGET` that names Core by host name and its
internal gRPC listen port, because the sandbox proxies names and not loopback; an explicit manifest environment override
remains authoritative.
DockerWorker command environments include
the runtime-owned `MN_EXECUTION_NODE` value for the Core node actually invoking
the command; manifest environment cannot override that placement identity.
Core uses only the gateway that the SDK manages on its node, and ignores inherited
OpenShell settings. OpenShell commands run with closed stdin.

Isolation and network policies are least privilege. Blueprint-specific binaries,
packages, domains, ports, and private IP allowances remain in blueprint/runtime
policy rather than global Core defaults.

## Configuration and Security

Runtime configuration is defined by `config/` and `MirrorNeuron.Config`. Real
environment values take precedence over environment-file defaults. Production
rejects known insecure defaults and requires configured authentication where
the schema says so.

Manifests, gRPC calls, remote-node data, Redis records, file paths, environment
values, uploads, and runner output are untrusted. Size, path, fan-out, TTL,
queue, resource, and command limits are enforced before expensive or dangerous
work. Secrets never appear in events or ordinary logs.

## Job and run API

`mirrorneuron.job.v1.JobService` is the sole authoritative protobuf contract.
It exposes durable definition, optional definition-response queries, and
explicit run operations and durable-job backup/restore. Submission, deployment,
general-schedule, bulk-cancel, clear, alias, and dual-registration operations are
not part of this service. Runtime environment code must
not interpret `MN_JOB_ID` as a run identity; it uses `MN_RUN_ID` and
`MN_ATTEMPT_ID` explicitly. Opted-in Jobs use the owner-routed `JobMailbox`
operation for durable notes, assignments and results between configured peers.
Delivery works across connected runtime computers while either Job is stopped. See `JOBS_AND_RUNS.md` for the
complete contract.

## Acceptance

```bash
mix format --check-formatted
mix test
mix compile --warnings-as-errors
```

Shell scripts also pass `bash -n`. Unit tests cover deterministic behavior;
Redis, OpenShell, Docker, and multi-node paths receive focused integration/E2E
coverage when those contracts change.

Stable Job summary and detail projections retain the definition revision so
HTTP and SDK callers can perform optimistic concurrency checks on mutations.

The current Compose template starts authenticated Membrane v2 with persistent
Markdown memory and CPU DuckDB processing. Set `MN_CONTEXT_AUTH_TOKEN` before
direct Compose startup; installed runtimes generate/reuse a private token and
forward it to workers. Membrane does not depend on Redis or a GPU compressor.
Optional last-resort record selection uses the existing LiteLLM `default` route
after CPU compaction. Context-purpose requests resolve the normal default route.
Deploy a matching SDK/engine release before
running new Markdown profiles; historical support snapshots remain unchanged.

The Core image also runs the LiteLLM gateway. Its Python environment includes
`grpcio>=1.82.1` and `protobuf>=7.35.1` for automatic Membrane `CompilePrompt`
requests; image construction validates the protobuf runtime compatibility.
Rebuilding the Membrane image alone cannot repair missing gateway dependencies.
The SDK stages and validates the actual RPC bindings when LiteLLM loads its
callback. This adds no blueprint dependencies or runtime package installation.

The gateway image pins LiteLLM 1.100.1 and applies a hash-checked build-time
correction to its streaming usage normalization. OpenAI-compatible usage
objects are converted to LiteLLM's `Usage` before final aggregation, preserving
provider prompt, completion, reasoning and cache counts across gateway hops.
This introduces no counting requests or token estimates. Image construction
runs the installed library against loopback-only synthetic streams with both
empty and non-empty choices; an upstream source change fails the build and
requires review. Rebuild the Core/gateway image to deploy this correction.

The separate gateway image built from `Dockerfile.litellm` pins LiteLLM 1.108.4
and tests the upstream streaming usage normalization. An authenticated proxy
can enable context-window escalation in a LiteLLM complexity-router entry.

Every runner relays structured SDK activity live. Explicit workflow heartbeat controls remain authoritative. The step
timeout triggers asynchronous inspection for both fixed and child tasks;
command progress and preparation use the same execution-clock contract.

## Runtime-owned child workflow rounds

The `workflow.child_workflows` contract admits bounded child templates beneath
one fixed parent step. `Runtime.ChildWorkflow` validates the planner's finite
DAG, commits immutable revisions and graph hashes, and creates namespaced
instances in the existing workflow ledger. Redis persistence, worker delivery,
resource admission and attempt fencing remain owned by the existing runtime.

The generated parent sink hands off completion, leaving the parent running.
Only after a complete child round can a new planner instance run. A final stop
maps the child's bounded output into the deferred sink result and releases the
parent exit. Children cannot modify parent inputs, parent edges, running work,
or another region. Invalid plans fail the parent and run before task dispatch.

Child plans (execute and stop) are limited to 128 KiB of compact UTF-8 JSON,
including task metadata and immutable artifact references. This accommodates
the admitted 128-step ceiling; large inputs and results remain in shared files
replicated by Syncthing. Older Core builds enforce 32 KiB, so deploy the matching
Core before submitting larger plans. Task and round limits are unchanged.

Child fields are additive to ledger v3 and restored with the existing topology.
Public events contain parent, round, revision and phase; completed worker payloads
are not public event bodies because they can contain confidential plans.
Completed child instances remain bounded by round/node limits and retain their
outcomes for inspection. Static and existing dynamic-region workflows preserve
their current execution semantics. Deploy this runtime together with the SDK
child-workflow compiler; no compatibility execution fallback is provided.

Validation:

```bash
mix test --no-start tests/unit/runtime/workflow/child_workflow_test.exs \
  tests/unit/runtime/workflow/dynamic tests/unit/runtime/workflow/ledger
```

## Workflow repair

`flow.auto_fix` is optional and off unless `enabled` is `true`. When a required step
fails after its own retries, Core holds it in `repairing` and starts the admitted
advisor. Core applies one validated decision: retry now or after a bounded delay,
retry with a hint, replace the step with one admitted template or a chain of them,
skip, or abort.

- Core never chooses a repair. It applies the advisor's decision or, when the advisor
  gives none that is valid, the first usable action of the declared `fallback` order.
- A repair's outcome is recorded. A strategy that failed for a step is refused if it
  is proposed again, so repair cannot loop on one approach.
- A template that no step lists as a substitute is a helper. It can only be an earlier
  step of a chain, which must end with a substitute for the failed step.
- A refused decision fails the advisor's attempt. Its next attempt reads the reason in
  `step_input.rejected_decision`.
- Limits per run, per original step and per elapsed time always apply. Limits come from
  the manifest; only the history is restored state.
- Replacement steps take over the failed step's inputs, trigger rule and consumers.
- Restoring a checkpoint closes an unfinished advisor and runs the held step again.
- A rejected `workflow_graph_patch` adds `_mn_patch_rejection` (`patch_id`, `reason`,
  `graph_revision`) to the controller's next attempt.

Deploy this runtime together with the SDK that compiles and runs the advisor.

```bash
mix test --no-start tests/unit/runtime/workflow/repair
mix test tests/e2e/runtime/auto_fix_test.exs
```

## Retired working-index lifecycle

Jobs with `required_context_engine: true` check the current Membrane endpoint
at `MN_CONTEXT_ADDR` before scheduling. SDK context sessions own current Markdown
memory lifecycle receipts. The retired Redis working-index namespace, cleanup and
cancellation adapter are removed.

## Response tool descriptions

Bounded response-agent tools accept an optional non-empty `description` of at
most 1,200 Unicode code points after trimming. Core preserves this planner
guidance without changing effects, argument validation, or execution authority.
Deploy this validator with the matching SDK common and job-response packages
before loading description-bearing blueprint declarations.

# Managed desktop identity

When MN_NODE_NAME is supplied, Core validates that it is a valid distributed
name equal to Node.self() before starting supervision or accepting job/operation
RPCs. Node inspection must never advertise nonode@nohost as healthy or eligible.
System summary includes identity expected/actual/valid diagnostics.

Desktop endpoint updates come from version-1 runtime-network.json under MN_HOME,
bound to the current node name. Federation retries use capped exponential
backoff. Existing peer registrations may change endpoints only with the same
node name, coordination-store identity, and peer credential. Job projections
and ownership survive these updates. Unreachable peers retain their identity;
operators may need to re-add their current endpoint if no known address works.

## Durable batch schedule occurrences

Batch schedules reserve an occurrence in Redis before starting work. A reservation
binds the schedule and occurrence to one execution ID and survives dispatcher
lease expiry, process restart, and run-record retention. Event occurrences use
the event ID independently of retry time. Only the reservation creator may
submit an execution; retries reconcile the exact recorded run and verify its
schedule/dispatch metadata, or return the durable submission receipt.

If interruption leaves a reservation without a verifiable run, dispatch reports
`schedule_occurrence_unconfirmed` for operator review; absence is not treated as
permission to execute again. A fresh intentional occurrence remains independent.
Receipts live until their owning schedule is deleted. Schedule deletion removes
them with the schedule under the same fenced mutation.

Dispatch bookkeeping failures are reported as failures. Receipt replay preserves
the original submission time and does not extend an already recorded execution
window or count the same retained dispatch twice. Service schedules retain their
existing single-run pause/resume/replacement behavior.

## Durable human interaction capability (cutover pending)

The interaction persistence adapter restores schema-declared list fields after
Redis Lua JSON decoding: options, fields, field options, presentation items and
sources remain arrays when empty. This applies to command receipts, reads,
snapshots and replay, including records already stored by Lua. Object fields and
answer values retain their original shape. HTTP/desktop consumers continue to
validate the canonical contract without storage-specific coercion.

`mn.interaction.v1` stores versioned requests and replay events atomically in Redis.
The `mirrorneuron.interactions.v1.InteractionService` Command and Watch RPCs use
the existing authenticated channel and JSON resource envelope. Explicit option
IDs and semantics, expected revisions and command IDs are required. Request
state is separate from effect state. Scope binds the original execution;
federated commands route to its owner. Snapshots include an opaque composite
cursor; expired cursors require resynchronization. Response receipts survive
transport loss and only one concurrent decision can commit.

The implementation retains at most 10,000 replay events and 5,000 records per
node; resolved/display records have seven-day retention. Capacity fails explicitly.
Pending deadlines are checked transactionally and by a deadline sweeper. Historical
blueprint audit files are not deleted. This capability is not yet a completed
legacy cutover: blueprint migration, remote-node/restart gates, retention cleanup
notifications and coordinated draining remain required before release.

## Native event executors

Native event executors declare `block_event.version = mn.block_events/v1` with
finite output ports and observation types. The runner environment advertises the
supported protocol; older runtimes cannot silently execute the new SDK binding.
Typed results carry immutable previous/next state identities, a result reference,
bounded emissions and optional isolated transport evidence. Core rejects unknown
ports/types, route/completion fields, oversized envelopes and stale transitions
before returning state/actions. Same-next replay is admitted with stable emission
idempotency keys. Ordinary default output routing is suppressed only for declared
event executors; Core retains logical-step completion.
Unversioned state requires a fresh run. The matching SDK/blocks event API is dev27.

Dev32-matched event workers require
`MN_BLOCK_EVENT_PUBLICATION_PROTOCOL=mn.published_files/v1`, supplied by Core
before execution. They may expose a verified publication manifest under
`publication`. Only after state/port/observation acceptance does the executor
deliver its files. References resolve from the trusted physical run. All receipts
and referenced bytes verify before any public name is replaced. Verification
captures bounded immutable bytes so later source changes cannot alter the copy.
The inventory permits at most 10,000 references / 64 MiB, within the existing
4 MiB event envelope bound. Destinations are confined to the actual run and
submission outputs, with canonical names and symlink rejection. Explicit file
names cannot use hidden top-level names, `blocks`, or `artifacts/results`;
worker publication cannot replace runtime state, locks, handoff receipts or
result pointers. File
permissions survive delivery; undeclared modes are private (0600), and the
stronger private policy wins for duplicate references. Required copy errors
remain retryable and preserve prior state. Optional copy errors produce Core
`block_publication_warning` events; invalid policies, unsafe paths and corrupt
files reject, even for optional files. Logical run files are always restored.
Optional warnings use Core telemetry outside the ordered durable action list,
so repaired delivery cannot renumber business events or completion actions.
Same-next replay repairs delivery without
redispatching the SDK hook. A stale transition cannot publish. Individual file
replacement is atomic; the receipt is the complete-inventory barrier, not a
filesystem transaction across public filenames.

Sandboxed workers read committed inputs and write results directly in their job's
mounted storage. The former `artifact_handoff` transfer of the OpenShell runner is
gone. Core still reads its receipts when an operator retries a run that has them.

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

## Manual durable checkpoint retry

- Failed runs expose `PlanRunRetry` and `RetryRun` in `mirrorneuron.job.v1`.
  Submission requires explicit overrides, expected attempt, checkpoint revision
  and an idempotency key. Core revalidates under the job lifecycle/start gate.
  Identical resubmissions return the accepted attempt; changed settings under
  the same key and stale selections are rejected.
- `mn.run_checkpoint/v1` records bind workflow-ledger v3 state to run/job IDs,
  attempt, immutable manifest/input digests, job-data generation and artifact
  integrity inventory. Redis remains the coordination authority. Unsupported or
  insufficient historical checkpoints are inspectable but cannot authorize retry.
- Completed steps/child tasks and dynamic graph state survive restoration.
  Unfinished steps restart from retained inputs; internal progress is restored
  only by declared durable domain contracts. Arbitrary process state is excluded.
  Missing boundaries or uncertain external effects block dispatch.
  Downstream steps skipped because a dependency could not succeed reopen on
  retry. Classification resolves and verifies staged skip outputs; missing or
  corrupt artifacts block retry. Intentional branch skips remain preserved.
- Accepted retry preserves job/run identity, increments attempt and lease epoch,
  clears current terminal output references and records failure, selected
  checkpoint, explicit changes and outcome in attempt history. Redis writes and
  shared completion markers are fenced against earlier attempts.
- Only declared retry-adjustable budget/connection fields accept explicit changes.
  Original bundle, topology and inputs remain unchanged. Durable active usage is
  preserved; failed waiting time is excluded. Per-invocation timeouts restart.
- Failed records and their checkpoint/bundle/artifact references outlive normal
  terminal retention until explicit deletion or data reset. Logs/delivery records
  remain bounded. Resource status exposes checkpoint count/bytes and artifact bytes.

## Durable job backup transport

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

## Execution-node context service binding

DockerWorker binds Membrane endpoint, authentication, observability and serving
counter settings from the execution node as one service configuration before
launch. A submitter's credential cannot authenticate a different node's service.
Missing execution-node endpoint/authentication fails before dispatch. Secrets
stay in the trusted runner environment and are excluded from diagnostic output.

## Model residency across checkpoint retries

Checkpoint retries retain their run ID and use `MN_ATTEMPT_ID` for managed-model
ownership. Preparation, gateway requests, native records, and terminal cleanup
carry the same attempt identity. Finishing an attempt closes only its model
references; a later attempt can prepare the model without reopening the old
attempt. Delayed cleanup and garbage collection cannot release a later
attempt's model. Unversioned callers keep their existing run-scoped fences.
Upgrade Core, the native SDK, gateway callbacks, and prepared worker SDKs
together; saved worker images keep the SDK version with which they were built.

## Standard runtime activity

Runtime events use the shared [`mn.runtime.event.v1` contract](../mn-python-sdk/docs/runtime-activity.md),
including level, blueprint owner, UTC timestamp and actor attribution.
The SDK selects meaningful activity for the CLI, API, desktop and web monitors;
raw events remain available for diagnostics.

Prepared Job detail projections include the public `mcp` supervision declaration
and staged manual/hash from the definition manifest. Summary projections omit
it. Private environment fields are never projected. Execution remains owned by
Core; API and SDK supervision adapters do not infer completed transitions.

Checkpoint artifact helpers have a 60-second execution bound. Within one inspection, identical complete artifact descriptors share verification; distinct descriptors and subsequent inspections retain independent hash, size, confinement, receipt and replay checks. A failed integrity capture still blocks checkpoint retry.

## Resource admission per PC

The detailed `GetRun` projection includes `placement` with the exact owner node,
friendly node label when available, and a sanitized current `reservation`.
Its state is `reserved`, `queued`, `unreserved`, or `unavailable`. Held claims
include allocation mode, CPU cores, RAM/disk MB, GPU count and reserved GPU MB;
unknown amounts remain null. Paused and terminal-cleanup claims remain reserved
until the owner releases them. Legacy or unavailable accounting cannot claim
zero resources. The projection excludes device/model identities, volume paths,
request tokens and cleanup capabilities. List projections do not read claims.

The owner Core admits compatible runs against declared CPU, RAM, disk and GPU
budgets. CPU and RAM are machine minimums shared by concurrent co-workers. GPU reservations and disk capacity are accounted across runs. Blueprints without a profile share CPU and RAM. Existing unprofiled GPU blueprints retain their GPU pool. Raw jobs without a profile retain whole-PC exclusivity. Shared profiles must cover their workers and peak model use. GPU constraints select compatible devices,
including per-device shared or exclusive reservations. Native attestation is
required before resident shared weights reduce a reservation. The executable
policy, headroom and unified-memory accounting are defined in
[Run resource allocation](docs/resource-allocation.md).

Starts atomically reserve capacity through a Redis version compare-and-set.
Busy manual `start_now` requests return `accepted: false` before execution
persistence. Explicit `enqueue_if_busy` requests and scheduled occurrences can
join the owner-local durable queue. An accepted busy start returns `status: queued`, an
`admission` receipt with `queue_id`, `owner_node`, friendly node label, queue
position and blocker, and no execution PID. It starts automatically without
confirmation. Bounded backfill protects older work after three bypasses while
allowing requests that fit the remaining capacity. Queued requests retain
their physical run ID, stable job, manifest, staged inputs, configuration hash,
bundle fingerprint and data generation. Repeated starts use the existing
idempotency identity. Reconciliation repairs requests persisted just before a
queue-write interruption.
Keyed start intents and receipts are stored in Redis before acknowledgement;
their hashes and selected run identity survive owner restart. A committed run
whose receipt write was interrupted is reconciled only when its manifest bears
that same request identity. Changed payloads or unrelated run IDs remain conflicts.

`MirrorNeuron.Runtime.NodeAdmission` owns dispatch, reconciliation and monotonic
fencing generations; `NodeAdmissionState` owns deterministic transitions. State
is stored at the owner under the node-admission namespace. Availability snapshots
never grant admission. Remote starts use authenticated federation and require
`resource_admission_v2`; the owner also requires that capability from its native SDK.
Workers, managed models, embeddings and model fallback stay on that PC. Hosted
API providers remain supported. Native worker and inference gateways check the
claim and generation. Model engines load only after admission and cold model
loads check live available memory. Definition preparation creates inactive worker
containers and stages Compose projects. Cached model artifacts are retained.

Pause, automatic retry, and recovery retain ownership. The claim is released only
after a terminal run has stopped commands/containers, drained native inference
leases and released run-owned GPU residency. A missing process, timeout, owner
partition or stale advertisement cannot release it. Recovery requires a current admission owner and reservation. Older distributed
executions and ownerless claim imports are unsupported. Native gateway-process attestations can prove that a request
owner exited; live or unverifiable requests continue to block release. Automatic
queue dispatch after verified cleanup is tested across admission-service restart
without a client reconciliation call.
Explicit checkpoint retries reacquire capacity on the same PC or explicitly queue.
Queued retries preserve their checkpoint selection and idempotency receipt;
dispatch verifies the checkpoint and original inputs again before a new attempt.

`CancelRun(queued_only: true)` returns a command receipt for the target Run.
The receipt completes when the queued Run is cancelled. If admission wins the
race, the receipt fails with `run_already_admitted` and the Run continues.

The node queue is projected as `resource_wait` schedules named `queue_<run_id>`.
`ListSchedules`, `GetSchedule`, `UpdateSchedule`, and `DeleteSchedule` expose these
through the authenticated Job service. Deleting a queue schedule cancels only an
unstarted execution. Updating `run_at` defers that same execution until a future
ISO timestamp; it holds no resources and becomes eligible when due. Revision checks and
the admission start gate protect cancellation/scheduling races. Scheduled
occurrences use the same queue and preserve occurrence deduplication/overlap
rules. Changed definitions, revoked owner credentials, or missing inputs fail for review and allow the next
entry to advance after cleanup. Queue and claims survive client/owner restart.

Roll out Core and the native SDK together. Before deployment, run the opt-in real
two-PC check: A runs on Spark; B queues there; C runs on the other PC; B starts
exactly once after A's cleanup. Source/unit verification does not substitute for
that hardware smoke test or authorize a deployment.

## Workflow action allowance protocol

`policies.workflow_budgets` contains one to 32 named compiled `{limit: integer}`
allowances, each from zero to 100,000. The canonical SDK resolves authored
configuration references before submission. `SetResource` operation
`workflow_budget`, schema `mn.workflow_budget/v1`, requires authenticated client
identity. Its closed start/complete/summary commands bind the Job, actual
workflow run, allowance name/limit and stable request scope. It never changes
physical resource percentages or node-admission state.

The job coordinator registers an allowance owner under the stable Job ID and
actual workflow run ID before starting workers. Resource commands resolve that
exact pair, independently of the execution ID used by ordinary coordinator
controls. The registration follows coordinator lifetime and is restored on
checkpoint retry; another Job or workflow run cannot share its allowance.

The registered job coordinator serializes admission. It rejects stopped/paused
owners, mismatched runs, undeclared or changed limits, malformed requests and
invalid accounting. New starts and completions are persisted through the existing
fenced job snapshot/replica barrier before acknowledgment. Persistence failure
cannot grant work. Successful replay returns the original reservation; a changed
request or completion rejects. Unknown starts remain charged and completion does
not refund capacity. Pool state is restored for checkpoint retry and cannot be
silently reused by a new run. Summary reads observe one coordinator snapshot.

Each allowance journal has at most 100,000 records and 4,000,000 encoded bytes;
individual metadata objects are bounded to 16 KiB. Capacity rejection occurs
before another grant, with no truncation or hidden reset. These are action units,
not monetary billing or a provider retry mechanism. Native model/tool effect
journals, leases and Core delivery remain responsible for dispatch safety.
SDK/blocks dev30 and this Core protocol must be rolled out together. Current
verification uses offline owner transitions and synthetic transports; it does not
authorize a live deployment.

The public workflow definition preserves the bounded, SDK-compiled
`workflow.service_lifecycle` contract (`mn.service.workflow.v1`), containing
startup/service/shutdown phase assignments and required monitored services.
It remains a presentation contract: serving does not complete ledger steps.

## Resource admission and ownership transfer

[Run resource allocation](docs/resource-allocation.md) defines the executable policy and lifecycle contract. Admission reserves before execution persistence; uncertain cleanup cannot fund another start. Transfers require a frozen source, verified inactive destination and ownership commit before activation.

## Delivery contract v2

Runs use `delivery_version: 2`; version 1 delivery and outbox bypasses are
unsupported. Deploy Core, native SDK (including the job-response component),
API, and monitor together. Distributed agent startup rejects workers that cannot
serve the recorded version. Federation forwards channel, cursor, receipt identity,
and overload information; an owner that ignores protected channels is rejected.
Do not downgrade an owner while v2 runs or their retry checkpoints remain active.

Data has an atomic Redis admission limit per agent (`config.backpressure`, or
`config.max_queue_depth`, default 100). Queued, leased, and deferred deliveries
all count until ACK/dead-letter; mailbox depth is reported separately. Configured
watermark hysteresis remains in force. V2 messages are bounded to 1 MiB; larger
payloads must use artifact references. Validated manifest live-input commands use
a distinct bounded lane with reserved capacity and bypass downstream pressure.
Control reports have their own bounded lane and job quota. A message's `class`,
`priority`, or inherited command header never selects a protected lane. At each
handler boundary the worker takes at most four commands before waiting data;
each lane preserves FIFO, including a deferred head. Ordinary commands do not
interrupt a handler. Pause/cancel keep their independent lifecycle paths.

A handler may return `{:defer, reason, state}` for a dependency/capacity wait.
Deferral preserves the execution retry budget and holds the delivery for 250 ms.
A ledger redelivery of the same message ends that hold. If it arrives while the
attempt is still being admitted, the receipt records it and the next deferral
does not hold. It applies to that one deferral, and it does not shorten the
backoff after an error. Completed v2 invocations journal
state and output actions before attempting downstream delivery. Replay resumes
those actions under the original message/attempt/epoch fences and restores the
latest agent checkpoint, so older output retries cannot roll state backward.
Conditional outputs use the producing invocation's recorded state to select their
routes, even when a later command has advanced the worker checkpoint. Recovery
after loss of the run owner follows the clean-attempt policy in
[Lifecycle and Persistence](#lifecycle-and-persistence).
Checkpoints over 1 MiB use staged artifacts (up to 64 MiB encoded); local state
must be serializable and cannot contain live PIDs, references, or functions.
An executing journal whose result was never confirmed requires reconciliation;
it does not authorize another effect. This does not make arbitrary external
effects transactional with Redis; existing effect fences remain required.
If a completed runner is waiting for a structured result artifact, it retries
artifact resolution without invoking the runner again or spending execution retries.

`SendRunInput` still acknowledges acceptance. `GetRunInputStatus(run_id,
command_id)` reads the original correlated receipt, including revision and
observation time. A declaration may name `completion_agent`; only that node's
completed invocation can publish `completed` and its result. A router ACK alone
never implies application. Without a completion owner the receipt remains an
acceptance receipt. Results over 16 KiB are artifact references. Reusing a command
ID for a different payload is a conflict; retrying an accepted ID does not submit
its effect again. Queue admission and the v2 receipt's acceptance are committed
atomically. Unconfirmed acceptance is `null`, never an invented rejection or
success. Cancellation or interruption settles outstanding receipts without
claiming a completed result. Receipt and signal history survive execution retry
cleanup and retain their original identities.

`StreamEvents` adds `channel: errors|responses` and nonnegative `after_sequence`.
Empty/`all` retains the legacy activity stream. Protected streams use independent
Redis connections, durable sequence positions, and coalesced wakeups rather than
unbounded subscriber mailboxes. Error incidents preserve first occurrence, count,
latest state, and recovery/terminal resolution. First runner failures are emitted
before backoff/fallback; worker exits are independently supervised. Observation
never changes the workflow ledger's lifecycle decision. Capacity waits are not
execution failures. Error and response journals are bounded (5,000 and 10,000
records, respectively), with seven-day retention while retained. A stale/future
cursor raises `signal_replay_gap`; cursor zero requests the retained current
incident/response projection. Infrastructure failures are unavailable/unconfirmed,
not successful durable delivery. The legacy bulk stream is not a protected path.

Run projections include an `observation` revision, observation time and persisted
update time. Reads do not call a running worker. Responder preparation runs outside
the status GenServer; native preparation is bounded and asynchronous. Normal long
response queries use durable reply operations and short native start/read RPCs.
An unfinished query returns its accepted operation identity for subsequent reads.
Admission keeps four active and sixteen waiting queries; reservation, timeout,
cancellation, and shutdown account for each slot exactly once. Saturation returns
`MN_OVERLOAD` metadata (acceptance, identity, scope and retry delay), never fallback
answer text or a responder rewarm.
Direct, streamed, and durable queries share this admission pool. A new durable
reply operation reserves its slot before returning acceptance.

The healthy local target is detection-to-connected-observer p95 <=250 ms and
p99 <=1 second under saturated data. Detection latency is a separate measurement.
Run the following against a disposable Redis instance to exercise
atomic saturation, fairness, deferrals, restart, receipts, replay and the protected
observer benchmark:

```bash
MN_FLOW_REDIS_URL=redis://127.0.0.1:<isolated-port> mix test --no-start \
  tests/e2e/runtime/flows
```

End-to-end API/browser and real federated latency must also be
measured in the deployment environment.

## Runner adapters and worker state

Runner credential redaction matches credential names ending in `TOKEN`, `SECRET`,
`KEY`, `COOKIE`, `PASSWORD` or `PASSWD`. Capability flags and token budgets are
configuration, so their values must not replace ordinary worker output bytes.

Core controls sibling Podman containers with the remote CLI and a mounted Podman API socket. The DockerWorker and DockerCompose manifest identifiers select these executors.

`MirrorNeuron.Runner` dispatches Native, Wasmtime, DockerWorker and DockerCompose invocations under the same Run admission fence. Each adapter owns its command supervision and translates pause, finish and retirement into operations on its prepared resources. A Compose project is identified by its recorded owner and project name. A batch pause retains the Run reservation. A service pause stops its active workers and keeps inference services declared with `config.compose.model_service: true` on the reserved node. Resume reuses the model. Finish and retirement tear down the owned project. An interrupted stop remains retryable, and terminal cleanup releases model residency only after the owned work stops.

A workflow retry enters through the delivery recorded by the ledger. During
backoff and after that delivery is queued, a late message from the old attempt
cannot start the retry or execute a handler under its credentials. Within an
active attempt, specialists retain their own inputs and share its attempt fence.

A service pause fences new work before stopping its resources. Fast pauses return
`paused`. When shutdown is still running, the control returns `pause_pending`.
The run records `pause_cleanup_status` and emits `job_paused` after the stop
succeeds. A failed stop emits `job_pause_cleanup_failed`. The operator can retry
pause, and resume requires a confirmed stop. Cancellation records its intent
before the node reconciler stops resources. A slow cancellation returns
`cancellation_pending` until the required nodes acknowledge it. If the public run is deleted before acknowledgment, owner-node admission uses
the durable cancellation receipt and drains its remaining native request leases
before releasing that reservation generation to the next Job.

After the adapter confirms that the named Compose project stopped, an explicit resume can start a new serving generation. The current delivery owner consumes that authorization once in the invocation journal. Ordinary retries and other runners retain the existing uncertain-effect protection.

The coordinator retains the executable definition once per deployment revision. Each worker receives its own placement, adjacent routing information and bundle references. Delivery polling reads the lane version and per-agent queue limits from the fenced Redis guard. Existing Jobs without this projection use their stored definition until its next write. A timeout awaiting ledger admission defers the same delivery before invoking the worker. A missing coordinator follows the normal recovery policy. Checkpoint validation keeps the same manifest and input digests.

## Runtime and surface separation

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
the same readiness contract natively. An SDK block worker can declare
`resume_from_checkpoint: true` when its handler reconciles prior effects from
durable receipts. Core also requires `idempotent: true` and the existing recovery
safety checks. It re-enters that invocation only after confirmed pause cleanup,
using the same delivery identity. Ordinary batch invocations retain their
existing uncertain-effect protection. No blueprint identity
participates in control selection.

Deploy matching Core and SDK/native/MCP components on ingress and execution
nodes. Pre-journal MCP transition records have no correlated completion proof;
they resolve to `control_receipt_unavailable` and require a fresh explicit action.
They are never inferred successful from a later run status or automatically
replayed.

A prepared mailbox manager with `mcp.blueprint.coworker_type` set to `suite` starts the recipient of each authorized assignment. The recipient owner commits the message before starting its Job. The message ID keys a durable start request and binds the new run to that assignment. Resource admission may queue the run. Retried sends reuse the same start receipt.

### Wasmtime

An executor with an omitted sandbox runner or explicit `MirrorNeuron.Runner.Wasmtime` runs the
WASI Preview 2 or WASI 0.3 command in its `wasm_component` bundle payload under normal Core
admission, cancellation and deadline handling. The component receives its
mapped step inputs (or the child work packet), invocation identity and declared
configuration inside a private `/job` directory. A relative `wasm_inputs`
may name a staged submission file, directory, a prefix containing both, or a
bundle payload. A single file is copied directly to `/job/inputs`; a prefix
preserves each admitted file or directory's relative path. Core verifies the
declared size and digest of each submission input before copying it into
`/job/inputs`. Each invocation receives a fresh filesystem view. Standard
output carries the executor result and a trap fails the attempt. The runtime
limits each linear memory to 256 MiB. A step deadline can reach 900 seconds,
or 86,400 seconds when the step has the human approval request capability.
After a confirmed pause stop, an explicit resume may restart a Wasm invocation
only when the worker declares `idempotent: true` and passes Core's retry-safety
checks. Its committed outbox still replays without repeating the worker; an
unconfirmed invocation without that declaration remains blocked.

The node advertises the Wasmtime driver when Core can locate both executables.
Native hardware snapshots supply host drivers, CPU and GPU telemetry. Refreshing
a snapshot preserves Core's own executable check for Wasmtime.

Pure commands use the Wasmtime CLI (`MN_WASMTIME_BIN`). A step declaring
`wasm_capabilities` uses the Wasmtime embedder (`MN_WASMTIME_HOST_BIN`).
Core authorizes each WIT host operation for the current run and the step's
explicit grants. The host may provide durable artifacts, model calls, human
review and mailbox services. Core schedules children from validated plan data.
Native WIT imports also require the worker to select a versioned, digest-pinned component. SDK interfaces bind to their `mn_sdk_<interface>` package name and payload source. A skill binds to its catalog name, with hyphens in the WIT interface written as underscores in the component name.
Core polls the native SDK for the outstanding `model.generate-json`,
`workflow-context.query-knowledge` or `membrane` call by its private observation ID. A matching
pending response establishes liveness while the guest is blocked in that import.
Core excludes SDK-reported preparation time from execution. For pinned GGUF
weights the model owner measures growth across the model and projector. The
gateway inference budget starts after the owner's preparation lease completes.
The `workflow-context.query-knowledge` WIT result reports
`embedding_model_unavailable` when the embedding provider cannot serve the
request, and `embedding_input_too_long` when the query exceeds the model's
input limit. The same query always fails that way, so the guest must shorten it
rather than retry. The guest receives a fixed code without provider response
bodies.

A command that links a native skill declares both the digest-pinned component in
`wit_skills` and the step grant `skill.<skill-name>.<method>`. The linker accepts
the versioned `mirror-neuron:native/<skill-name>@1.0.0` interface. The broker
binds the call to the current Job and run and dispatches it to the invoking
node's native SDK. Its private socket and per-method grants also apply to WASI
Preview 2 commands. Files from another block cross the boundary through verified
handoff receipts. Binary verification exposes the digest and byte-count check
without returning the contents. Typed JSON commits retain the artifact kind
consumed by downstream Python workers.

A Wasmtime command reports progress with agent beacons bound to its executor process. Core accounts for the full output stream against its byte budget and routes SDK data results separately from truncated diagnostic text. The workflow graph owns event and completion authority.

Before a Docker or Native step, Core asks the node's SDK to prepare what the step
was promised at launch: its Agent Skill files and, for a deferred worker, its
image and sandbox. The step reports `runtime_preparation_started` and
`runtime_preparation_finished` with kind `dependencies`, and its time limit starts
afterwards. When a run attempt ends, Core releases the skills it held and retries a
release that fails. A paused run keeps them.

The `mirror-neuron:run/agent-skill-control@1.0.0` import (`available`, `load`,
`unload`) needs the `agent-skills.load` grant. The SDK allows a load only if the
Job's blueprint enabled `dynamic_skills`, the blueprint and the node's catalog both
list the skill, and an air-gapped Job loads only air-gapped skills. A run records
`agent_skill_loaded` and `agent_skill_unloaded` with the skill's name and commit.

A Wasmtime `microservice` skill import requires the selected component, its digest and an individual method grant. Core resolves `service` against the executing job’s `runtime.models` and supplies that recipe to the native SDK alongside the job and run identity. The SDK manages the Docker service on the admitted node.

## Asynchronous WIT waits

Every admitted native WIT skill registers a scoped pending operation with its
executor SDK. The runner observes that operation while the guest is suspended
in the import and restores ordinary guest-beacon supervision on completion.
Execution deadlines and cancellation remain authoritative; no blueprint beacon
exemption or larger timeout is required for a bounded native observation.
Structured model transports receive the enclosing worker's declared compute
budget (capped by the existing Wasmtime compute limit), rather than imposing
an unrelated 90-second HTTP deadline. The runner still owns the step deadline.

Pending WIT approvals suspend on their durable interaction records. Decisions
wake the continuation through the interaction registry, and control-fence checks
retire it when the Run stops. The approval's original expiry and enclosing step
deadline remain in force. A pending approval is not guest compute progress.
The embedder's approval socket has no separate response deadline; closing the
invocation on cancellation retires it with the other suspended imports.
