defmodule Atelier.Runner.SyncTest do
  @moduledoc "A switch flipped where the database is reaches a runner that is not in the cluster."

  use ExUnit.Case, async: false

  alias Atelier.FakeStore
  alias Atelier.Observability

  setup do
    FakeStore.reset()
    Observability.reset_overrides()
    on_exit(&Observability.reset_overrides/0)
    :ok
  end

  test "the far side's overrides are applied, keyed as they arrive over JSON" do
    FakeStore.answer(:observability_overrides, fn [] ->
      {:ok, %{"capture" => true, "sample_rate" => 0.5, "not_a_switch" => 1}}
    end)

    Atelier.Runner.Sync.sync()

    assert Observability.setting(:capture) == true
    assert Observability.setting(:sample_rate) == 0.5
  end

  test "a failed read keeps what it had" do
    Observability.apply_overrides(%{capture: true})

    ExUnit.CaptureLog.capture_log(fn -> Atelier.Runner.Sync.sync() end)

    assert Observability.setting(:capture) == true
  end
end
