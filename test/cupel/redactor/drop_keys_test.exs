defmodule Cupel.Redactor.DropKeysTest do
  use ExUnit.Case, async: true

  import Cupel.Fixtures, only: [span: 1]

  alias Cupel.Redactor.DropKeys

  # TC-1.4.3 (AC-1.4.5)
  test "removes the keys at any depth of input, output and attributes, in maps and lists" do
    span =
      span(%{
        input: [%{"role" => "user", "content" => "x", "api_key" => "k"}],
        output: %{"choices" => [%{"message" => %{"ssn" => "1", "content" => "y"}}]},
        attributes: %{"http" => %{"api_key" => "k"}, :ssn => "1", "kept" => [[%{api_key: 1}]]}
      })

    redacted = DropKeys.redact(span, keys: ["api_key", :ssn])

    assert redacted.input == [%{"role" => "user", "content" => "x"}]
    assert redacted.output == %{"choices" => [%{"message" => %{"content" => "y"}}]}
    assert redacted.attributes == %{"http" => %{}, "kept" => [[%{}]]}
  end

  # Hardening #11 item 3: keys inside JSON-encoded strings.
  describe "a string holding a JSON object or array" do
    test "OpenAI tool-call arguments lose the key" do
      args = ~s({"ssn": "123-45-6789", "name": "x"})

      span =
        span(%{
          output: %{
            "tool_calls" => [%{"function" => %{"name" => "lookup", "arguments" => args}}]
          }
        })

      [call] = DropKeys.redact(span, keys: ["ssn"]).output["tool_calls"]
      assert Jason.decode!(call["function"]["arguments"]) == %{"name" => "x"}
    end

    test "an exporter attribute string and a JSON array lose the key, at any depth" do
      params = ~s(  {"model": "m", "api_key": "sk-1", "nested": {"api_key": "sk-2"}})
      list = ~s([{"api_key": "sk-3"}, "plain", 1])
      inner = Jason.encode!(%{"wrapped" => Jason.encode!(%{"api_key" => "sk-4", "k" => 1})})

      span =
        span(%{
          attributes: %{"llm.invocation_parameters" => params, "list" => list},
          input: [inner]
        })

      redacted = DropKeys.redact(span, keys: ["api_key"])

      assert Jason.decode!(redacted.attributes["llm.invocation_parameters"]) ==
               %{"model" => "m", "nested" => %{}}

      assert Jason.decode!(redacted.attributes["list"]) == [%{}, "plain", 1]
      [wrapped] = redacted.input
      assert wrapped |> Jason.decode!() |> Map.fetch!("wrapped") |> Jason.decode!() == %{"k" => 1}
      refute inspect(redacted) =~ "sk-"
    end

    test "a key spelled with JSON escapes is still found" do
      span =
        span(%{
          input: [
            ~s({"\\u0061pi_key": "sk-1", "k": 1}),
            ~s({"a\\/b": "sk-2", "k": 1}),
            ~s({"": "sk-3", "k": 1})
          ]
        })

      assert DropKeys.redact(span, keys: ["api_key"]).input |> hd() |> Jason.decode!() ==
               %{"k" => 1}

      [_, slash, empty] = DropKeys.redact(span, keys: ["a/b", ""]).input
      assert Jason.decode!(slash) == %{"k" => 1}
      assert Jason.decode!(empty) == %{"k" => 1}
    end

    test "a string with no dropped key, or that is not JSON, is kept byte for byte" do
      kept = [
        ~s({ "model" :  "m" }),
        ~s({"api_key": broken),
        "api_key is a word here",
        ~s("api_key"),
        ~s([1, 2])
      ]

      span = span(%{input: kept})
      assert DropKeys.redact(span, keys: ["api_key"]).input == kept
    end
  end

  # TC-1.4.3 (AC-1.4.5): identity and accounting fields are never touched
  test "leaves every other field alone, and the span unchanged with no keys" do
    span =
      span(%{
        name: "api_key",
        model: "m",
        input_tokens: 3,
        error: "api_key missing",
        input: %{"keep" => "v"}
      })

    redacted = DropKeys.redact(span, keys: ["api_key", "keep_not"])
    assert redacted == span
    assert DropKeys.redact(span, []) == span
  end

  # TC-1.4.3 (AC-1.4.5): structs are values, not maps to walk
  test "does not walk into structs, and keeps non-string-able keys" do
    at = ~U[2026-01-01 00:00:00Z]
    span = span(%{attributes: %{"at" => at, {1, 2} => "tuple key", 7 => "int"}})

    assert DropKeys.redact(span, keys: ["7", "calendar"]).attributes == %{
             "at" => at,
             {1, 2} => "tuple key"
           }

    # A key with no string form in :keys matches nothing, not every unstringable key.
    assert DropKeys.redact(span, keys: [{3, 4}]) == span
  end
end
