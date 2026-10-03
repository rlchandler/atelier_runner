defmodule Atelier.CacheInvalidator do
  @moduledoc """
  Applies cache invalidations broadcast by other nodes.

  `Resolver.invalidate/1` erases the local `:persistent_term` entry and
  broadcasts — but a broadcast with no subscriber goes nowhere, and a publish
  would then take effect only on the node that performed it. Every other node
  would keep serving the previous definition until it happened to restart, which
  is the failure mode "publishes without a deploy" exists to avoid, arriving
  quietly instead of loudly.

  So the host supervises this. It is one idle process that subscribes to one
  topic; there is no configuration and nothing to tune.

      children = [
        # ...
        Atelier.CacheInvalidator
      ]

  Invalidations are idempotent — erasing a key that is already gone costs
  nothing — so a duplicate delivery, or the publishing node receiving its own
  broadcast, is harmless.

  Internal. The public API is `Atelier`.
  """

  use GenServer

  alias Atelier.Config
  alias Atelier.Resolver

  require Logger

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl GenServer
  def init(_opts) do
    cond do
      # A runner whose store is across a network has no cluster to hear from;
      # its cached definitions expire instead (`Atelier.Resolver`).
      is_nil(Config.pubsub()) and not Atelier.Store.local?() ->
        :ignore

      true ->
        :ok = Phoenix.PubSub.subscribe(Config.pubsub!(), Resolver.topic())
        {:ok, %{}}
    end
  end

  @impl GenServer
  def handle_info({:atelier_invalidate, agent_key}, state) do
    Resolver.invalidate_local(agent_key)
    {:noreply, state}
  end

  # A message shape we do not recognise is not worth crashing a supervised
  # process over — the cost of ignoring it is one stale cache entry until the
  # next publish, and the cost of crashing is losing every later invalidation.
  def handle_info(message, state) do
    Logger.debug("[atelier] unexpected invalidation message: #{inspect(message)}")
    {:noreply, state}
  end
end
