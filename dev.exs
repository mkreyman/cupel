# The demo host: `mix dev` runs this file (`mix run --no-halt dev.exs`) and serves the
# dashboard at http://localhost:4040/cupel. It is a host application, not library code, so
# it configures its own endpoint and repo through the application environment.
#
#   /cupel         allow_dev: true, so every viewer sees every scope (dev only)
#   /cupel-locked  no resolver, so every viewer gets the 403 page
#   /cupel-readonly  a resolver whose can_edit?/1 is false: every scope, no edits
#
# On boot it installs Cupel's tables and seeds traces (US-1.11): 120 traces over the last
# 7 days in scopes "acme" and "globex", unless some trace already started in that window,
# one agent trace with the fixed id 0af7651916cd43dd8448eb211c80319c that the trace
# detail spec opens (US-1.12), and one 21-span trace 0af7651916cd43dd8448eb211c80319d whose
# tree is taller than a phone screen (the spec's scroll-into-view check), and two datasets
# in "acme", one holding a copy of the agent trace's failed span (US-1.16).
# CUPEL_DEMO_SEED=none seeds nothing (the "No traces yet" and "No datasets yet" states); CUPEL_DEMO_SEED=old seeds
# one trace 40 days old (the "No traces in the last 30 days" state). No redactor is
# configured, so the trace list shows its banner. PORT overrides 4040 and DATABASE_URL the
# demo database.

Logger.configure(level: :info)

port = String.to_integer(System.get_env("PORT", "4040"))

Application.put_env(:cupel, Demo.Repo,
  url: System.get_env("DATABASE_URL", "postgres://postgres:postgres@localhost/cupel_dev"),
  pool_size: 5
)

Application.put_env(:cupel, DemoWeb.Endpoint,
  url: [host: "localhost"],
  secret_key_base: String.duplicate("cupel-demo-secret-key-base-", 4),
  live_view: [signing_salt: "cupel-demo-salt"],
  http: [ip: {127, 0, 0, 1}, port: port],
  adapter: Bandit.PhoenixAdapter,
  server: true,
  debug_errors: true,
  check_origin: false,
  pubsub_server: Demo.PubSub
)

defmodule Demo.Repo do
  use Ecto.Repo, otp_app: :cupel, adapter: Ecto.Adapters.Postgres
end

defmodule Demo.Migration do
  use Ecto.Migration

  def up, do: Cupel.Migration.up(version: 1)
  def down, do: Cupel.Migration.down(version: 1)
end

# The second host migration a host adds for release 2: the eval tables (US-1.13).
defmodule Demo.MigrationV2 do
  use Ecto.Migration

  def up, do: Cupel.Migration.up(version: 2)
  def down, do: Cupel.Migration.down(version: 2)
end

# The third: the trace list's root indexes, built CONCURRENTLY (hardening #11 item 39).
defmodule Demo.MigrationV3 do
  use Ecto.Migration
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up, do: Cupel.Migration.up(version: 3)
  def down, do: Cupel.Migration.down(version: 3)
end

# The fourth: the prompt-cache token columns (#17).
defmodule Demo.MigrationV4 do
  use Ecto.Migration

  def up, do: Cupel.Migration.up(version: 4)
  def down, do: Cupel.Migration.down(version: 4)
end

# The demo eval (US-1.14): dataset "support-tickets" in scope "acme", five examples, the
# last designed to fail (its task returns an error). Run it with
# CUPEL_DEMO_EVAL=Cupel.Dev.DemoEval mix dev, which runs the eval as mix cupel.eval does
# and exits with its code instead of serving.
defmodule Cupel.Dev.DemoEval do
  use Cupel.Eval,
    dataset: {"acme", "support-tickets"},
    scorers: [Cupel.Scorers.ExactMatch, Cupel.Scorers.Contains],
    task_version: "rules-v1"

  @answers %{
    "printer offline" => "Ticket created: printer",
    "password reset" => "Ticket created: password",
    "vpn drops" => "Ticket created: vpn",
    "invoice question" => "Routed to billing"
  }

  @impl Cupel.Eval
  def task(%{"q" => q}) do
    # CUPEL_DEMO_EVAL_SLEEP_MS slows each example down, so the experiment screen's
    # Running status can be watched counting up (US-1.17).
    if ms = System.get_env("CUPEL_DEMO_EVAL_SLEEP_MS"), do: Process.sleep(String.to_integer(ms))

    case Map.fetch(@answers, q) do
      {:ok, answer} -> {:ok, answer}
      :error -> {:error, :model_refused}
    end
  end
