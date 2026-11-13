defmodule Mix.Tasks.Cupel.Gen.Skill do
  @shortdoc "Writes a Claude Code skill that teaches a coding agent to use Cupel"

  @moduledoc """
  Writes `.claude/skills/cupel/SKILL.md` in the current project: a Claude Code skill named
  `cupel` holding Cupel's guides (traces, evals, and SQL on a dev server), so the agent
  loads the same text `load_guide` serves without a round trip to the MCP endpoint.

      mix cupel.gen.skill
      mix cupel.gen.skill --force

  An existing file is left alone unless `--force` is given. The task prints the path
  either way. `--root DIR` writes under `DIR` instead of the current directory.
  """

  use Mix.Task

  alias Cupel.MCP.Tools.Guide

  @description "Cupel LLM traces and evals for this app: token use, cost, failing calls, " <>
                 "datasets, experiments. Use when asked why an AI feature is slow, costly " <>
                 "or wrong."

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: [force: :boolean, root: :string])
    root = Keyword.get_lazy(opts, :root, &File.cwd!/0)
    path = Path.join([root, ".claude", "skills", "cupel", "SKILL.md"])

    if File.exists?(path) and not Keyword.get(opts, :force, false) do
      Mix.shell().info("#{path} exists; run with --force to overwrite it.")
    else
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents())
      Mix.shell().info("Wrote #{path}")
    end

    :ok
  end

  @doc "The SKILL.md text: frontmatter, then every guide."
  @spec contents() :: String.t()
  def contents do
    guides = Enum.map_join(Guide.all_topics(), "\n", &Guide.text/1)
    "---\nname: cupel\ndescription: #{Jason.encode!(@description)}\n---\n\n" <> guides
  end
end
