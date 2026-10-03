defmodule Atelier.Runner.Supervisor do
  @moduledoc """
  What running agents needs running: the trace Collector, and whatever keeps
  this node's view of the database current.

  Which of those depends on where the database is:

    * **here** (`Atelier.Store.Ecto`) — the cache invalidator, listening for
      publishes on the host's PubSub;
    * **elsewhere** (`Atelier.Store.HTTP`) — `Atelier.Runner.Sync`, which copies
      the observability switches from the far side, and
      `Atelier.Files.Uploader`, which sends the far side the files tools write
      here. A cached definition expires on its own (`Atelier.Resolver`).

  The ones that do not apply start as `:ignore`, so one tree serves both.

  Internal. A host adds `Atelier.Runner` — or `Atelier`, which includes it — to
  its tree.
  """

  use Supervisor

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      Atelier.Store.HTTP.Cache,
      Atelier.CacheInvalidator,
      Atelier.Runner.Sync,
      Atelier.Files.Uploader,
      Atelier.Traces.Collector
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
