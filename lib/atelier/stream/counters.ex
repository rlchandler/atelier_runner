defmodule Atelier.Stream.Counters do
  @moduledoc """
  The `seq` of each open stream: one counter per stream, in a public ETS table
  owned by this process so it outlives any one run.

  Bounded: a stream's counter is forgotten when it closes (`done` or `error`),
  and the table is emptied if it ever grows past its limit — which costs only
  a restart of numbering for streams still open, and says so in no way a
  listener would mistake for data loss beyond a jump in `seq`.

  Internal. The public API is `Atelier.Stream`.
  """

  use GenServer

  @table __MODULE__
  @limit 50_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The next number for `stream`: 0, 1, 2, … — or 0 when the table is not running."
  @spec next(String.t()) :: non_neg_integer()
  def next(stream) do
    if :ets.whereis(@table) == :undefined do
      0
    else
      if :ets.info(@table, :size) > @limit, do: :ets.delete_all_objects(@table)
      :ets.update_counter(@table, stream, 1, {stream, -1})
    end
  rescue
    ArgumentError -> 0
  end

  @doc "Forget a closed stream."
  @spec forget(String.t()) :: :ok
  def forget(stream) do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, stream)
    :ok
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    {:ok, %{}}
  end
end
