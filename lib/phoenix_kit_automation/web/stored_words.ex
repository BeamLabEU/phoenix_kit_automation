defmodule PhoenixKitAutomation.Web.StoredWords do
  @moduledoc false
  # What is stored is English: step and run errors, run titles, version notes,
  # the names the engine gives. Workers write it without a viewer's locale and
  # the code compares some of it. Here a page puts the module's own sentences
  # into the viewer's language; anything else (a person's text, another
  # module's, a provider's) is shown as stored. A translated string is only
  # ever shown, never stored or compared.

  use Gettext, backend: PhoenixKitAutomation.Gettext

  @doc "A stored error message of a step or a run, by the error's kind."
  def error("Stopped by a Fail node", _kind), do: gettext("Stopped by a Fail node")
  # "Stopped" is the Fail node's default; any other message is its author's.
  def error("Stopped", "stopped"), do: gettext("Stopped")
  def error(message, "stopped"), do: message
  def error(message, kind), do: sentence(message) || opening(kind, message) || message

  # Sentences with nothing filled in: `Engine.describe_error/1`'s, and what
  # `Web.Helpers.error_words/1` says of an old row it will not show.
  defp sentence("The node took too long"), do: gettext("The node took too long")

  defp sentence("The node failed. The server log says what kind of failure it was."),
    do: gettext("The node failed. The server log says what kind of failure it was.")

  defp sentence("The node failed. The reason was not recorded in words."),
    do: gettext("The node failed. The reason was not recorded in words.")

  defp sentence(
         "The address points into this server's own network, which the HTTP node may not call"
       ),
       do:
         gettext(
           "The address points into this server's own network, which the HTTP node may not call"
         )

  defp sentence("The address's host name does not resolve"),
    do: gettext("The address's host name does not resolve")

  defp sentence("Only http and https addresses can be called"),
    do: gettext("Only http and https addresses can be called")

  defp sentence("The address is missing or not valid"),
    do: gettext("The address is missing or not valid")

  defp sentence("The step stopped answering (its worker was lost)"),
    do: gettext("The step stopped answering (its worker was lost)")

  defp sentence("The workflow to run does not exist"),
    do: gettext("The workflow to run does not exist")

  defp sentence("This item already has a run"), do: gettext("This item already has a run")
  defp sentence("The workflow has no trigger"), do: gettext("The workflow has no trigger")

  defp sentence("This node only starts runs; it has nothing to run"),
    do: gettext("This node only starts runs; it has nothing to run")

  defp sentence("The record's key came out empty"),
    do: gettext("The record's key came out empty")

  defp sentence("The record's collection came out empty"),
    do: gettext("The record's collection came out empty")

  defp sentence("The workflow to run has never been switched on (or is archived)"),
    do: gettext("The workflow to run has never been switched on (or is archived)")

  defp sentence("The workflow's version is gone"), do: gettext("The workflow's version is gone")

  defp sentence("The workflow's saved graph is damaged"),
    do: gettext("The workflow's saved graph is damaged")

  defp sentence("This kind of node is not installed"),
    do: gettext("This kind of node is not installed")

  defp sentence("The address redirected more than three times"),
    do: gettext("The address redirected more than three times")

  defp sentence("The address redirected from https to plain http, which is not followed"),
    do: gettext("The address redirected from https to plain http, which is not followed")

  defp sentence("The workflow's version has no such trigger"),
    do: gettext("The workflow's version has no such trigger")

  defp sentence("The node returned something that is not a result"),
    do: gettext("The node returned something that is not a result")

  defp sentence("The run passed its deadline"), do: gettext("The run passed its deadline")
  defp sentence(_), do: nil

  # Sentences with a value in them, known by how they open and by the kind the
  # engine stores with them: a provider's own "Not a list: …" has another kind
  # and stays whole.
  defp opening("http_error", "The call failed: " <> reason),
    do: gettext("The call failed: %{reason}", reason: call_reason(reason))

  defp opening("unknown_port", "The node answered on an output it does not have: " <> port),
    do: gettext("The node answered on an output it does not have: %{port}", port: port)

  defp opening("not_a_list", "Not a list: " <> value),
    do: gettext("Not a list: %{value}", value: value)

  defp opening("exit", "The node crashed: " <> text),
    do: gettext("The node crashed: %{reason}", reason: text)

  defp opening("throw", "The node threw: " <> text),
    do: gettext("The node threw: %{reason}", reason: text)

  defp opening("http_status", "The address answered with HTTP " <> status),
    do: gettext("The address answered with HTTP %{status}", status: status)

  defp opening("budget", "The run spent more than its budget of $" <> amount),
    do: gettext("The run spent more than its budget of $%{amount}", amount: amount)

  defp opening("too_deep", "Workflows started each other more than " <> rest) do
    case Integer.parse(rest) do
      {depth, " deep; is one starting itself?"} ->
        gettext("Workflows started each other more than %{depth} deep; is one starting itself?",
          depth: depth
        )

      _ ->
        nil
    end
  end

  defp opening(_kind, _message), do: nil

  # The HTTP node's own reason; a transport's text stays as it came.
  defp call_reason("the answer says it is " <> rest = reason) do
    case String.split(rest, " but can't be read as that") do
      [encoding, ""] ->
        gettext("the answer says it is %{encoding} but can't be read as that", encoding: encoding)

      _ ->
        reason
    end
  end

  defp call_reason(reason), do: reason

  @doc "A run's title: the two the module writes, else the trigger item's own."
  def run_title("Test run"), do: gettext("Test run")

  def run_title("Scheduled " <> slot = title) do
    if slot =~ ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d\z/,
      do: gettext("Scheduled %{time}", time: slot),
      else: title
  end

  def run_title(title), do: title

  @doc "A node's stored name; the start node of a re-run is named by the engine."
  def node_name(%{
        "type" => "automation.manual",
        "id" => "rerun" <> _,
        "name" => "Re-run from " <> node
      }),
      do: gettext("Re-run from %{node}", node: node)

  def node_name(%{"name" => name}), do: name
  def node_name(_node), do: nil

  @doc "A version's note: the engine's own, else as stored."
  def version_note("re-run from " <> rest = note) do
    case Regex.run(~r/\A(.+) of run ([0-9a-f-]{36})\z/, rest) do
      [_, node, run] -> gettext("re-run from %{node} of run %{run}", node: node, run: run)
      nil -> note
    end
  end

  def version_note("test run"), do: gettext("test run")
  def version_note(note), do: note

  @doc "What \"Ask a person\" asks: the default in words, an author's question as written."
  def question("Approve this item?"), do: gettext("Approve this item?")
  def question(question), do: question
end
