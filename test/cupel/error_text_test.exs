defmodule Cupel.ErrorTextTest do
  # Hardening #11 item 2: the error text and stack trace Cupel stores never quote a value
  # the failing code was handling, only its shape.
  use ExUnit.Case, async: true

  alias Cupel.ErrorText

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

  defp banner(fun) do
    {kind, reason, stacktrace} = caught(fun)
    ErrorText.banner(kind, reason, stacktrace)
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

      assert ErrorText.message(:error, %RuntimeError{message: "boom"}, []) == "boom"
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
    test "an exception with its own message keeps the module and the message" do
      assert banner(fn -> raise "boom" end) == "** (RuntimeError) boom"
      assert banner(fn -> raise ArgumentError, "bad" end) == "** (ArgumentError) bad"
    end

    test "a long message is cut to 1 KB" do
      text = banner(fn -> raise String.duplicate("x", 5_000) end)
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
      assert banner(fn -> raise KeyError, message: "custom" end) == "** (KeyError) custom"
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
      defmodule BadMessage do
        @moduledoc false
        defexception [:secret]
        @impl Exception
        def message(_), do: raise("nope")
      end

      ssn = @ssn
      text = banner(fn -> raise BadMessage, secret: ssn end)
      assert text == "** (Cupel.ErrorTextTest.BadMessage) (message/1 failed)"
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