end

# The same dataset with a second task version (US-1.20): it escalates the angry customer
# and routes the invoice question to sales, so comparing a DemoEval run with a DemoEvalV2
# run shows one gain and one loss, as the seeded "baseline" and "escalation-fix" do.
defmodule Cupel.Dev.DemoEvalV2 do
  use Cupel.Eval,
    dataset: {"acme", "support-tickets"},
    scorers: [Cupel.Scorers.ExactMatch, Cupel.Scorers.Contains],
    task_version: "rules-v2"

  @answers %{
    "printer offline" => "Ticket created: printer",
    "password reset" => "Ticket created: password",
    "vpn drops" => "Ticket created: vpn",
    "invoice question" => "Routed to sales",
    "angry customer" => "Escalated to a human"
  }

  @impl Cupel.Eval
  def task(%{"q" => q}) do
    case Map.fetch(@answers, q) do
      {:ok, answer} -> {:ok, answer}
      :error -> {:error, :model_refused}
    end
  end
end

defmodule Demo.EvalSeed do
  @examples [
    {"printer offline", "Ticket created: printer"},
    {"password reset", "Ticket created: password"},
    {"vpn drops", "Ticket created: vpn"},
    {"invoice question", "Routed to billing"},
    {"angry customer", "Escalated to a human"}
  ]

  # Idempotent: the dataset and its examples are created once.
  def run do
    dataset =
      case Cupel.Datasets.get_dataset_by_name("acme", "support-tickets") do
        {:ok, dataset} ->
          dataset

        {:error, :not_found} ->
          {:ok, dataset} =
            Cupel.Datasets.create_dataset(%{
              scope: "acme",
              name: "support-tickets",
              description: "Support requests and the action the assistant should take."
            })

          dataset
      end

    if dataset.example_count == 0 do
      for {q, expected} <- @examples do
        {:ok, _} =
          Cupel.Datasets.add_example(dataset, %{
            input: %{"q" => q},
            expected: %{"value" => expected},
            metadata: %{}
          })
      end
    end

    seed_experiments(dataset)
    :ok
  end

  # Two finished experiments on the dataset for the experiments screens (US-1.17):
  # "baseline" fails the angry customer; "escalation-fix" fixes it and breaks the invoice
  # question, so the compare screen shows one gain and one loss. A run of an existing name
  # resumes it, so a reboot stores nothing new.
  @baseline %{
    "printer offline" => "Ticket created: printer",
    "password reset" => "Ticket created: password",
    "vpn drops" => "Ticket created: vpn",
    "invoice question" => "Routed to billing"
  }

  defp seed_experiments(dataset) do
    fixed =
      @baseline
      |> Map.put("angry customer", "Escalated to a human")
      |> Map.put("invoice question", "Routed to sales")

    for {name, version, answers} <- [
          {"baseline", "rules-v1", @baseline},
          {"escalation-fix", "rules-v2", fixed}
        ] do
      task = fn %{"q" => q} ->
        case Map.fetch(answers, q) do
          {:ok, answer} -> {:ok, answer}
          :error -> {:error, :model_refused}
        end
      end

      {:ok, _} =
        Cupel.Evals.run(dataset.id, task, [Cupel.Scorers.ExactMatch, Cupel.Scorers.Contains],
          name: name,
          task_version: version
        )
    end
  end
end

