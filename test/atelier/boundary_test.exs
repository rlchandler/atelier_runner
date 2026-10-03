defmodule Atelier.Runner.BoundaryTest do
  @moduledoc """
  This package runs in a sandbox with no database, so it may not need one.

  The compiler already refuses a call into `atelier` — the dependency runs the
  other way. What it cannot refuse is `Ecto.Repo`, `Ecto.Multi` or a migration,
  which `ecto` (a dependency here, for the schemas) would happily compile; and
  a lock file that grew `ecto_sql` would quietly ship a database driver to
  every sandbox.
  """

  use ExUnit.Case, async: true

  @sources Path.wildcard("lib/**/*.ex")

  test "the check is looking at real files" do
    assert length(@sources) > 30
  end

  test "nothing here opens, migrates or transacts against a database" do
    # In code, not in prose: a moduledoc may say what a host's migration does
    # with a declared field.
    forbidden =
      ~r/(?:alias|import|use|require)\s+Ecto\.(?:Repo|Multi|Migration|Adapters)|Ecto\.(?:Repo|Multi|Migration|Adapters)(?:\.\w+)*\.[a-z_]\w*\(|Config\.repo!?\(|\brepo\(\)\./

    offenders =
      for path <- @sources,
          path != "lib/atelier/config.ex",
          File.read!(path) =~ forbidden,
          do: path

    assert offenders == [], "reaches for a database: #{inspect(offenders)}"
  end

  test "no database driver is in the lock file a sandbox installs" do
    lock = File.read!("mix.lock")
    refute lock =~ ~s("ecto_sql")
    refute lock =~ ~s("postgrex")
  end

  test "it names nothing from the control plane" do
    control_plane =
      ~r/Atelier\.(Definitions|Compositions\.(?!Topology|Condition)|Drafts|ChangeRequests|Publish|Activations|Fixtures\.|Tests\.(list|current_revision)|Traces\.(write_batch|get|list|broadcast)|Bundle\.|Transfer|Environments|Assistant|Blobs|Store\.Ecto\.)/

    offenders =
      for path <- @sources,
          File.read!(path) =~ control_plane,
          do: path

    assert offenders == [], "names the control plane: #{inspect(offenders)}"
  end
end
