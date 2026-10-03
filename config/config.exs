import Config

# A library ships no configuration: a host's config is what runs it. This file
# exists for this package's own `mix test`, which stands in for a runner with no
# database at all.
if config_env() == :test, do: import_config("test.exs")
