defmodule Atelier.Engine.Host do
  @moduledoc """
  What a host adds to a composition run: context, agent options, verification,
  and the events it wants to see.

  Orthogonal to how the run is driven. Whether a host calls `Engine.run/3`,
  writes its own loop over `ready/1`, or implements `Engine.Driver`, this is
  where the things only the host knows get in — the working directory a node
  should use, the tools it may execute for real, whether the thing a node
  produced is actually valid.

      config :atelier, engine_host: MyApp.InfraBuild

  Every callback is optional. A composition with no host runs; it just runs
  without context, without extra options, and without verification.

  Replaces the chain host this library shipped before, which said the same
  things about a step.

  ## What a host may not do

  Routing. A host may *watch* where a run goes through `on_node/4`, but it
  cannot decide it. If a supervisor's choice of specialist were host-overridable
  the versioned composition would no longer determine behaviour, and "which
  combination did we ship" is the question the whole review and publish story
  exists to answer. A host that wants different routing writes a pattern.
  """

  alias Atelier.Config
  alias Atelier.Schema.Run

  @doc "Extra context for one node, merged over what the state supplies."
  @callback node_context(run :: Run.t(), node :: map()) :: map()

  @doc "Options for the agent this node runs — tools, a chat model, a timeout."
  @callback build_opts(run :: Run.t(), node :: map()) :: keyword()

  @doc """
  Whether what a node produced passes a named check.

  The node names the check; the host knows what it means. `{:error, text}`
  sends the node back for repair with the text appended, up to its budget.
  """
  @callback verify(run :: Run.t(), node :: map(), name :: String.t(), answer :: term()) ::
              :ok | {:error, String.t()}

  @doc """
  Something happened to a node: `:started`, `:completed`, `:failed`,
  `:gated`, `:repairing`, or an event the pattern declared.
  """
  @callback on_node(event :: atom(), run :: Run.t(), node :: map(), payload :: map()) :: any()

  @doc "The checks this host can perform, for the editor to offer."
  @callback verifications() :: [%{name: String.t(), description: String.t()}]

  @optional_callbacks node_context: 2, build_opts: 2, verify: 4, on_node: 4, verifications: 0

  @doc "The configured host, or nil."
  @spec impl() :: module() | nil
  def impl, do: Config.engine_host()

  @doc false
  def node_context(run, node), do: call(:node_context, [run, node], %{}) || %{}

  @doc false
  def build_opts(run, node), do: call(:build_opts, [run, node], []) || []

  @doc false
  def verify(run, node, name, answer) do
    case call(:verify, [run, node, name, answer], :no_host) do
      :no_host ->
        {:error, "no engine host implements verify/4, and #{inspect(name)} was asked for"}

      other ->
        other
    end
  end

  @doc false
  def on_node(event, run, node, payload), do: call(:on_node, [event, run, node, payload], :ok)

  @doc "The checks the host offers, or none."
  @spec verifications() :: [%{name: String.t(), description: String.t()}]
  def verifications, do: call(:verifications, [], []) || []

  defp call(fun, args, default) do
    module = impl()

    if module && Config.exports?(module, fun, length(args)),
      do: apply(module, fun, args),
      else: default
  end
end
