# Atelier.Runner

**The part of Atelier that runs agents, without needing a database.** It
resolves an agent definition, builds and runs the agent, drives multi-agent
compositions, runs regression suites, and records runs and traces. Everything it
reads or writes goes through a pluggable store, so it can run next to your
database or inside a sandbox that cannot reach it.

It is part of [Atelier](https://github.com/rlchandler/atelier), a library for
versioned agent definitions in Elixir: edit a prompt, test it, review the
change, publish it without a deploy and roll it back. **If you are new to
Atelier, start with the [main README](https://github.com/rlchandler/atelier#readme).**

> **Status: pre-release.** Not on Hex yet. Install from git.

## What it does

There are two ways to use this package:

- **Next to your database** (most applications). The store is
  `Atelier.Store.Ecto`, which `atelier` provides. You never configure this
  package directly: `atelier` depends on it and the `Atelier` module delegates
  here.
- **In a sandbox with no database** (a Fly sprite, a VM, a CI box). The store
  is `Atelier.Store.HTTP`, which calls a runner API your main application serves
  from `atelier_web`. Runs, traces, suite results and files your tools write all
  land in your main database, and the builder shows them.

What it holds:

| Modules | What they do |
|---|---|
| `Atelier.Runner` | the facade and the child spec |
| `Atelier.Store`, `Atelier.Store.HTTP` | where reads and writes go, and how a sandbox reaches the host |
| `Atelier.Resolver`, `Atelier.Runtime` | from an agent key to a definition to a running agent |
| `Atelier.Engine` | compositions: claiming nodes, running, merging state, gates and repair |
| `Atelier.Tests.Runner`, `mix atelier.test` | the regression suite |
| `Atelier.Traces.Capture`, `Atelier.Traces.Collector` | recording what agents did |
| `Atelier.Stream` | streaming what agents are doing as they do it |
| `Atelier.Test.StoreConformance` | the test suite every store must pass |

### Guarantees

The engine cannot tell which store it has, and `Atelier.Test.StoreConformance`
holds both stores to the same answers, including under concurrency:

- each composition node visit is claimed by exactly one driver
- a write from a stale copy of a run is refused, never lost
- every write a runner may retry is idempotent
- two drivers on one fan-out run each node once

## Installation

If you use `atelier`, you already have this package. Install it on its own only
for a sandboxed runner, alongside a runtime adapter:

```elixir
# mix.exs: the runner and an adapter; no atelier, no ecto_sql, no Postgres
def deps do
  [
    {:atelier_runner, github: "rlchandler/atelier_runner"},
    {:atelier_sagents, github: "rlchandler/atelier_sagents"}
  ]
end
```

Requires Elixir 1.15 or later. Add
[`slipstream`](https://hex.pm/packages/slipstream) if you want to stream events
over a Phoenix channel rather than HTTP.

## Usage

Configure the store to point at your main application's runner API, and list the
same tools and providers your host uses:

```elixir
# config/runtime.exs: :atelier_runner, because there is no :atelier here
config :atelier_runner,
  store:
    {Atelier.Store.HTTP,
     base_url: System.fetch_env!("ATELIER_RUNNER_URL"),
     key: System.fetch_env!("ATELIER_RUNNER_KEY")},
  runtime: Atelier.Runtime.Sagents,
  tools: [MyApp.Tools.WriteTerraformFile],
  providers: [
    anthropic: [module: LangChain.ChatModels.ChatAnthropic, api_key: {:system, "ANTHROPIC_API_KEY"}]
  ]
```

Start it in your supervision tree:

```elixir
children = [Atelier.Runner]
```

Then build agents and run compositions exactly as the host would:

```elixir
{:ok, agent} = Atelier.Runner.build_agent("support", agent_id: conversation_id)

{:ok, run} =
  Atelier.Runner.run_composition(Atelier.Runner.composition("infra_build"), input)
```

Your tools, your `Atelier.Engine.Host` and your provider credentials travel with
the sandbox: the runner runs your code where it runs.

### Streaming

Pass `stream: "conv-123"` (or `stream: true` to use the run's own id) and the host
receives tokens, tool calls and composition node events through
`Atelier.Stream.subscribe/1`. From a sandbox, events go to the host over the
runner API, or over a Phoenix channel when you add `slipstream` and set
`stream_socket:`. Delivery is best effort and batched every 30 ms. A stream that
cannot keep up sheds token deltas and reports a `gap`, but never drops the events
a listener waits for.

### Examples

- [`hello_runner`](https://github.com/rlchandler/atelier_examples/tree/main/hello_runner)
  is the smallest complete sandboxed runner. It runs `hello_agent`'s agent from
  a project with no database.
- [`docs/remote-runner.md`](https://github.com/rlchandler/atelier/blob/main/docs/remote-runner.md)
  covers the host side, what changes when the store is remote, and deploying to
  Fly.

## Contributing

Contributions are welcome. For anything larger than a small fix, please open an
issue first.

This package's suite runs with no database at all, and a boundary test fails the
build if a Repo, a migration or a database driver ever appears here.

```bash
git clone https://github.com/rlchandler/atelier_runner.git
cd atelier_runner
mix deps.get
mix test
mix precommit   # what CI runs: warnings as errors, formatting, tests
```

The toolchain is pinned in `.tool-versions` (Elixir 1.19.2 on OTP 28.2). To test
against local checkouts of `atelier_spec` and the packages built on this one,
clone them side by side and set `ATELIER_DEPS=path`. CI checks out sibling
branches with the same name as yours. See
[Contributing](https://github.com/rlchandler/atelier#contributing) in the main
README for the full workflow.

## License

Licensed under the [Apache License, Version 2.0](https://github.com/rlchandler/atelier_runner/blob/main/LICENSE).

Unless you explicitly state otherwise, any contribution you intentionally submit
for inclusion in this work is licensed as above, without any additional terms or
conditions.
