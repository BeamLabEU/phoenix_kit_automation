defmodule PhoenixKitAutomation.Web.Helpers do
  @moduledoc false
  use Phoenix.Component
  use Gettext, backend: PhoenixKitAutomation.Gettext

  import PhoenixKitWeb.Components.Core.Badge, only: [status_badge: 1]

  alias PhoenixKit.Modules.Storage.URLSigner
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.Number
  alias PhoenixKitAutomation.{Crash, Engine, Json, Log}
  alias PhoenixKitAutomation.Web.{Redact, StoredWords}

  # Brackets, in a translated sentence, the name of the markup that goes there.
  @mark "\uFFFC"

  def can?(socket_or_assigns, sub) do
    scope =
      case socket_or_assigns do
        %Phoenix.LiveView.Socket{assigns: a} -> a[:phoenix_kit_current_scope]
        a -> a[:phoenix_kit_current_scope]
      end

    Scope.owner?(scope) or Scope.can?(scope, "automation." <> sub)
  rescue
    _ -> false
  end

  def edit?(s), do: can?(s, "edit")
  def operate?(s), do: can?(s, "operate")

  def actor(socket) do
    PhoenixKitWeb.Actor.uuid(socket)
  rescue
    _ -> nil
  end

  @doc """
  Why the workflow `uuid` could not be switched on, in words. A reason with
  no words of its own goes to the log.
  """
  def switch_on_error(:not_found, _uuid),
    do: gettext("Couldn't switch it on: the workflow no longer exists.")

  def switch_on_error(:version_not_found, _uuid),
    do:
      gettext(
        "Couldn't switch it on: the version it ran before is gone. Open it and switch it on there."
      )

  def switch_on_error(reason, uuid) do
    Log.failure("switching on workflow #{uuid}", reason)
    gettext("Couldn't switch it on. The server log says what kind of failure it was.")
  end

  @doc "Whether a write was refused because the row had been deleted."
  def gone?(%Ecto.Changeset{errors: errors}), do: match?({_, [stale: true]}, errors[:uuid])

  @unrecorded "The node failed. The reason was not recorded in words."

  @call "The call failed: "
  @port "The node answered on an output it does not have: "

  # What an HTTP client says when it refuses a request, quoting what was sent.
  @quotes_the_request [
    "invalid value for header",
    "invalid header name",
    "invalid request target",
    " for url: "
  ]

  @doc """
  The stored error of a step or a run, as the screen says it. Rows written by
  earlier releases can hold `inspect/1` of the reason as the message.
  """
  def error_words(%{"error" => %{} = error}), do: error_words(error)

  def error_words(%{"message" => message} = error) when is_binary(message) do
    words = if(message == Engine.unexplained(), do: message, else: stored_words(error))
    # Last, once the stored English has been read: into the viewer's language.
    StoredWords.error(words, error["kind"])
  end

  def error_words(%{"error" => message}) when is_binary(message),
    do: StoredWords.error(message, nil)

  def error_words(error), do: pretty(error)

  # A crash stored by an earlier release carries the exception's whole text.
  defp stored_words(%{"kind" => kind, "message" => message})
       when kind in ["raised", "exit", "throw"],
       do: Crash.stored(kind, message) || @unrecorded

  # Earlier releases kept the client's whole text here, or `inspect/1` of the
  # reason (cut at 200 characters).
  defp stored_words(%{"kind" => "http_error", "message" => @call <> text}) do
    if String.contains?(text, @quotes_the_request) or stored_value?(text, 200),
      do: @unrecorded,
      else: @call <> Redact.settings(text)
  end

  defp stored_words(%{"kind" => "unknown_port", "message" => @port <> port}),
    do: if(stored_value?(port, 500), do: @unrecorded, else: @port <> port)

  defp stored_words(%{"message" => message} = error),
    do: if(stored_term?(message, error["kind"]), do: @unrecorded, else: message)

  # A term holding values, as opposed to the kind of one.
  defp stored_value?(text, cut), do: term?(text, cut) and not Log.kind?(text)

  # A Fail node's text is the author's own, whatever it looks like.
  defp stored_term?(_message, "stopped"), do: false

  # Earlier releases stored `inspect/1` of the reason, and the AI module's
  # catalogue puts the same after "Unexpected error: ".
  defp stored_term?("Unexpected error: " <> rest, _kind),
    do: term?(rest, 500) or rest =~ ~r/\A:[\w?!]+\z/

  defp stored_term?(message, kind) do
    # An atom is stored as its own name, a module without the "Elixir." part.
    message == ":#{kind}" or "Elixir." <> message == "#{kind}" or term?(message, 500)
  end

  # Whether the whole message is one term as `inspect/1` writes it, or one cut
  # off where the text was (`cut` characters). A sentence that only starts
  # with a bracket ("{name} is missing") is not.
  defp term?("#" <> _ = message, cut) do
    message =~ ~r/\A#[A-Z][\w.]*</ and
      (String.ends_with?(message, ">") or String.length(message) >= cut)
  end

  defp term?("<<" <> _ = message, cut),
    do: String.ends_with?(message, ">>") or String.length(message) >= cut

  defp term?(message, cut) do
    # A JSON object, as a service answers, is no term of ours: `inspect/1`
    # never writes `{"key":`.
    if message =~ ~r/\A(\{|\[|%([A-Z][\w.]*)?\{|MapSet\.new\()/ and
         not (message =~ ~r/\A(\[\s*)?\{\s*"(?:[^"\\]|\\.)*"\s*:/) do
      # Brackets inside a string do not count.
      bare = String.replace(message, ~r/"(?:\\.|[^"\\])*(?:"|\z)/s, ~s(""))

      case closed_at(String.to_charlist(bare), 0) do
        :open -> String.length(message) >= cut
        rest -> rest == []
      end
    else
      false
    end
  end

  # What follows the bracket that closes the first one opened, or `:open`.
  defp closed_at([], _depth), do: :open
  defp closed_at([c | rest], depth) when c in ~c"{[(", do: closed_at(rest, depth + 1)
  defp closed_at([c | rest], 1) when c in ~c"}])", do: rest
  defp closed_at([c | rest], depth) when c in ~c"}])", do: closed_at(rest, depth - 1)
  defp closed_at([_ | rest], depth), do: closed_at(rest, depth)

  attr(:status, :string, required: true)
  attr(:class, :string, default: "")

  def run_badge(assigns) do
    ~H"""
    <.status_badge
      status={@status}
      label={status_label(@status)}
      color={badge_class(@status)}
      wrap={false}
      loading={@status == "running"}
      class={@class}
    />
    """
  end

  attr(:status, :string, required: true)
  attr(:class, :string, default: "")

  @doc """
  A workflow's state as its status menu names it: a switched-off one (stored
  as "paused") reads "Off", not "Paused", which is what a held run is called.
  """
  def workflow_badge(assigns) do
    ~H"""
    <.status_badge
      status={@status}
      label={workflow_status_label(@status)}
      color={badge_class(@status)}
      wrap={false}
      class={@class}
    />
    """
  end

  def workflow_status_label("paused"), do: gettext("Off")
  def workflow_status_label(status), do: status_label(status)

  @badge_classes %{
    "running" => "badge-info",
    "queued" => "badge-ghost",
    "paused" => "badge-warning",
    "ready" => "badge-warning",
    "waiting" => "badge-secondary",
    "succeeded" => "badge-success",
    "failed" => "badge-error",
    "cancelled" => "badge-neutral",
    "skipped" => "badge-ghost",
    "active" => "badge-success",
    "draft" => "badge-ghost",
    "archived" => "badge-neutral"
  }

  def badge_class(s), do: Map.get(@badge_classes, s, "badge-ghost")

  def status_label("running"), do: gettext("Running")
  def status_label("queued"), do: gettext("Queued")
  def status_label("paused"), do: gettext("Paused")
  def status_label("ready"), do: gettext("Ready")
  def status_label("waiting"), do: gettext("Waiting")
  def status_label("succeeded"), do: gettext("Done")
  def status_label("failed"), do: gettext("Failed")
  def status_label("cancelled"), do: gettext("Cancelled")
  def status_label("skipped"), do: gettext("Skipped")
  def status_label("active"), do: gettext("On")
  def status_label("draft"), do: gettext("Draft")
  def status_label("archived"), do: gettext("Archived")
  def status_label(s), do: s

  @doc "What a translation puts where `sentence/1` has the markup `name`."
  def mark(name), do: @mark <> name <> @mark

  attr(:text, :string, required: true)

  slot :part, required: true do
    attr(:name, :string, required: true)
  end

  @doc """
  A translated sentence with markup inside it: `text` is the translation made
  with `mark("x")` for each marked place and one `<:part name="x">` holds what
  goes there, so the word order is the translator's.
  """
  def sentence(assigns) do
    # Text and markup names take turns: the even pieces are text.
    assigns = assign(assigns, pieces: Enum.with_index(String.split(assigns.text, @mark)))

    ~H"<%= for {piece, i} <- @pieces do %>{if rem(i, 2) == 0, do: piece, else: render_slot(named(@part, piece))}<% end %>"
  end

  defp named(parts, name), do: Enum.filter(parts, &(&1.name == name))

  @doc """
  A moment as the viewer reads it (core's settings: their own time zone,
  else the site's; the site's date and time formats). `viewer`: a scope.
  """
  def at_text(at, viewer), do: UtilsDate.for_viewer(at, viewer, seconds: true, empty: "—")

  @doc "The time of day alone, as the viewer reads it. Seconds matter in a run's event list."
  def clock(at, viewer),
    do: UtilsDate.for_viewer(at, viewer, as: :time, seconds: true, empty: "—")

  @doc "\"3m ago\" (core's `PhoenixKit.Utils.Date.ago/1`, translated); nil as a dash."
  def ago(nil), do: "—"
  def ago(%NaiveDateTime{} = t), do: ago(DateTime.from_naive!(t, "Etc/UTC"))
  def ago(%DateTime{} = t), do: UtilsDate.ago(t)

  def duration(nil, _), do: "—"
  def duration(start, nil), do: duration(start, NaiveDateTime.utc_now())

  def duration(%NaiveDateTime{} = a, %NaiveDateTime{} = b) do
    ms = NaiveDateTime.diff(b, a, :millisecond)

    cond do
      ms < 1000 ->
        milliseconds(ms)

      ms < 60_000 ->
        gettext("%{seconds} s",
          seconds: Number.format(ms / 1000, locale: :current, decimals: 1)
        )

      ms < 3_600_000 ->
        gettext("%{minutes} min %{seconds} s",
          minutes: div(ms, 60_000),
          seconds: rem(div(ms, 1000), 60)
        )

      true ->
        gettext("%{hours} h %{minutes} min",
          hours: div(ms, 3_600_000),
          minutes: rem(div(ms, 60_000), 60)
        )
    end
  end

  def milliseconds(ms), do: gettext("%{ms} ms", ms: ms)

  # Always US dollars, whatever the site's own currency: costs are what the
  # AI module records, which is what providers charge, in US dollars
  # (`PhoenixKitAI.Money`). Showing them in another currency would need an
  # exchange rate nothing here keeps.
  def money(nil), do: "$0"

  def money(%Decimal{} = d) do
    if Decimal.equal?(d, 0),
      do: "$0",
      else: "$" <> (d |> Decimal.round(4) |> Decimal.normalize() |> Decimal.to_string(:normal))
  end

  def money(n) when is_number(n), do: money(Decimal.from_float(n * 1.0))

  def pretty(nil), do: "null"
  def pretty(value), do: Json.encode_pretty!(value)

  @doc "Image previews for the uuids under `*file_uuid` keys of an item."
  def file_uuids(%{} = item) do
    item
    |> Enum.filter(fn {k, v} -> is_binary(v) and String.ends_with?(to_string(k), "file_uuid") end)
    |> Enum.map(&elem(&1, 1))
    |> Enum.take(4)
  end

  def file_uuids(_), do: []

  def thumb_url(uuid) do
    URLSigner.signed_url(uuid, "small")
  rescue
    _ -> nil
  end

  attr(:value, :any, required: true)
  attr(:label, :string, default: nil)
  attr(:open, :boolean, default: true)
  attr(:max, :integer, default: 8_000)

  @doc "A JSON value, pretty, cut at `max` characters, with image previews for file uuids."
  def json_block(assigns) do
    text = pretty(assigns.value)

    assigns =
      assign(assigns,
        text: String.slice(text, 0, assigns.max),
        cut: String.length(text) > assigns.max
      )

    ~H"""
    <details class="collapse collapse-arrow bg-base-200/60 rounded-box" open={@open}>
      <summary class="collapse-title text-xs font-semibold uppercase tracking-wide py-2 min-h-0">{@label}</summary>
      <div class="collapse-content">
        <div :if={file_uuids(@value) != []} class="flex flex-wrap gap-2 mb-2">
          <img
            :for={u <- file_uuids(@value)}
            :if={thumb_url(u)}
            src={thumb_url(u)}
            class="h-20 rounded-box object-cover border border-base-300"
            alt=""
            loading="lazy"
          />
        </div>
        <pre class="text-xs whitespace-pre-wrap break-all max-h-96 overflow-auto font-mono">{@text}</pre>
        <p :if={@cut} class="text-xs opacity-60 mt-1">{gettext("Cut short for display.")}</p>
      </div>
    </details>
    """
  end
end
