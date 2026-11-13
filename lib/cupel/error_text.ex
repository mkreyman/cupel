defmodule Cupel.ErrorText do
  @moduledoc false
  # The error text and stack trace Cupel stores for a failed span (hardening #11 item 2).
  #
  # `Exception.format_stacktrace/1` prints a frame's argument list when the frame carries one
  # (FunctionClauseError, UndefinedFunctionError, a BIF), and `Exception.format_banner/3`
  # quotes the term a MatchError, CaseClauseError, KeyError and the like failed on. Either
  # can put the value the code was handling (a patient record, an SSN) into storage, past a
  # DropKeys-only redactor. So frames keep their arity only, and a value-quoting error shows
  # the term's shape: atoms as they are, every other leaf as its type (`<binary>`,
  # `<integer>`, ...), bounded in depth, length and bytes. A message the exception carries
  # itself (`raise "..."`, a host exception's message/1) is the host's own text and is kept,
  # cut to 1 KB. Nothing here raises.

  alias Cupel.Redactor.Pipeline

  @max_bytes 1_024
  @max_depth 4
  @max_items 10

  @doc false
  @spec banner(:error | :exit | :throw, term(), Exception.stacktrace()) :: String.t()
  def banner(:error, reason, stacktrace) do
    exception = normalize(reason, stacktrace)
    "** (#{inspect(exception.__struct__)}) " <> bound(message(exception))
  end

  def banner(:throw, value, _stacktrace), do: "** (throw) " <> bound(shape(value))
  def banner(:exit, reason, _stacktrace), do: "** (exit) " <> bound(exit_text(reason))

  @doc false
  # The banner's text without its `** (Kind) ` prefix: an exception's message (shaped for
  # the value-quoting built-ins), or the shape of a thrown value or an exit reason. What an
  # eval result or a scorer error stores.
  @spec message(:error | :exit | :throw, term(), Exception.stacktrace()) :: String.t()
  def message(:error, reason, stacktrace), do: bound(message(normalize(reason, stacktrace)))
  def message(:throw, value, _stacktrace), do: shape(value)
  def message(:exit, reason, _stacktrace), do: bound(exit_text(reason))

  @doc false
  # The reason of an `{:error, reason}` a task or scorer returned: a string is its author's
  # own message and is kept (cut to 1 KB), like an exception's message; any other term is
  # shaped.
  @spec reason(term()) :: String.t()
  def reason(text) when is_binary(text), do: bound(text)
  def reason(term), do: shape(term)

  @doc false
  @spec stacktrace(Exception.stacktrace()) :: String.t()
  def stacktrace(stacktrace) when is_list(stacktrace) do
    frames = Enum.map(stacktrace, &arity_only/1)

    try do
      Exception.format_stacktrace(frames)
    rescue
      _ -> inspect(frames, limit: 50, printable_limit: @max_bytes)
    end
  end

  def stacktrace(_other), do: ""

  defp arity_only({module, fun, args, location}) when is_list(args),
    do: {module, fun, length(args), location}

  defp arity_only({fun, args, location}) when is_list(args), do: {fun, length(args), location}
  defp arity_only(frame), do: frame

  defp normalize(reason, stacktrace) do
    Exception.normalize(:error, reason, stacktrace)
  rescue
    _ -> %ErlangError{original: reason}
  end

  # Built-in exceptions whose message quotes the value they failed on.
  defp message(%MatchError{term: term}), do: "no match of right hand side value: " <> shape(term)
  defp message(%CaseClauseError{term: term}), do: "no case clause matching: " <> shape(term)
  defp message(%WithClauseError{term: term}), do: "no with clause matching: " <> shape(term)
  defp message(%TryClauseError{term: term}), do: "no try clause matching: " <> shape(term)
  defp message(%BadMapError{term: term}), do: "expected a map, got: " <> shape(term)
  defp message(%BadFunctionError{term: term}), do: "expected a function, got: " <> shape(term)

  defp message(%BadBooleanError{term: term, operator: operator}),
    do: "expected a boolean on left-side of #{inspect(to_string(operator))}, got: " <> shape(term)

  defp message(%BadArityError{function: function, args: args}) when is_function(function),
    do: "#{shape(function)} with arity #{arity(function)} called with #{length(args)} argument(s)"

  defp message(%KeyError{message: nil, key: key}), do: "key #{shape(key)} not found"

  defp message(%Protocol.UndefinedError{protocol: protocol, value: value}),
    do: "protocol #{inspect(protocol)} not implemented for " <> shape(value)

  defp message(%ErlangError{original: original}), do: "Erlang error: " <> shape(original)

  defp message(%module{} = exception) do
    case module.message(exception) do
      text when is_binary(text) -> text
      _ -> "(message/1 failed)"
    end
  rescue
    _ -> "(message/1 failed)"
  catch
    _, _ -> "(message/1 failed)"
  end

  defp arity(function), do: function |> Function.info(:arity) |> elem(1)

  # GenServer.call/3 and friends exit with `{reason, {module, function, args}}`; the args
  # hold the message sent, so only the call's name and arity are kept.
  defp exit_text({reason, {module, function, args}})
       when is_atom(module) and is_atom(function) and is_list(args) do
    "exited in: #{inspect(module)}.#{function}/#{length(args)} with reason " <> shape(reason)
  end

  defp exit_text(reason), do: shape(reason)

  defp bound(text), do: Pipeline.text(text, @max_bytes)

  @doc false
  @spec shape(term()) :: String.t()
  def shape(term), do: term |> shape(0) |> IO.iodata_to_binary() |> bound()

  defp shape(_term, depth) when depth > @max_depth, do: "…"
  defp shape(atom, _depth) when is_atom(atom), do: inspect(atom)
  defp shape(binary, _depth) when is_binary(binary), do: "<binary>"
  defp shape(bits, _depth) when is_bitstring(bits), do: "<bitstring>"
  defp shape(integer, _depth) when is_integer(integer), do: "<integer>"
  defp shape(float, _depth) when is_float(float), do: "<float>"
  defp shape(pid, _depth) when is_pid(pid), do: "<pid>"
  defp shape(port, _depth) when is_port(port), do: "<port>"
  defp shape(ref, _depth) when is_reference(ref), do: "<reference>"
  defp shape(fun, _depth) when is_function(fun), do: "<function>"
  defp shape(%module{}, _depth) when is_atom(module), do: ["%", inspect(module), "{…}"]

  defp shape(map, depth) when is_map(map) do
    pairs = map |> Enum.take(@max_items + 1) |> Enum.map(&pair(&1, depth + 1))
    ["%{", items(pairs, map_size(map)), "}"]
  end

  defp shape(tuple, depth) when is_tuple(tuple) do
    elements = tuple |> Tuple.to_list() |> Enum.take(@max_items + 1)
    ["{", items(Enum.map(elements, &shape(&1, depth + 1)), tuple_size(tuple)), "}"]
  end

  defp shape(list, depth) when is_list(list), do: ["[", list_items(list, depth + 1, 0), "]"]

  defp pair({key, value}, depth) when is_atom(key),
    do: [inspect(key), " => ", shape(value, depth)]

  defp pair({key, value}, depth), do: [shape(key, depth), " => ", shape(value, depth)]

  defp items(shaped, total) when total > @max_items,
    do: Enum.intersperse(Enum.take(shaped, @max_items) ++ ["…"], ", ")

  defp items(shaped, _total), do: Enum.intersperse(shaped, ", ")

  # By hand: a list may be improper, and a long one stops at @max_items.
  defp list_items([], _depth, _count), do: []
  defp list_items([_ | _], _depth, @max_items), do: ["…"]
  defp list_items([head], depth, _count), do: [shape(head, depth)]

  defp list_items([head | [_ | _] = tail], depth, count),
    do: [shape(head, depth), ", " | list_items(tail, depth, count + 1)]

  defp list_items([head | tail], depth, _count),
    do: [shape(head, depth), " | ", shape(tail, depth)]
end
