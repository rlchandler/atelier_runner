defmodule AtelierRunner.MixProject do
  use Mix.Project

  @version "0.1.0-dev"
  @source_url "https://github.com/rlchandler/atelier_runner"
  @description "The part of Atelier that runs agents: resolve, run, record, trace — " <>
                 "against the host's database or, from a sandbox, over the runner API."

  def project do
    [
      app: :atelier_runner,
      version: @version,
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      elixirc_options: [warnings_as_errors: true],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description: @description,
      package: package(),
      docs: docs(),
      name: "Atelier.Runner",
      source_url: @source_url
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto]]
  end

  def cli do
    [preferred_envs: [precommit: :test, docs: :dev]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp aliases do
    [
      # `format --check-formatted`, not `format`: a check that silently
      # rewrites your files and then passes is not a check, and this alias is
      # what CI runs.
      precommit: [
        "compile --warnings-as-errors",
        "deps.unlock --unused",
        "format --check-formatted",
        "test"
      ]
    ]
  end

  # Every dependency here reaches a sandbox, so each is argued for.
  #
  #   atelier_spec    — the values, the patterns, the wire format
  #   ecto            — the schemas a run is recorded as, and a UUID. Not
  #                     `ecto_sql`: nothing here opens a connection, and a
  #                     sandbox has no database to open one to
  #   phoenix_pubsub  — cache invalidation where there is a cluster to hear it;
  #                     idle where there is not
  #   req             — the HTTP store, which is how a sandbox reaches the
  #                     runner API
  #   telemetry       — what each of those requests cost
  #   slipstream      — optional: the Phoenix-channel client a runner streams
  #                     over. A runner that does not stream never installs it
  #
  # No Repo, no adapter, no migrations, no control plane. Those are `atelier`,
  # which depends on this.
  defp deps do
    [
      sibling(:atelier_spec),
      {:ecto, "~> 3.10"},
      {:jason, "~> 1.4"},
      {:phoenix_pubsub, "~> 2.1"},
      {:req, "~> 0.5"},
      {:telemetry, "~> 1.0"},
      {:slipstream, "~> 1.2", optional: true},
      {:plug, "~> 1.15", only: :test},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end

  # The packages of this library depend on each other, and they are separate
  # repositories, so a sibling has to be named rather than inherited.
  #
  #   ATELIER_DEPS=hex    a version requirement — what `mix hex.publish` needs
  #   ATELIER_DEPS=path   the checkout beside this one
  #   unset               git, which is what works before the first release
  defp sibling(app, opts \\ []) do
    case System.get_env("ATELIER_DEPS") do
      "hex" -> {app, "~> #{@version}", opts}
      "path" -> {app, [path: "../#{app}", override: true] ++ opts}
      _ -> {app, [github: "rlchandler/#{app}", override: true] ++ opts}
    end
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib mix.exs README.md LICENSE)
    ]
  end

  defp docs do
    groups = groups_for_modules()
    published = Enum.flat_map(groups, fn {_group, modules} -> modules end)

    [
      main: "readme",
      extras: ["README.md"],
      output: if(internal_docs?(), do: "doc/internal", else: "doc"),
      filter_modules: fn module, _metadata -> internal_docs?() or module in published end,
      groups_for_modules: groups
    ]
  end

  @doc false
  def groups_for_modules do
    [
      {"Start here", [Atelier.Runner, Atelier.Stream]},
      {"Where the database is", [Atelier.Store, Atelier.Store.HTTP]},
      {"Ports you may implement",
       [
         Atelier.Runtime,
         Atelier.Tools.Registry,
         Atelier.Middleware.Registry,
         Atelier.Engine.Host,
         Atelier.Engine.Driver,
         Atelier.Correlation.Links,
         Atelier.Files
       ]},
      {"Values you hold", [Atelier.Subject]},
      {"Records you receive",
       [
         Atelier.Schema.Agent,
         Atelier.Schema.Version,
         Atelier.Schema.Composition,
         Atelier.Schema.CompositionVersion,
         Atelier.Schema.Run
       ]},
      {"Mix tasks", [Mix.Tasks.Atelier.Test]},
      {"Testing", [Atelier.Test.StoreConformance]},
      {"Observability", [Atelier.Correlation.Ambient, Atelier.Traces.Capture]}
    ]
  end

  defp internal_docs?, do: System.get_env("ATELIER_INTERNAL_DOCS") == "1"
end
