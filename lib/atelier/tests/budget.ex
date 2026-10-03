defmodule Atelier.Tests.Budget do
  @moduledoc """
  What a suite run will cost, and what happens when that is too much.

  ## Failing beats dropping

  When a suite does not fit its budget, the run **fails**. It does not quietly
  run a subset. A partial suite reporting green is a lie, and a drop policy —
  oldest first, cheapest first, whatever — is a slow way of letting coverage rot
  without anyone deciding to. Failing forces the actual conversation: raise the
  cap, retire cases, or move more of them onto cassettes.

  The failure says the estimate, the cap, and the cheapest ways to fit, because
  "budget exceeded" with no numbers is a dead end.

  ## Uncapped by default

  Shipping without a cap is deliberate. Every run reports what it would cost
  whether or not a cap is set, so the cap gets chosen from a measurement rather
  than from a guess that fails runs for no reason.

  Internal. The public API is `Atelier`.
  """

  alias Atelier.Config
  alias Atelier.Schema.TestCase
  alias Atelier.Tests.Playback, as: Cassette

  # Deliberately crude. This is a guard rail, not an invoice: it needs to be
  # roughly right and never wrong in the direction of pretending a run is free.
  @assumed_tokens_per_sample 1_500
  @assumed_cost_per_1k 0.005

  @doc """
  What running `cases` would cost, and how it splits.

  A case with a fresh cassette costs nothing — that is the entire argument for
  cassettes, made in numbers.
  """
  @spec estimate([TestCase.t()], keyword()) :: map()
  def estimate(cases, opts \\ []) do
    mode = Keyword.get(opts, :mode, :cassette)

    {free, paid} =
      Enum.split_with(cases, fn test_case ->
        mode == :cassette and Cassette.playable?(test_case) and
          not Cassette.stale?(test_case, Keyword.get(opts, :model))
      end)

    samples = Enum.sum(Enum.map(paid, & &1.samples))

    %{
      cases: length(cases),
      free_cases: length(free),
      paid_cases: length(paid),
      samples: samples,
      estimated_cost: samples * @assumed_tokens_per_sample / 1000 * @assumed_cost_per_1k
    }
  end

  @doc """
  Check an estimate against the configured cap.

  `:ok` when there is no cap, which is the shipped default — the point of the
  first few weeks is to find out what a run actually costs.
  """
  @spec check(map()) :: :ok | {:error, map()}
  def check(estimate) do
    case Config.budget_cap() do
      nil -> :ok
      cap when estimate.estimated_cost <= cap -> :ok
      cap -> {:error, over(estimate, cap)}
    end
  end

  @doc "A human-readable explanation of an over-budget run, with the ways out."
  @spec explain(map()) :: String.t()
  def explain(%{estimate: estimate, cap: cap, suggestions: suggestions}) do
    """
    This suite is estimated at $#{format(estimate.estimated_cost)}, over the cap of $#{format(cap)}.

    #{estimate.paid_cases} case(s) need a provider call; #{estimate.free_cases} run from cassettes.

    Cheapest ways to fit:
    #{Enum.map_join(suggestions, "\n", &("  - " <> &1))}
    """
  end

  defp over(estimate, cap) do
    %{
      estimate: estimate,
      cap: cap,
      suggestions: suggestions(estimate, cap)
    }
  end

  defp suggestions(estimate, cap) do
    [
      "record cassettes for the #{estimate.paid_cases} case(s) still calling a provider",
      "reduce sampling on the cases that use more than one sample",
      "raise the cap to at least $#{format(estimate.estimated_cost)} if this is what the suite is worth",
      "retire cases that no longer earn their place"
    ]
    |> Enum.take(if estimate.paid_cases > 0, do: 4, else: 2)
    |> Kernel.++(if cap == 0, do: ["the cap is zero, which disables every paid case"], else: [])
  end

  defp format(number) when is_float(number), do: :erlang.float_to_binary(number, decimals: 4)
  defp format(number), do: to_string(number)
end