defmodule Demo.Seed do
  # Demo traces: an agent root, an LLM call and a tool call, about one in ten with a failed
  # tool call. Deterministic per index, so the screens look the same on every machine.

  @names [
    "support-agent",
    "Ticket Creator",
    "summarize-thread",
    "triage-email",
    "billing-assistant"
  ]
  @models [
    {"gpt-4o", "openai", "0.0000025", "0.00001"},
    {"claude-sonnet-4-5", "anthropic", "0.000003", "0.000015"}
  ]

  def run(mode, now \\ DateTime.utc_now())

  def run("none", _now), do: :ok

  def run("old", now) do
    insert(trace(0, DateTime.add(now, -40, :day)))
  end

  def run(_mode, now) do
    week_ago = DateTime.add(now, -7, :day)

    # Counted before the fixed traces below go in, so an empty database gets the demo set.
    seeded = Cupel.Store.count_traces(from: week_ago)

    # The trace detail spec's traces (US-1.12). Their ids are fixed and the insert is
    # idempotent, so a reboot keeps the first copy.
    insert(agent_trace(DateTime.add(now, -120, :second)))
    insert(long_trace(DateTime.add(now, -180, :second)))
    insert(deep_trace(DateTime.add(now, -240, :second)))
    datasets()

    case seeded do
      {:ok, 0} ->
        # Spread over the week, newest first; the first eight inside the last hour.
        spans =
          Enum.flat_map(0..119, fn i ->
            seconds = if i < 8, do: i * 420, else: div(i * 7 * 86_400, 120)
            trace(i, DateTime.add(now, -seconds, :second))
          end)

        insert(spans)

      _ ->
        :ok
    end
  end

  @agent_trace_id "0af7651916cd43dd8448eb211c80319c"

  # Two datasets in "acme" (US-1.16): "printer-faults" holds a copy of the agent trace's
  # failed create_ticket span, "billing-questions" two hand-written examples. A dataset
  # that already exists is left as it is, so a reboot adds nothing.
  defp datasets do
    with {:ok, faults} <-
           Cupel.Datasets.create_dataset(%{
             scope: "acme",
             name: "printer-faults",
             description: "Support requests where a tool call failed"
           }) do
      {:ok, _, _} =
        Cupel.Datasets.copy_span_to_dataset(faults.id, @agent_trace_id, "a000000000000004")
    end

    with {:ok, billing} <-
           Cupel.Datasets.create_dataset(%{
             scope: "acme",
             name: "billing-questions",
             description: "Invoice questions and the answers support gave"
           }) do
      for {question, answer} <- [
            {"Why was I charged twice in March?", "The second charge is a pending hold."},
            {"Can I get a copy of invoice INV-2207?", "Invoice INV-2207 is attached."}
          ] do
        {:ok, _} =
          Cupel.Datasets.add_example(billing, %{
            input: %{"role" => "user", "content" => question},
            expected: %{"role" => "assistant", "content" => answer}
          })
      end
    end

    IO.puts("Cupel demo: seeded datasets")
  end

  # An agent root; two llm calls with system, user and assistant messages; a tool call
  # with its arguments and result; and a tool call that failed.
  defp agent_trace(t0) do
    at = fn ms -> DateTime.add(t0, ms, :millisecond) end

    base = %{
      trace_id: @agent_trace_id,
      parent_span_id: "a000000000000001",
      scope: "acme",
      model: nil,
      provider: nil,
      input: nil,
      output: nil,
      input_tokens: nil,
      output_tokens: nil,
      cost: nil,
      status: :ok,
      error: nil,
      attributes: %{}
    }

    system = %{
      "role" => "system",
      "content" => "You are a support agent. Open a ticket when the customer reports a fault."
    }

    question = %{
      "role" => "user",
      "content" => "My office printer shows error E-104 and will not print. Order #8841."
    }

    [
      Map.merge(base, %{
        parent_span_id: nil,
        span_id: "a000000000000001",
        kind: :agent,
        name: "support-agent",
        input: question,
        output: %{"role" => "assistant", "content" => "Ticket T-5521 is open."},
        started_at: t0,
        duration_us: 4_812_000
      }),
      Map.merge(base, %{
        span_id: "a000000000000002",
        kind: :llm,
        name: "chat claude-sonnet-4-5",
        model: "claude-sonnet-4-5",
        provider: "anthropic",
        input: [system, question],
        output: %{
          "role" => "assistant",
          "content" => "I will open a ticket for the printer fault E-104 on order #8841."
        },
        input_tokens: 1_210,
        output_tokens: 312,
        cache_read_tokens: 4_096,
        cost: Decimal.new("0.0095388"),
        started_at: at.(4),
        duration_us: 1_934_000
      }),
      Map.merge(base, %{
        span_id: "a000000000000003",
        kind: :tool,
        name: "lookup_order",
        input: %{"order_id" => "8841"},
        output: %{"order_id" => "8841", "product" => "LaserJet 400", "warranty" => true},
        started_at: at.(1_950),
        duration_us: 48_000
      }),
      Map.merge(base, %{
        span_id: "a000000000000004",
        kind: :tool,
        name: "create_ticket",
        status: :error,
        error: "timeout calling create_ticket after 5000 ms",
        input: %{"title" => "Printer error E-104", "order_id" => "8841", "priority" => "high"},
        started_at: at.(2_010),
        duration_us: 5_000_000
      }),
      Map.merge(base, %{
        span_id: "a000000000000005",
        kind: :llm,
        name: "chat claude-sonnet-4-5",
        model: "claude-sonnet-4-5",
        provider: "anthropic",
        input: [
          system,
          question,
          %{"role" => "assistant", "content" => "Opening the ticket now."},
          %{"role" => "user", "content" => "The create_ticket tool timed out. Retry once."}
        ],
        output: %{"role" => "assistant", "content" => "Ticket T-5521 is open."},
        input_tokens: 1_402,
        output_tokens: 41,
        cost: Decimal.new("0.004821"),
        started_at: at.(2_020),
        duration_us: 2_640_000
      })
    ]
  end

  @long_trace_id "0af7651916cd43dd8448eb211c80319d"

  # A root with 20 tool calls, the first one failed: at 390x844 its tree is taller than
  # the viewport, so the panel below it starts out of view (the AC-1.12.8 scroll check).
  defp long_trace(t0) do
    root = %{
      trace_id: @long_trace_id,
      parent_span_id: nil,
      span_id: "b000000000000000",
      scope: "acme",
      kind: :agent,
      name: "batch-agent",
      started_at: t0,
      duration_us: 2_100_000,
      model: nil,
      provider: nil,
      input: nil,
      output: nil,
      input_tokens: nil,
      output_tokens: nil,
      cost: nil,
      status: :ok,
      error: nil,
      attributes: %{}
    }

    steps =
      for i <- 1..20 do
        failed? = i == 1

        %{
          root
          | parent_span_id: "b000000000000000",
            span_id: "b0000000000000" <> String.pad_leading(Integer.to_string(i), 2, "0"),
            kind: :tool,
            name: "step_#{i}",
            started_at: DateTime.add(t0, i * 100, :millisecond),
            duration_us: 90_000,
            status: if(failed?, do: :error, else: :ok),
            error: if(failed?, do: "step_1 failed: upstream returned 502")
        }
      end

    [root | steps]
  end

  @deep_trace_id "d0000000000000000000000000000001"

  # One llm span whose input nests 60 lists deep (hardening #11 item 17): past the span
  # panel's depth of 32, so it shows compact JSON with the note, never a pretty-print.
  defp deep_trace(t0) do
    nested = Enum.reduce(1..60, "bottom", fn _, acc -> [acc] end)

    [
      %{
        trace_id: @deep_trace_id,
        parent_span_id: nil,
        span_id: "d000000000000000",
        scope: "acme",
        kind: :llm,
        name: "deeply-nested-input",
        started_at: t0,
        duration_us: 120_000,
        model: "gpt-4o-mini",
        provider: "openai",
        input: %{"messages" => nested},
        output: %{"role" => "assistant", "content" => "ok"},
        input_tokens: 12,
        output_tokens: 1,
        cost: nil,
        status: :ok,
        error: nil,
        attributes: %{}
      }
    ]
  end

  defp insert(spans) do
    {:ok, %{inserted: n}} = Cupel.Store.insert_all(spans)
    IO.puts("Cupel demo: seeded #{n} spans")
  end

  defp trace(i, started_at) do
    trace_id = id(16)
    root_id = id(8)
    {model, provider, in_price, out_price} = Enum.at(@models, rem(i, 2))
    input_tokens = 400 + rem(i * 137, 2_600)
    output_tokens = 60 + rem(i * 53, 900)

    cost =
      Decimal.add(
        Decimal.mult(Decimal.new(in_price), input_tokens),
        Decimal.mult(Decimal.new(out_price), output_tokens)
      )

    llm_us = 300_000 + rem(i * 7_919, 2_400_000)
    tool_us = 2_000 + rem(i * 311, 90_000)
    error? = rem(i, 10) == 7

    base = %{
      trace_id: trace_id,
      scope: if(rem(i, 3) == 2, do: "globex", else: "acme"),
      model: nil,
      provider: nil,
      input: nil,
      output: nil,
      input_tokens: nil,
      output_tokens: nil,
      cost: nil,
      status: :ok,
      error: nil,
      attributes: %{}
    }

    [
      Map.merge(base, %{
        span_id: root_id,
        parent_span_id: nil,
        kind: :agent,
        name: Enum.at(@names, rem(i, length(@names))),
        started_at: started_at,
        duration_us: llm_us + tool_us + 1_500
      }),
      Map.merge(base, %{
        span_id: id(8),
        parent_span_id: root_id,
        scope: nil,
        kind: :llm,
        name: "chat #{model}",
        model: model,
        provider: provider,
        input: [%{"role" => "user", "content" => "Customer #{i} asks about their invoice."}],
        output: %{"role" => "assistant", "content" => "Here is what I found for customer #{i}."},
        input_tokens: input_tokens,
        output_tokens: output_tokens,
        cost: cost,
        started_at: DateTime.add(started_at, 1, :millisecond),
        duration_us: llm_us
      }),
      Map.merge(base, %{
        span_id: id(8),
        parent_span_id: root_id,
        scope: nil,
        kind: :tool,
        name: "create_ticket",
        status: if(error?, do: :error, else: :ok),
        error: if(error?, do: "ticket service returned 503"),
        started_at: DateTime.add(started_at, div(llm_us, 1000) + 2, :millisecond),
        duration_us: tool_us
      })
    ]
  end

  defp id(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
end

defmodule DemoWeb.Redirect do
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    conn
    |> Phoenix.Controller.redirect(to: Keyword.fetch!(opts, :to))
    |> Plug.Conn.halt()
  end
end

# A resolver for /cupel-readonly (hardening #11 item 22): every viewer sees every scope
# and may change nothing, so the dashboard shows its read-only state.
defmodule DemoWeb.ReadOnlyResolver do
  @behaviour Cupel.Resolver

  @impl true
  def user(_conn), do: :demo_viewer

  @impl true
  def can_view?(_user), do: true

  @impl true
  def scopes(_user), do: :all

  @impl true
  def can_edit?(_user), do: false
end

defmodule DemoWeb.Router do
  use Phoenix.Router

  import Cupel.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :fetch_session
    plug :fetch_live_flash
    plug :protect_from_forgery
  end

  # The MCP endpoint takes JSON POSTs, so it sits outside the browser pipeline's CSRF check.
  # Connect Claude Code: claude mcp add --transport http cupel http://127.0.0.1:4040/cupel/mcp
  scope "/" do
    cupel_mcp "/cupel/mcp", allow_dev: true
  end

  scope "/" do
    pipe_through :browser

    cupel_dashboard "/cupel", allow_dev: true
    cupel_dashboard "/cupel-locked", as: :cupel_locked
    cupel_dashboard "/cupel-readonly", resolver: DemoWeb.ReadOnlyResolver, as: :cupel_readonly
  end

  get "/", DemoWeb.Redirect, to: "/cupel"
end

defmodule DemoWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :cupel

  @session_options [store: :cookie, key: "_cupel_demo_key", signing_salt: "cupel-demo"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]
  plug Plug.Session, @session_options
  plug DemoWeb.Router
end

repo_config = Demo.Repo.config()

case Ecto.Adapters.Postgres.storage_up(repo_config) do
  :ok -> :ok
  {:error, :already_up} -> :ok
  {:error, reason} -> raise "could not create the demo database: #{inspect(reason)}"
end

Task.async(fn ->
  children = [
    Demo.Repo,
    {Phoenix.PubSub, name: Demo.PubSub},
    {Cupel, repo: Demo.Repo},
    DemoWeb.Endpoint
  ]

  {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)

  # Install Cupel's tables (idempotent), then seed.
  Ecto.Migrator.up(Demo.Repo, 20_261_112_000_000, Demo.Migration, log: false)
  Ecto.Migrator.up(Demo.Repo, 20_261_112_000_001, Demo.MigrationV2, log: false)
  Ecto.Migrator.up(Demo.Repo, 20_261_112_000_002, Demo.MigrationV3, log: false)
  Ecto.Migrator.up(Demo.Repo, 20_261_223_000_000, Demo.MigrationV4, log: false)
  seed = System.get_env("CUPEL_DEMO_SEED", "week")
  Demo.Seed.run(seed)
  # CUPEL_DEMO_SEED=none seeds nothing, the eval dataset included, so a fresh database
  # shows every empty state.
  if seed != "none", do: Demo.EvalSeed.run()

  # CUPEL_DEMO_EVAL="<module> [--name N]": run that eval as mix cupel.eval would, then
  # exit (US-1.14).
  if eval = System.get_env("CUPEL_DEMO_EVAL") do
    code = Cupel.Evals.CLI.run(String.split(eval), config: Cupel.Config.get(), shell: Mix.shell())
    System.stop(code)
    Process.sleep(:infinity)
  end

  IO.puts("Cupel demo: http://localhost:#{port}/cupel")
  Process.sleep(:infinity)
end)
|> Task.await(:infinity)
