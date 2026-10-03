defmodule Atelier.Runner.Sync do
  @moduledoc """
  Keeps a runner's observability switches the same as the far side's.

  A switch flipped during an incident (`Atelier.Observability.set/2`) is
  broadcast to the host's cluster, and a runner in a sandbox is not in it. So
  where the store is remote, this asks for the overrides on an interval —
  `config :atelier_runner, sync_interval:`, the definition TTL by default — and
  applies what it gets. A failed read keeps what it had.

  Not started where the store is the database: PubSub reaches every node there.

  Internal. The public API is `Atelier.Runner`.
  """

  use GenServer

  alias Atelier.Config
  alias Atelier.Observability
  alias Atelier.Store

  require Logger

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Read the far side's switches now. For tests, and for a runner that just woke up."
  @spec sync() :: :ok
  def sync do
    case Store.observability_overrides() do
      {:ok, overrides} ->
        Observability.apply_overrides(overrides)

      {:error, reason} ->
        Logger.warning("[atelier] could not read observability switches: #{inspect(reason)}")
    end

    :ok
  end

  @impl true
  def init(_opts) do
    if Store.local?() do
      :ignore
    else
      # A URL a key should not be sent to is refused here, before anything is
      # sent. Whether the far side speaks this wire format is asked on the
      # first sync rather than in `init/1`, so a boot is never held up by the
      # network — and a mismatch still stops the runner, by failing this
      # process until its supervisor gives up.
      store = Store.impl()
      if Config.exports?(store, :check_url!, 0), do: store.check_url!()

      send(self(), :first_sync)
      {:ok, %{}}
    end
  end

  @impl true
  def handle_info(:first_sync, state) do
    store = Store.impl()
    if Config.exports?(store, :check_wire!, 0), do: store.check_wire!()
    handle_info(:sync, state)
  end

  def handle_info(:sync, state) do
    sync()
    Process.send_after(self(), :sync, interval())
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp interval, do: Config.env(:sync_interval, Config.env(:definition_ttl, 30_000))
end
