defmodule Mix.Tasks.Atelier.Test do
  @shortdoc "Run the regression suite: agents, tools, and compositions"

  @moduledoc """
  Run every test case against what this environment resolves — each agent's
  cases against its live definition, each tool's against its contract, each
  composition's through the composition runner.

      mix atelier.test                       # cassettes, no provider calls, no keys
      mix atelier.test --live                # real provider calls
      mix atelier.test --agent conversation
      mix atelier.test --tool run_infracost
      mix atelier.test --composition infra_build
      mix atelier.test --refresh --from production

  ## Two resolution modes, and the difference matters

  **Pinned** (the default) resolves definitions locally. Reproducible, offline,
  and the right thing for a commit build: a build whose inputs are fetched at run
  time is not a reproducible build, and a green commit that cannot be re-verified
  next month is not much of a signal.

  **Refresh** (`--refresh --from NAME`) pulls the latest from a named environment
  first. That catches drift between what production runs and what the repository
  believes — and it belongs on a schedule that opens a change request when it
  finds drift, not on a commit gate that fails somebody's unrelated build because
  a prompt was published an hour ago.

  ## Cassettes by default

  The default mode replays recorded responses: no provider call, no API key, the
  same answer every time. A case with no usable recording is reported as **not
  evaluated** rather than quietly falling through to a paid call — a mode whose
  promise is "this costs nothing" has to keep it. Tool cases call no model and
  run the same either way; a composition case runs the composition, so it is
  live or nothing.

  Internal. The public API is `Atelier`.
  """

  use Mix.Task

  alias Atelier.Store
  alias Atelier.Subject
  alias Atelier.Tests.Budget
  alias Atelier.Tests.Runner

  @switches [
    agent: :string,
    tool: :string,
    composition: :string,
    live: :boolean,
    refresh: :boolean,
    from: :string
  ]

  @impl Mix.Task
  def run(argv) do
    Mix.Task.run("app.start")
    {opts, _rest, _invalid} = OptionParser.parse(argv, switches: @switches)

    if opts[:refresh], do: refresh(opts)

    mode = if opts[:live], do: :live, else: :cassette
    subjects = subjects_to_run(opts)

    if subjects == [] do
      Mix.shell().info("Nothing with test cases.")
    else
      subjects |> Enum.map(&run_subject(&1, mode)) |> report()
    end
  end

  # Pulling from another environment needs the control plane, which a runner
  # in a sandbox does not have.
  defp refresh(opts) do
    from = opts[:from] || Mix.raise("--refresh needs --from ENVIRONMENT")

    unless Mix.Task.get("atelier.pull"),
      do: Mix.raise("--refresh needs the atelier package, which can pull from #{from}")

    Mix.shell().info("Refreshing definitions from #{from}...")
    Mix.Task.run("atelier.pull", ["--from", from])
  end

  # One named subject, or every subject that has a case. Read through the
  # store, so the same task runs a suite in a sandbox with no database.
  defp subjects_to_run(opts) do
    subjects = ok!(Store.suite_subjects(), "list the subjects with cases")

    cond do
      key = opts[:agent] -> [named(subjects, :agent, key)]
      name = opts[:tool] -> [named(subjects, :tool, name)]
      key = opts[:composition] -> [named(subjects, :composition, key)]
      true -> subjects
    end
  end

  defp named(subjects, kind, key) do
    Enum.find(subjects, &(&1.kind == kind and &1.key == key)) ||
      Mix.raise("no #{kind} #{inspect(key)} with test cases")
  end

  defp run_subject(subject, mode) do
    manifest = ok!(Store.suite_manifest(subject), "read the suite for #{label(subject)}")

    case Runner.run_suite(subject, definition_of(subject, manifest), suite_opts(subject, mode)) do
      {:ok, test_run} ->
        report_subject(subject, manifest.cases, test_run)
        test_run

      {:error, {:over_budget, over}} ->
        # Fails rather than running a subset. A partial suite reporting green is
        # a lie, and a drop policy lets coverage rot without anyone deciding to.
        Mix.shell().error(Budget.explain(over))
        Mix.raise("suite for #{label(subject)} is over budget")

      {:error, reason} ->
        Mix.raise("suite for #{label(subject)} could not run: #{inspect(reason)}")
    end
  end

  # What each kind of subject is run against: an agent's live definition, a
  # tool's contract, a composition's live version — all from the manifest.
  defp definition_of(%Subject{kind: :composition} = subject, %{live: nil}),
    do: Mix.raise("#{label(subject)} has no live version")

  defp definition_of(%Subject{kind: :agent} = subject, %{live: nil}),
    do: Mix.raise("#{label(subject)} has no live definition")

  defp definition_of(_subject, %{live: live}), do: live

  # A composition case has no cassette to play: it runs or it does not run.
  defp suite_opts(%Subject{kind: :composition}, _mode), do: [mode: :live]
  defp suite_opts(_subject, mode), do: [mode: mode]

  defp report_subject(subject, cases, test_run) do
    Mix.shell().info("#{label(subject)}: #{test_run.passed}/#{test_run.total} passed")

    for result <- test_run.results, result.outcome != "pass" do
      name = case_name(cases, result.test_case_id)
      Mix.shell().info("  #{result.outcome}\t#{name}")

      for assertion <- result.assertion_results, assertion["outcome"] != "pass" do
        Mix.shell().info(
          "      #{assertion["tier"]}/#{assertion["kind"]}: #{assertion["detail"]}"
        )
      end
    end
  end

  defp ok!({:ok, value}, _what), do: value
  defp ok!({:error, reason}, what), do: Mix.raise("could not #{what}: #{inspect(reason)}")

  defp label(%Subject{kind: :agent, key: key}), do: "agent #{key}"
  defp label(%Subject{kind: :tool, id: name}), do: "tool #{name}"
  defp label(%Subject{kind: :composition, key: key}), do: "composition #{key}"

  defp case_name(cases, id) do
    case Enum.find(cases, &(&1.id == id)) do
      nil -> id
      test_case -> test_case.name
    end
  end

  defp report(runs) do
    failed = Enum.sum(Enum.map(runs, & &1.failed))
    required = Enum.sum(Enum.map(runs, & &1.required_failed))
    skipped = Enum.sum(Enum.map(runs, & &1.skipped))

    if skipped > 0 do
      # Never silent. A suite that quietly did not check something reads as
      # "everything passed", which is the opposite of what happened.
      Mix.shell().info("#{skipped} case(s) not evaluated — see above.")
    end

    cond do
      required > 0 -> Mix.raise("#{required} required case(s) failing")
      failed > 0 -> Mix.shell().info("#{failed} advisory case(s) failing.")
      true -> Mix.shell().info("All cases passed.")
    end
  end
end
