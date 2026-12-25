defmodule BaudrateWeb.ArticleHistoryLiveTest do
  use BaudrateWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Baudrate.Repo
  alias Baudrate.Content
  alias Baudrate.Content.Board
  alias Baudrate.Setup.Setting

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    user = setup_user("user")
    conn = log_in_user(conn, user)

    board =
      %Board{}
      |> Board.changeset(%{name: "General", slug: "general-hist"})
      |> Repo.insert!()

    {:ok, %{article: article}} =
      Content.create_article(
        %{title: "Test Article", body: "Original body", slug: "hist-article", user_id: user.id},
        [board.id]
      )

    {:ok, conn: conn, user: user, board: board, article: article}
  end

  test "renders history page with revisions", %{conn: conn, user: user, article: article} do
    {:ok, _updated} =
      Content.update_article(article, %{title: "Updated Title", body: "Updated body"}, user)

    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}/history")
    assert html =~ "Edit History"
    assert html =~ "Updated Title"
    assert html =~ user.username
    assert html =~ "#1"
  end

  test "shows empty state when no revisions exist", %{conn: conn, article: article} do
    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}/history")
    assert html =~ "No edit history available."
  end

  test "shows diff when selecting a revision", %{conn: conn, user: user, article: article} do
    {:ok, a2} =
      Content.update_article(article, %{title: "Second Version", body: "Second body"}, user)

    {:ok, _a3} =
      Content.update_article(a2, %{title: "Third Version", body: "Third body"}, user)

    {:ok, lv, _html} = live(conn, "/articles/#{article.slug}/history")

    # Select the newest revision (index 0)
    html = lv |> element("button[phx-value-index='0']") |> render_click()

    # Should show the revision content
    assert html =~ "Version #2"
  end

  test "revision table is a plain table with labelled actions and marked selection", %{
    conn: conn,
    user: user,
    article: article
  } do
    {:ok, a2} =
      Content.update_article(article, %{title: "Second Version", body: "Second body"}, user)

    {:ok, _a3} =
      Content.update_article(a2, %{title: "Third Version", body: "Third body"}, user)

    {:ok, lv, _html} = live(conn, "/articles/#{article.slug}/history")

    refute has_element?(lv, "#article-history-table[role]")
    assert has_element?(lv, "#article-history-table th .sr-only", "Actions")
    assert has_element?(lv, "button[phx-value-index='0'][aria-label='View version #2']")

    lv |> element("button[phx-value-index='0']") |> render_click()

    assert has_element?(lv, "tr.article-history-revision-row[aria-current='true']")
    assert has_element?(lv, "ins .article-history-diff-ins-label", "Added:")
    assert has_element?(lv, "del .article-history-diff-del-label", "Removed:")
  end

  test "shows full content for oldest revision (no previous to diff against)", %{
    conn: conn,
    user: user,
    article: article
  } do
    {:ok, _updated} =
      Content.update_article(article, %{title: "Edited", body: "Edited body"}, user)

    {:ok, lv, _html} = live(conn, "/articles/#{article.slug}/history")

    # Select the only revision (index 0, the oldest)
    html = lv |> element("button[phx-value-index='0']") |> render_click()
    assert html =~ "Original body"
  end

  test "redirects guests on restricted board", %{user: user} do
    restricted_board =
      %Board{}
      |> Board.changeset(%{
        name: "Restricted",
        slug: "restricted-hist",
        min_role_to_view: "user"
      })
      |> Repo.insert!()

    {:ok, %{article: restricted_article}} =
      Content.create_article(
        %{title: "Secret", body: "body", slug: "secret-hist", user_id: user.id},
        [restricted_board.id]
      )

    # Guest conn (no auth)
    guest_conn = Phoenix.ConnTest.build_conn()

    assert {:error, {:redirect, %{to: "/login" <> _}}} =
             live(guest_conn, "/articles/#{restricted_article.slug}/history")
  end

  test "article page shows history link when revisions exist", %{
    conn: conn,
    user: user,
    article: article
  } do
    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
    refute html =~ "hero-clock"

    {:ok, _updated} =
      Content.update_article(article, %{title: "Edited", body: "Edited body"}, user)

    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
    assert html =~ "hero-clock"
  end

  describe "board-less articles" do
    test "renders history for board-less article", %{conn: conn, user: user} do
      {:ok, %{article: boardless}} =
        Content.create_article(
          %{
            title: "Boardless History",
            body: "Original body",
            slug: "boardless-history",
            user_id: user.id
          },
          []
        )

      {:ok, _updated} =
        Content.update_article(boardless, %{title: "Edited Boardless", body: "Edited body"}, user)

      {:ok, _lv, html} = live(conn, "/articles/#{boardless.slug}/history")
      assert html =~ "Edit History"
      assert html =~ "Edited Boardless"
    end

    test "guest can view history of board-less article" do
      author = setup_user("user")

      {:ok, %{article: boardless}} =
        Content.create_article(
          %{
            title: "Boardless Guest History",
            body: "Original body",
            slug: "boardless-guest-history",
            user_id: author.id
          },
          []
        )

      {:ok, _updated} =
        Content.update_article(
          boardless,
          %{title: "Edited Guest Boardless", body: "Edited body"},
          author
        )

      guest_conn = Phoenix.ConnTest.build_conn()
      {:ok, _lv, html} = live(guest_conn, "/articles/#{boardless.slug}/history")
      assert html =~ "Edit History"
    end
  end

  test "back link navigates to article", %{conn: conn, user: user, article: article} do
    {:ok, _} =
      Content.update_article(article, %{title: "Edited", body: "Edited body"}, user)

    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}/history")
    assert html =~ ~s(href="/articles/#{article.slug}")
    assert html =~ "Back to article"
  end

  # This page had a fourth copy of "may this user see this article?" that
  # tested board view roles only. `/articles/:slug` refused a remote row
  # ingested as followers-only, and this page — on the same public route scope
  # — rendered its title and revisions. It delegates to
  # `ArticleHelpers.user_can_view_article?/2` now.
  describe "remote rows that were never public" do
    test "a followers-only remote article's history is refused", %{conn: conn, board: board} do
      article = remote_article(board, "followers_only")

      assert {:error, {:redirect, %{to: "/"}}} =
               live(conn, "/articles/#{article.slug}/history")
    end

    test "a direct remote article's history is refused", %{conn: conn, board: board} do
      article = remote_article(board, "direct")

      assert {:error, {:redirect, %{to: "/"}}} =
               live(conn, "/articles/#{article.slug}/history")
    end

    test "a public remote article's history still renders", %{conn: conn, board: board} do
      article = remote_article(board, "public")

      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}/history")
      assert html =~ "Edit History"
    end
  end

  defp remote_article(board, visibility) do
    actor =
      Repo.insert!(%Baudrate.Federation.RemoteActor{
        ap_id: "https://remote.example/users/h#{System.unique_integer([:positive])}",
        username: "h#{System.unique_integer([:positive])}",
        domain: "remote.example",
        inbox: "https://remote.example/inbox",
        actor_type: "Person",
        public_key_pem: "-----BEGIN PUBLIC KEY-----\nstub\n-----END PUBLIC KEY-----",
        fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    author = setup_user("user")

    {:ok, %{article: article}} =
      Content.create_article(
        %{
          title: "Remote History",
          body: "b",
          slug: "hist-remote-#{System.unique_integer([:positive])}",
          user_id: author.id
        },
        [board.id]
      )

    article
    |> Ecto.Changeset.change(%{
      remote_actor_id: actor.id,
      user_id: nil,
      visibility: visibility
    })
    |> Repo.update!()
  end

  test "a version that is not in the list changes nothing", ctx do
    {:ok, _} = Content.update_article(ctx.article, %{title: "Two", body: "Two"}, ctx.user)
    {:ok, lv, _html} = live(ctx.conn, "/articles/#{ctx.article.slug}/history")

    for index <- ["99", "-1", "x"], do: render_hook(lv, "select_revision", %{"index" => index})
    assert render(lv) =~ "Edit History"
  end

  test "a changed content warning is part of the difference", ctx do
    {:ok, _} =
      Content.update_article(ctx.article, %{body: "Original body", summary: "Spiders"}, ctx.user)

    {:ok, _} = ctx.article |> Repo.reload!() |> Content.update_article(%{body: "Three"}, ctx.user)

    {:ok, lv, _html} = live(ctx.conn, "/articles/#{ctx.article.slug}/history")
    lv |> element("button[phx-value-index='0']") |> render_click()
    assert has_element?(lv, "[id^=article-history-warning]", "Spiders")
  end
end
