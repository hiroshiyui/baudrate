defmodule BaudrateWeb.ArticleHistoryLive do
  @moduledoc """
  LiveView for displaying an article's edit history.

  Shows all revisions with timestamps and editor names. Selecting a revision
  displays a diff against the previous version, computed with
  `Baudrate.Content.RevisionDiff`.

  Accessible to both guests and authenticated users via `:optional_auth`.
  Board visibility is enforced the same way as `ArticleLive`.
  """

  use BaudrateWeb, :live_view

  alias Baudrate.Content
  alias BaudrateWeb.ArticleHelpers

  @impl true
  def mount(%{"slug" => slug}, _session, socket) do
    article = Content.get_article_by_slug!(slug)
    current_user = socket.assigns.current_user

    # `ArticleHelpers.user_can_view_article?/2`, not a local copy. This module
    # had a fourth implementation of "may this user see this article?" that
    # tested board view roles only — no refusal for a remote row ingested as
    # followers-only or direct, and none for an author whose domain is blocked.
    # So `/articles/:slug` refused such an article while this page, on the same
    # public route scope, rendered its title and revisions.
    if not ArticleHelpers.user_can_view_article?(article, current_user) do
      redirect_to = if current_user, do: ~p"/", else: ~p"/login"
      {:ok, redirect(socket, to: redirect_to)}
    else
      revisions = Content.list_article_revisions(article.id)

      {:ok,
       socket
       |> assign(:article, article)
       |> assign(:revisions, revisions)
       |> assign(:selected_index, nil)
       |> assign(:page_title, gettext("Edit History — %{title}", title: article.title))}
    end
  end

  @impl true
  def handle_event("select_revision", %{"index" => index_str}, socket) do
    case Integer.parse(index_str) do
      {index, ""} when index in 0..(length(socket.assigns.revisions) - 1)//1 ->
        {:noreply,
         socket
         |> assign(:selected_index, index)
         |> push_event("focus", %{id: "article-history-diff-heading"})}

      _ ->
        {:noreply, socket}
    end
  end

  @doc """
  Computes a diff between two strings, as `{tag, text}` tuples where `tag` is
  `:eq`, `:ins` or `:del`. Bounded: see `Baudrate.Content.RevisionDiff`.
  """
  defdelegate compute_diff(old_text, new_text), to: Content.RevisionDiff, as: :compute

  @doc """
  Returns the previous revision (older) relative to the given index.
  Revisions are ordered newest-first, so index+1 is the previous version.
  If no previous revision exists, the article's current state is used as
  a conceptual "first" — but in practice the oldest revision *is* the
  first snapshot, and there's nothing before it.
  """
  def get_previous_revision(revisions, index) do
    Enum.at(revisions, index + 1)
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}
end
