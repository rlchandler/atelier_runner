# Atelier.Runner

The part of [Atelier](https://github.com/rlchandler/atelier) that runs agents:
it resolves a definition, builds and runs the agent, drives a composition, runs
the regression suite, and records the runs and traces — **without needing a
database**.

Everything it reads and writes goes through `Atelier.Store`:

- **Next to the database**, the store is `Atelier.Store.Ecto`, which `atelier`
  provides. A host that has the whole library never configures this package.
  `atelier` depends on it, and `Atelier` delegates here.
- **In a sandbox with no database** — a Fly sprite, a VM, a CI box — the store
  is `Atelier.Store.HTTP`, which calls the runner API that the host serves
  (`atelier_web`'s `atelier_runner_api/1`). Runs, traces, suite results and the
  files your tools write all land in the host's database, and the builder
  shows them.

## In a sandbox

```elixir
# mix.exs — the runner and an adapter; no atelier, no ecto_sql, no Postgres
{:atelier_runner, github: "rlchandler/atelier_runner"},
{:atelier_sagents, github: "rlchandler/atelier_sagents"}
```

```elixir
# config/runtime.exs — :atelier_runner, because there is no :atelier here
config :atelier_runner,
  store:
    {Atelier.Store.HTTP,
     base_url: System.fetch_env!("ATELIER_RUNNER_URL"),
     key: System.fetch_env!("ATELIER_RUNNER_KEY")},
  runtime: Atelier.Runtime.Sagents,
  tools: [MyApp.Tools.WriteTerraformFile],
  providers: [anthropic: [module: LangChain.ChatModels.ChatAnthropic, api_key: {:system, "ANTHROPIC_API_KEY"}]]
```

```elixir
# the supervision tree
children = [Atelier.Runner]
```

```elixir
{:ok, agent} = Atelier.Runner.build_agent("support", agent_id: conversation_id)
{:ok, run} = Atelier.Runner.run_composition(Atelier.Runner.composition("infra_build"), input)
```

Your tool implementations, your `Atelier.Engine.Host`, and your provider
credentials come with the sandbox: the runner runs your code where it runs.
[`docs/remote-runner.md`](https://github.com/rlchandler/atelier/blob/main/docs/remote-runner.md)
covers the host side, what changes when the store is remote, and Fly.
`atelier_examples/hello_runner` is the smallest complete one.

## Streaming

A run can stream what its agent does — tokens, tool calls, composition nodes —
as it does it. Pass `stream: "conv-123"` (or `stream: true` for the run's own
id); the host listens with `Atelier.Stream.subscribe/1`. From a sandbox the
events go to the host over the runner API, or over a Phoenix channel when you
add [`slipstream`](https://hex.pm/packages/slipstream) and set
`stream_socket:`. Best effort, batched every 30 ms, and a stream that cannot
keep up sheds deltas and says so with a `gap` — never the events a listener
waits for. See `docs/remote-runner.md` §4.

## What it holds

| | |
|---|---|
| `Atelier.Runner` | the facade and the child spec |
| `Atelier.Store`, `Atelier.Store.HTTP`, `Atelier.Store.Wire` | where the database is, and how a sandbox reaches it |
| `Atelier.Resolver`, `Atelier.Runtime`, `Atelier.Request` | key → definition → a running agent |
| `Atelier.Engine` and friends | compositions: claiming, running, merging, gates, repair |
| `Atelier.Runs.Execution`, `Atelier.Tools.Invocation` | recording what ran |
| `Atelier.Tests.Runner`, `Atelier.Tests.Assertion`, `mix atelier.test` | the regression suite |
| `Atelier.Traces.Capture`, `Atelier.Traces.Collector` | what agents did |
| `Atelier.Stream`, `Atelier.Stream.Remote` | what agents are doing, as they do it |
| `Atelier.Test.StoreConformance` | the suite every store passes |

Module names are the ones they had in `atelier`; they ship from here now.

## Guarantees

The engine cannot tell which store it has, and `Atelier.Test.StoreConformance`
holds both stores to the same answers. That covers the cases that only matter
under concurrency, run against the database in `atelier` and over a real socket
in `atelier_web`:

- each node visit is claimed by exactly one driver;
- a write from a stale copy of a run is refused, never lost;
- every write a runner may retry is idempotent: runs, claims, trace events,
  test runs and files;
- two drivers on one fan-out run, at once, run each node once.

This package's own suite runs with no database at all, and its boundary test
fails the build if a Repo, a migration, or a database driver ever appears here.

## License

Apache-2.0.
