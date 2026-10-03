defmodule Atelier.Store.HTTP.Cache do
  @moduledoc """
  What `Atelier.Store.HTTP` read, with the ETag it came with.

  One public ETS table, owned by this process so it outlives any one caller.
  Bounded: when it grows past its limit it is emptied, which costs one full read
  per entry and nothing else — every entry is something the far side can answer
  again.

  Not started where the store is the database.

  Internal. The public API is `Atelier.Runner`.
  """

  use GenServer

  @table __MODULE__
  @limit 5_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "What is held for `path` — its ETag, body, and whether it can never change — or `:miss`."
  @spec get(String.t()) :: {:ok, String.t(), term(), boolean()} | :miss
  def get(path) do
    case :ets.whereis(@table) do
      :undefined ->
        :miss

      _ ->
        case :ets.lookup(@table, path) do
          [{^path, etag, body, immutable?}] -> {:ok, etag, body, immutable?}
          [] -> :miss
        end
    end
  end

  @doc "Hold `body` for `path`, under `etag`. A no-op when the cache is not running."
  @spec put(String.t(), String.t(), term(), boolean()) :: :ok
  def put(path, etag, body, immutable?) do
    if :ets.whereis(@table) != :undefined do
      if :ets.info(@table, :size) >= @limit, do: :ets.delete_all_objects(@table)
      :ets.insert(@table, {path, etag, body, immutable?})
    end

    :ok
  end

  @doc "Forget everything. For tests."
  @spec clear() :: :ok
  def clear do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end

  @impl true
  def init(_opts) do
    if Atelier.Store.local?() do
      :ignore
    else
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
      {:ok, %{}}
    end
  end
end
