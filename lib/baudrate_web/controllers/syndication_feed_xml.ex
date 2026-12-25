defmodule BaudrateWeb.SyndicationFeedXML do
  @moduledoc """
  Renders RSS 2.0 and Atom 1.0 XML feeds from article data.

  Uses compile-time EEx templates for efficiency. Provides helper functions
  for XML escaping, date formatting (RFC 822 for RSS, RFC 3339 for Atom),
  and article URL/content generation.
  """

  use Gettext, backend: BaudrateWeb.Gettext

  require EEx

  alias Baudrate.Content.ContentWarning

  @template_dir Path.join(__DIR__, "syndication_feed_xml")

  EEx.function_from_file(:def, :render_rss, Path.join(@template_dir, "rss.xml.eex"), [:assigns])
  EEx.function_from_file(:def, :render_atom, Path.join(@template_dir, "atom.xml.eex"), [:assigns])

  @doc """
  Renders a feed in the given format (`:rss` or `:atom`).
  """
  def render(:rss, assigns), do: render_rss(assigns)
  def render(:atom, assigns), do: render_atom(assigns)

  @doc """
  Escapes a string for safe inclusion in XML text nodes and attributes.

  Delegates to `BaudrateWeb.XML.escape/1`, which the sitemap templates share.
  """
  defdelegate xml_escape(text), to: BaudrateWeb.XML, as: :escape

  @doc """
  Returns the display name for an article's author.
  """
  # A tombstone keeps its username, but everywhere a name is shown it is
  # "deleted account" (ADR 0072); feeds were the one place that showed the old
  # name, and a feed reader keeps it.
  def author_name(%{user: %{status: "deleted"}}), do: gettext("deleted account")
  def author_name(%{user: %{username: username}}) when is_binary(username), do: username
  def author_name(_), do: gettext("Unknown")

  @doc """
  Returns the full URL for an article.
  """
  def article_url(article) do
    BaudrateWeb.Endpoint.url() <> "/articles/#{article.slug}"
  end

  @doc """
  Returns the article body rendered as sanitized HTML for feed content.

  Escapes `]]>` sequences to prevent premature CDATA section termination.
  """
  def article_html(article) do
    html = Baudrate.Content.Markdown.to_html(article.body)

    # A feed reader has nothing to click open, so the warning comes first
    # (ADR 0052).
    warning =
      if ContentWarning.warned?(article),
        do: "<p><strong>#{BaudrateWeb.XML.escape(content_warning(article))}</strong></p><hr>",
        else: ""

    escape_cdata(warning <> html)
  end

  @doc "The article's content warning as a line of text."
  def content_warning(%{summary: summary}) when is_binary(summary) and summary != "",
    do: gettext("Content warning: %{summary}", summary: summary)

  def content_warning(_article), do: gettext("Content warning")

  @doc """
  Escapes `]]>` sequences inside CDATA sections to prevent injection.

  Replaces `]]>` with `]]]]><![CDATA[>` which splits the CDATA section
  and re-opens it, producing the literal text `]]>` in the output.
  """
  def escape_cdata(text) when is_binary(text) do
    text
    |> BaudrateWeb.XML.strip_invalid()
    |> String.replace("]]>", "]]]]><![CDATA[>")
  end

  def escape_cdata(nil), do: ""

  @days ~w(Mon Tue Wed Thu Fri Sat Sun)
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc """
  Formats a `DateTime` as RFC 822 (used in RSS 2.0 `<pubDate>`).

  Example: `"Sun, 23 Feb 2026 05:57:22 +0000"`
  """
  def rfc822(%DateTime{} = dt) do
    day_name = Enum.at(@days, Date.day_of_week(dt) - 1)
    month_name = Enum.at(@months, dt.month - 1)

    "#{day_name}, #{pad2(dt.day)} #{month_name} #{dt.year} #{pad2(dt.hour)}:#{pad2(dt.minute)}:#{pad2(dt.second)} +0000"
  end

  @doc """
  Formats a `DateTime` as RFC 3339 (used in Atom 1.0 `<updated>`/`<published>`).

  Example: `"2026-02-23T05:57:22Z"`
  """
  def rfc3339(%DateTime{} = dt) do
    DateTime.to_iso8601(dt)
  end

  defp pad2(n) when n < 10, do: "0#{n}"
  defp pad2(n), do: "#{n}"
end
