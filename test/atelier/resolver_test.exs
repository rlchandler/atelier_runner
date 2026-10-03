defmodule Atelier.ResolverTest do
  @moduledoc """
  With the store across a network there is no broadcast to say a definition
  changed, so a cached one expires and is read again — and a far side that has
  gone away is answered with what was last read, not asked on every call.
  """

  use ExUnit.Case, async: false

  alias Atelier.Definition
  alias Atelier.FakeStore
  alias Atelier.Resolver

  setup do
    FakeStore.reset()
    Resolver.invalidate_all()
    on_exit(&Resolver.invalidate_all/0)
    :ok
  end

  defp definition(prompt),
    do: Definition.new!(%{agent_key: "remote", system_prompt: prompt, model: %{"model" => "m"}})

  test "a cached definition is served until it expires, then read again" do
    FakeStore.answer(:live_definition, fn ["remote"] -> {:ok, definition("one")} end)

    assert %{system_prompt: "one"} = Resolver.resolve("remote")
    assert %{system_prompt: "one"} = Resolver.resolve("remote")
    assert FakeStore.count(:live_definition) == 1

    FakeStore.answer(:live_definition, fn ["remote"] -> {:ok, definition("two")} end)
    Process.sleep(60)

    assert %{system_prompt: "two"} = Resolver.resolve("remote")
    assert FakeStore.count(:live_definition) == 2
  end

  test "a far side that stops answering is answered with the last definition, asked once per TTL" do
    FakeStore.answer(:live_definition, fn ["remote"] -> {:ok, definition("one")} end)
    assert %{system_prompt: "one"} = Resolver.resolve("remote")

    FakeStore.answer(:live_definition, fn ["remote"] -> {:error, :unavailable} end)
    Process.sleep(60)

    ExUnit.CaptureLog.capture_log(fn ->
      for _ <- 1..5, do: assert(%{system_prompt: "one"} = Resolver.resolve("remote"))
    end)

    assert FakeStore.count(:live_definition) == 2
  end

  test "with nothing cached and nothing answering, the code baseline" do
    ExUnit.CaptureLog.capture_log(fn ->
      assert %{system_prompt: "baseline"} =
               Resolver.resolve("remote", fallback: fn -> definition("baseline") end)
    end)
  end

  test "a pinned version is read from the store every time and never falls back" do
    FakeStore.answer(:version_definition, fn ["remote", 3] -> {:ok, definition("v3")} end)
    assert %{system_prompt: "v3"} = Resolver.resolve("remote", version: 3)

    FakeStore.answer(:version_definition, fn _ -> {:error, :not_found} end)
    assert_raise RuntimeError, ~r/no version 4/, fn -> Resolver.resolve("remote", version: 4) end
  end
end
