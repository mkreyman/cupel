defmodule Cupel.Redactor.HashContentTest do
  use ExUnit.Case, async: true

  import Cupel.Fixtures, only: [span: 1]

  alias Cupel.Redactor.HashContent

  defp sha(text), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  defp hmac(salt, text),
    do: "sha256:" <> Base.encode16(:crypto.mac(:hmac, :sha256, salt, text), case: :lower)

  defp messages_span do
    span(%{
      input: [
        %{"role" => "user", "content" => "hello"},
        %{"role" => "user", "content" => [%{"type" => "text", "text" => "hello"}]},
        %{"role" => "user", "parts" => [%{"type" => "text", "content" => "hello"}]}
      ],
      output: "hello"
    })
  end

  # TC-1.4.5 (AC-1.4.7)
  test "hashes chat content, content parts, OpenTelemetry parts and a binary output" do
    redacted = HashContent.redact(messages_span(), [])
    h = sha("hello")

    assert redacted.input == [
             %{"role" => "user", "content" => h},
             %{"role" => "user", "content" => [%{"type" => "text", "text" => h}]},
             %{"role" => "user", "parts" => [%{"type" => "text", "content" => h}]}
           ]

    assert redacted.output == h
    assert h =~ ~r/^sha256:[0-9a-f]{64}$/
  end

  # TC-1.4.5 (AC-1.4.7)
  test "with a salt uses HMAC-SHA256, deterministically" do
    span = messages_span()
    redacted = HashContent.redact(span, salt: "s1")
    h = hmac("s1", "hello")

    assert [%{"content" => ^h}, %{"content" => [%{"text" => ^h}]}, %{"parts" => [part]}] =
             redacted.input

    assert part == %{"type" => "text", "content" => h}
    assert redacted.output == h
    assert h != sha("hello")
    assert HashContent.redact(span, salt: "s1") == redacted
    assert HashContent.redact(span, salt: "s2").output != h
  end

  # TC-1.4.5 (AC-1.4.7): every value of an OpenTelemetry part but "type", any shape
  test "hashes every non-type value of a part, JSON-encoding non-strings" do
    args = %{"city" => "Paris"}

    span =
      span(%{
        output: [
          %{
            "role" => "assistant",
            "parts" => [
              %{"type" => "tool_call", "id" => "c1", "name" => "weather", "arguments" => args},
              %{type: "tool_call_response", response: "sunny", id: "c1"}
            ]
          }
        ]
      })

    [%{"parts" => [call, reply], "role" => "assistant"}] = HashContent.redact(span, []).output

    assert call == %{
             "type" => "tool_call",
             "id" => sha("c1"),
             "name" => sha("weather"),
             "arguments" => sha(Jason.encode!(args))
           }

    assert reply == %{type: "tool_call_response", response: sha("sunny"), id: sha("c1")}
  end

  # TC-1.4.5 (AC-1.4.7): atom keys, a single message map, and what is not message content
  test "handles atom keys and a single message map, and leaves other fields alone" do
    span =
      span(%{
        input: %{
          role: :user,
          content: [%{type: "image_url", url: "u"}, %{type: "text", text: "a"}]
        },
        output: %{"role" => "assistant", "content" => nil},
        name: "kept",
        model: "kept"
      })

    redacted = HashContent.redact(span, [])

    assert redacted.input == %{
             role: :user,
             content: [%{type: "image_url", url: sha("u")}, %{type: "text", text: sha("a")}]
           }

    assert redacted.output == %{"role" => "assistant", "content" => nil}
    assert Map.take(redacted, [:name, :model]) == Map.take(span, [:name, :model])
  end

  # G1: the error text and every attribute outside the allowlist are content too.
  test "hashes the error and every attribute string but the allowlisted keys" do
    span =
      span(%{
        error: "** (RuntimeError) patient 123-45-6789",
        attributes: %{
          "exception.stacktrace" => "Lookup.by_ssn(\"123-45-6789\")",
          "note" => %{"text" => "SSN 123-45-6789", "n" => 3, "tags" => ["a"]},
          :atom_key => "free text",
          "gen_ai.request.model" => "gpt-5",
          "gen_ai.response.model" => "gpt-5-2026",
          "gen_ai.provider.name" => "openai",
          "gen_ai.system" => "openai",
          "gen_ai.operation.name" => "chat",
          "gen_ai.response.id" => "resp_1",
          "gen_ai.response.finish_reasons" => ["stop"],
          "gen_ai.usage.input_tokens" => 3,
          "llm.model_name" => "m",
          "openinference.span.kind" => "LLM",
          "http.response.status_code" => 200,
          "error.type" => "timeout",
          "finish_reason" => "stop",
          "stop_reason" => "end_turn",
          "request_id" => "req_1",
          "cupel.remote_parent_span_id" => "00f067aa0ba902b7",
          "temperature" => 0.2
        }
      })

    redacted = HashContent.redact(span, salt: "s")
    h = &hmac("s", &1)

    assert redacted.error == h.("** (RuntimeError) patient 123-45-6789")
    assert redacted.attributes["exception.stacktrace"] == h.("Lookup.by_ssn(\"123-45-6789\")")

    assert redacted.attributes["note"] == %{
             "text" => h.("SSN 123-45-6789"),
             "n" => 3,
             "tags" => [h.("a")]
           }

    assert redacted.attributes[:atom_key] == h.("free text")

    kept =
      Map.drop(span.attributes, ["exception.stacktrace", "note", :atom_key])

    assert Map.drop(redacted.attributes, ["exception.stacktrace", "note", :atom_key]) == kept
    refute inspect(redacted) =~ "123-45-6789"
  end

  # G1: an atom key named like an allowlisted one is kept too; a nil error stays nil.
  test "matches allowlisted keys as strings, and leaves a nil error and empty attributes" do
    span = span(%{error: nil, attributes: %{request_id: "r1", other: "x"}})
    redacted = HashContent.redact(span, [])
    assert redacted.error == nil
    assert redacted.attributes == %{request_id: "r1", other: sha("x")}
    assert HashContent.redact(span(%{attributes: %{}}), []).attributes == %{}
  end

  # TC-1.4.5 (AC-1.4.7): fail closed, no string leaf of input or output is stored in clear
  test "hashes bare strings in a list" do
    span = span(%{input: ["hi", ["nested"], 3, nil], output: ["bye"]})
    redacted = HashContent.redact(span, [])

    assert redacted.input == [sha("hi"), [sha("nested")], 3, nil]
    assert redacted.output == [sha("bye")]
  end

  # TC-1.4.5 (AC-1.4.7)
  test "hashes through a wrapper map, keeping the role and type of the messages inside" do
    span =
      span(%{
        input: %{
          "model" => "gpt-x",
          "temperature" => 0.2,
          "messages" => [
            %{"role" => "system", "content" => "be brief"},
            %{"role" => "user", "parts" => [%{"type" => "text", "content" => "hi"}]}
          ]
        }
      })

    assert HashContent.redact(span, []).input == %{
             "model" => sha("gpt-x"),
             "temperature" => 0.2,
             "messages" => [
               %{"role" => "system", "content" => sha("be brief")},
               %{"role" => "user", "parts" => [%{"type" => "text", "content" => sha("hi")}]}
             ]
           }
  end

  # TC-1.4.5 (AC-1.4.7)
  test "hashes every string leaf of a map that is not a message, and a message's other keys" do
    span =
      span(%{
        output: %{"result" => %{"ticket" => "T-1", "notes" => ["patient Jane"]}, "ok" => true},
        input: [
          %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [%{"id" => "c1", "function" => %{"arguments" => "{\"q\":1}"}}]
          }
        ]
      })

    redacted = HashContent.redact(span, salt: "s")
    h = &hmac("s", &1)

    assert redacted.output == %{
             "result" => %{"ticket" => h.("T-1"), "notes" => [h.("patient Jane")]},
             "ok" => true
           }

    assert redacted.input == [
             %{
               "role" => "assistant",
               "content" => nil,
               "tool_calls" => [
                 %{"id" => h.("c1"), "function" => %{"arguments" => h.("{\"q\":1}")}}
               ]
             }
           ]
  end

  defmodule Note do
    @moduledoc false
    defstruct [:text, :role, :tags]
  end

  # TC-1.4.5 (AC-1.4.7): a struct is no hiding place for text; time and money values stay
  test "hashes the strings inside a struct and keeps time and decimal values" do
    at = ~U[2026-01-01 00:00:00Z]

    kept = [
      at,
      ~N[2026-01-01 00:00:00],
      ~D[2026-01-01],
      ~T[12:00:00],
      Decimal.new("1.50")
    ]

    span =
      span(%{
        input: [%Note{text: "patient Jane", role: "user", tags: ["a", 1]} | kept],
        output: %{"note" => %Note{text: "x", tags: [%Note{text: "y"}]}, "at" => at}
      })

    redacted = HashContent.redact(span, [])

    # A struct is hashed like a map that is not a message, even with a :role field.
    assert redacted.input == [
             %{text: sha("patient Jane"), role: sha("user"), tags: [sha("a"), 1]} | kept
           ]

    assert redacted.output == %{
             "note" => %{
               text: sha("x"),
               role: nil,
               tags: [%{text: sha("y"), role: nil, tags: nil}]
             },
             "at" => at
           }
  end

  test "nil input and output stay nil" do
    span = span(%{input: nil, output: nil})
    assert HashContent.redact(span, []) == span
  end
end
