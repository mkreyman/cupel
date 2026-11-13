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
