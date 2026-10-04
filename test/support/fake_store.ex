defmodule Atelier.FakeStore do
  @moduledoc """
  A store that is not the database, answering whatever a test tells it to.

  What a runner in a sandbox sees, without a network: every callback answers
  from a function the test installed, or `{:error, :unavailable}`. Every call
  is recorded, so a test can say how often the far side was asked.
  """

  @behaviour Atelier.Store

  @doc "Start fresh: no answers, no calls."
  def reset do
    case Agent.start(fn -> %{answers: %{}, calls: []} end, name: __MODULE__) do
      {:ok, _} ->
        :ok

      {:error, {:already_started, _}} ->
        Agent.update(__MODULE__, fn _ -> %{answers: %{}, calls: []} end)
    end
  end

  @doc "Answer `callback` with `fun`, which is given the call's arguments as a list."
  def answer(callback, fun), do: Agent.update(__MODULE__, &put_in(&1, [:answers, callback], fun))

  @doc "Every call so far, oldest first, as `{callback, args}`."
  def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

  @doc "How many times `callback` was called."
  def count(callback), do: Enum.count(calls(), &(elem(&1, 0) == callback))

  @impl true
  def local?, do: false

  for {name, arity} <- Atelier.Store.behaviour_info(:callbacks),
      name not in [:local?, :allow] do
    args = Macro.generate_arguments(arity, __MODULE__)

    @impl true
    def unquote(name)(unquote_splicing(args)) do
      dispatch(unquote(name), unquote(args))
    end
  end

  @doc "The stream fallback the HTTP store offers, answered like any callback."
  def post_stream_events(events), do: dispatch(:post_stream_events, [events])

  defp dispatch(name, args) do
    fun =
      Agent.get_and_update(__MODULE__, fn state ->
        {get_in(state, [:answers, name]), %{state | calls: [{name, args} | state.calls]}}
      end)

    if fun, do: fun.(args), else: {:error, :unavailable}
  end
end
