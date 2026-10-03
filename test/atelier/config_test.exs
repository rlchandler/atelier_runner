defmodule Atelier.ConfigTest do
  @moduledoc """
  A runner in a sandbox configures `:atelier_runner`; a host with the whole
  library configures `:atelier`. Both have to be read, the first winning.
  """

  use ExUnit.Case, async: false

  alias Atelier.Config

  setup do
    on_exit(fn ->
      Application.delete_env(:atelier, :config_test_key)
      Application.delete_env(:atelier_runner, :config_test_key)
    end)
  end

  test ":atelier_runner wins, :atelier is the fallback, then the default" do
    assert Config.env(:config_test_key, :default) == :default

    Application.put_env(:atelier, :config_test_key, :from_atelier)
    assert Config.env(:config_test_key, :default) == :from_atelier

    Application.put_env(:atelier_runner, :config_test_key, :from_runner)
    assert Config.env(:config_test_key, :default) == :from_runner
  end

  test "a false set in :atelier_runner is not mistaken for unset" do
    Application.put_env(:atelier, :config_test_key, true)
    Application.put_env(:atelier_runner, :config_test_key, false)
    assert Config.env(:config_test_key) == false
  end

  test "the store, with and without options" do
    assert Config.store() == Atelier.FakeStore
    assert Config.store_opts() == []

    previous = Application.get_env(:atelier_runner, :store)
    Application.put_env(:atelier_runner, :store, {Atelier.Store.HTTP, base_url: "http://x"})
    on_exit(fn -> Application.put_env(:atelier_runner, :store, previous) end)

    assert Config.store() == Atelier.Store.HTTP
    assert Config.store_opts() == [base_url: "http://x"]
  end
end
