defmodule Cupel.RedactorTest.NotARedactor do
  @moduledoc false
end

defmodule Cupel.RedactorTest.Upcase do
  @moduledoc false
  @behaviour Cupel.Redactor
  @impl true
  def redact(span, _opts), do: %{span | output: String.upcase(span.output)}
end

defmodule Cupel.RedactorTest.Suffix do
  @moduledoc false
  @behaviour Cupel.Redactor
  @impl true
  def redact(span, opts), do: %{span | output: span.output <> Keyword.get(opts, :suffix, "!")}
end

defmodule Cupel.RedactorTest.Raises do
  @moduledoc false
  @behaviour Cupel.Redactor
  @impl true
  def redact(_span, _opts), do: raise("boom")
end

defmodule Cupel.RedactorTest.Throws do
  @moduledoc false
  @behaviour Cupel.Redactor
  @impl true
  def redact(_span, _opts), do: throw(:nope)
end

defmodule Cupel.RedactorTest.Exits do
  @moduledoc false
  @behaviour Cupel.Redactor
  @impl true
  def redact(_span, _opts), do: exit(:gone)
end

defmodule Cupel.RedactorTest.ReturnsNil do
  @moduledoc false
  @behaviour Cupel.Redactor
  @impl true
  def redact(_span, _opts), do: nil
end

defmodule Cupel.RedactorTest do
  use ExUnit.Case, async: true

  import Cupel.Fixtures, only: [span: 1]

  alias Cupel.Config
  alias Cupel.Redactor

  alias Cupel.RedactorTest.{
    Exits,
    NotARedactor,
    Raises,
    ReturnsNil,
    Suffix,
    Throws,
    Upcase
  }

  @ssn ~r/[0-9]{3}-[0-9]{2}-[0-9]{4}/

  describe "Config :redactors" do
    # TC-1.4.1 (AC-1.4.1)
    test "normalizes modules and {module, opts} tuples, defaulting to []" do
      config =
        Config.validate!(
          repo: Cupel.Test.Repo,
          redactors: [Redactor.DropKeys, {Redactor.Mask, patterns: [@ssn]}]
        )

      assert [{Redactor.DropKeys, []}, {Redactor.Mask, [patterns: [%Regex{} = regex]]}] =
               config.redactors

      assert Regex.source(regex) == Regex.source(@ssn)
      assert Config.validate!(repo: Cupel.Test.Repo).redactors == []
    end

    # TC-1.4.1 (AC-1.4.2)
    test "refuses a module that is not loaded or does not export redact/2" do
      assert_raise ArgumentError,
                   "Cupel redactor Cupel.RedactorTest.NotARedactor does not define redact/2",
                   fn -> Config.validate!(repo: Cupel.Test.Repo, redactors: [NotARedactor]) end

      assert_raise ArgumentError, "Cupel redactor Missing.Module does not define redact/2", fn ->
        Config.validate!(repo: Cupel.Test.Repo, redactors: [Missing.Module])
      end

      assert_raise ArgumentError, "Cupel redactor Missing.Module does not define redact/2", fn ->
        Config.validate!(repo: Cupel.Test.Repo, redactors: [{Missing.Module, keys: ["x"]}])
      end
    end

    # TC-1.4.1 (AC-1.4.1): an entry of the wrong shape names the option
    test "refuses entries that are neither a module nor {module, keyword}" do
      for bad <- [Redactor.DropKeys, ["Mask"], [{Redactor.Mask, :nope}], [{"Mask", []}], [nil]] do
        assert_raise ArgumentError,
                     ~r/^Cupel option :redactors must be a list of modules or \{module, keyword\} tuples/,
                     fn -> Config.validate!(repo: Cupel.Test.Repo, redactors: bad) end
      end
    end
  end

  describe "run/2" do
    # TC-1.4.2 (AC-1.4.3)
    test "calls each redactor in order, passing the previous result and its opts" do
      span = span(%{output: "ok"})

      assert {:ok, %{output: "OK!"}} = Redactor.run(span, [{Upcase, []}, {Suffix, []}])
      assert {:ok, %{output: "ok!"}} = Redactor.run(span, [{Suffix, []}])
      assert {:ok, %{output: "OK?"}} = Redactor.run(span, [{Upcase, []}, {Suffix, suffix: "?"}])
      assert {:ok, ^span} = Redactor.run(span, [])
    end

    # TC-1.4.2 (AC-1.4.4)
    test "returns {:error, {module, reason}} and no span when a redactor fails" do
      span = span(%{output: "ok"})

      assert {:error, {Raises, %RuntimeError{message: "boom"}}} =
               Redactor.run(span, [{Upcase, []}, {Raises, []}])

      assert {:error, {ReturnsNil, {:bad_return, nil}}} = Redactor.run(span, [{ReturnsNil, []}])
      assert {:error, {Throws, {:throw, :nope}}} = Redactor.run(span, [{Throws, []}])
      assert {:error, {Exits, {:exit, :gone}}} = Redactor.run(span, [{Exits, []}])

      # A failure stops the chain: the redactor after it never runs.
      assert {:error, {Raises, _}} = Redactor.run(span, [{Raises, []}, {Suffix, []}])
    end

    # TC-1.4.2 (AC-1.4.4): a module with no redact/2 at run time is a failure, not a crash
    test "a missing redact/2 is an error" do
      assert {:error, {NotARedactor, %UndefinedFunctionError{}}} =
               Redactor.run(span(%{output: "ok"}), [{NotARedactor, []}])
    end
  end

  test "no_redactor_warning/0 is the README's fixed string" do
    assert Redactor.no_redactor_warning() ==
             "No redactor is configured. Message content is stored as sent."
  end
end
