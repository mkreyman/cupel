defmodule Cupel.Redactor.MaskTest do
  use ExUnit.Case, async: true

  import Cupel.Fixtures, only: [span: 1]

  alias Cupel.Redactor
  alias Cupel.Redactor.Mask

  @ssn ~r/[0-9]{3}-[0-9]{2}-[0-9]{4}/

  # TC-1.4.4 (AC-1.4.6)
  test "replaces matches in nested strings and the error text, keys and non-strings unchanged" do
    span =
      span(%{
        input: [%{"content" => "SSN 123-45-6789"}],
        output: "your 123-45-6789 and 987-65-4321",
        attributes: %{"123-45-6789" => %{"deep" => ["123-45-6789", 1_234_567_890]}},
        error: "failed for 123-45-6789",
        input_tokens: 12
      })

    redacted = Mask.redact(span, patterns: [@ssn])

    assert redacted.input == [%{"content" => "SSN [REDACTED]"}]
    assert redacted.output == "your [REDACTED] and [REDACTED]"
    assert redacted.attributes == %{"123-45-6789" => %{"deep" => ["[REDACTED]", 1_234_567_890]}}
    assert redacted.error == "failed for [REDACTED]"
    assert redacted.input_tokens == 12
  end

  # TC-1.4.4 (AC-1.4.6)
  test "uses opts[:replacement] and applies every pattern" do
    span = span(%{input: [%{"content" => "SSN 123-45-6789"}], error: nil, name: "SSN"})

    redacted = Mask.redact(span, patterns: [~r/SSN/], replacement: "***")
    assert redacted.input == [%{"content" => "*** 123-45-6789"}]
    assert redacted.error == nil
    assert redacted.name == "SSN"

    assert Mask.redact(span, patterns: [~r/SSN/, @ssn]).input == [
             %{"content" => "[REDACTED] [REDACTED]"}
           ]
  end

  test "with no patterns the span is unchanged" do
    span = span(%{input: "123-45-6789"})
    assert Mask.redact(span, []) == span
  end

  # Hardening #11 item 1: PCRE's match limit must fail the span closed, not store it unmasked.
  describe "a pattern that hits the PCRE match limit" do
    @hostile String.duplicate("a", 40) <> "! patient ssn 123-45-6789"
    @catastrophic ~r/\d{3}-\d{2}-\d{4}|(a|aa)+b/

    test "Mask.redact/2 raises instead of returning the text unmasked" do
      assert_raise Mask.MatchLimitError, ~r/match_limit/, fn ->
        Mask.redact(span(%{input: @hostile}), patterns: [@catastrophic])
      end
    end

    test "Redactor.run/2 fails closed, with no span map returned" do
      assert {:error, {Mask, %Mask.MatchLimitError{}}} =
               Redactor.run(
                 span(%{output: [%{"content" => @hostile}]}),
                 [{Mask, patterns: [@ssn, @catastrophic]}]
               )
    end

    test "a string the pattern does not match, or matches cleanly, is still masked" do
      assert Mask.redact(span(%{input: "aab ssn 123-45-6789"}), patterns: [@catastrophic]).input ==
               "[REDACTED] ssn [REDACTED]"

      assert Mask.redact(span(%{input: "nothing here"}), patterns: [@catastrophic]).input ==
               "nothing here"
    end

    # Exported regexes (the E modifier) exist from Elixir 1.19; Cupel's floor is 1.17.
    if Version.match?(System.version(), ">= 1.19.0") do
      test "an exported regex is checked too" do
        exported = Regex.compile!("\\d{3}-\\d{2}-\\d{4}|(a|aa)+b", [:export])

        assert_raise Mask.MatchLimitError, fn ->
          Mask.redact(span(%{input: @hostile}), patterns: [exported])
        end

        assert Mask.redact(span(%{input: "ssn 123-45-6789"}), patterns: [exported]).input ==
                 "ssn [REDACTED]"
      end
    end
  end

  # Definition of done: the iex example.
  test "through Redactor.run/2" do
    span = span(%{input: [%{"content" => "SSN 123-45-6789"}]})

    assert {:ok, %{input: [%{"content" => "SSN [REDACTED]"}]}} =
             Redactor.run(span, [{Mask, patterns: [@ssn]}])
  end
end
