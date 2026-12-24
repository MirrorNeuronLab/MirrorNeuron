<h1 align="center">MirrorNeuron 🧠</h1>

<p align="center">
  <strong>Durable AI workflows on your own machines.</strong><br>
  Package the work. Run it. Inspect every step.
</p>

<p align="center">
  <a href="https://github.com/MirrorNeuronLab/mn-docs/blob/HEAD/index.md">Documentation</a> ·
  <a href="#get-started">Get started</a> ·
  <a href="https://github.com/MirrorNeuronLab/mn-docs/blob/HEAD/examples.md">Examples</a> ·
  <a href="#develop-core">Contribute</a>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-22C55E?style=flat-square" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/Runtime-Elixir%2FOTP-6E4A7E?style=flat-square&amp;logo=elixir&amp;logoColor=white" alt="Elixir/OTP runtime">
  <img src="https://img.shields.io/badge/State-Redis-DC382D?style=flat-square" alt="Redis-backed state">
  <img src="https://img.shields.io/badge/Status-Beta-F59E0B?style=flat-square" alt="Beta status">
</p>

MirrorNeuron runs AI workflows that need more than a model call: several agents,
long-running work, recovery after a restart, and results you can inspect. Start on
one machine and connect more when you need capacity.

**This repository is MirrorNeuron Core**, the Elixir/OTP engine. It schedules work,
supervises agents, keeps durable state in Redis, and serves gRPC. The CLI, SDK, REST
API and Web UI build on it.

> [!IMPORTANT]
> MirrorNeuron is in beta. This README follows the current source, so an installed
> release can differ. Check `mn --version` and `mn --help`.

## How it works

```text
Blueprint → SDK validates and compiles → Job → Run on its owner Core → Events, logs, artifacts
```

- A **blueprint** packages a workflow with its configuration, contracts and code.
- A **job** is a configured blueprint that stays on one owner machine.
- A **run** is one execution of a job. You can watch, pause, resume, retry or cancel it.

Each machine has its own Core and its own Redis. Connected machines exchange
authenticated gRPC requests, so you scale by running independent jobs on different
owners. A job does not move by itself when its owner is offline.

Every step runs in a sandbox:

| Runner | Sandbox                   | Runs                                                    |
| ------ | ------------------------- | ------------------------------------------------------- |
| Native | Anthropic sandbox-runtime | Commands and Python workers on the node                 |
| Wasm   | Anthropic sandbox-runtime | WASI components, which reach services only through Core |
| Docker | NVIDIA OpenShell          | Commands in the worker's image, through Podman          |

A worker reaches only its workspace, its job storage and Core, unless its blueprint
declares a wider `policy`. If the sandbox cannot start, the step fails.

## Get started

You need macOS, Linux, or Windows with WSL2. The installer sets up Podman when it is
missing.

```bash
git clone https://github.com/MirrorNeuronLab/mn-deploy.git
cd mn-deploy
./install.sh
```

Open a new terminal and check the runtime:

```bash
mn runtime status
```

Then run a blueprint from the [examples](https://github.com/MirrorNeuronLab/mn-docs/blob/HEAD/examples.md).
A blueprint can execute code and call external services. Validation checks its
contract, not whether you should trust it, so read it first.

```bash
mn blueprint validate ./my-blueprint
mn blueprint doctor ./my-blueprint
mn blueprint run ./my-blueprint --detached
```

Use the IDs that the last command prints:

```bash
mn run watch <run-id>
mn run logs <run-id> --channel logs
mn run result <run-id>
```

The Web UI is at `http://localhost:55173` and the REST API at
`http://localhost:54001/api/v1` by default. Continue with the
[quickstart](https://github.com/MirrorNeuronLab/mn-docs/blob/HEAD/quickstart.md) or the
[CLI reference](https://github.com/MirrorNeuronLab/mn-docs/blob/HEAD/cli.md).

## What to rely on

- Redis holds the durable state. After a restart, eligible work resumes from its last
  checkpoint. Process memory is not saved.
- Recovery can repeat a step, so external effects need idempotency. Exactly-once
  external effects are not guaranteed.
- Connected machines trust each other. A local install is not private by itself: a
  blueprint can call the remote providers you configure.

See [Reliability](https://github.com/MirrorNeuronLab/mn-docs/blob/HEAD/reliability.md) and
[Security](https://github.com/MirrorNeuronLab/mn-docs/blob/HEAD/security.md).

## Develop Core

You need Elixir `~> 1.16`, a compatible Erlang/OTP, and Redis.

```bash
git clone https://github.com/MirrorNeuronLab/MirrorNeuron.git
cd MirrorNeuron
mix deps.get
mix format --check-formatted
mix compile --warnings-as-errors
mix test
```

Run `mix test --only blueprint_runtime` before you test a full blueprint. It covers job
lifecycle, admission, schedules and queues, and needs no GPU or model. Isolate tests from
an installed runtime as [CODE_LAYOUT.md](CODE_LAYOUT.md) describes.

| Read                                               | For                                                  |
| -------------------------------------------------- | ---------------------------------------------------- |
| [CODE_LAYOUT.md](CODE_LAYOUT.md)                   | Modules, entry points and their tests                |
| [SPEC.md](SPEC.md)                                 | The normative Core specification                     |
| [RUNTIME_CONTRACTS.md](RUNTIME_CONTRACTS.md)       | Detailed notes on recovery, federation and transport |
| [JOBS_AND_RUNS.md](JOBS_AND_RUNS.md)               | Job and run behaviour                                |
| [JOB_TIMEOUTS.md](JOB_TIMEOUTS.md)                 | Timeout ownership                                    |
| [Resource allocation](docs/resource-allocation.md) | Reservations, queues and moving idle jobs            |
| [CONTRIBUTING.md](CONTRIBUTING.md)                 | Contributor workflow                                 |
| [RELEASE.md](RELEASE.md)                           | Core releases                                        |

## Related repositories

| Repository                                                | Purpose                                         |
| --------------------------------------------------------- | ----------------------------------------------- |
| [mn-deploy](https://github.com/MirrorNeuronLab/mn-deploy) | Installers and release tools                    |
| [mn-cli](https://github.com/MirrorNeuronLab/mn-cli)       | The `mn` command                                |
| [mn-api](https://github.com/MirrorNeuronLab/mn-api)       | REST, MCP and WebSocket API                     |
| [mn-web-ui](https://github.com/MirrorNeuronLab/mn-web-ui) | Browser interface                               |
| [mn-sdk](https://github.com/MirrorNeuronLab/mn-sdk)       | Blueprint compiler, host runtime and Python SDK |
| [mn-motifs](https://github.com/MirrorNeuronLab/mn-motifs) | Reusable workflow shapes and node templates     |
| [mn-skills](https://github.com/MirrorNeuronLab/mn-skills) | Reusable skills                                 |
| [Membrane](https://github.com/MirrorNeuronLab/Membrane)   | Context and memory engine                       |
| [mn-docs](https://github.com/MirrorNeuronLab/mn-docs)     | Guides and reference                            |

## Security and license

Report vulnerabilities on the
[security page](https://github.com/MirrorNeuronLab/MirrorNeuron/security), not in public
issues. MirrorNeuron Core is released under the [MIT License](LICENSE).
