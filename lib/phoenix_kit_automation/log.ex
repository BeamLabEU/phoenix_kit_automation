defmodule PhoenixKitAutomation.Log do
  @moduledoc false

  require Logger

  # What `kind_of/1` calls a value that has no name of its own.
  @nameless ["a string", "a map", "a list", "a number", "a tuple", "a value of another type"]

  @doc """
  Writes to the log that something failed for a reason the screen does not
  show. `what` says where; of the reason only its kind is written, never what
  it holds, which can be an item's contents.
  """
  def failure(what, reason),
    do: Logger.warning("[Automation] #{what} failed: #{kind_of(reason)}")

  @doc "Writes a crash: its class and where it happened, without any arguments."
  def crash(what, class, stacktrace) do
    Logger.warning(
      "[Automation] #{what} crashed: #{class}\n" <> PhoenixKitAutomation.Crash.stack(stacktrace)
    )
  end

  @doc "The kind of a value, without anything it holds."
  # `{:error, reason}` and `{:fatal, reason}` are only the wrapping of a reason.
  def kind_of({wrap, reason}) when wrap in [:error, :fatal],
    do: "{:#{wrap}, #{kind_of(reason)}}"

  # Of a crash, the class of the exception as well.
  def kind_of({:raised, text}), do: "{:raised, #{exception_name(text)}}"
  def kind_of(atom) when is_atom(atom), do: inspect(atom)
  def kind_of(%module{}), do: inspect(module)

  def kind_of(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0 do
    case elem(tuple, 0) do
      tag when is_atom(tag) -> inspect(tag)
      _ -> "a tuple"
    end
  end

  def kind_of(string) when is_binary(string), do: "a string"
  def kind_of(map) when is_map(map), do: "a map"
  def kind_of(list) when is_list(list), do: "a list"
  def kind_of(number) when is_number(number), do: "a number"
  def kind_of(_), do: "a value of another type"

  @doc "Whether a text is one `kind_of/1` writes: it holds no value."
  def kind?("{:error, " <> rest), do: wrapped?(rest)
  def kind?("{:fatal, " <> rest), do: wrapped?(rest)
  def kind?("{:raised, " <> rest), do: rest =~ ~r/\A([A-Z][\w.]*|unnamed)\}\z/

  def kind?(text) when text in @nameless, do: true

  # `inspect/1` of an atom: `:name`, `:"two words"`, `nil`, a module's name.
  def kind?(text),
    do: text =~ ~r/\A(:[^\s"]+|:"(\\.|[^"\\])*"|nil|true|false|[A-Z][\w.]*)\z/

  defp wrapped?(rest),
    do: String.ends_with?(rest, "}") and kind?(binary_part(rest, 0, byte_size(rest) - 1))

  defp exception_name(text) do
    case is_binary(text) && Regex.run(~r/\A\*\* \(([A-Z][\w.]*)\)/, text) do
      [_, name] -> name
      _ -> "unnamed"
    end
  end
end
