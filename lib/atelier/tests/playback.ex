defmodule Atelier.Tests.Playback do
  @moduledoc """
  Playing a cassette: a run built from a recording rather than from a provider.

  The half of `Atelier.Tests.Cassette` a suite needs while it runs — whether a
  case can play, whether its recording is too old, and the run it plays back.
  Recording and approving a cassette is a reviewer's business and stays with
  the database; `Atelier.Tests.Cassette` delegates here for the rest.

  Internal. The public API is `Atelier`.
  """

  alias Atelier.Config
  alias Atelier.Schema.Run
  alias Atelier.Schema.TestCase

  @doc "Whether a case can run without touching a provider."
  @spec playable?(TestCase.t()) :: boolean()
  def playable?(%TestCase{cassette: cassette}) when is_map(cassette), do: map_size(cassette) > 0
  def playable?(%TestCase{}), do: false

  @doc """
  A run built from the recording rather than from a provider.

  Shaped exactly like a real run, so every assertion evaluates against the same
  structure whether the answer came from a recording or a request.
  """
  @spec play(TestCase.t()) :: Run.t()
  def play(%TestCase{cassette: cassette} = test_case) do
    %Run{
      agent_id: test_case.agent_id,
      fixture_id: test_case.fixture_id,
      status: cassette["status"] || "completed",
      response: cassette["response"] || %{},
      token_usage: cassette["token_usage"] || %{},
      latency_ms: cassette["latency_ms"],
      request: cassette["request"] || %{},
      # The whole execution, so a multi-turn agent stays coverable in CI without
      # keys or side effects. A single-turn cassette would have meant the agents
      # most worth regression-testing were exactly the ones the suite could not
      # cover — and `tool_called` would have had nothing to read.
      execution: cassette["execution"],
      mode: cassette["mode"] || "replay"
    }
  end

  @doc """
  Whether a cassette is too old, or was recorded against a different model.

  A model change invalidates immediately: cadence is about drift behind a stable
  model id, and a different model is not drift, it is a different thing.
  """
  @spec stale?(TestCase.t(), String.t() | nil) :: boolean()
  def stale?(%TestCase{cassette: nil}, _model), do: true

  def stale?(%TestCase{} = test_case, model) do
    model_changed?(test_case, model) or past_cadence?(test_case)
  end

  defp model_changed?(%TestCase{cassette_model: recorded}, model) do
    is_binary(model) and is_binary(recorded) and recorded != model
  end

  defp past_cadence?(%TestCase{cassette_recorded_at: nil}), do: true

  defp past_cadence?(%TestCase{cassette_recorded_at: at}) do
    case Config.cassette_cadence() do
      :manual -> false
      cadence -> DateTime.diff(DateTime.utc_now(), at, :second) > seconds(cadence)
    end
  end

  defp seconds(:nightly), do: 86_400
  defp seconds(:weekly), do: 7 * 86_400
  defp seconds(:monthly), do: 30 * 86_400
  defp seconds(_other), do: 7 * 86_400
end
