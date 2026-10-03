import Config

# A runner in a sandbox: no repo, no pubsub, a store that is not the database.
# `config :atelier_runner`, because a sandbox has no `:atelier` application to
# configure — which is exactly what `Atelier.Config.env/2` reads first.
config :atelier_runner,
  store: Atelier.FakeStore,
  definition_ttl: 50,
  capture: false

config :logger, level: :warning

if File.exists?(Path.expand("test_local.exs", __DIR__)), do: import_config("test_local.exs")
