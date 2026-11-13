defmodule Cupel.ErrorText do
  @moduledoc false
  # The error text and stack trace Cupel stores for a failed span (hardening #11 item 2).
  #
  # `Exception.format_stacktrace/1` prints a frame's argument list when the frame carries one
  # (FunctionClauseError, UndefinedFunctionError, a BIF), and an exception's message quotes
  # the data it failed on, whoever defines it: Elixir's MatchError, KeyError,
  # Enum.OutOfBoundsError, the ArgumentError built from an Erlang `{:badarg, term}`,
  # File.Error's path; Ecto.InvalidChangesetError's changeset (the record's fields),
  # Ecto.Query.CastError's value, Postgrex.Error's `Key (ssn)=(...) already exists`. Any of
  # them can put the value the code was handling into storage, past a DropKeys-only
  # redactor. So frames keep their arity only, and the text of an error is built as follows
  # (hardening #12 review 1: the rule fails closed, it does not list the exceptions that
  # quote):
  #
  #   * An exception's own text is kept, cut to 1 KB, only when the host app wrote it: it
  #     was raised as an exception (not an Erlang term Elixir translated) and the TOP stack
  #     frame's module belongs to the host app, the application of the instance's repo
  #     (`host_app/1`). Its text is then message/1, or, for one of Elixir's own exceptions,
  #     its `:message` field only (message/1 of a KeyError raised with a term still quotes).
  #   * Every other exception, a dependency's or Elixir's, is described from its fields,
  #     never its message: a term field shows the term's shape (atoms as they are, every
  #     other leaf as its type, `<binary>`, `<integer>`, ..., bounded in depth, length and
  #     bytes); a module, function and arity are named. An exception that holds only its
  #     defaults (`:badarg`, `:badarith`, CondClauseError) keeps its fixed message. The rest
  #     read "(message withheld, raised in M.f/a)" and the other fields' shape; an Erlang
  #     term reads as the term's shape.
  #   * With no host app (no repo given, or a repo in no loaded application) no text is kept.
  #
  # Nothing here raises.

  alias Cupel.Redactor.Pipeline

  @max_bytes 1_024
  @max_depth 4
  @max_items 10
  @elixir_apps [:elixir, :eex, :ex_unit, :iex, :logger, :mix]

  @doc false
  # The host app whose code may write an error's text: the application of the repo given
  # (a module, or a `Cupel.Config`), nil when it belongs to none.
  @spec host_app(Cupel.Config.t() | module() | nil) :: atom() | nil
  def host_app(%{repo: repo}), do: host_app(repo)

  def host_app(repo) when is_atom(repo) and not is_nil(repo) do
    case :application.get_application(repo) do
      {:ok, app} -> app
      :undefined -> nil
    end
  end

  def host_app(_other), do: nil

  @doc false
  @spec banner(:error | :exit | :throw, term(), Exception.stacktrace(), atom() | nil) ::
          String.t()
  def banner(kind, reason, stacktrace, host_app \\ nil)

  def banner(:error, reason, stacktrace, host_app) do
    exception = normalize(reason, stacktrace)

    "** (#{inspect(exception.__struct__)}) " <>
      bound(text(exception, reason, stacktrace, host_app))
  end

  def banner(:throw, value, _stacktrace, _host_app), do: "** (throw) " <> bound(shape(value))
  def banner(:exit, reason, _stacktrace, _host_app), do: "** (exit) " <> bound(exit_text(reason))

  @doc false
  # The banner's text without its `** (Kind) ` prefix: an exception's text as above, or the
  # shape of a thrown value or an exit reason. What an eval result or a scorer error stores.
  @spec message(:error | :exit | :throw, term(), Exception.stacktrace(), atom() | nil) ::
          String.t()
  def message(kind, reason, stacktrace, host_app \\ nil)

  def message(:error, reason, stacktrace, host_app),
    do: bound(text(normalize(reason, stacktrace), reason, stacktrace, host_app))

  def message(:throw, value, _stacktrace, _host_app), do: shape(value)
  def message(:exit, reason, _stacktrace, _host_app), do: bound(exit_text(reason))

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

  defp text(exception, reason, stacktrace, host_app) do
    fields(exception) || host_text(exception, reason, stacktrace, host_app) ||
      defaults(exception) || withheld(exception, reason, stacktrace)
  end

  # Elixir's own exceptions with a dedicated text, built from their fields.
  defp fields(%MatchError{term: term}), do: "no match of right hand side value: " <> shape(term)
  defp fields(%CaseClauseError{term: term}), do: "no case clause matching: " <> shape(term)
  defp fields(%WithClauseError{term: term}), do: "no with clause matching: " <> shape(term)
  defp fields(%TryClauseError{term: term}), do: "no try clause matching: " <> shape(term)
  defp fields(%BadMapError{term: term}), do: "expected a map, got: " <> shape(term)
  defp fields(%BadFunctionError{term: term}), do: "expected a function, got: " <> shape(term)

  defp fields(%BadBooleanError{term: term, operator: operator}) when is_atom(operator),
    do: "expected a boolean on left-side of #{inspect(to_string(operator))}, got: " <> shape(term)

  defp fields(%BadArityError{function: function, args: args})
       when is_function(function) and is_list(args),
       do:
         "#{shape(function)} with arity #{arity(function)} called with #{length(args)} argument(s)"

  defp fields(%KeyError{message: nil, key: key}), do: "key #{shape(key)} not found"

  defp fields(%Protocol.UndefinedError{protocol: protocol, value: value}) when is_atom(protocol),
    do: "protocol #{inspect(protocol)} not implemented for " <> shape(value)

  defp fields(%ErlangError{original: original}), do: "Erlang error: " <> shape(original)

  defp fields(%FunctionClauseError{module: module, function: function, arity: arity})
       when is_atom(module) and not is_nil(module) and is_atom(function) and
              not is_nil(function) and is_integer(arity),
       do: "no function clause matching in " <> Exception.format_mfa(module, function, arity)

  defp fields(%UndefinedFunctionError{message: nil, module: module, function: function} = error)
       when is_atom(module) and not is_nil(module) and is_atom(function) and
              not is_nil(function) and is_integer(error.arity) do
    mfa = Exception.format_mfa(module, function, error.arity)

    if Code.ensure_loaded?(module),
      do: "function #{mfa} is undefined or private",
      else: "function #{mfa} is undefined (module #{inspect(module)} is not available)"
  end

  defp fields(_exception), do: nil

  # An exception holding nothing but its defaults has a message fixed by its module.
  defp defaults(%module{} = exception) do
    if exception == module.__struct__(), do: message(exception)
  rescue
    _ -> nil
  end

  # Text the host app wrote: raised as an exception, with the top frame in the host app.
  # The host's own exception keeps message/1; an Elixir exception keeps the :message the host
  # gave it. A dependency's exception keeps nothing even when host code raises or re-raises
  # it (`raise e`), because its message quotes the values it was built from (an
  # Ecto.InvalidChangesetError's changeset, a Postgrex.Error's detail).
  defp host_text(%module{} = exception, reason, [{frame_module, _, _, _} | _], host_app)
       when is_exception(reason) and is_atom(frame_module) and is_atom(host_app) and
              not is_nil(host_app) do
    if :application.get_application(frame_module) == {:ok, host_app} do
      cond do
        :application.get_application(module) == {:ok, host_app} -> message(exception)
        in_elixir_app?(module) -> message_field(exception)
        true -> nil
      end
    end
  end

  defp host_text(_exception, _reason, _stacktrace, _host_app), do: nil

  defp message_field(%{message: message}) when is_binary(message), do: message
  defp message_field(_exception), do: nil

  # An Erlang term Elixir translated: the term's shape is all there is to show.
  defp withheld(_exception, reason, _stacktrace) when not is_exception(reason),
    do: "(message withheld) Erlang error: " <> shape(reason)

  defp withheld(exception, _reason, stacktrace) do
    rest =
      exception
      |> Map.from_struct()
      |> Map.drop([:__exception__, :message])
      |> Enum.reject(fn {_field, value} -> is_nil(value) end)
      |> Enum.sort()
      |> Enum.map(fn {field, value} -> [Atom.to_string(field), ": ", shape(value, 1)] end)

    suffix = if rest == [], do: "", else: [" %{", Enum.intersperse(rest, ", "), "}"]
    IO.iodata_to_binary(["(message withheld", raised_in(stacktrace), ")", suffix])
  end

  # The function the exception was raised in: names and arity only, never arguments.
  defp raised_in([{module, function, arity, _location} | _])
       when is_atom(module) and is_atom(function) do
    arity = if is_list(arity), do: length(arity), else: arity
    ", raised in " <> Exception.format_mfa(module, function, arity)
  rescue
    _ -> ""
  end

  defp raised_in(_stacktrace), do: ""

  # An exception module of Elixir's own applications, by where its beam was loaded from.
  defp in_elixir_app?(module) do
    case :code.which(module) do
      path when is_list(path) and path != [] ->
        path = List.to_string(path)
        Enum.any?(elixir_lib_dirs(), &String.starts_with?(path, &1))

      _ ->
        false
    end
  end

  defp elixir_lib_dirs do
    Enum.flat_map(@elixir_apps, fn app ->
      case :code.lib_dir(app) do
        dir when is_list(dir) -> [List.to_string(dir) <> "/"]
        _ -> []
      end
    end)
  end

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
