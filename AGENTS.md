# AGENTS.md

Instructions for coding agents working in this repository. These instructions
apply only to `MirrorNeuron` Core.

## Start Here

1. Use `CODE_LAYOUT.md` to find the owning module. `SPEC.md` is over 1,500 lines, so
   search its headings and read the sections for your change.
2. Read the touched module, adjacent modules, and the closest unit/E2E tests.
3. Check `git status` and preserve unrelated work.
4. Confirm the change belongs in Core. Product-specific agents, Python
   compilation helpers, CLI rendering, REST adaptation, and domain workflows
   belong outside this repository.

Core is an Elixir/OTP runtime. Prefer small, idiomatic changes using explicit
messages, pattern matching, supervision, and stable data contracts.

## Architecture Boundary

Core owns workflow execution, supervision, physical routing, delivery,
persistence, clustering, scheduling, resource admission, runner selection, and
gRPC services. Isolated or domain execution happens through runners and staged
payloads; do not embed blueprint business behavior in Core.

Important paths:

- `lib/mirror_neuron.ex`: public runtime/control facade.
- `lib/mirror_neuron/application.ex`: OTP startup and supervision.
- Executable manifest validation and bundle loading live in
  `lib/mirror_neuron/manifest.ex`, `manifest/`, `validation/`, and `bundle/`.
- `lib/mirror_neuron/runtime/`: job lifecycle, delivery, workflow ledger,
  backpressure, deployment, recovery, and reliability.
- `lib/mirror_neuron/scheduler/`: placement planning, resource admission and
  queueing, timed/event schedules, occurrence fencing, service windows, resource
  specifications, and executor lease pools. Existing public module names remain
  stable even when their files move into this directory.
- `lib/mirror_neuron/builtins/`: generic routing/execution/step boundaries.
- `lib/mirror_neuron/agent_templates/`: generic agent process templates.
- `lib/mirror_neuron/persistence/`, `redis/`: durable state, snapshots,
  retention, and Redis HA.
- `lib/mirror_neuron/cluster/`: membership, leadership, draining, and repair.
- Service declarations, health checks, preflight and discovery live in
  `lib/mirror_neuron/services/`, with matching tests in `tests/unit/services/`.
- `lib/mirror_neuron/model_services/`, `monitor/`: model service discovery,
  requests, and bounded diagnostic projections.
- `lib/mirror_neuron/runner/`, `execution/`: host, Docker, Wasmtime,
  OpenShell, sandbox, upload, and native ownership boundaries. The Rust
  Wasmtime host binary is built from `native/wasmtime-runner/`.
- `lib/mirror_neuron/artifacts/`: job artifacts and shared storage.
- `lib/mirror_neuron/grpc/`, `proto/`: public gRPC handlers/contracts.
- `config/`: defaults and runtime environment validation.
- `tests/unit`, `tests/e2e`, `tests/api`: layered ExUnit coverage.

## Runtime Invariants

- Validate and normalize manifests before scheduling or starting work.
- Avoid oversized runtime and persistence modules. New behavior must live in a
  cohesive module with a clear domain boundary; split mixed concerns before
  extending a large legacy module, preserving public module contracts through
  narrow delegating facades where needed.
- Only generated/owning step boundary controls complete logical steps.
- Keep coordination messages bounded, explicit, and serializable. Large or
  sensitive results are durable artifacts referenced by messages.
- Preserve message identity, TTL, lease, ACK, retry, deduplication, and
  dead-letter semantics. A retry must not duplicate externally visible work.
- Persist lifecycle changes and publish corresponding events consistently.
- Scope locks, queues, supervisors, and cleanup to the job/agent/resource they
  protect; unrelated jobs must continue making progress.
- Recovery must reject unsafe or incompatible state rather than guessing.
- Control-node forwarding and local execution must expose equivalent public
  results.
- Keep resource admission and runner policy explicit. Do not bypass isolation
  or broaden OpenShell/network policy to make a test pass.
- Treat manifests, paths, environment values, runner output, Redis data, gRPC
  requests, and remote-node data as untrusted.

## OpenShell and Runner Safety

- Put blueprint-specific system packages and network rules in the blueprint's
  custom image/policy, not the Core image.
- Private/LAN access needs exact hosts/ports and scoped `allowed_ips`; do not
  broadly permit RFC1918 ranges.
- Policies list the resolved executable and any required launcher. Diagnose
  denials from sandbox logs before widening a rule.
- Plain HTTP clients may need narrow TCP passthrough rather than REST inspection
  when they do not use CONNECT.
- Cleanup only sandboxes, processes, uploads, and leases owned by the job.

## Where to Start

- For manifests and bundles, start in `manifest/`, `validation/`, or
  `bundle/job_bundle.ex` and the matching directories under `tests/unit/`.
- Lifecycle/delivery: `runtime/job/`, `runtime/agent/`, `runtime/delivery/`,
  `runtime/workflow/`, and matching tests under `tests/unit/runtime/` and
  `tests/e2e/runtime/`.
- Scheduling: `scheduler/scheduler.ex`, `scheduler/placement/`,
  `scheduler/admission/`, `scheduler/schedules/`, `scheduler/resources/`,
  `scheduler/execution_pools/`, and `tests/unit/scheduler/`.
- Persistence/recovery: `persistence/`, `runtime/recovery/`, and matching
  persistence, backup, and recovery tests.
- Distributed registration and remote calls live in
  `cluster/distributed_registry.ex` and `cluster/rpc.ex`.
- Runners/sandbox: `runner/`, `execution/`,
  `scheduler/execution_pools/`, and runner and cleanup tests.
- gRPC: `lib/mirror_neuron/grpc/`, `proto/`, API/gRPC handler tests. Update proto
  sources and regenerate bindings with `scripts/generate_*_proto.sh` when the wire
  contract changes.
- `proto/runtime_control.proto` is the source for three copies that must stay
  byte-identical. The generate script updates the one in `mn-sdk/python`. Copy it
  yourself to `mn-client-support/proto/` and `mn-sdk/rust/crates/client/proto/`.

## Change and Verification Workflow

- Add focused success, failure, lifecycle-transition, and recovery tests for
  meaningful changes.
- Public manifest, gRPC, config, event, message, or persistence changes require
  compatibility review and updates to `README.md`/`SPEC.md` as applicable.
- Do not add dependencies without a clear Core-level need.
- Do not hand-edit build artifacts or generated protobuf files without their
  source change/regeneration path.

Tests use Redis, a gRPC port and `MN_HOME`. Never run them against a live
installation: unset any `MN_*` variables your shell exports, then use a disposable
Redis and the settings in the "Tests" section of `CODE_LAYOUT.md`.

Run one file with `mix test <path>`, then the full set:

```bash
mix format --check-formatted
mix test
mix compile --warnings-as-errors
rg --files scripts -g '*.sh' -0 | xargs -0 -n1 bash -n
```

Redis-backed and live cluster/OpenShell tests may need external services; keep
ordinary unit tests deterministic and report unexercised integrations.

## Issue-Fixing Policy

- Fix the root cause in the owning runtime contract unless the user explicitly
  requests a temporary workaround.
- Do not add fallback paths, shims, or flags that hide a broken primary path.
- Keep product-specified compatibility behavior narrow, documented, and tested.
