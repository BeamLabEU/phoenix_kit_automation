defmodule PhoenixKitAutomation.Crash do
  @moduledoc false
  # What may be said of a raise, an exit or a throw. Many exceptions print the
  # whole term they failed on (KeyError, MatchError, CaseClauseError…), which
  # here is a node's settings, credentials among them, or an item's contents.
  # The text is kept only where the author or the transport wrote it, with
  # the addresses in it masked as settings are.

  alias PhoenixKitAutomation.Log
  alias PhoenixKitAutomation.Web.Redact

  @own_words [
    RuntimeError,
    DBConnection.ConnectionError,
    Finch.TransportError,
    Mint.TransportError,
    Req.TransportError
  ]

  # As they stand in a stored banner: "** (RuntimeError) …".
  @own_names Enum.map(@own_words, &inspect/1)

  @max 500

  @doc "An exception as it is stored and shown: its class, and its text if it may be."
  def banner(%module{} = exception) do
    case words(exception) do
      nil -> "** (#{inspect(module)})"
      text -> String.slice("** (#{inspect(module)}) " <> text, 0, @max)
    end
  end

  @doc """
  A text without what neither the database nor a page can take: bytes that are
  no UTF-8 are replaced, a NUL is dropped.
  """
  def clean(text) when is_binary(text),
    do: text |> String.replace_invalid() |> String.replace(<<0>>, "")

  @doc "The text of a transport's exception; of another, its class."
  def message(%module{} = exception), do: words(exception) || inspect(module)

  @doc "An exit reason as it is stored and shown: the class of what happened."
  def exit_text(%{__exception__: true} = exception), do: banner(exception)
  def exit_text({%{__exception__: true} = exception, _}), do: banner(exception)
  def exit_text({inner, _}) when is_tuple(inner), do: exit_text(inner)
  def exit_text({tag, _}) when is_atom(tag), do: name(tag)
  def exit_text(atom) when is_atom(atom), do: name(atom)
  def exit_text(other), do: Log.kind_of(other)

  @doc "The class of an exit reason, for the log: never a text."
  def exit_class(%{__exception__: true, __struct__: module}), do: inspect(module)
  def exit_class({%{__exception__: true, __struct__: module}, _}), do: inspect(module)
  def exit_class({inner, _}) when is_tuple(inner), do: exit_class(inner)
  def exit_class(reason), do: exit_text(reason)

  @doc "A stack as text, a frame's arguments replaced by their number."
  def stack(stacktrace),
    do: stacktrace |> Enum.map(&without_arguments/1) |> Exception.format_stacktrace()

  defp without_arguments({module, function, args, info}) when is_list(args),
    do: {module, function, length(args), info}

  defp without_arguments({function, args, info}) when is_list(args),
    do: {function, length(args), info}

  defp without_arguments(frame), do: frame

  @doc """
  What of a crash an earlier release stored (it kept the whole text) may be
  shown, by the error's kind; nil when nothing can be told.
  """
  def stored("raised", message), do: stored_banner(message)

  def stored("exit", "The node crashed: " <> rest) do
    if text = stored_exit(rest), do: "The node crashed: " <> text
  end

  def stored("throw", "The node threw: " <> rest) do
    # A kind, an atom or a module: never the value itself.
    if Log.kind?(rest), do: "The node threw: " <> rest
  end

  def stored(_kind, _message), do: nil

  defp stored_banner(message) do
    case Regex.run(~r/\A\*\* \(([A-Z][\w.]*)\)(.*)\z/s, message) do
      [_, name, rest] when name in @own_names -> "** (#{name})" <> masked(rest, message)
      [_, name, _] -> "** (#{name})"
      nil -> nil
    end
  end

  # An earlier release cut the text off at 500 characters.
  defp masked(rest, message) do
    if String.length(message) >= @max,
      do: Redact.cut_text(rest),
      else: Redact.settings(rest)
  end

  # An earlier release stored `inspect/1` of the exit reason.
  defp stored_exit("** (" <> _ = banner), do: stored_banner(banner)

  defp stored_exit(rest) do
    cond do
      Log.kind?(rest) or rest =~ ~r/\A[a-z_]\w*[?!]?\z/i -> rest
      found = Regex.run(~r/\A\{*%([A-Z][\w.]*)\{/, rest) -> "** (#{Enum.at(found, 1)})"
      found = Regex.run(~r/\A\{+:([a-z_]\w*)[,}]/, rest) -> Enum.at(found, 1)
      true -> nil
    end
  end

  defp words(%module{} = exception) when module in @own_words,
    do: exception |> Exception.message() |> clean() |> Redact.settings()

  defp words(_), do: nil

  # A plain name stands without its colon. Any other atom keeps it, so it is
  # told from a string an earlier release stored.
  defp name(atom) do
    full = inspect(atom)
    plain = String.trim_leading(full, ":")
    if plain =~ ~r/\A[A-Za-z_]\w*[?!]?\z/, do: plain, else: full
  end
end
