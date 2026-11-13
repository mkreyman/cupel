defmodule Cupel.ErrorTextTest do
  # Hardening #11 item 2: the error text and stack trace Cupel stores never quote a value
  # the failing code was handling, only its shape.
  use ExUnit.Case, async: true

  alias Cupel.ErrorText
  alias Cupel.Test.HostCode

  @ssn "123-45-6789"

  defmodule Lookup do
    @moduledoc false
    @spec by_ssn(String.t()) :: :ok
    def by_ssn("never"), do: :ok
  end

  defp caught(fun) do
    fun.()
    flunk("expected a failure")
  catch
    kind, reason -> {kind, reason, __STACKTRACE__}
  end

  # The host app is the test repo's, :cupel; Cupel.Test.HostCode is its code. A raise in
  # this file's anonymous functions is in no application, so its text is never the host's.
  defp host, do: ErrorText.host_app(Cupel.Test.Repo)

  defp banner(fun) do
    {kind, reason, stacktrace} = caught(fun)
    ErrorText.banner(kind, reason, stacktrace, host())
  end

  defp stacktrace(fun) do
    {_kind, _reason, stacktrace} = caught(fun)
    ErrorText.stacktrace(stacktrace)
  end

  describe "stacktrace/1" do
    test "a frame's argument list is replaced by its arity" do
      ssn = @ssn
      text = stacktrace(fn -> Lookup.by_ssn(ssn) end)

      assert text =~ "Cupel.ErrorTextTest.Lookup.by_ssn/1"
      refute text =~ @ssn
    end

    test "an undefined function's frame keeps no arguments" do
      ssn = @ssn
      module = Enum.random([:cupel_no_such_module])
      text = stacktrace(fn -> module.f(ssn) end)

      assert text =~ ":cupel_no_such_module.f/1"
      refute text =~ @ssn
    end

    test "an anonymous function frame with arguments keeps only the arity" do
      text = ErrorText.stacktrace([{fn _ -> :ok end, [@ssn], []}])
      refute text =~ @ssn
      assert text =~ "/1"
    end

    test "a stack trace Exception cannot format is not inspected with its arguments" do
      text = ErrorText.stacktrace([{:m, :f, [@ssn], :not_a_location}])
      refute text =~ @ssn
    end
  end

  describe "message/3 and reason/1" do
    test "message/3 is the banner without its prefix" do
      {kind, reason, st} = caught(fn -> {:ok, _} = Enum.random([{:error, @ssn}]) end)

      assert ErrorText.message(kind, reason, st) ==
               "no match of right hand side value: {:error, <binary>}"

      {kind, reason, st} = caught(fn -> HostCode.fail!("boom") end)
      assert ErrorText.message(kind, reason, st, host()) == "boom"

      assert ErrorText.message(kind, reason, st) ==
               "(message withheld, raised in Cupel.Test.HostCode.fail!/1)"

      assert ErrorText.message(:throw, {:x, @ssn}, []) == "{:x, <binary>}"
      assert ErrorText.message(:exit, {:x, @ssn}, []) == "{:x, <binary>}"
    end

    test "reason/1 keeps a string reason, cut to 1 KB, and shapes any other term" do
      assert ErrorText.reason("rate limited") == "rate limited"
      assert ErrorText.reason(String.duplicate("x", 5_000)) =~ "(truncated, 5000 bytes)"
      assert ErrorText.reason({:lookup_failed, @ssn}) == "{:lookup_failed, <binary>}"
      assert ErrorText.reason(:rate_limited) == ":rate_limited"
    end
  end

  describe "banner/3" do
    test "an exception raised in the host app keeps the module and the message" do
      assert host() == :cupel
      assert banner(fn -> HostCode.fail!("boom") end) == "** (RuntimeError) boom"
      assert banner(fn -> HostCode.raise!(ArgumentError, "bad") end) == "** (ArgumentError) bad"
    end

    test "a message raised outside the host app is withheld" do
      assert banner(fn -> raise "boom" end) =~ "** (RuntimeError) (message withheld, raised in "
      {kind, reason, st} = caught(fn -> HostCode.fail!("boom") end)
      assert ErrorText.banner(kind, reason, st, :some_other_app) =~ "(message withheld"
      assert ErrorText.host_app(nil) == nil
      assert ErrorText.host_app(:cupel_no_such_module) == nil
    end

    test "a long message is cut to 1 KB" do
      text = banner(fn -> HostCode.fail!(String.duplicate("x", 5_000)) end)
      assert byte_size(text) < 1_200
      assert text =~ "(truncated, 5000 bytes)"
    end

    test "a MatchError shows the shape of the term, not its values" do
      ssn = @ssn

      text =
        banner(fn ->
          {:ok, _} = Enum.random([{:error, %{"ssn" => ssn, "mrn" => 1234, at: 1.5}}])
        end)

      refute text =~ @ssn
      refute text =~ "1234"
      assert text =~ "** (MatchError) no match of right hand side value: {:error, %{"
      assert text =~ ":at => <float>"
      assert text =~ "<binary> => <binary>"
      assert text =~ "<binary> => <integer>"
    end

    test "every value-quoting built-in exception is shaped" do
      # Through Enum.random/1 so the type checker does not see the failures coming.
      ssn = Enum.random([@ssn])
      map = Enum.random([%{"ssn" => ssn}])

      cases = [
        {"CaseClauseError", fn -> case ssn, do: (:x -> :ok) end},
        {"KeyError", fn -> Map.fetch!(map, "x") end},
        {"KeyError", fn -> Map.fetch!(map, ssn) end},
        {"Protocol.UndefinedError", fn -> Enum.map(ssn, & &1) end},
        {"BadMapError", fn -> :erlang.map_get(:key, ssn) end},
        {"BadFunctionError", fn -> ssn.() end},
        {"BadArityError", fn -> Enum.random([&Function.identity/1]).(ssn, ssn) end},
        {"FunctionClauseError", fn -> Lookup.by_ssn(ssn) end},
        {"ErlangError", fn -> :erlang.error({:custom, ssn}) end},
        {"KeyError", fn -> raise KeyError, key: ssn, term: map end},
        {"BadBooleanError", fn -> raise BadBooleanError, term: ssn, operator: :and end},
        {"TryClauseError", fn -> raise TryClauseError, term: ssn end},
        {"WithClauseError", fn -> raise WithClauseError, term: ssn end}
      ]

      for {module, fun} <- cases do
        text = banner(fun)
        refute text =~ @ssn, text
        assert String.starts_with?(text, "** (#{module}) "), text
      end
    end

    test "a KeyError with its own message keeps it" do
      assert banner(fn -> HostCode.raise!(KeyError, message: "custom") end) ==
               "** (KeyError) custom"
    end

    # Hardening #12 review 1: a built-in exception's message is never trusted; only its
    # fields are, so the rule fails closed for every built-in, listed here or not.
    test "a built-in exception whose stdlib message quotes the value is shaped" do
      ssn = Enum.random([@ssn])
      map = Enum.random([%{"ssn" => ssn}])

      cases = [
        {"Enum.OutOfBoundsError", fn -> Enum.fetch!([map], 3) end},
        {"ArgumentError", fn -> :erlang.error({:badarg, map}) end},
        {"ArgumentError", fn -> Date.from_iso8601!(ssn) end},
        {"ArgumentError", fn -> String.to_integer(ssn) end},
        {"ArgumentError", fn -> Keyword.validate!([{ssn, 1}], []) end},
        {"KeyError", fn -> Keyword.fetch!([a: ssn], :b) end},
        {"File.Error", fn -> File.read!("/nonexistent/" <> ssn) end},
        {"Version.InvalidVersionError", fn -> Version.parse!(ssn) end},
        {"System.EnvError", fn -> System.fetch_env!("CUPEL_NO_" <> ssn) end},
        {"OptionParser.ParseError", fn -> OptionParser.parse!(["--" <> ssn], strict: []) end},
        {"UnicodeConversionError", fn -> List.to_string([ssn, 0xD800]) end},
        {"URI.Error", fn -> URI.new!("http://[" <> ssn) end},
        {"ErlangError", fn -> :erlang.error({:badarith_custom, map}) end}
      ]

      for {module, fun} <- cases do
        text = banner(fun)
        refute text =~ @ssn, text
        assert String.starts_with?(text, "** (#{module}) "), text
      end
    end

    test "a built-in message from Elixir's own code is withheld, its fields shaped" do
      ssn = Enum.random([@ssn])

      assert banner(fn -> Date.from_iso8601!(ssn) end) ==
               "** (ArgumentError) (message withheld, raised in Date.from_iso8601!/2)"

      assert banner(fn -> :erlang.error({:badarg, %{"ssn" => ssn}}) end) ==
               "** (ArgumentError) (message withheld) Erlang error: {:badarg, %{<binary> => <binary>}}"

      # File.read! is /1 up to Elixir 1.18 and /2 after.
      assert banner(fn -> File.read!("/nonexistent/" <> ssn) end) =~
               ~r"^\*\* \(File.Error\) \(message withheld, raised in File.read!/[12]\) %\{action: <binary>, path: <binary>, reason: :enoent\}$"
    end

    test "a built-in exception carrying only its defaults keeps its fixed message" do
      assert banner(fn -> :erlang.error(:badarg) end) == "** (ArgumentError) argument error"

      assert banner(fn -> 1 + Enum.random([:a]) end) ==
               "** (ArithmeticError) bad argument in arithmetic expression"

      assert banner(fn -> cond do: (Enum.random([false]) -> :ok) end) ==
               "** (CondClauseError) no cond clause evaluated to a truthy value"
    end

    test "a function clause or undefined function is named from its fields" do
      ssn = Enum.random([@ssn])
      module = Enum.random([:cupel_no_such_module])

      assert banner(fn -> Lookup.by_ssn(ssn) end) ==
               "** (FunctionClauseError) no function clause matching in " <>
                 "Cupel.ErrorTextTest.Lookup.by_ssn/1"

      assert banner(fn -> module.f(ssn) end) ==
               "** (UndefinedFunctionError) function :cupel_no_such_module.f/1 is undefined " <>
                 "(module :cupel_no_such_module is not available)"
    end

    test "a host message with no stack frame to attribute it to is withheld" do
      assert ErrorText.message(:error, %RuntimeError{message: @ssn}, []) == "(message withheld)"
    end

    test "a host exception raised in the host app keeps its message" do
      assert banner(fn -> HostCode.raise!(HostCode.HostError, "patient lookup failed") end) ==
               "** (Cupel.Test.HostCode.HostError) patient lookup failed"
    end

    # Lean review of #12: host code that raises or re-raises a dependency's exception must
    # not store the message, which quotes the values the exception was built from.
    test "a dependency's exception raised or re-raised by host code is withheld" do
      ssn = @ssn

      detail = %{
        code: :unique_violation,
        pg_code: "23505",
        severity: "ERROR",
        constraint: "patients_ssn_index",
        detail: "Key (ssn)=(#{ssn}) already exists.",
        message: "duplicate key value violates unique constraint"
      }

      postgrex = banner(fn -> HostCode.reraise!(%Postgrex.Error{postgres: detail}) end)
      refute postgrex =~ ssn
      assert postgrex =~ "** (Postgrex.Error) (message withheld, raised in Cupel.Test.HostCode"

      changeset =
        Ecto.Changeset.change({%{}, %{ssn: :string}}, %{ssn: ssn})
        |> Map.put(:action, :insert)

      ecto =
        banner(fn ->
          HostCode.raise!(Ecto.InvalidChangesetError, action: :insert, changeset: changeset)
        end)

      refute ecto =~ ssn
      assert ecto =~ "** (Ecto.InvalidChangesetError) (message withheld"
    end

    test "throw and exit show the shape of the value" do
      ssn = @ssn
      assert banner(fn -> throw({:found, ssn}) end) == "** (throw) {:found, <binary>}"
      assert banner(fn -> exit({:shutdown, ssn}) end) == "** (exit) {:shutdown, <binary>}"
      assert banner(fn -> exit(:normal) end) == "** (exit) :normal"
    end

    test "a GenServer.call exit names the call and the reason, never the message" do
      ssn = @ssn

      text =
        banner(fn -> exit({:timeout, {GenServer, :call, [self(), {:lookup, ssn}, 5000]}}) end)

      assert text == "** (exit) exited in: GenServer.call/3 with reason :timeout"
    end

    test "an exception whose message/1 raises is reported by module" do
      ssn = @ssn
      text = banner(fn -> HostCode.raise!(HostCode.BadMessageError, secret: ssn) end)
      assert text == "** (Cupel.Test.HostCode.BadMessageError) (message/1 failed)"
    end

    test "shapes are bounded in depth, length and bytes" do
      deep = Enum.reduce(1..50, :leaf, fn _, acc -> {acc} end)
      assert banner(fn -> throw(deep) end) =~ "…"

      long = Enum.to_list(1..100)
      assert banner(fn -> throw(long) end) =~ ", …]"

      wide = Map.new(1..100, &{:"key_#{&1}_#{String.duplicate("k", 200)}", &1})
      assert byte_size(banner(fn -> throw(wide) end)) < 1_200
    end

    test "improper lists, pids, references, functions and structs are shaped" do
      text =
        banner(fn ->
          throw({[:a | :b], self(), make_ref(), &Function.identity/1, ~D[2026-01-01]})
        end)

      assert text == "** (throw) {[:a | :b], <pid>, <reference>, <function>, %Date{…}}"
    end
  end
end
