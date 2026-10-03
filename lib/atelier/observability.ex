defmodule Atelier.Observability do
  @moduledoc """
  The runtime switches for trace capture, and the middleware entry that reads
  them.

  A developer tool that ships to every environment and is gated at runtime
  rather than compile time, so it can be switched on during an incident
  without a deploy. Everything defaults off or permissive in config
  (`Atelier.Config`); this module layers **runtime overrides** on top — held
  in `:persistent_term`, broadcast to the cluster, and gone on restart, so a
  debugging session left on cannot outlive the next deploy.

  ## Switches

    * `:capture` — whether anything is recorded at all
    * `:sample_rate` — the fraction of traces captured when it is
    * `:redact` — scrub secret-keyed values before persisting
    * `:retention_days` — how long a trace survives `Atelier.prune_traces/1`
    * `:only_kinds` — capture only these kinds, when set
    * `:only_correlation` — capture only traces carrying these values, as a
      keyword over declared fields: `[conversation_id: ["…"]]`

  Whether the screens resolve and whether a replay may spend are the host's
  switches: who may look, and whose money, are questions a library does not
  answer.

      Atelier.Observability.enable(:capture)
      Atelier.Observability.set(:sample_rate, 0.05)
      Atelier.Observability.settings()
  """

  alias Atelier.Config
  alias Atelier.Correlation
  alias Atelier.Correlation.Ambient

  require Logger

  @topic "atelier:observability:settings"
  @overrides_key {__MODULE__, :overrides}
  @mutable [:capture, :sample_rate, :redact, :retention_days, :only_kinds, :only_correlation]

  @doc """
  The observability middleware entry for an agent, or `[]` when capture is off
  or this trace is not sampled.

  Prepended at each construction site so it runs first: `before_model` sees
  pre-mutation state and `after_model`, which runs last, sees the final one.
  With capture off this is `[]` and the agent is byte for byte what it is
  without the feature, which is what makes shipping it to production safe.

  Options are the trace's correlation — declared fields, plus `:agent_id`,
  `:kind`, `:agent_key`, `:agent_version_id`, and `:mode` (`:server` or
  `:execute`, see the middleware). A zero-arity function defers work that only
  matters when capture is on: a correlation lookup can hit the database, and
  agent construction must not pay for that with the switch down.
  """
  @spec middleware(keyword() | (-> keyword())) :: [{module(), keyword()}]
  def middleware(opts \\ [])

  def middleware(build_opts) when is_function(build_opts, 0) do
    if setting(:capture), do: middleware(build_opts.()), else: []
  end

  def middleware(opts) when is_list(opts) do
    # Where capture hooks into a turn is the adapter's business, so the entry
    # comes from the adapter. No adapter, or one with nowhere to hook, records
    # nothing — which beats naming a module this package does not depend on.
    if capture?(opts) do
      case Atelier.Runtime.optional(
             :capture_middleware,
             [Keyword.merge(Ambient.get(), opts)],
             nil
           ) do
        {module, config} -> [{module, config}]
        _ -> []
      end
    else
      []
    end
  end

  @doc """
  Whether a trace with this correlation should be captured: the switch, then
  the allowlists, then sampling.

  Evaluated once, at construction, so a trace records fully or not at all — a
  half-recorded trace is worse than none, because a gap cannot be told from
  an agent that did not do the thing.
  """
  @spec capture?(keyword()) :: boolean()
  def capture?(opts \\ []) do
    setting(:capture) == true and allowed?(opts) and sampled?()
  end

  @doc "Whether payloads are scrubbed before being persisted."
  @spec redact?() :: boolean()
  def redact?, do: setting(:redact) == true

  @doc "The current value of a switch: runtime override, else config, else default."
  @spec setting(atom()) :: term()
  def setting(key) when key in @mutable do
    case Map.fetch(overrides(), key) do
      {:ok, value} -> value
      :error -> Config.setting(key)
    end
  end

  @doc "Every switch with its value and where it came from (`:runtime` or `:config`)."
  @spec settings() :: %{atom() => %{value: term(), source: :runtime | :config}}
  def settings do
    overrides = overrides()

    Map.new(@mutable, fn key ->
      source = if Map.has_key?(overrides, key), do: :runtime, else: :config
      {key, %{value: setting(key), source: source}}
    end)
  end

  @doc "The switches a running node may change."
  @spec mutable() :: [atom()]
  def mutable, do: @mutable

  @doc "Turn a switch on, cluster-wide."
  @spec enable(atom()) :: :ok | {:error, term()}
  def enable(key), do: set(key, true)

  @doc "Turn a switch off, cluster-wide."
  @spec disable(atom()) :: :ok | {:error, term()}
  def disable(key), do: set(key, false)

  @doc """
  Override a switch at runtime, on every node.

  Node-local and non-persistent by design: a restart drops the override back
  to the configured value.
  """
  @spec set(atom(), term()) :: :ok | {:error, term()}
  def set(key, value) when key in @mutable do
    put_local(key, value)

    # Stamped with the origin node so the local Collector ignores our own
    # broadcast: `put_local/2` already applied it here, and re-applying it on
    # delivery would let an in-flight message undo a later reset.
    case Config.pubsub() do
      nil ->
        :ok

      pubsub ->
        Phoenix.PubSub.broadcast(pubsub, @topic, {:atelier_observability, node(), key, value})
    end

    Logger.info("[atelier] observability #{key} set to #{inspect(value)}")
    :ok
  end

  def set(key, _value), do: {:error, {:unknown_setting, key}}

  @doc false
  # Applied by the Collector on every node when a `set/2` broadcast arrives.
  def put_local(key, value) when key in @mutable do
    :persistent_term.put(@overrides_key, Map.put(overrides(), key, value))
  end

  @doc "Drop every runtime override — back to what config says."
  @spec reset_overrides() :: :ok
  def reset_overrides, do: :persistent_term.put(@overrides_key, %{})

  @doc "The PubSub topic carrying cluster-wide switch changes."
  @spec settings_topic() :: String.t()
  def settings_topic, do: @topic

  @doc """
  The switches overridden at runtime on this node, without the configured values.

  What a runner elsewhere copies, so a switch flipped here during an incident
  reaches the sandboxes too — see `apply_overrides/1`.
  """
  @spec overrides() :: %{atom() => term()}
  def overrides, do: :persistent_term.get(@overrides_key, %{})

  @doc """
  Replace this node's runtime overrides with `overrides`, as read from where the
  database is. Unknown keys are ignored rather than raised on: a runner older
  than the server should keep the switches it knows.
  """
  @spec apply_overrides(map()) :: :ok
  def apply_overrides(overrides) when is_map(overrides) do
    known =
      for {key, value} <- overrides,
          key = known_key(key),
          not is_nil(key),
          into: %{},
          do: {key, from_wire(key, value)}

    :persistent_term.put(@overrides_key, known)
  end

  # Over JSON, `only_correlation: [conversation_id: [...]]` arrives as a map
  # with string keys. A field this node does not declare is dropped: it could
  # not match anything here anyway.
  defp from_wire(:only_correlation, value) when is_map(value) do
    names = Map.new(Correlation.names(), &{Atom.to_string(&1), &1})

    for {field, values} <- value, name = names[to_string(field)], do: {name, values}
  end

  defp from_wire(_key, value), do: value

  defp known_key(key) when key in @mutable, do: key
  defp known_key(key) when is_binary(key), do: Enum.find(@mutable, &(Atom.to_string(&1) == key))
  defp known_key(_key), do: nil

  # Allowlists make production capture targeted rather than a firehose: capture
  # exactly the conversation being debugged and nothing else.
  defp allowed?(opts) do
    kind_allowed?(opts) and correlation_allowed?(opts)
  end

  defp kind_allowed?(opts) do
    case setting(:only_kinds) do
      kinds when is_list(kinds) and kinds != [] ->
        to_string(Keyword.get(opts, :kind)) in Enum.map(kinds, &to_string/1)

      _ ->
        true
    end
  end

  defp correlation_allowed?(opts) do
    case setting(:only_correlation) do
      allowed when is_list(allowed) and allowed != [] ->
        Enum.all?(allowed, fn {field, values} ->
          Correlation.known?(field) and
            to_string(Keyword.get(opts, field)) in Enum.map(List.wrap(values), &to_string/1)
        end)

      _ ->
        true
    end
  end

  defp sampled? do
    case setting(:sample_rate) do
      rate when is_number(rate) and rate >= 1 -> true
      rate when is_number(rate) and rate <= 0 -> false
      rate when is_number(rate) -> :rand.uniform() < rate
      _ -> true
    end
  end
end
