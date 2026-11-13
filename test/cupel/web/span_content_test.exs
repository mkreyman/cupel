defmodule Cupel.Web.SpanContentTest do
  use ExUnit.Case, async: true

  alias Cupel.Web.SpanContent

  # TC-1.12.6 (AC-1.12.9): the cut never splits a character.
  test "a cut lands on a UTF-8 boundary" do
    # "é" is two bytes; one starts at byte 102_399 and straddles the limit.
    text = String.duplicate("a", 102_399) <> "é" <> String.duplicate("b", 10)

    %{blocks: [{:pre, shown}], note: note} = SpanContent.build(text)

    assert String.valid?(shown)
    assert byte_size(shown) == 102_399
    assert note == %{shown_kb: 100, total_kb: 100}
  end

  # TC-1.12.6 (AC-1.12.9): the limit is per field, across all of its messages.
  test "messages share one field budget" do
    long = String.duplicate("x", 60_000)

    messages = [
      %{"role" => "user", "content" => long},
      %{"role" => "assistant", "content" => long},
      %{"role" => "user", "content" => "dropped"}
    ]

    %{blocks: blocks, note: note} = SpanContent.build(messages)

    shown =
      for {:message, _role, pieces} <- blocks, {_, text} <- pieces, reduce: 0 do
        acc -> acc + byte_size(text)
      end

    assert shown == 102_400
    assert length(blocks) == 2
    assert note == %{shown_kb: 100, total_kb: 117}
  end

  # AC-1.12.4
  test "what counts as a message" do
    assert %{blocks: [{:message, "user", [{:text, "hi"}]}]} =
             SpanContent.build(%{"role" => "user", "content" => "hi"})

    # Content that is not a string shows as JSON.
    assert %{blocks: [{:message, "user", [{:json, json}]}]} =
             SpanContent.build(%{"role" => "user", "content" => [%{"type" => "text"}]})

    assert json == Jason.encode!([%{"type" => "text"}], pretty: true)

    # A list with one non-message is a value, not messages.
    value = [%{"role" => "user", "content" => "hi"}, %{"x" => 1}]
    assert %{blocks: [{:pre, pre}]} = SpanContent.build(value)
    assert pre == Jason.encode!(value, pretty: true)

    assert %{blocks: [{:pre, "plain text"}], note: nil} = SpanContent.build("plain text")
    assert SpanContent.build(nil) == nil
  end

  # AC-1.12.9: a marker always carries its note, even with a short head.
  test "a writer marker shows its head and its size" do
    marker = %{"cupel.truncated" => true, "bytes" => 70_000, "head" => "start"}

    assert SpanContent.build(marker) == %{
             blocks: [{:pre, "start"}],
             note: %{shown_kb: 0, total_kb: 68}
           }
  end

  # G28 (AC-1.12.9, AC-1.18.6): the writer's marker for a struct or tuple has no "head";
  # the panel shows only the size it recorded, never the marker's own JSON.
  test "a headless writer marker shows only its size" do
    marker = %{"cupel.truncated" => true, "bytes" => 70_000}

    assert SpanContent.build(marker) == %{blocks: [], note: %{size_kb: 68}}
  end

  # G28: a map that merely looks like a marker but has no integer size is a plain value.
  test "a marker without a size is shown as a value" do
    value = %{"cupel.truncated" => true, "bytes" => "many"}

    assert %{blocks: [{:pre, pre}], note: nil} = SpanContent.build(value)
    assert pre == Jason.encode!(value, pretty: true)
  end
end
