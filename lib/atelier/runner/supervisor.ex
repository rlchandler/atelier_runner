defmodule Atelier.Runner.Supervisor do
  @moduledoc """
  What running agents needs running: the trace Collector, and whatever keeps
  this node's view of the database current.

  Which of those depends on where the database is:

    * **here** (`Atelier.Store.Ecto`) — the cache invalidator, listening for
      publishes on the host's PubSub;
    * **elsewhere** (`Atelier.Store.HTTP`) — `Atelier.Runner.Sync`, which copies
      the observability switches from the far side;
      `Atelier.Files.Uploader`, which sends the far side the files tools write
      here; and `Atelier.Stream.Remote` (with its channel, when configured),
      which sends it what agents are doing as they do it. A cached definition
      expires on its own (`Atelier.Resolver`).

  The ones that do not apply start as `:ignore`, so one tree serves both.

  Internal. A host adds `Atelier.Runner` — or `Atelier`, which includes it — to
  its tree.
  """

  use Supervisor

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    # The channel client exists only when `slipstream` is installed; a runner
    # that does not stream over a socket never compiles it.
    channel =
      if Code.ensure_loaded?(Atelier.Stream.Remote.Channel),
        do: [Atelier.Stream.Remote.Channel],
        else: []

    children =
      [
        Atelier.Store.HTTP.Cache,
        Atelier.CacheInvalidator,
        Atelier.Runner.Sync,
        Atelier.Files.Uploader,
        Atelier.Traces.Collector,
        Atelier.Stream.Counters
      ] ++ channel ++ [Atelier.Stream.Remote]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
