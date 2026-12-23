defmodule Cupel.PhiRedactionTest do
  # Gap analysis, group P: what reaches storage, a Cupel process or telemetry is redacted.
  # Every storage test reads the stored row back as text and looks for the raw value.
  use Cupel.DataCase, async: true

  require Ecto.Query

  import Cupel.Test.LogCapture

  alias Cupel.Datasets
  alias Cupel.Evals
  alias Cupel.Redactor.HashContent
  alias Cupel.Redactor.Mask
  alias Cupel.Test.FunScorer
  alias Cupel.Test.HostCode
  alias Cupel.Writer
  alias Ecto.Adapters.SQL.Sandbox

  @ssn "123-45-6789"
  @ssn_re ~r/\d{3}-\d{2}-\d{4}/

  defmodule Lookup do
    @moduledoc false
    @spec by_ssn(String.t()) :: :ok
    def by_ssn("never"), do: :ok
  end

  defp start_instance(opts) do
    inst = unique_name()
    start_supervised!({Cupel, [name: inst, repo: Repo] ++ opts})
    Sandbox.allow(Repo, self(), await_work_tree(inst))
    {inst, Module.concat(inst, "Writer")}
  end

  defp forward(events, name) do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      events,
      fn event, measurements, metadata, _ ->
        if metadata[:name] == name, do: send(test, {:event, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # The stored rows of one trace, as Postgres prints them.
  defp stored_rows(trace_id) do
    %{rows: rows} =
      Repo.query!("SELECT row_to_json(s)::text FROM cupel_spans s WHERE trace_id = $1", [
        trace_id
      ])

    Enum.map(rows, fn [json] -> json end)
  end

  defp stored_span(trace_id, name) do
    Repo.get_by!(Cupel.Span, trace_id: trace_id, name: name)
  end

  # Hardening #11 item 2: with DropKeys as the only redactor, the error text and stack
  # trace of a failed call carry no argument or matched value.
  test "a failed trace stores the error's shape and arity, never the values" do
    {inst, writer} = start_instance(redactors: [{Cupel.Redactor.DropKeys, keys: ["api_key"]}])
    ssn = Enum.random([@ssn])

    assert_raise FunctionClauseError, fn ->
      Cupel.trace("lookup", [instance: inst], fn -> Lookup.by_ssn(ssn) end)
    end

    assert_raise MatchError, fn ->
      Cupel.trace("match", [instance: inst], fn ->
        {:ok, _} = Enum.random([{:error, %{"ssn" => ssn}}])
      end)
    end

    # Hardening #12 review 1: built-ins whose stdlib message quotes the term.
    assert_raise Enum.OutOfBoundsError, fn ->
      Cupel.trace("bounds", [instance: inst], fn -> Enum.fetch!([%{"ssn" => ssn}], 3) end)
    end

    assert_raise ArgumentError, fn ->
      Cupel.trace("badarg", [instance: inst], fn -> :erlang.error({:badarg, %{"ssn" => ssn}}) end)
    end

    assert Writer.flush(writer) == :ok

    %{rows: rows} =
      Repo.query!(
        "SELECT row_to_json(s)::text FROM cupel_spans s " <>
          "WHERE name IN ('lookup', 'match', 'bounds', 'badarg')"
      )

    assert length(rows) == 4
    for [row] <- rows, do: refute(row =~ @ssn)

    lookup = Repo.get_by!(Cupel.Span, name: "lookup")
    assert lookup.attributes["exception.stacktrace"] =~ "Lookup.by_ssn/1"
    match = Repo.get_by!(Cupel.Span, name: "match")
    assert match.error =~ "** (MatchError) no match of right hand side value: {:error, %{"
  end

  # Hardening #12 review 1: a dependency's exception quotes the data it failed on as much as
  # a built-in does; only a message raised in the host app's own code is kept.
  describe "error text of a dependency's exception, DropKeys only" do
    setup do
      {inst, writer} = start_instance(redactors: [{Cupel.Redactor.DropKeys, keys: ["api_key"]}])
      %{inst: inst, writer: writer}
    end

    defp failed_trace(inst, writer, name, fun) do
      try do
        Cupel.trace(name, [instance: inst], fun)
        flunk("expected a failure")
      rescue
        _ -> :ok
      end

      assert Writer.flush(writer) == :ok
      span = Repo.get_by!(Cupel.Span, name: name)

      [[row]] =
        Repo.query!("SELECT row_to_json(s)::text FROM cupel_spans s WHERE id = $1", [span.id]).rows

      refute row =~ @ssn, row
      span.error
    end

    test "Repo.insert! of an invalid changeset (Ecto.InvalidChangesetError)", ctx do
      ssn = Enum.random([@ssn])

      changeset =
        %Cupel.Example{}
        |> Ecto.Changeset.change(input: %{"ssn" => ssn})
        |> Ecto.Changeset.add_error(:input, "is invalid")

      error = failed_trace(ctx.inst, ctx.writer, "invalid", fn -> Repo.insert!(changeset) end)
      assert error =~ "** (Ecto.InvalidChangesetError) (message withheld, raised in "
      assert error =~ "changeset: %Ecto.Changeset{…}"
    end

    test "a unique violation whose Postgres detail carries the value (Postgrex.Error)", ctx do
      Repo.query!("CREATE TEMP TABLE cupel_phi_unique (ssn text UNIQUE)")
      Repo.query!("INSERT INTO cupel_phi_unique VALUES ($1)", [@ssn])

      error =
        failed_trace(ctx.inst, ctx.writer, "unique", fn ->
          Repo.query!("INSERT INTO cupel_phi_unique VALUES ($1)", [@ssn])
        end)

      assert error =~ "** (Postgrex.Error) (message withheld, raised in "
      assert error =~ ":unique_violation"
    end

    test "a query parameter that does not cast (Ecto.Query.CastError)", ctx do
      ssn = Enum.random([@ssn])
      query = Ecto.Query.from(s in Cupel.Span, where: s.id == ^ssn)
      error = failed_trace(ctx.inst, ctx.writer, "cast", fn -> Repo.all(query) end)
      assert error =~ "** (Ecto.Query.CastError) (message withheld, raised in "
      assert error =~ "value: <binary>"
    end

    test "a message raised in the host app's own code is kept", ctx do
      error =
        failed_trace(ctx.inst, ctx.writer, "host", fn ->
          HostCode.fail!("plain message")
        end)

      assert error == "** (RuntimeError) plain message"
    end
  end

  describe "G1: HashContent covers error and attributes, end to end" do
    test "a raised error, its stacktrace, annotate keys and record_llm_call keys" do
      {inst, writer} = start_instance(redactors: [{HashContent, salt: "s"}])

      trace_id =
        try do
          Cupel.trace("visit", [instance: inst, attributes: %{"patient" => @ssn}], fn ->
            Cupel.annotate(note: "SSN #{@ssn}", request_id: "req_1")

            Cupel.record_llm_call(%{
              model: "m",
              error: "rejected #{@ssn}",
              chart: %{"ssn" => @ssn},
              "gen_ai.response.id": "resp_1"
            })

            Lookup.by_ssn(@ssn)
          end)
        rescue
          FunctionClauseError -> :raised
        end

      assert trace_id == :raised
      assert Writer.flush(writer) == :ok

      %{rows: [[trace_id]]} =
        Repo.query!("SELECT trace_id FROM cupel_spans WHERE name = 'visit' AND scope IS NULL")

      rows = stored_rows(trace_id)
      assert length(rows) == 2
      for row <- rows, do: refute(row =~ @ssn)

      root = stored_span(trace_id, "visit")
      assert root.status == :error
      assert root.error =~ ~r/^sha256:[0-9a-f]{64}$/
      assert root.attributes["exception.stacktrace"] =~ ~r/^sha256:/
      assert root.attributes["note"] =~ ~r/^sha256:/
      assert root.attributes["patient"] =~ ~r/^sha256:/
      assert root.attributes["request_id"] == "req_1"

      llm = stored_span(trace_id, "llm")
      assert llm.error =~ ~r/^sha256:/
      # Hardening #11 item 4: the key of a map that is not a message is hashed too.
      assert [{"sha256:" <> _, "sha256:" <> _}] = Map.to_list(llm.attributes["chart"])
      assert llm.attributes["gen_ai.response.id"] == "resp_1"
      assert llm.model == "m"
    end
  end

  describe "G2: the writer never holds unredacted content" do
    test "the span in the writer's mailbox is already redacted" do
      {inst, writer} = start_instance(redactors: [{Mask, patterns: [@ssn_re]}])
      pid = Process.whereis(writer)
      :ok = :sys.suspend(pid)

      Cupel.trace("t", [instance: inst, input: "SSN #{@ssn}"], fn ->
        Cupel.annotate(output: "ok #{@ssn}", note: @ssn)
      end)

      {:messages, messages} = Process.info(pid, :messages)
      assert [{:"$gen_cast", {:span, span, _size}}] = messages
      assert span.input == "SSN [REDACTED]"
      refute inspect(messages, limit: :infinity, printable_limit: :infinity) =~ @ssn
      :ok = :sys.resume(pid)

      assert Writer.flush(writer) == :ok

      %{rows: [[row]]} =
        Repo.query!("SELECT row_to_json(s)::text FROM cupel_spans s WHERE trace_id = $1", [
          span.trace_id
        ])

      refute row =~ @ssn
    end

    test "a span whose redactor fails is dropped in the caller, nothing is sent" do
      {inst, writer} = start_instance(redactors: [{Cupel.Test.RaisingRedactor, []}])
      forward([[:cupel, :writer, :dropped]], inst)
      pid = Process.whereis(writer)
      :ok = :sys.suspend(pid)

      assert Cupel.trace("t", [instance: inst, input: @ssn], fn -> :ok end) == :ok

      assert_receive {:event, [:cupel, :writer, :dropped], %{count: 1},
                      %{reason: :redactor_error, writer: ^writer}}

      assert {:messages, []} = Process.info(pid, :messages)
      :ok = :sys.resume(pid)
      assert %{buffered: 0} = Writer.stats(writer)
    end

    # Hardening #11 item 1: the issue's probe, end to end.
    test "a Mask pattern that hits PCRE's match limit drops the span, nothing is stored" do
      catastrophic = ~r/\d{3}-\d{2}-\d{4}|(a|aa)+b/
      hostile = String.duplicate("a", 40) <> "! patient ssn #{@ssn}"
      {inst, writer} = start_instance(redactors: [{Mask, patterns: [catastrophic]}])
      forward([[:cupel, :writer, :dropped]], inst)

      assert Cupel.trace("t", [instance: inst, input: hostile], fn -> :ok end) == :ok

      assert_receive {:event, [:cupel, :writer, :dropped], %{count: 1},
                      %{reason: :redactor_error, writer: ^writer}}

      assert Writer.flush(writer) == :ok
      assert Repo.aggregate(Cupel.Span, :count) == 0
    end

    test "the writer's status shows counts, never the buffered spans or the last message" do
      {inst, writer} = start_instance([])
      Cupel.trace("t", [instance: inst, input: "secret-#{@ssn}"], fn -> :ok end)
      _ = Writer.stats(writer)

      status = inspect(:sys.get_status(writer), limit: :infinity, printable_limit: :infinity)
      refute status =~ @ssn
      assert status =~ "buffered"

      span = span(%{input: "secret-#{@ssn}"})

      formatted =
        Writer.format_status(%{
          state: :sys.get_state(writer),
          message: {:"$gen_cast", {:span, span, 100}},
          reason: :normal,
          log: []
        })

      refute inspect(formatted, limit: :infinity, printable_limit: :infinity) =~ @ssn
      assert %{state: %{buffered: 1}} = formatted
    end

    test "a writer crash log carries no span content" do
      {inst, writer} = start_instance([])
      pid = Process.whereis(writer)
      Cupel.trace("t", [instance: inst, input: "secret-#{@ssn}"], fn -> :ok end)
      _ = Writer.stats(writer)

      # A flush with a timeout that is not a number crashes the writer inside handle_call,
      # so its crash report prints the state (buffered spans) and the last message.
      log =
        capture_log(fn ->
          ref = Process.monitor(pid)
          catch_exit(GenServer.call(writer, {:flush, "x"}))
          assert_receive {:DOWN, ^ref, :process, ^pid, _}
          _ = await_work_tree(inst)
        end)

      assert log =~ "terminating"
      refute log =~ @ssn
    end

    test "annotate/1 and a refused scope report the shape of the value, never the value" do
      test = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:cupel, :internal_error],
        fn _, _, metadata, _ ->
          if self() == test, do: send(test, {:internal_error, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      sink = fn _ -> :ok end

      Cupel.annotate("SSN #{@ssn}")
      assert_receive {:internal_error, %{function: :annotate, reason: reason}}
      assert reason == "{:badarg, string}"

      Cupel.trace("t", [scope: %{"ssn" => @ssn}, sink: sink], fn -> :ok end)
      assert_receive {:internal_error, %{function: :trace, reason: reason}}
      assert reason == "{:invalid_scope, map}"

      Cupel.trace("t", [sink: fn _ -> raise ArgumentError, "bad #{@ssn}" end], fn -> :ok end)
      assert_receive {:internal_error, %{function: :trace, reason: reason}}
      assert reason == "ArgumentError"
    end

    test "InternalError.describe/1 gives the shape of any term" do
      describe = &Cupel.InternalError.describe/1
      assert describe.(:timeout) == ":timeout"

      assert describe.({:exit, {:noproc, {GenServer, :call, [@ssn]}}}) ==
               "{:exit, {:noproc, {GenServer, :call, list}}}"

      assert describe.(%RuntimeError{message: @ssn}) == "RuntimeError"
      assert describe.(~D[2026-01-01]) == "%Date{}"

      assert describe.({1, 1.0, self(), make_ref(), fn -> :ok end, <<1::3>>}) ==
               "{integer, float, pid, reference, function, bitstring}"

      deep = {:a, {:b, {:c, {:d, {:e, @ssn}}}}}
      refute describe.(deep) =~ @ssn
      assert describe.([@ssn]) == "list"
      assert describe.(nil) == "nil"
    end
  end

  describe "G3: eval and dataset writes are redacted and bounded" do
    test "add_example/3 redacts input, expected and metadata before the insert" do
      cfg = config(redactors: [{Mask, patterns: [@ssn_re]}])
      {:ok, ds} = Datasets.create_dataset(dataset(), config: cfg)

      assert {:ok, ex} =
               Datasets.add_example(
                 ds,
                 %{
                   input: %{"q" => "SSN #{@ssn}"},
                   expected: %{"value" => "ok #{@ssn}"},
                   metadata: %{"note" => @ssn}
                 },
                 config: cfg
               )

      assert ex.input == %{"q" => "SSN [REDACTED]"}

      %{rows: [[row]]} =
        Repo.query!("SELECT row_to_json(e)::text FROM cupel_examples e WHERE id = $1", [ex.id])

      refute row =~ @ssn
      stored = Repo.get!(Cupel.Example, ex.id)
      assert stored.input == %{"q" => "SSN [REDACTED]"}
      assert stored.expected == %{"value" => "ok [REDACTED]"}
      assert stored.metadata == %{"note" => "[REDACTED]"}
    end

    test "add_example/3 truncates a field past max_field_bytes after redaction" do
      cfg = config(max_field_bytes: 1_024, redactors: [{HashContent, salt: "s"}])
      {:ok, ds} = Datasets.create_dataset(dataset(), config: cfg)
      long = Map.new(1..40, fn i -> {"k#{i}", "SSN #{@ssn} #{i}"} end)

      assert {:ok, ex} = Datasets.add_example(ds, %{input: long}, config: cfg)
      stored = Repo.get!(Cupel.Example, ex.id)
      assert %{"cupel.truncated" => true, "bytes" => _, "head" => head} = stored.input
      assert byte_size(head) <= 1_024
      refute inspect(stored) =~ @ssn
    end

    test "add_example/3 whose redactor fails writes nothing" do
      cfg = config(redactors: [{Cupel.Test.RaisingRedactor, []}])
      {:ok, ds} = Datasets.create_dataset(dataset(), config: cfg)

      assert {:error, :redactor_error} =
               Datasets.add_example(ds, %{input: %{"q" => @ssn}}, config: cfg)

      assert {:ok, 0} = Datasets.count_examples(ds.id, config: cfg)
    end

    test "a result's output, error and scorer details and errors are redacted" do
      plain = config([])
      {:ok, ds} = Datasets.create_dataset(dataset(), config: plain)

      for q <- ["ok", "fail"] do
        {:ok, _} = Datasets.add_example(ds, %{input: %{"q" => q}}, config: plain)
      end

      cfg = config(redactors: [{Mask, patterns: [@ssn_re]}])

      task = fn
        %{"q" => "ok"} -> {:ok, "answer for #{@ssn}"}
        %{"q" => "fail"} -> {:error, {:lookup_failed, @ssn}}
      end

      details =
        FunScorer.new(
          name: "reason",
          fun: fn _ex, out -> {:ok, 0.5, %{"why" => "saw #{@ssn} in #{out}"}} end
        )

      failing =
        FunScorer.new(name: "boom", fun: fn _ex, _out -> {:error, "judge said #{@ssn}"} end)

      assert {:ok, x} = Evals.run(ds.id, task, [details, failing], name: "r", config: cfg)

      %{rows: rows} =
        Repo.query!("SELECT row_to_json(r)::text FROM cupel_results r WHERE experiment_id = $1", [
          x.id
        ])

      assert length(rows) == 2
      for [row] <- rows, do: refute(row =~ @ssn)

      [ok] = Repo.all(from_results(x.id, :ok))
      assert ok.output == %{"value" => "answer for [REDACTED]"}
      assert ok.scores["reason"]["details"]["why"] =~ "[REDACTED]"
      assert ok.scores["reason"]["score"] == 0.5
      assert ok.scores["boom"]["error"] =~ "[REDACTED]"

      # A non-string reason is stored as its shape before any redactor sees it (#11 item 2).
      [err] = Repo.all(from_results(x.id, :error))
      assert err.error == "{:lookup_failed, <binary>}"
    end

    # Hardening #11 item 2, eval class: with DropKeys only, a task's or a scorer's failure
    # is stored as the shape of the value, never the value.
    test "eval error text shows shapes, never the values a task or scorer handled" do
      plain = config([])
      {:ok, ds} = Datasets.create_dataset(dataset(), config: plain)

      for q <- ["raise", "error", "other", "throw", "exit", "not_json", "bounds", "badarg"] do
        {:ok, _} = Datasets.add_example(ds, %{input: %{"q" => q}}, config: plain)
      end

      cfg = config(redactors: [{Cupel.Redactor.DropKeys, keys: ["api_key"]}])
      record = Enum.random([%{"ssn" => @ssn}])

      task = fn
        %{"q" => "raise"} -> {:ok, _} = Enum.random([{:error, record}])
        %{"q" => "error"} -> {:error, {:lookup_failed, @ssn}}
        %{"q" => "other"} -> {:found, @ssn}
        %{"q" => "throw"} -> throw({:found, record})
        %{"q" => "exit"} -> exit({:found, @ssn})
        %{"q" => "not_json"} -> {:ok, {:tuple, @ssn}}
        # Hardening #12 review 1: a rescue normalizes {:badarg, term} into a message.
        %{"q" => "bounds"} -> {:ok, Enum.fetch!([record], 3)}
        %{"q" => "badarg"} -> :erlang.error({:badarg, record})
      end

      assert {:ok, x} = Evals.run(ds.id, task, [], name: "e", config: cfg)

      errors = x.id |> from_results(:error) |> Repo.all() |> Enum.map(& &1.error)
      assert length(errors) == 8
      for error <- errors, do: refute(error =~ @ssn, error)

      assert "no match of right hand side value: {:error, %{<binary> => <binary>}}" in errors
      assert "{:lookup_failed, <binary>}" in errors
    end

    test "scorer error text shows shapes, never the values" do
      plain = config([])
      {:ok, ds} = Datasets.create_dataset(dataset(), config: plain)
      {:ok, _} = Datasets.add_example(ds, %{input: %{"q" => "x"}}, config: plain)
      cfg = config(redactors: [{Cupel.Redactor.DropKeys, keys: ["api_key"]}])

      scorers = [
        FunScorer.new(name: "err", fun: fn _ex, _out -> {:error, {:bad, @ssn}} end),
        FunScorer.new(name: "other", fun: fn _ex, _out -> {:odd, @ssn} end),
        FunScorer.new(name: "nan", fun: fn _ex, _out -> {:ok, @ssn, %{}} end),
        FunScorer.new(name: "details", fun: fn _ex, _out -> {:ok, 1, [@ssn]} end),
        FunScorer.new(
          name: "raise",
          fun: fn _ex, _out -> Map.fetch!(Enum.random([%{"ssn" => @ssn}]), "x") end
        ),
        FunScorer.new(
          name: "badarg",
          fun: fn _ex, _out -> :erlang.error({:badarg, %{"ssn" => @ssn}}) end
        )
      ]

      assert {:ok, x} =
               Evals.run(ds.id, fn _ -> {:ok, "out"} end, scorers, name: "s", config: cfg)

      [result] = Repo.all(from_results(x.id, :ok))

      for {_name, %{"error" => error}} <- result.scores, do: refute(error =~ @ssn, error)
      assert map_size(result.scores) == 6
      assert result.scores["details"]["error"] == "scorer details are not a map: [<binary>]"
      assert result.scores["err"]["error"] == "{:bad, <binary>}"
      assert result.scores["nan"]["error"] =~ "not a number: <binary>"
    end

    test "a result whose redactor fails is stored as an error with no content" do
      plain = config([])
      {:ok, ds} = Datasets.create_dataset(dataset(), config: plain)
      {:ok, _} = Datasets.add_example(ds, %{input: %{"q" => "x"}}, config: plain)
      cfg = config(redactors: [{Cupel.Test.RaisingRedactor, []}])

      assert {:ok, x} = Evals.run(ds.id, fn _ -> {:ok, @ssn} end, [], name: "r", config: cfg)
      [result] = Repo.all(from_results(x.id, :error))
      assert result.output == nil
      assert result.scores == %{}
      assert result.error == "Cupel could not redact this result (Cupel.Test.RaisingRedactor)."
    end

    test "a result's output and error past max_field_bytes are truncated" do
      plain = config([])
      {:ok, ds} = Datasets.create_dataset(dataset(), config: plain)

      for q <- ["ok", "fail"] do
        {:ok, _} = Datasets.add_example(ds, %{input: %{"q" => q}}, config: plain)
      end

      cfg = config(max_field_bytes: 1_024)
      long = String.duplicate("é", 2_000)

      task = fn
        %{"q" => "ok"} -> {:ok, long}
        %{"q" => "fail"} -> {:error, long}
      end

      assert {:ok, x} = Evals.run(ds.id, task, [], name: "t", config: cfg)

      [ok] = Repo.all(from_results(x.id, :ok))
      assert %{"cupel.truncated" => true, "bytes" => _, "head" => _} = ok.output

      [err] = Repo.all(from_results(x.id, :error))
      assert byte_size(err.error) <= 1_024 + 64
      assert String.valid?(err.error)
      assert err.error =~ "truncated"
    end
  end

  describe "G3 class: a span's error text is bounded like its other fields" do
    test "an error past max_field_bytes is cut to valid UTF-8 with its size noted" do
      {inst, writer} = start_instance(max_field_bytes: 1_024)
      long = String.duplicate("é", 2_000)

      assert_raise RuntimeError, fn ->
        Cupel.trace("long-error", [instance: inst], fn -> HostCode.fail!(long) end)
      end

      assert Writer.flush(writer) == :ok

      %{rows: [[error]]} =
        Repo.query!("SELECT error FROM cupel_spans WHERE name = 'long-error' AND scope IS NULL")

      assert String.valid?(error)
      assert error =~ ~r/ \.\.\. \(truncated, \d+ bytes\)$/
      assert byte_size(error) <= 1_024 + 64
    end
  end

  describe "G5: the instance clock" do
    test "trace/3, span/3 and record_llm_call/1 read the instance's :now" do
      at = ~U[2026-01-02 03:04:05.000000Z]
      {inst, _writer} = start_instance(now: fn -> at end)
      test = self()
      sink = fn span -> send(test, {:span, span}) end

      Cupel.trace("root", [instance: inst, sink: sink], fn ->
        Cupel.span("child", [sink: sink], fn -> :ok end)
        Cupel.record_llm_call(%{model: "m", duration_us: 1_000_000, sink: sink})
      end)

      assert_receive {:span, %{name: "child", started_at: ^at}}
      assert_receive {:span, %{name: "llm", started_at: started}}
      assert started == DateTime.add(at, -1, :second)
      assert_receive {:span, %{name: "root", started_at: ^at}}
    end

    test ":now must be a 0-arity function" do
      assert_raise ArgumentError, ~r/:now must be a function of arity 0/, fn ->
        config(now: :not_a_fun)
      end

      assert is_function(config([]).now, 0)
    end
  end

  defp from_results(experiment_id, status) do
    import Ecto.Query

    from(r in Cupel.Result,
      where: r.experiment_id == ^experiment_id and r.status == ^status,
      order_by: r.id
    )
  end
end
