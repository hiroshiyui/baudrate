defmodule BaudrateWeb.GuestEventGuardTest do
  @moduledoc """
  Gate: on the pages guests browse, a guest may send only the events a page
  lists in `GuestEventGuard`; any other event is refused with a flash, and the
  page process survives. Before, a guest sending a member's event by hand
  (`toggle_like`, `submit_comment`, …) crashed it on `current_user.id`.

  The events are read from each page's own `handle_event/3` clauses, so a new
  handler is covered the day it is written.
  """
  use BaudrateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Baudrate.Content
  alias Baudrate.Repo
  alias Baudrate.Setup.Setting
  alias BaudrateWeb.GuestEventGuard

  setup do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    author = setup_user("user")

    board =
      %Content.Board{}
      |> Content.Board.changeset(%{
        name: "Guarded",
        slug: "guarded-#{System.unique_integer([:positive])}"
      })
      |> Repo.insert!()

    {:ok, %{article: article}} =
      Content.create_article(
        %{
          title: "Guarded",
          body: "body",
          slug: "guarded-#{System.unique_integer([:positive])}",
          user_id: author.id
        },
        [board.id]
      )

    {:ok, comment} =
      Content.create_comment(%{body: "a comment", article_id: article.id, user_id: author.id})

    %{author: author, board: board, article: article, comment: comment}
  end

  defp events_of(view) do
    path = view.module_info(:compile)[:source] |> to_string()

    Regex.scan(~r/def handle_event\("([a-z_]+)"/, File.read!(path), capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  defp pages(ctx) do
    [
      {BaudrateWeb.ArticleLive, "/articles/#{ctx.article.slug}"},
      {BaudrateWeb.BoardLive, "/boards/#{ctx.board.slug}"},
      {BaudrateWeb.UserProfileLive, "/users/#{ctx.author.username}"},
      {BaudrateWeb.SearchLive, "/search"},
      {BaudrateWeb.PolicyLive, "/terms"},
      {BaudrateWeb.ArticleHistoryLive, "/articles/#{ctx.article.slug}/history"},
      {BaudrateWeb.CommentHistoryLive, "/comments/#{ctx.comment.id}/history"}
    ]
  end

  test "a guest's member-only events are refused, and the page survives", ctx do
    for {view, path} <- pages(ctx) do
      {:ok, lv, _html} = live(build_conn(), path)
      member_events = events_of(view) -- GuestEventGuard.guest_events(view)

      for event <- member_events do
        params = %{"id" => to_string(ctx.comment.id), "board-id" => to_string(ctx.board.id)}
        html = render_hook(lv, event, params)

        assert html =~ "Please sign in to do that.",
               "#{inspect(view)} let a guest's #{inspect(event)} through"

        assert Process.alive?(lv.pid)
      end
    end
  end

  test "the guard is mounted on every page in the guests' live session" do
    routes =
      for %{metadata: %{phoenix_live_view: {view, _, _, %{name: :public_browsable} = session}}} <-
            BaudrateWeb.Router.__routes__(),
          do: {view, session}

    assert routes != []

    for {view, %{extra: %{on_mount: hooks}}} <- routes do
      assert Enum.any?(hooks, &match?(%{id: {GuestEventGuard, :default}}, &1)),
             "#{inspect(view)} is browsable by guests without GuestEventGuard"
    end
  end

  test "a guest event a page lists still works for a guest", ctx do
    {:ok, lv, _html} = live(build_conn(), "/articles/#{ctx.article.slug}/history")
    refute render_hook(lv, "select_revision", %{"index" => "0"}) =~ "Please sign in to do that."
  end

  test "a member's events pass the guard", %{conn: conn, article: article} do
    member = setup_user("user")
    {:ok, lv, _html} = live(log_in_user(conn, member), "/articles/#{article.slug}")
    refute render_click(lv, "toggle_like", %{}) =~ "Please sign in to do that."
  end
end
