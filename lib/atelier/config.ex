defmodule Atelier.Config do
  @moduledoc """
  Everything the library takes from its host, resolved in one place.

  Two categories live here, and they fail differently on purpose.

  **Wiring** — the repo, the LLM module, the PubSub server. These have no
  sensible default: a library cannot invent a repo. Reading one that has not been
  configured raises immediately, at the first call, with a message naming the key
  and showing the config block to add. A missing repo discovered at boot is a
  five-second fix; the same mistake discovered as a confusing `Protocol.UndefinedError`
  under load is an afternoon.

  **Policy thresholds** — how many flip-flops quarantine a flaky test, how often
  cassettes re-record, what a test run may cost. These all have defaults, and
  none of them is a constant. Another consumer's traffic, cost structure, and
  tolerance for flakiness will not match ours, so any number hardcoded here is a
  number that makes the library wrong for somebody else. The defaults are
  starting points to tune from real data, not claims about the right value.

      config :atelier,
        repo: MyApp.Repo,
        pubsub: MyApp.PubSub,
        providers: [anthropic: [module: LangChain.ChatModels.ChatAnthropic, ...]],
        correlation: [...],
        quarantine_flips: 3,
        quarantine_max_age_days: 30,
        cassette_cadence: :weekly,
        budget_cap: nil

  ## Where it is read from

  `config :atelier, ...` in a host that has the whole library. A runner that
  ships only `atelier_runner` — a sandbox with no database — has no `:atelier`
  application, and configuring one would earn a warning at every boot, so it
  writes `config :atelier_runner, ...` instead. Every key is read from
  `:atelier_runner` first and `:atelier` second (`env/2`), so the two never need
  to agree on which one a key lives in.

  Internal. The public API is `Atelier`.
  """

  # The store a host with the whole library gets without configuring one. Named
  # as a value rather than called: `atelier` ships it, and a runner without
  # `atelier` configures `Atelier.Store.HTTP` instead.
  @default_store Atelier.Store.Ecto

  @defaults [
    quarantine_flips: 3,
    quarantine_max_age_days: 30,
    cassette_cadence: :weekly,
    budget_cap: nil,
    # Observability. All off or permissive by default so shipping the library
    # to production records nothing until somebody turns it on
    # (`Atelier.Observability`).
    capture: false,
    sample_rate: 1.0,
    redact: true,
    retention_days: 7,
    only_kinds: nil,
    only_correlation: nil,
    collector_high_water: 5_000
  ]

  @doc "The host's `Ecto.Repo`. Raises when unconfigured."
  @spec repo!() :: module()
  def repo!, do: fetch!(:repo)

  @doc """
  The `Atelier.Middleware.Registry` in use.

  `Atelier.Middleware.Modules` unless a host names its own: the shipped one
  knows the framework's middleware and reads the host's additions from
  `config :atelier, middleware:`, so most hosts never implement the behaviour.
  """
  @spec middleware_registry() :: module()
  def middleware_registry,
    do: env(:middleware_registry, Atelier.Middleware.Modules)

  @doc """
  The `Atelier.Runtime` implementation, or nil.

  Optional, and nil is a real answer rather than a misconfiguration: a host that
  has configured no runtime gets a builder that can browse, version and review
  definitions and cannot run them. That is a coherent product and it should not
  raise on the way to saying so.
  """
  @spec runtime() :: module() | nil
  def runtime, do: env(:runtime)

  @doc "The `Atelier.Runtime` implementation. Raises when unconfigured."
  @spec runtime!() :: module()
  def runtime!, do: fetch!(:runtime)

  @doc """
  The `Atelier.Tools.Registry` in use.

  `Atelier.Tools.Modules` unless a host names its own: the shipped one reads
  `config :atelier, tools:`, a list of modules implementing `Atelier.Tool`,
  which is all a host has to write.
  """
  @spec tool_registry() :: module()
  def tool_registry, do: env(:tool_registry, Atelier.Tools.Modules)

  @doc """
  Whether a host-supplied module exports a function.

  `function_exported?/3` answers for **loaded** modules, and a host's module is
  loaded when something has called it. Asked first, before anything has, it
  says no — so an optional callback reads as absent, a registry reads as
  implementing nothing, and the answer depends on what ran earlier in the VM
  rather than on the module. A check that fails when nothing is wrong is worse
  than no check, because the first thing anyone does with it is stop believing
  it. Load it, then ask.
  """
  @spec exports?(module() | nil, atom(), arity()) :: boolean()
  def exports?(nil, _fun, _arity), do: false

  def exports?(module, fun, arity) when is_atom(module) and is_atom(fun) and is_integer(arity),
    do: Code.ensure_loaded?(module) and function_exported?(module, fun, arity)

  @doc """
  The host's `Atelier.Context.Registry` implementation, or nil.

  Optional, unlike the tool registry: without one, `Atelier.Context`
  answers `:unknown` for every agent and the publish check is inert. A gate that
  starts blocking the moment a library is upgraded is a gate people route
  around.
  """
  @spec context_registry() :: module() | nil
  def context_registry, do: env(:context_registry)

  @doc """
  The host's `Atelier.Engine.Host` implementation, or nil.

  Optional, because a composition runs without one: the engine sequences its
  nodes on its own and a host only adds what production needs around them.
  """
  @spec engine_host() :: module() | nil
  def engine_host, do: env(:engine_host)

  @doc """
  Whether this node may spend on a provider for a run that is not the host's own.

      config :atelier, spend: {MyApp.Switches, :replay_enabled?, []}

  A function, an MFA, or a boolean; unset means yes. Consulted before every
  builder run and every assistant turn that is not `trusted: true` — a host's
  own production run is not a person at a screen, and this switch is about
  what a person at a screen may cost. Reading a definition and calling a
  provider are separately bought, and a deployment with the builder on
  should not start spending because somebody opened it.
  """
  @spec spend?() :: boolean()
  def spend? do
    case env(:spend) do
      nil ->
        true

      {module, fun, args} when is_atom(module) and is_atom(fun) ->
        apply(module, fun, args) == true

      fun when is_function(fun, 0) ->
        fun.() == true

      value ->
        value == true
    end
  end

  @doc "The host's `Atelier.Correlation.Links` implementation, or nil."
  @spec correlation_links() :: module() | nil
  def correlation_links, do: env(:correlation_links)

  @doc "The host's `Atelier.Files` implementation, or nil: which tools write files, and reading them back."
  @spec files() :: module() | nil
  def files, do: env(:files)

  @doc "The assistant's model: `[provider:, model:, temperature:]`. Unset means no assistant."
  @spec assistant() :: keyword()
  def assistant, do: env(:assistant, [])

  @doc "The host's `Phoenix.PubSub` server. Raises when unconfigured."
  @spec pubsub!() :: atom()
  def pubsub!, do: fetch!(:pubsub)

  @doc "The declared correlation fields. See `Atelier.Correlation`."
  @spec correlation() :: [Atelier.Correlation.Field.t()]
  defdelegate correlation, to: Atelier.Correlation, as: :fields

  @doc """
  Consecutive pass/fail flips that demote a test case from required to advisory.

  Not a constant: a suite people stop trusting is worse than no suite, and where
  that line sits depends on how noisy the host's agents actually are.
  """
  @spec quarantine_flips() :: pos_integer()
  def quarantine_flips, do: setting(:quarantine_flips)

  @doc "Days a case may sit quarantined before it is escalated as overdue."
  @spec quarantine_max_age_days() :: pos_integer()
  def quarantine_max_age_days, do: setting(:quarantine_max_age_days)

  @doc """
  How often cassettes re-record, independent of model changes.

  `:weekly`, `:monthly`, `:nightly`, or `:manual`. A model-spec change always
  re-records regardless of this — a cassette recorded against a model we no
  longer call is testing history.
  """
  @spec cassette_cadence() :: :nightly | :weekly | :monthly | :manual
  def cassette_cadence, do: setting(:cassette_cadence)

  @doc """
  Estimated-cost ceiling for one test run, or `nil` for uncapped.

  Ships `nil` deliberately. Every run reports what it actually spent whether or
  not a cap is set, so the cap gets chosen from a measurement rather than from a
  guess that fails runs for no reason. When a cap *is* set and the suite does not
  fit it, the run fails rather than dropping cases — a partial suite reporting
  green is a lie.
  """
  @spec budget_cap() :: float() | nil
  def budget_cap, do: setting(:budget_cap)

  @doc "Any policy setting, with its default applied."
  @spec setting(atom()) :: term()
  def setting(key) do
    env(key, Keyword.fetch!(@defaults, key))
  end

  @doc "Every policy setting with its resolved value."
  @spec settings() :: keyword()
  def settings, do: Enum.map(@defaults, fn {key, _} -> {key, setting(key)} end)

  @doc """
  One configuration key: from `:atelier_runner` when that application has it,
  else from `:atelier`, else `default`. See "Where it is read from".
  """
  @spec env(atom(), term()) :: term()
  def env(key, default \\ nil) do
    case Application.fetch_env(:atelier_runner, key) do
      {:ok, value} -> value
      :error -> Application.get_env(:atelier, key, default)
    end
  end

  @doc """
  The `Atelier.Store` in use.

      config :atelier, store: Atelier.Store.Ecto
      config :atelier_runner, store: {Atelier.Store.HTTP, base_url: "…", key: "…"}

  `Atelier.Store.Ecto` — the host's own database — unless one is named.
  """
  @spec store() :: module()
  def store do
    case env(:store) do
      nil -> @default_store
      {module, _opts} when is_atom(module) -> module
      module when is_atom(module) -> module
    end
  end

  @doc "The options given with the store, when it was configured as `{module, opts}`."
  @spec store_opts() :: keyword()
  def store_opts do
    case env(:store) do
      {_module, opts} when is_list(opts) -> opts
      _ -> []
    end
  end

  @doc "The host's `Phoenix.PubSub` server, or nil — a runner in a sandbox has none."
  @spec pubsub() :: atom() | nil
  def pubsub, do: env(:pubsub)

  defp fetch!(key) do
    case env(key) do
      nil -> raise ArgumentError, missing(key)
      value -> value
    end
  end

  defp missing(key) do
    """
    atelier is missing required configuration: #{inspect(key)}

        config :atelier,
          repo: MyApp.Repo,
          pubsub: MyApp.PubSub,
          runtime: Atelier.Runtime.Sagents
    """
  end
end
