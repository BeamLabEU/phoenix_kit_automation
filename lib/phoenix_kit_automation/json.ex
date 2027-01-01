defmodule PhoenixKitAutomation.Json do
  @moduledoc false
  # What the built-in `JSON` module does not offer: an encode and a decode that
  # answer instead of raising, and indented output. Everything else calls
  # `JSON` directly.

  use Gettext, backend: PhoenixKitAutomation.Gettext

  alias PhoenixKit.Utils.Json, as: CoreJson

  @doc "`{:error, exception}` for a term JSON cannot carry (not UTF-8, no encoder)."
  @spec encode(term()) :: {:ok, String.t()} | {:error, Exception.t()}
  def encode(term) do
    {:ok, JSON.encode!(term)}
  rescue
    error in [ErlangError, Protocol.UndefinedError] -> {:error, error}
  end

  @doc """
  `JSON.decode/1` for a body from outside. That one raises `SystemLimitError`
  for an integer of more than a million digits; here it is an error like any
  other text that cannot be read.
  """
  @spec decode(binary()) :: {:ok, term()} | {:error, term()}
  def decode(text) do
    JSON.decode(text)
  rescue
    SystemLimitError -> {:error, :number_too_large}
  end

  @doc "What `decode/1` found wrong, in words, for the person who typed the text."
  @spec error_text(term()) :: String.t()
  def error_text({:unexpected_end, _position}), do: gettext("the text ends too early")

  def error_text({:invalid_byte, position, _byte}),
    do: gettext("unexpected character at position %{position}", position: position)

  def error_text({:unexpected_sequence, position, _bytes}),
    do: gettext("unexpected text at position %{position}", position: position)

  def error_text(:number_too_large), do: gettext("a number is too large")

  @doc "Indented JSON, for a person to read. Structs are written by their encoder."
  @spec encode_pretty!(term()) :: String.t()
  def encode_pretty!(term) do
    # Through text first: core indents plain maps and lists.
    term |> JSON.encode!() |> JSON.decode!() |> CoreJson.encode_pretty!()
  end
end
