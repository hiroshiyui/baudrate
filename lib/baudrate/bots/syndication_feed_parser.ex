defmodule Baudrate.Bots.SyndicationFeedParser do
  @moduledoc """
  Parses RSS 2.0, RSS 1.0 (RDF), Atom 1.0, and JSON Feed documents.

  Delegates feed parsing to the `baudrate_feed_parser` Rustler NIF, which is
  backed by the [`feed-rs`](https://github.com/feed-rs/feed-rs) Rust library
  (ADR 0087). Input that is not a feed is `{:error, reason}`.  Raw field values returned by the NIF are then normalized here:

  - Titles: HTML stripped via `Baudrate.Sanitizer.Native.strip_tags/1`, HTML
    entities decoded, whitespace trimmed, truncated to 255 characters.
  - Body: full `content` block preferred over `summary`; sanitized and
    normalized via `Baudrate.Sanitizer.Native.normalize_feed_html/1`
    (removes empty paragraphs and excessive line-break runs after
    Ammonia strips disallowed elements).
  - Tags: de-duplicated list of plain-text category strings.
  - Publication date: parsed from RFC 3339 string; clamped to the range
    (10 years ago, now]; dates outside this window are discarded.
  - GUID: entry `id` field; falls back to the link URL.  Entries without a
    usable GUID are silently dropped.
  """

  alias Baudrate.Bots.SyndicationFeedParserNative

  @max_title_length 255

  @doc """
  Parses a feed binary and returns a list of normalized entry maps.

  Each entry is a map with keys:
    * `:guid` — unique identifier (entry id or link URL)
    * `:title` — plain text title (truncated to 255 chars)
    * `:body` — sanitized HTML content
    * `:link` — original source URL
    * `:tags` — list of category strings
    * `:published_at` — `DateTime` or nil

  Returns `{:ok, entries}` or `{:error, reason}`.
  """
  @spec parse(binary()) :: {:ok, [map()]} | {:error, term()}
  def parse(data) when is_binary(data) do
    case SyndicationFeedParserNative.parse_feed(data) do
      {:ok, raw_entries} ->
        entries =
          raw_entries
          |> Enum.map(&normalize_entry/1)
          |> Enum.reject(&is_nil/1)

        {:ok, entries}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # --- Entry normalization ---

  defp normalize_entry(%SyndicationFeedParserNative.Entry{} = raw) do
    entry = strip_nul(raw)
    link = entry.link
    guid = if is_binary(entry.id) and entry.id != "", do: entry.id, else: link

    if is_nil(guid) or guid == "" do
      nil
    else
      %{
        guid: bound_guid(guid),
        title: normalize_title(entry.title),
        body: normalize_body(entry.content, entry.summary),
        link: web_link(link),
        tags: normalize_tags(entry.tags),
        published_at: clamp_published_at(entry.published_rfc3339)
      }
    end
  end

  # The link becomes the article's source link, and a feed may say anything
  # there, `javascript:` included.
  defp web_link(link) when is_binary(link) do
    case URI.new(String.trim(link)) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        String.trim(link)

      _ ->
        nil
    end
  end

  defp web_link(_link), do: nil

  # A JSON feed may carry U+0000, which PostgreSQL text cannot hold: the ledger
  # lookup or the insert raises, and the bot dies before its fetch is recorded.
  defp strip_nul(%SyndicationFeedParserNative.Entry{} = entry) do
    struct(
      entry,
      Map.new(Map.from_struct(entry), fn {key, value} -> {key, without_nul(value)} end)
    )
  end

  defp without_nul(value) when is_binary(value), do: String.replace(value, <<0>>, "")
  defp without_nul(values) when is_list(values), do: Enum.map(values, &without_nul/1)
  defp without_nul(value), do: value

  # `bot_syndication_items.guid` holds 2048 characters, and a longer one raised
  # on every fetch. A digest identifies the entry just as well.
  @max_guid_length 2048

  defp bound_guid(guid) do
    if Baudrate.Text.codepoint_length(guid) <= @max_guid_length,
      do: guid,
      else: "sha256:" <> Base.encode16(:crypto.hash(:sha256, guid), case: :lower)
  end

  defp normalize_title(nil), do: "(untitled)"

  defp normalize_title(raw) when is_binary(raw) do
    # Strip HTML tags if present (Ammonia's strip_tags re-encodes entities, so
    # decode them afterwards).  Also decode entities on plain-text titles —
    # The parser decodes XML entities for most feeds, but some feeds supply
    # HTML-encoded titles (e.g. "Rust &amp; Ruby") without any markup, so the
    # entity decode must always run.
    text =
      if String.contains?(raw, "<") do
        Baudrate.Sanitizer.Native.strip_tags(raw)
      else
        raw
      end
      |> Baudrate.Sanitizer.Native.decode_html_entities()

    # After stripping, not before: a title that is only an `<img>` is empty.
    case String.trim(text) do
      "" -> "(untitled)"
      text -> Baudrate.Text.truncate(text, @max_title_length)
    end
  end

  defp normalize_body(content, summary) do
    raw =
      cond do
        is_binary(content) and content != "" -> content
        is_binary(summary) and summary != "" -> summary
        true -> ""
      end

    Baudrate.Sanitizer.Native.normalize_feed_html(raw)
  end

  defp normalize_tags(tags) when is_list(tags) do
    tags
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp normalize_tags(_), do: []

  # --- Date helpers ---

  defp clamp_published_at(nil), do: nil

  defp clamp_published_at(rfc3339) when is_binary(rfc3339) do
    now = DateTime.utc_now()
    ten_years_ago = DateTime.add(now, -10 * 365 * 24 * 3600, :second)

    case DateTime.from_iso8601(rfc3339) do
      {:ok, dt, _} ->
        cond do
          DateTime.compare(dt, ten_years_ago) == :lt -> nil
          DateTime.compare(dt, now) == :gt -> nil
          true -> dt
        end

      {:error, _} ->
        nil
    end
  end
end
