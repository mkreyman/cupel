defmodule Mix.Tasks.Cupel.Gen.SkillTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Mix.Tasks.Cupel.Gen.Skill

  # TC-1.21.4
  @tag :tmp_dir
  test "writes SKILL.md once, refuses to overwrite, and rewrites with --force", %{tmp_dir: dir} do
    path = Path.join([dir, ".claude", "skills", "cupel", "SKILL.md"])

    output = capture_io(fn -> Skill.run(["--root", dir]) end)
    assert output =~ "Wrote #{path}"

    text = File.read!(path)
    # The description holds ": ", so it is a quoted YAML scalar.
    assert "---\nname: cupel\ndescription: \"Cupel LLM traces and evals for this app: " <> _ =
             text

    assert text =~ "Use when asked why an AI feature is slow, costly or wrong.\"\n---\n"
    assert text =~ "\n# Cupel traces\n"
    assert text =~ "\n# Cupel evals\n"
    assert text =~ "\n# Cupel SQL (dev server only)\n"

    File.write!(path, "edited")
    output = capture_io(fn -> Skill.run(["--root", dir]) end)
    assert output =~ "#{path} exists; run with --force to overwrite it."
    assert File.read!(path) == "edited"

    output = capture_io(fn -> Skill.run(["--root", dir, "--force"]) end)
    assert output =~ "Wrote #{path}"
    assert File.read!(path) == text
  end
end
