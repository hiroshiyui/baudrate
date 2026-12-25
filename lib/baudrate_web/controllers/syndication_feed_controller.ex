defmodule BaudrateWeb.SyndicationFeedController do
  @moduledoc """
  Controller for RSS 2.0 and Atom 1.0 syndication feeds.

  Provides feeds at three scopes:

    * **Site-wide** — all public boards (`/feeds/rss`, `/feeds/atom`)
    * **Per-board** — single public board (`/feeds/boards/:slug/rss`, `/feeds/boards/:slug/atom`)
    * **Per-user** — user's articles in public boards (`/feeds/users/:username/rss`, `/feeds/users/:username/atom`)
    * **Per-tag** — articles carrying a hashtag (`/feeds/tags/:tag/rss`, `/feeds/tags/:tag/atom`)

  Only local articles are included (no remote/federated articles). Feeds include
  `Cache-Control` and `Last-Modified` headers, with `If-Modified-Since` → 304
  support for efficient polling by feed readers.
  """

  use BaudrateWeb, :controller

  alias Baudrate.{Auth, Content}
  alias BaudrateWeb.SyndicationFeedXML

  @slug_re ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/
  @username_re ~r/\A[a-zA-Z0-9_]+\z/
  # The same pattern `BaudrateWeb.TagLive` accepts, so a feed exists for
  # exactly the tag pages that do.
  @tag_re ~r/\A\p{L}[\w]{0,63}\z/u

  # --- Site-wide feeds ---

  @doc "Renders the site-wide RSS 2.0 feed of recent public articles."
  def site_rss(conn, _params) do
    articles = Content.list_recent_public_articles()
    site_name = Baudrate.Setup.get_setting("site_name") || "Baudrate"
    base = BaudrateWeb.Endpoint.url()

    render_feed(conn, :rss, articles, %{
      title: site_name,
      link: base <> "/",
      description: gettext("Recent articles on %{site_name}", site_name: site_name),
      self_url: base <> "/feeds/rss"
    })
  end

  @doc "Renders the site-wide Atom 1.0 feed of recent public articles."
  def site_atom(conn, _params) do
    articles = Content.list_recent_public_articles()
    site_name = Baudrate.Setup.get_setting("site_name") || "Baudrate"
    base = BaudrateWeb.Endpoint.url()

    render_feed(conn, :atom, articles, %{
      title: site_name,
      link: base <> "/",
      self_url: base <> "/feeds/atom"
    })
  end

  # --- Board feeds ---

  @doc "Renders the RSS 2.0 feed for a single public board."
  def board_rss(conn, %{"slug" => slug}) do
    with true <- Regex.match?(@slug_re, slug),
         board when not is_nil(board) <- get_public_board(slug),
         {:ok, articles} <- Content.list_recent_articles_for_public_board(board) do
      base = BaudrateWeb.Endpoint.url()

      render_feed(conn, :rss, articles, %{
        title: board.name,
        link: base <> "/boards/#{board.slug}",
        description:
          board.description || gettext("Articles in %{board_name}", board_name: board.name),
        self_url: base <> "/feeds/boards/#{board.slug}/rss"
      })
    else
      _ -> send_resp(conn, 404, "Not Found")
    end
  end

  @doc "Renders the Atom 1.0 feed for a single public board."
  def board_atom(conn, %{"slug" => slug}) do
    with true <- Regex.match?(@slug_re, slug),
         board when not is_nil(board) <- get_public_board(slug),
         {:ok, articles} <- Content.list_recent_articles_for_public_board(board) do
      base = BaudrateWeb.Endpoint.url()

      render_feed(conn, :atom, articles, %{
        title: board.name,
        link: base <> "/boards/#{board.slug}",
        self_url: base <> "/feeds/boards/#{board.slug}/atom"
      })
    else
      _ -> send_resp(conn, 404, "Not Found")
    end
  end

  # --- User feeds ---

  @doc "Renders the RSS 2.0 feed of a user's articles in public boards."
  def user_rss(conn, %{"username" => username}) do
    with true <- Regex.match?(@username_re, username),
         user when not is_nil(user) <- Auth.get_user_by_username(username),
         false <- user.status in ["banned", "deleted"] do
      articles = Content.list_recent_public_articles_by_user(user.id)
      base = BaudrateWeb.Endpoint.url()

      conn
      |> undiscoverable(user)
      |> render_feed(:rss, articles, %{
        title: gettext("%{username}'s articles", username: user.username),
        link: base <> "/users/#{user.username}",
        description: gettext("Recent articles by %{username}", username: user.username),
        self_url: base <> "/feeds/users/#{user.username}/rss"
      })
    else
      _ -> send_resp(conn, 404, "Not Found")
    end
  end

  @doc "Renders the Atom 1.0 feed of a user's articles in public boards."
  def user_atom(conn, %{"username" => username}) do
    with true <- Regex.match?(@username_re, username),
         user when not is_nil(user) <- Auth.get_user_by_username(username),
         false <- user.status in ["banned", "deleted"] do
      articles = Content.list_recent_public_articles_by_user(user.id)
      base = BaudrateWeb.Endpoint.url()

      conn
      |> undiscoverable(user)
      |> render_feed(:atom, articles, %{
        title: gettext("%{username}'s articles", username: user.username),
        link: base <> "/users/#{user.username}",
        self_url: base <> "/feeds/users/#{user.username}/atom"
      })
    else
      _ -> send_resp(conn, 404, "Not Found")
    end
  end

  # A member who opted out of discovery (ADR 0073): the feed still works for
  # a reader who subscribed, and search engines are told not to index it.
  defp undiscoverable(conn, %{discoverable: false}),
    do: put_resp_header(conn, "x-robots-tag", "noindex")

  defp undiscoverable(conn, _user), do: conn

  # --- Tag feeds ---

  @doc "Renders the RSS 2.0 feed of local public articles carrying a tag."
  def tag_rss(conn, %{"tag" => tag}), do: render_tag_feed(conn, :rss, tag)

  @doc "Renders the Atom 1.0 feed of local public articles carrying a tag."
  def tag_atom(conn, %{"tag" => tag}), do: render_tag_feed(conn, :atom, tag)

  defp render_tag_feed(conn, format, raw_tag) do
    tag = String.downcase(raw_tag)

    if Regex.match?(@tag_re, tag) do
      articles = Content.list_recent_public_articles_by_tag(tag)
      base = BaudrateWeb.Endpoint.url()
      suffix = if format == :rss, do: "rss", else: "atom"

      render_feed(conn, format, articles, %{
        title: gettext("Articles tagged #%{tag}", tag: tag),
        link: base <> "/tags/" <> URI.encode(tag),
        description: gettext("Recent articles tagged #%{tag}", tag: tag),
        self_url: base <> "/feeds/tags/" <> URI.encode(tag) <> "/" <> suffix
      })
    else
      send_resp(conn, 404, "Not Found")
    end
  end

  # --- Helpers ---

  defp get_public_board(slug) do
    case Baudrate.Repo.get_by(Content.Board, slug: slug) do
      %{min_role_to_view: "guest"} = board -> board
      _ -> nil
    end
  end

  # sobelow_skip ["XSS.ContentType", "XSS.SendResp"]
  defp render_feed(conn, format, articles, meta) do
    updated = newest_date(articles)
    language = Gettext.get_locale(BaudrateWeb.Gettext)
    etag = etag({format, language, meta, articles})
    conn = put_resp_header(conn, "etag", etag)

    # By content, not by date: an article that was deleted, moved or hidden
    # leaves the feed without anything in it getting a newer date.
    if etag in get_req_header(conn, "if-none-match") do
      send_resp(conn, 304, "")
    else
      content_type =
        case format do
          :rss -> "application/rss+xml"
          :atom -> "application/atom+xml"
        end

      assigns =
        Map.merge(meta, %{
          articles: articles,
          language: language,
          updated: updated
        })

      xml = SyndicationFeedXML.render(format, assigns)

      conn
      |> put_resp_content_type(content_type)
      |> put_resp_header("cache-control", "public, max-age=300")
      |> send_resp(200, xml)
    end
  end

  # Atom requires `updated`, also of a feed with nothing in it.
  defp newest_date([]), do: ~U[1970-01-01 00:00:00Z]

  defp newest_date(articles),
    do: articles |> Enum.map(& &1.updated_at) |> Enum.max(DateTime)

  defp etag({format, language, meta, articles}) do
    entries =
      for a <- articles do
        {a.slug, a.title, a.summary, a.body, a.updated_at, SyndicationFeedXML.author_name(a)}
      end

    version = Application.spec(:baudrate, :vsn)
    data = :erlang.term_to_binary({version, format, language, Enum.sort(meta), entries})
    ~s("#{:sha256 |> :crypto.hash(data) |> Base.url_encode64(padding: false)}")
  end
end
