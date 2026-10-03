defmodule Atelier.Correlation.Ambient do
  @moduledoc """
  Correlation carried by the process, for the agents built inside it.

  Some correlation is known where an agent is built — the conversation it
  answers, the account it belongs to — and some is known only by whatever
  started the work: the background job a chain step runs inside, say. That
  job is stamped here by the host when the job starts, and the capture
  middleware reads every ambient field at trace start, so no construction
  site has to thread it down.

  Process-dictionary scoped, which is exactly the guarantee wanted: a link is
  recorded only when the agent genuinely runs *inside* the process that set
  it. Work handed to another process reads nothing and records no link,
  rather than inheriting a stale one. `with/2` is for the cases that want to
  opt in to carrying it across.

  Only fields declared in `config :atelier, correlation:` are accepted, because a value
  nobody declared a column for has nowhere to go and would otherwise vanish
  silently.
  """

  alias Atelier.Correlation

  @key {__MODULE__, :fields}

  @doc "Record correlation for this process. Undeclared fields are refused."
  @spec put(keyword()) :: :ok | {:error, {:unknown_correlation_fields, [atom()]}}
  def put(fields) when is_list(fields) do
    with {:ok, fields} <- Correlation.validate_opts(fields) do
      Process.put(@key, Keyword.merge(get(), fields))
      :ok
    end
  end

  @doc "Every ambient field this process carries."
  @spec get() :: keyword()
  def get, do: Process.get(@key, [])

  @doc "One ambient field, or nil."
  @spec get(atom()) :: term() | nil
  def get(field) when is_atom(field), do: Keyword.get(get(), field)

  @doc "Forget everything this process carries."
  @spec clear() :: :ok
  def clear do
    Process.delete(@key)
    :ok
  end

  @doc """
  Run `fun` with `fields` ambient, restoring whatever was there before.

  For propagating correlation into a process the host started itself.
  """
  @spec with(keyword() | nil, (-> result)) :: result when result: term()
  def with(nil, fun), do: fun.()

  def with(fields, fun) when is_list(fields) do
    previous = get()
    :ok = put(fields)

    try do
      fun.()
    after
      Process.put(@key, previous)
    end
  end
end
