defmodule BaudrateWeb.ArticleLiveTest do
  use BaudrateWeb.ConnCase

  import Ecto.Query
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
      |> Board.changeset(%{name: "General", slug: "general-art"})
      |> Repo.insert!()

    {:ok, %{article: article}} =
      Content.create_article(
        %{
          title: "Test Article",
          body: "Article body text",
          slug: "test-article",
          user_id: user.id
        },
        [board.id]
      )

    {:ok, conn: conn, user: user, board: board, article: article}
  end

  test "renders JSON-LD with sioc:Post and DC meta", %{conn: conn, article: article} do
    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")

    assert html =~ "application/ld+json"
    assert html =~ "sioc:Post"
    assert html =~ "DC.title"
    assert html =~ "DC.creator"
  end

  test "renders article with edit/delete buttons for author", %{conn: conn, article: article} do
    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
    assert html =~ "Test Article"
    assert html =~ "Edit"
    assert html =~ "Delete"
  end

  test "does not show edit/delete for non-author", %{article: article} do
    Repo.insert!(%Setting{key: "registration_mode", value: "open"})
    other_user = setup_user("user")

    conn =
      Phoenix.ConnTest.build_conn()
      |> log_in_user(other_user)

    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
    assert html =~ "Test Article"
    refute html =~ "hero-pencil-square"
  end

  test "deletes article and redirects", %{conn: conn, article: article} do
    {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

    lv |> element("button[phx-click=delete_article]") |> render_click()

    assert_redirect(lv)
  end

  test "renders comment section", %{conn: conn, article: article} do
    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
    assert html =~ "Comments"
    assert html =~ "Write a comment"
  end

  test "posts a comment", %{conn: conn, article: article} do
    {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

    html =
      lv
      |> form("form[phx-submit=submit_comment]", comment: %{body: "Great article!"})
      |> render_submit()

    assert html =~ "Great article!"
  end

  # ADR 0065: the composer submits, so a comment that must wait for a
  # moderator is held rather than published, and the member is told where it
  # went rather than seeing it vanish.
  test "a comment held for review is not shown, and the member is told", %{
    conn: conn,
    article: article
  } do
    Repo.insert!(%Setting{key: "hold_first_posts", value: "5"})
    newcomer = setup_user("user")
    {:ok, lv, _html} = live(log_in_user(conn, newcomer), "/articles/#{article.slug}")

    html =
      lv
      |> form("form[phx-submit=submit_comment]", comment: %{body: "My very first words"})
      |> render_submit()

    assert html =~ "once a moderator has looked at it"
    refute html =~ "My very first words"
    assert Content.list_comments_for_article(article) == []
    assert [%{kind: "comment"}] = Baudrate.Moderation.HeldPosts.list_for_author(newcomer.id)
  end

  test "a comment a filter refuses says so without naming the filter", %{
    conn: conn,
    article: article
  } do
    admin = setup_user("admin")

    {:ok, _} =
      Baudrate.Moderation.ContentFilters.create_filter(
        %{"pattern" => "casino", "kind" => "word", "action" => "block"},
        admin
      )

    {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

    html =
      lv
      |> form("form[phx-submit=submit_comment]", comment: %{body: "Casino tonight"})
      |> render_submit()

    assert html =~ "doesn&#39;t allow"
    refute html =~ "casino"
    assert Content.list_comments_for_article(article) == []
  end

  test "updates comment list when new comment is posted via PubSub", %{
    conn: conn,
    user: user,
    article: article
  } do
    {:ok, lv, html} = live(conn, "/articles/#{article.slug}")
    refute html =~ "PubSub comment here"

    # Create a comment from another process (simulates another user)
    Content.create_comment(%{
      "body" => "PubSub comment here",
      "article_id" => article.id,
      "user_id" => user.id
    })

    # The LiveView should re-render with the new comment
    assert render(lv) =~ "PubSub comment here"
  end

  test "announces a comment by another user through a status region", %{
    conn: conn,
    article: article
  } do
    other = setup_user("user")
    {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

    assert has_element?(lv, "#comments-live-status[role='status']")
    refute has_element?(lv, "#comments[aria-live]")

    Content.create_comment(%{
      "body" => "Announced comment",
      "article_id" => article.id,
      "user_id" => other.id
    })

    assert has_element?(lv, "#comments-live-status", "New comment by #{other.username}")
  end

  test "updates comment list when comment is deleted via PubSub", %{
    conn: conn,
    user: user,
    article: article
  } do
    {:ok, comment} =
      Content.create_comment(%{
        "body" => "Will be deleted remotely",
        "article_id" => article.id,
        "user_id" => user.id
      })

    {:ok, lv, html} = live(conn, "/articles/#{article.slug}")
    assert html =~ "Will be deleted remotely"

    # Delete the comment from another process
    Content.soft_delete_comment(comment, deleted_by: comment.user_id)

    # The LiveView should re-render without the deleted comment
    refute render(lv) =~ "Will be deleted remotely"
  end

  test "displays author signature after article body", %{conn: conn, user: user, article: article} do
    {:ok, _updated_user} = Baudrate.Auth.update_signature(user, "My **awesome** signature")

    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
    assert html =~ "Signature"
    assert html =~ "awesome"
  end

  test "comment pagination controls appear when root comments exceed per_page", %{
    conn: conn,
    user: user,
    article: article
  } do
    # Create 21 root comments (exceeds default per_page of 20)
    for i <- 1..21 do
      Content.create_comment(%{
        "body" => "Root comment #{i}",
        "article_id" => article.id,
        "user_id" => user.id
      })
    end

    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
    # Pagination should render with next-page button
    assert html =~ "join-item btn btn-sm btn-active"
    assert html =~ "»"
  end

  test "renders board-less article for authenticated user", %{conn: conn, user: user} do
    {:ok, %{article: boardless}} =
      Content.create_article(
        %{title: "Boardless Post", body: "No boards", slug: "boardless-post", user_id: user.id},
        []
      )

    {:ok, _lv, html} = live(conn, "/articles/#{boardless.slug}")
    assert html =~ "Boardless Post"
  end

  test "renders board-less article for guest visitor" do
    author = setup_user("user")

    {:ok, %{article: boardless}} =
      Content.create_article(
        %{
          title: "Guest Viewable",
          body: "Public post",
          slug: "guest-viewable",
          user_id: author.id
        },
        []
      )

    conn = Phoenix.ConnTest.build_conn()
    {:ok, _lv, html} = live(conn, "/articles/#{boardless.slug}")
    assert html =~ "Guest Viewable"
  end

  describe "remove_from_board" do
    setup %{board: board} do
      %{board: board |> Board.changeset(%{ap_enabled: false}) |> Repo.update!()}
    end

    # An article in no board is public, so the author of a one-board article
    # must not be able to empty it — not even with a crafted event.
    test "the last board is refused", %{conn: conn, board: board, article: article} do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      refute has_element?(lv, "#article-menu-remove-board-#{board.id}")

      html = render_click(lv, "remove_from_board", %{"board-id" => to_string(board.id)})
      refute html =~ "Article removed from"

      assert [%{id: id}] = Repo.preload(article, :boards, force: true).boards
      assert id == board.id
    end

    test "after one of two boards goes, the other offers no removal", %{
      conn: conn,
      board: board,
      article: article
    } do
      other =
        %Board{}
        |> Board.changeset(%{name: "Second", slug: "second-art"})
        |> Repo.insert!()

      Content.add_article_to_board(article, other.id)

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      lv |> element("#article-menu-remove-board-#{other.id}") |> render_click()

      assert [%{id: id}] = Repo.preload(article, :boards, force: true).boards
      assert id == board.id
      refute has_element?(lv, "#article-menu-remove-board-#{board.id}")
    end
  end

  describe "moving to another board (7C)" do
    test "a moderator of both boards moves it, and it is logged", %{
      conn: conn,
      board: board,
      article: article
    } do
      target =
        %Board{}
        |> Board.changeset(%{name: "Elsewhere", slug: "elsewhere-art"})
        |> Repo.insert!()

      moderator = setup_user("moderator")
      {:ok, lv, _html} = live(log_in_user(conn, moderator), "/articles/#{article.slug}")

      lv |> element("#article-menu-move") |> render_click()
      assert has_element?(lv, ~s(#article-move-to option[value="#{target.id}"]))
      refute has_element?(lv, ~s(#article-move-to option[value="#{board.id}"]))

      html =
        lv
        |> form("#article-move-form", %{from_id: board.id, to_id: target.id})
        |> render_submit()

      assert html =~ "Article moved to Elsewhere."
      assert [%{id: id}] = Repo.preload(article, :boards, force: true).boards
      assert id == target.id

      assert Repo.exists?(
               from(l in Baudrate.Moderation.Log,
                 where: l.action == "move_article" and l.target_id == ^article.id
               )
             )
    end

    test "with nowhere to move it, focus lands on the panel's heading", %{
      conn: conn,
      board: board,
      article: article
    } do
      moderator = setup_user("user")
      {:ok, _} = Content.add_board_moderator(board.id, moderator.id)
      {:ok, lv, _html} = live(log_in_user(conn, moderator), "/articles/#{article.slug}")

      lv |> element("#article-menu-move") |> render_click()
      assert has_element?(lv, "#article-move-no-targets")
      assert_push_event(lv, "focus", %{id: "article-move-heading"})
    end

    test "the author is offered nothing, and a crafted move is refused", %{
      conn: conn,
      board: board,
      article: article
    } do
      target =
        %Board{}
        |> Board.changeset(%{name: "Elsewhere", slug: "elsewhere-art2"})
        |> Repo.insert!()

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")
      refute has_element?(lv, "#article-menu-move")

      render_submit(lv, "move_article", %{
        "from_id" => to_string(board.id),
        "to_id" => to_string(target.id)
      })

      assert [%{id: id}] = Repo.preload(article, :boards, force: true).boards
      assert id == board.id
    end
  end

  describe "toggle_pin" do
    test "admin can pin and unpin an article", %{article: article} do
      admin = setup_user("admin")

      admin_conn =
        Phoenix.ConnTest.build_conn()
        |> log_in_user(admin)

      {:ok, lv, html} = live(admin_conn, "/articles/#{article.slug}")
      assert html =~ "Pin"

      # Pin the article
      lv |> element("button[phx-click=toggle_pin]") |> render_click()
      html = render(lv)
      assert html =~ "Pinned"

      # Unpin the article
      lv |> element("button[phx-click=toggle_pin]") |> render_click()
      html = render(lv)
      refute html =~ "badge-primary"
    end
  end

  describe "toggle_lock" do
    test "admin can lock and unlock an article", %{article: article} do
      admin = setup_user("admin")

      admin_conn =
        Phoenix.ConnTest.build_conn()
        |> log_in_user(admin)

      {:ok, lv, html} = live(admin_conn, "/articles/#{article.slug}")
      assert html =~ "Lock"

      # Lock the article
      lv |> element("button[phx-click=toggle_lock]") |> render_click()
      html = render(lv)
      assert html =~ "Locked"
      assert html =~ "This thread is locked"

      # Unlock the article
      lv |> element("button[phx-click=toggle_lock]") |> render_click()
      html = render(lv)
      refute html =~ "This thread is locked"
    end
  end

  describe "submit_comment authorization" do
    test "rejects forged submit when article is locked", %{conn: conn, article: article} do
      article
      |> Ecto.Changeset.change(locked: true)
      |> Repo.update!()

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      html =
        render_hook(lv, "submit_comment", %{
          "comment" => %{"body" => "Sneaking past the lock"}
        })

      assert html =~ "not allowed to comment"
      refute html =~ "Sneaking past the lock"

      assert Repo.aggregate(
               from(c in Baudrate.Content.Comment, where: c.article_id == ^article.id),
               :count,
               :id
             ) == 0
    end

    test "rejects forged reply when parent_id belongs to a different article",
         %{conn: conn, user: user, article: article} do
      {:ok, %{article: other_article}} =
        Content.create_article(
          %{
            title: "Other Article",
            body: "x",
            slug: "other-article-parent-mismatch",
            user_id: user.id
          },
          []
        )

      {:ok, foreign_parent} =
        Content.create_comment(%{
          "body" => "Foreign parent",
          "article_id" => other_article.id,
          "user_id" => user.id
        })

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      render_hook(lv, "reply_to", %{"id" => Integer.to_string(foreign_parent.id)})

      html =
        render_hook(lv, "submit_comment", %{
          "comment" => %{"body" => "Cross-article forged reply"}
        })

      assert html =~ "Invalid reply target"

      assert Repo.aggregate(
               from(c in Baudrate.Content.Comment,
                 where: c.article_id == ^article.id and c.parent_id == ^foreign_parent.id
               ),
               :count,
               :id
             ) == 0
    end

    test "ignores a client-supplied parent_id that bypasses the reply target check",
         %{conn: conn, user: user, article: article} do
      # No reply_to was chosen, so the only same-article guard is the one on
      # `replying_to`. A raw `comment[parent_id]` used to sail past it.
      {:ok, %{article: other_article}} =
        Content.create_article(
          %{title: "Other", body: "x", slug: "other-article-parent-inject", user_id: user.id},
          []
        )

      {:ok, foreign_parent} =
        Content.create_comment(%{
          "body" => "Foreign parent",
          "article_id" => other_article.id,
          "user_id" => user.id
        })

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      render_hook(lv, "submit_comment", %{
        "comment" => %{
          "body" => "Injected parent",
          "parent_id" => Integer.to_string(foreign_parent.id),
          "ap_id" => "https://mastodon.social/users/victim/statuses/1",
          "article_id" => Integer.to_string(other_article.id),
          "user_id" => "1"
        }
      })

      comment =
        Repo.one!(from(c in Baudrate.Content.Comment, where: c.body == "Injected parent"))

      assert comment.article_id == article.id
      assert comment.user_id == user.id
      assert is_nil(comment.parent_id)
      refute comment.ap_id == "https://mastodon.social/users/victim/statuses/1"
      assert String.starts_with?(comment.ap_id, Baudrate.Federation.base_url())
    end
  end

  describe "delete_comment cross-article guard" do
    test "rejects forged delete of a comment from another article",
         %{user: user, article: article} do
      {:ok, %{article: other_article}} =
        Content.create_article(
          %{
            title: "Other Article 2",
            body: "y",
            slug: "other-article-cross-delete",
            user_id: user.id
          },
          []
        )

      {:ok, foreign_comment} =
        Content.create_comment(%{
          "body" => "Should not be deletable from another article",
          "article_id" => other_article.id,
          "user_id" => user.id
        })

      admin = setup_user("admin")

      admin_conn =
        Phoenix.ConnTest.build_conn()
        |> log_in_user(admin)

      {:ok, lv, _html} = live(admin_conn, "/articles/#{article.slug}")

      html =
        render_hook(lv, "delete_comment", %{"id" => Integer.to_string(foreign_comment.id)})

      assert html =~ "Comment not found"

      assert Repo.get!(Baudrate.Content.Comment, foreign_comment.id).deleted_at == nil
    end
  end

  describe "delete_comment" do
    test "admin can delete a comment", %{user: user, article: article} do
      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Comment to delete",
          "article_id" => article.id,
          "user_id" => user.id
        })

      admin = setup_user("admin")

      admin_conn =
        Phoenix.ConnTest.build_conn()
        |> log_in_user(admin)

      {:ok, lv, html} = live(admin_conn, "/articles/#{article.slug}")
      assert html =~ "Comment to delete"

      lv
      |> element(~s|button[phx-click="delete_comment"][phx-value-id="#{comment.id}"]|)
      |> render_click()

      html = render(lv)
      refute html =~ "Comment to delete"
    end

    test "an author can delete their own comment, but not someone else's",
         %{conn: conn, user: user, article: article} do
      other = setup_user("user")

      {:ok, own} =
        Content.create_comment(%{
          "body" => "Mine",
          "article_id" => article.id,
          "user_id" => user.id
        })

      {:ok, theirs} =
        Content.create_comment(%{
          "body" => "Theirs",
          "article_id" => article.id,
          "user_id" => other.id
        })

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      refute has_element?(lv, ~s|button[phx-click="delete_comment"][phx-value-id="#{theirs.id}"]|)

      lv
      |> element(~s|button[phx-click="delete_comment"][phx-value-id="#{own.id}"]|)
      |> render_click()

      refute has_element?(lv, "#comment-#{own.id}")

      # The server refuses a forged event for someone else's comment.
      render_hook(lv, "delete_comment", %{"id" => Integer.to_string(theirs.id)})
      assert Repo.reload!(theirs).deleted_at == nil
    end

    test "replies to a deleted comment stay visible under a placeholder",
         %{conn: conn, user: user, article: article} do
      other = setup_user("user")

      {:ok, parent} =
        Content.create_comment(%{
          "body" => "Secret parent",
          "article_id" => article.id,
          "user_id" => other.id
        })

      {:ok, reply} =
        Content.create_comment(%{
          "body" => "Surviving reply",
          "article_id" => article.id,
          "user_id" => user.id,
          "parent_id" => parent.id
        })

      {:ok, _} = Content.soft_delete_comment(parent, deleted_by: parent.user_id)

      {:ok, lv, html} = live(conn, "/articles/#{article.slug}")

      assert has_element?(lv, "#comment-deleted-#{parent.id}")
      assert has_element?(lv, "#comment-replies-#{parent.id} #comment-#{reply.id}")
      assert html =~ "Surviving reply"
      refute html =~ "Secret parent"
      refute has_element?(lv, ~s|button[phx-click="delete_comment"][phx-value-id="#{parent.id}"]|)
    end
  end

  describe "reply_to and cancel_reply" do
    test "each reply box starts empty, and focus follows it", ctx do
      [one, two] =
        for body <- ["one", "two"] do
          {:ok, comment} =
            Content.create_comment(%{
              "body" => body,
              "article_id" => ctx.article.id,
              "user_id" => ctx.user.id
            })

          comment
        end

      {:ok, lv, _html} = live(ctx.conn, "/articles/#{ctx.article.slug}")
      render_hook(lv, "reply_to", %{"id" => to_string(one.id)})
      assert_push_event(lv, "focus", %{id: "comment_body"})
      render_hook(lv, "validate_comment", %{"comment" => %{"body" => "meant for one"}})
      assert render(lv) =~ "meant for one"

      render_hook(lv, "reply_to", %{"id" => to_string(two.id)})
      refute render(lv) =~ "meant for one"

      render_hook(lv, "cancel_reply", %{})
      id = "comment-#{two.id}"
      assert_push_event(lv, "focus", %{id: ^id})
      assert has_element?(lv, "##{id}")
    end

    test "clicking reply shows reply form and cancel hides it", %{
      conn: conn,
      user: user,
      article: article
    } do
      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Parent comment",
          "article_id" => article.id,
          "user_id" => user.id
        })

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      # Click reply
      lv
      |> element(~s|button[phx-click="reply_to"][phx-value-id="#{comment.id}"]|)
      |> render_click()

      html = render(lv)
      assert html =~ "cancel_reply"

      # Cancel reply
      lv |> element(~s|button[phx-click="cancel_reply"]|) |> render_click()
      html = render(lv)
      refute html =~ "cancel_reply"
    end
  end

  describe "draft autosave hooks" do
    test "top-level comment form renders with DraftSaveHook", %{
      conn: conn,
      article: article,
      user: user
    } do
      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
      assert html =~ ~s(phx-hook="DraftSaveHook")
      # Per account — see the note in `article_new_live_test.exs`.
      assert html =~ "data-draft-key=\"draft:u#{user.id}:comment:#{article.id}\""
      assert html =~ ~s(data-draft-fields="comment[body]")
      assert html =~ "draft-indicator-comment"
    end

    test "reply form renders with DraftSaveHook and comment-specific key", %{
      conn: conn,
      user: user,
      article: article
    } do
      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Draft reply test",
          "article_id" => article.id,
          "user_id" => user.id
        })

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      lv
      |> element(~s|button[phx-click="reply_to"][phx-value-id="#{comment.id}"]|)
      |> render_click()

      html = render(lv)
      assert html =~ ~s(phx-hook="DraftSaveHook")

      assert html =~
               "data-draft-key=\"draft:u#{user.id}:comment:#{article.id}:reply:#{comment.id}\""
    end
  end

  describe "board-less articles" do
    test "authenticated user can post comments on board-less article", %{conn: conn, user: user} do
      {:ok, %{article: boardless}} =
        Content.create_article(
          %{
            title: "Boardless Commenting",
            body: "Test body",
            slug: "boardless-commenting",
            user_id: user.id
          },
          []
        )

      {:ok, lv, html} = live(conn, "/articles/#{boardless.slug}")
      assert html =~ "Write a comment"

      html =
        lv
        |> form("form[phx-submit=submit_comment]", comment: %{body: "Comment on boardless!"})
        |> render_submit()

      assert html =~ "Comment on boardless!"
    end

    test "admin sees moderation controls on board-less article", %{user: user} do
      {:ok, %{article: boardless}} =
        Content.create_article(
          %{
            title: "Boardless Moderation",
            body: "Test body",
            slug: "boardless-moderation",
            user_id: user.id
          },
          []
        )

      admin = setup_user("admin")

      admin_conn =
        Phoenix.ConnTest.build_conn()
        |> log_in_user(admin)

      {:ok, _lv, html} = live(admin_conn, "/articles/#{boardless.slug}")
      assert html =~ "Pin"
      assert html =~ "Lock"
      assert html =~ "Delete"
    end

    test "locking then unlocking a board-less article restores comment form", %{user: user} do
      {:ok, %{article: boardless}} =
        Content.create_article(
          %{
            title: "Boardless Lock Test",
            body: "Test body",
            slug: "boardless-lock-test",
            user_id: user.id
          },
          []
        )

      admin = setup_user("admin")

      admin_conn =
        Phoenix.ConnTest.build_conn()
        |> log_in_user(admin)

      {:ok, lv, _html} = live(admin_conn, "/articles/#{boardless.slug}")

      # Lock the article
      lv |> element("button[phx-click=toggle_lock]") |> render_click()
      html = render(lv)
      assert html =~ "This thread is locked"

      # Unlock the article
      lv |> element("button[phx-click=toggle_lock]") |> render_click()
      html = render(lv)
      refute html =~ "This thread is locked"
      assert html =~ "Write a comment"
    end
  end

  describe "forward a comment to a board" do
    test "is rate limited like forwarding an article", %{
      conn: conn,
      user: user,
      board: board,
      article: article
    } do
      {:ok, comment} =
        Content.create_comment(%{body: "Forward this", article_id: article.id, user_id: user.id})

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")
      render_click(lv, "toggle_comment_forward", %{"id" => to_string(comment.id)})

      BaudrateWeb.RateLimiter.Sandbox.set_response({:deny, 60_000})

      html = render_click(lv, "forward_comment_to_board", %{"board-id" => to_string(board.id)})
      assert html =~ "Too many actions"

      refute Repo.exists?(
               from(a in Baudrate.Content.Article,
                 where: a.forwarded_from_comment_id == ^comment.id
               )
             )
    end
  end

  describe "forward to board" do
    test "shows forward button for board-less articles owned by user", %{conn: conn, user: user} do
      {:ok, %{article: boardless}} =
        Content.create_article(
          %{
            title: "Forward Me",
            body: "No board yet",
            slug: "forward-me",
            user_id: user.id
          },
          []
        )

      {:ok, _lv, html} = live(conn, "/articles/#{boardless.slug}")
      assert html =~ "Forward to Board"
    end

    test "shows forward button for forwardable articles in boards", %{
      conn: conn,
      article: article
    } do
      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
      assert html =~ "Forward to Board"
    end

    test "does not show forward button for non-forwardable articles in boards (other user)", %{
      user: user
    } do
      board =
        %Board{}
        |> Board.changeset(%{name: "NF Board", slug: "nf-board-live"})
        |> Repo.insert!()

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Non Forwardable",
            body: "body",
            slug: "non-fwd-live",
            user_id: user.id,
            forwardable: false
          },
          [board.id]
        )

      other = setup_user("user")
      other_conn = build_conn() |> log_in_user(other)
      {:ok, _lv, html} = live(other_conn, "/articles/#{article.slug}")
      refute html =~ "Forward to Board"
    end

    test "shows forward button for other user's public board-less articles", %{user: user} do
      {:ok, %{article: boardless}} =
        Content.create_article(
          %{
            title: "Others Forward",
            body: "Not mine",
            slug: "others-forward",
            user_id: user.id
          },
          []
        )

      other = setup_user("user")

      other_conn =
        Phoenix.ConnTest.build_conn()
        |> log_in_user(other)

      {:ok, _lv, html} = live(other_conn, "/articles/#{boardless.slug}")
      assert html =~ "Forward to Board"
    end

    test "does not show forward button for followers_only articles", %{user: user} do
      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "FO Article",
            body: "Private content",
            slug: "fo-article-live",
            user_id: user.id
          },
          []
        )

      # A row written before local composers dropped followers-only (D1).
      Repo.update_all(from(a in Baudrate.Content.Article, where: a.id == ^article.id),
        set: [visibility: "followers_only"]
      )

      other = setup_user("user")

      other_conn =
        Phoenix.ConnTest.build_conn()
        |> log_in_user(other)

      {:ok, _lv, html} = live(other_conn, "/articles/#{article.slug}")
      refute html =~ "Forward to Board"
    end

    test "autocomplete search returns board results", %{conn: conn, user: user} do
      _target_board =
        %Board{}
        |> Board.changeset(%{name: "Target Board", slug: "target-fwd"})
        |> Repo.insert!()

      {:ok, %{article: boardless}} =
        Content.create_article(
          %{
            title: "Search Forward",
            body: "body",
            slug: "search-forward",
            user_id: user.id
          },
          []
        )

      {:ok, lv, _html} = live(conn, "/articles/#{boardless.slug}")

      # Open search
      lv |> element("button[phx-click=toggle_forward_search]") |> render_click()

      # Search for board
      html =
        lv
        |> form("form[phx-change=search_forward_board]", %{query: "Target"})
        |> render_change()

      assert html =~ "Target Board"
    end

    test "forward action moves article to board and shows flash", %{conn: conn, user: user} do
      target_board =
        %Board{}
        |> Board.changeset(%{name: "Destination", slug: "destination-fwd"})
        |> Repo.insert!()

      {:ok, %{article: boardless}} =
        Content.create_article(
          %{
            title: "Will Forward",
            body: "body",
            slug: "will-forward",
            user_id: user.id
          },
          []
        )

      {:ok, lv, _html} = live(conn, "/articles/#{boardless.slug}")

      # Open search and forward directly
      lv |> element("button[phx-click=toggle_forward_search]") |> render_click()

      lv
      |> form("form[phx-change=search_forward_board]", %{query: "Dest"})
      |> render_change()

      html =
        lv
        |> element(
          ~s|button[phx-click="forward_to_board"][phx-value-board-id="#{target_board.id}"]|
        )
        |> render_click()

      assert html =~ "Article forwarded to board"
    end

    test "admin can forward another user's board-less article", %{user: user} do
      admin = setup_user("admin")

      admin_conn =
        Phoenix.ConnTest.build_conn()
        |> log_in_user(admin)

      target_board =
        %Board{}
        |> Board.changeset(%{name: "Admin Dest", slug: "admin-dest-fwd"})
        |> Repo.insert!()

      {:ok, %{article: boardless}} =
        Content.create_article(
          %{
            title: "Admin Forward",
            body: "body",
            slug: "admin-forward",
            user_id: user.id
          },
          []
        )

      {:ok, lv, html} = live(admin_conn, "/articles/#{boardless.slug}")
      assert html =~ "Forward to Board"

      lv |> element("button[phx-click=toggle_forward_search]") |> render_click()

      lv
      |> form("form[phx-change=search_forward_board]", %{query: "Admin"})
      |> render_change()

      html =
        lv
        |> element(
          ~s|button[phx-click="forward_to_board"][phx-value-board-id="#{target_board.id}"]|
        )
        |> render_click()

      assert html =~ "Article forwarded to board"
    end
  end

  describe "bookmark" do
    test "bookmark toggle exposes aria-pressed state", %{conn: conn, article: article} do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")
      assert has_element?(lv, "#article-bookmark-toggle[aria-pressed='false']")
      refute has_element?(lv, "#article-bookmark-toggle[aria-label]")

      lv |> element("#article-bookmark-toggle") |> render_click()
      assert has_element?(lv, "#article-bookmark-toggle[aria-pressed='true']")
    end

    test "article menu trigger declares a collapsed popup and menu is not tabbable", %{
      conn: conn,
      article: article
    } do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      assert has_element?(
               lv,
               "#article-menu-trigger[aria-haspopup='true'][aria-expanded='false']"
             )

      refute has_element?(lv, "#article-menu[tabindex]")
    end

    test "toggle bookmark button", %{conn: conn, article: article} do
      {:ok, lv, html} = live(conn, "/articles/#{article.slug}")
      # Should show unbookmarked state
      assert html =~ "Bookmark"
      refute html =~ "Bookmarked"

      # Click to bookmark
      lv |> element(~s|button[phx-click="toggle_bookmark"]|) |> render_click()
      html = render(lv)
      assert html =~ "Bookmarked"

      # Click to unbookmark
      lv |> element(~s|button[phx-click="toggle_bookmark"]|) |> render_click()
      html = render(lv)
      assert html =~ "hero-bookmark"
      refute html =~ "hero-bookmark-solid"
    end

    test "guest does not see bookmark button", %{article: article} do
      conn = Phoenix.ConnTest.build_conn()
      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
      refute html =~ "toggle_bookmark"
    end

    test "toggle comment bookmark button", %{conn: conn, user: user, article: article} do
      {:ok, comment} =
        Content.create_comment(%{
          "body" => "A bookmarkable comment",
          "article_id" => article.id,
          "user_id" => user.id
        })

      {:ok, lv, html} = live(conn, "/articles/#{article.slug}")
      assert html =~ ~s|phx-click="toggle_comment_bookmark"|
      refute Content.comment_bookmarked?(user.id, comment.id)

      selector =
        ~s|button[phx-click="toggle_comment_bookmark"][phx-value-id="#{comment.id}"]|

      html = lv |> element(selector) |> render_click()
      assert html =~ "hero-bookmark-solid"
      assert Content.comment_bookmarked?(user.id, comment.id)

      lv |> element(selector) |> render_click()
      refute Content.comment_bookmarked?(user.id, comment.id)
    end

    test "guest does not see the comment bookmark button", %{user: user, article: article} do
      {:ok, _comment} =
        Content.create_comment(%{
          "body" => "A comment",
          "article_id" => article.id,
          "user_id" => user.id
        })

      conn = Phoenix.ConnTest.build_conn()
      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
      refute html =~ "toggle_comment_bookmark"
    end
  end

  describe "article like" do
    test "non-author can toggle article like", %{article: article} do
      other_user = setup_user("user")
      conn = log_in_user(Phoenix.ConnTest.build_conn(), other_user)

      {:ok, lv, html} = live(conn, "/articles/#{article.slug}")
      # Should show like count and toggle button
      assert html =~ "toggle_like"
      assert html =~ "hero-heart"

      # Click to like
      lv |> element(~s|button[phx-click="toggle_like"]|) |> render_click()
      html = render(lv)
      assert html =~ "hero-heart-solid"

      # Click to unlike
      lv |> element(~s|button[phx-click="toggle_like"]|) |> render_click()
      html = render(lv)
      refute html =~ "hero-heart-solid"
    end

    test "like toggle keeps its visible count as the name and exposes aria-pressed", %{
      article: article
    } do
      other_user = setup_user("user")
      conn = log_in_user(Phoenix.ConnTest.build_conn(), other_user)

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")
      assert has_element?(lv, "#article-like-toggle[aria-pressed='false']", "0 Likes")
      refute has_element?(lv, "#article-like-toggle[aria-label]")
      assert has_element?(lv, "#article-boost-toggle[aria-pressed='false']")

      lv |> element("#article-like-toggle") |> render_click()
      assert has_element?(lv, "#article-like-toggle[aria-pressed='true']", "1 Like")
    end

    test "author does not see like toggle button", %{conn: conn, article: article} do
      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
      refute html =~ "toggle_like"
    end

    test "guest sees like count but no toggle button", %{article: article} do
      conn = Phoenix.ConnTest.build_conn()
      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
      refute html =~ "toggle_like"
      # Should still render the heart icon (non-interactive)
      assert html =~ "hero-heart"
    end
  end

  describe "comment like" do
    test "non-author can toggle comment like", %{article: article, user: user} do
      {:ok, comment} =
        Content.create_comment(%{
          "body" => "A likeable comment",
          "article_id" => article.id,
          "user_id" => user.id
        })

      other_user = setup_user("user")
      conn = log_in_user(Phoenix.ConnTest.build_conn(), other_user)

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      # Click to like
      lv
      |> element(~s|button[phx-click="toggle_comment_like"][phx-value-id="#{comment.id}"]|)
      |> render_click()

      html = render(lv)
      assert html =~ "hero-heart-solid"

      # Click to unlike
      lv
      |> element(~s|button[phx-click="toggle_comment_like"][phx-value-id="#{comment.id}"]|)
      |> render_click()

      html = render(lv)
      # After unliking, should show empty heart in the comment area
      refute html =~ "hero-heart-solid"
    end

    test "author does not see like toggle on own comment", %{
      conn: conn,
      article: article,
      user: user
    } do
      {:ok, _comment} =
        Content.create_comment(%{
          "body" => "My own comment",
          "article_id" => article.id,
          "user_id" => user.id
        })

      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
      refute html =~ "toggle_comment_like"
    end
  end

  test "threaded replies stay with their root when paginated", %{
    conn: conn,
    user: user,
    article: article
  } do
    # Create 21 root comments so we have 2 pages
    root_comments =
      for i <- 1..21 do
        {:ok, c} =
          Content.create_comment(%{
            "body" => "Root #{i}",
            "article_id" => article.id,
            "user_id" => user.id
          })

        c
      end

    # Add a reply to the first root comment
    first_root = List.first(root_comments)

    {:ok, _reply} =
      Content.create_comment(%{
        "body" => "Reply to first root",
        "article_id" => article.id,
        "user_id" => user.id,
        "parent_id" => first_root.id
      })

    # Page 1 should show the first root and its reply
    {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
    assert html =~ "Root 1"
    assert html =~ "Reply to first root"
  end

  test "visiting article marks it as read", %{conn: conn, user: user, article: article} do
    # No read record before visit
    read =
      Baudrate.Repo.one(
        from(ar in Baudrate.Content.ArticleRead,
          where: ar.user_id == ^user.id and ar.article_id == ^article.id
        )
      )

    assert is_nil(read)

    # Visit the article
    {:ok, _lv, _html} = live(conn, "/articles/#{article.slug}")

    # Now there should be a read record
    read =
      Baudrate.Repo.one(
        from(ar in Baudrate.Content.ArticleRead,
          where: ar.user_id == ^user.id and ar.article_id == ^article.id
        )
      )

    assert read
    assert read.read_at
  end

  describe "remote commenter safety menu" do
    setup %{article: article} do
      BaudrateWeb.RateLimiter.Sandbox.set_global_response({:allow, 1})
      uid = System.unique_integer([:positive])

      actor =
        %Baudrate.Federation.RemoteActor{}
        |> Baudrate.Federation.RemoteActor.changeset(%{
          ap_id: "https://remote.example/users/rc-#{uid}",
          username: "rc_#{uid}",
          domain: "remote.example",
          public_key_pem: "-----BEGIN PUBLIC KEY-----\nfake\n-----END PUBLIC KEY-----",
          inbox: "https://remote.example/users/rc-#{uid}/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert!()

      {:ok, comment} =
        Content.create_remote_comment(%{
          body: "Remote reply",
          body_html: "<p>Remote reply</p>",
          ap_id: "https://remote.example/notes/rc-#{uid}",
          article_id: article.id,
          remote_actor_id: actor.id
        })

      %{actor: actor, comment: comment}
    end

    test "blocking the commenter hides their comments",
         %{conn: conn, user: user, article: article, actor: actor, comment: comment} do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")
      assert has_element?(lv, "#comment-#{comment.id}-block-actor")

      lv |> element("#comment-#{comment.id}-block-actor") |> render_click()

      assert Baudrate.Auth.blocked?(user, actor.ap_id)
      refute has_element?(lv, "#comment-#{comment.id}-block-actor")
      assert_push_event(lv, "focus", %{id: "comments-heading"})
    end

    test "muting the commenter hides their comments",
         %{conn: conn, user: user, article: article, actor: actor, comment: comment} do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")
      lv |> element("#comment-#{comment.id}-mute-actor") |> render_click()

      assert Baudrate.Auth.muted?(user, actor.ap_id)
      refute has_element?(lv, "#comment-#{comment.id}-mute-actor")
    end

    test "the commenter's account can be reported",
         %{conn: conn, article: article, actor: actor, comment: comment} do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      lv |> element("#comment-#{comment.id}-report-actor") |> render_click()
      assert has_element?(lv, "#report-modal-title", "Report Account")

      lv
      |> form("#report-modal form", %{"reason" => "Spam bot", "category" => "spam"})
      |> render_submit()

      assert [%{remote_actor_id: id, comment_id: nil}] =
               Baudrate.Moderation.list_reports(status: "open")

      assert id == actor.id
    end
  end

  describe "submit_report with malformed target IDs" do
    test "handles non-numeric article report target gracefully", %{
      conn: conn,
      article: article
    } do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      # Open report modal with a crafted non-numeric ID
      render_click(lv, "open_report_modal", %{
        "type" => "article",
        "id" => "abc",
        "label" => "test"
      })

      # The submit_report event should not crash the LiveView
      html = render_click(lv, "submit_report", %{"reason" => "spam"})

      assert html =~ "Failed to submit report"
    end

    test "handles non-numeric comment report target gracefully", %{
      conn: conn,
      article: article
    } do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      render_click(lv, "open_report_modal", %{
        "type" => "comment",
        "id" => "not-a-number",
        "label" => "test"
      })

      html = render_click(lv, "submit_report", %{"reason" => "harassment"})

      assert html =~ "Failed to submit report"
    end
  end

  describe "reporting remote content" do
    test "records the remote author as the reported actor, so the report can be forwarded",
         %{conn: conn, user: user, board: board} do
      uid = System.unique_integer([:positive])

      {:ok, actor} =
        %Baudrate.Federation.RemoteActor{}
        |> Baudrate.Federation.RemoteActor.changeset(%{
          ap_id: "https://remote.example/users/r#{uid}",
          username: "r#{uid}",
          domain: "remote.example",
          public_key_pem: elem(Baudrate.Federation.KeyStore.generate_keypair(), 0),
          inbox: "https://remote.example/users/r#{uid}/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()

      {:ok, %{article: article}} =
        Content.create_remote_article(
          %{
            title: "Remote post",
            body: "Body",
            slug: "remote-report-#{uid}",
            ap_id: "https://remote.example/articles/#{uid}",
            remote_actor_id: actor.id
          },
          [board.id]
        )

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      render_click(lv, "open_report_modal", %{
        "type" => "article",
        "id" => Integer.to_string(article.id),
        "label" => article.title
      })

      render_click(lv, "submit_report", %{"reason" => "spam", "category" => "spam"})

      assert [report] = Baudrate.Moderation.list_reports(status: "open")
      assert report.reporter_id == user.id
      assert report.article_id == article.id
      assert report.remote_actor_id == actor.id
    end

    test "refuses a report naming another article's id", %{
      conn: conn,
      article: article,
      user: user
    } do
      {:ok, %{article: other}} =
        Content.create_article(
          %{title: "Other", body: "B", slug: "other-report-target", user_id: user.id},
          []
        )

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      render_click(lv, "open_report_modal", %{
        "type" => "article",
        "id" => Integer.to_string(other.id),
        "label" => "x"
      })

      assert render_click(lv, "submit_report", %{"reason" => "spam"}) =~ "Failed to submit report"
    end
  end

  describe "view original link" do
    test "is absent for local articles", %{conn: conn, article: article} do
      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
      # The article-actions "View original" link renders a hero-link icon;
      # the title-attribute-only link above the article body does not.
      refute html =~ "hero-link"
    end

    test "is shown for bot articles with a source URL", %{
      conn: conn,
      user: user,
      board: board
    } do
      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "RSS Feed Article",
            body: "<p>From RSS</p>",
            slug: "rss-feed-article",
            user_id: user.id,
            url: "https://example.com/original-post"
          },
          [board.id],
          trusted: true
        )

      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
      assert html =~ "hero-link"
      assert html =~ "https://example.com/original-post"
    end

    test "is shown for AP remote articles", %{conn: conn, board: board} do
      remote_actor =
        %Baudrate.Federation.RemoteActor{}
        |> Baudrate.Federation.RemoteActor.changeset(%{
          ap_id: "https://remote.example/users/bob",
          username: "bob",
          domain: "remote.example",
          display_name: "Bob",
          public_key_pem: "-----BEGIN PUBLIC KEY-----\nfake\n-----END PUBLIC KEY-----",
          inbox: "https://remote.example/users/bob/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now()
        })
        |> Repo.insert!()

      remote_article =
        %Baudrate.Content.Article{}
        |> Baudrate.Content.Article.remote_changeset(%{
          title: "Remote Article",
          body: "<p>Remote body</p>",
          slug: "remote-article-test",
          ap_id: "https://remote.example/articles/42",
          url: "https://remote.example/articles/42",
          remote_actor_id: remote_actor.id
        })
        |> Repo.insert!()

      Repo.insert!(%Baudrate.Content.BoardArticle{
        article_id: remote_article.id,
        board_id: board.id
      })

      {:ok, _lv, html} = live(conn, "/articles/#{remote_article.slug}")
      assert html =~ "hero-link"
      assert html =~ "https://remote.example/articles/42"
    end
  end

  describe "mention autocomplete" do
    test "mention_suggest returns local users", %{conn: conn, article: article} do
      other = setup_user("user")
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      render_hook(lv, "mention_suggest", %{"prefix" => String.slice(other.username, 0, 4)})

      assert_push_event(lv, "mention_suggestions", %{users: users})
      usernames = Enum.map(users, & &1.username)
      assert other.username in usernames
    end

    test "mention_suggest includes remote commenters", %{conn: conn, article: article} do
      remote_actor =
        %Baudrate.Federation.RemoteActor{}
        |> Baudrate.Federation.RemoteActor.changeset(%{
          ap_id: "https://remote.example/users/alice",
          username: "alice",
          domain: "remote.example",
          display_name: "Alice",
          public_key_pem: "-----BEGIN PUBLIC KEY-----\nfake\n-----END PUBLIC KEY-----",
          inbox: "https://remote.example/users/alice/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now()
        })
        |> Repo.insert!()

      # Create a remote comment on this article
      %Baudrate.Content.Comment{}
      |> Baudrate.Content.Comment.remote_changeset(%{
        body: "Hello from the fediverse!",
        article_id: article.id,
        remote_actor_id: remote_actor.id,
        ap_id: "https://remote.example/notes/1"
      })
      |> Repo.insert!()

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      render_hook(lv, "mention_suggest", %{"prefix" => "ali"})

      assert_push_event(lv, "mention_suggestions", %{users: users})

      remote_users = Enum.filter(users, &(&1.type == "remote"))
      refute remote_users == []
      assert Enum.any?(remote_users, &(&1.username == "alice" and &1.domain == "remote.example"))
    end

    test "mention_suggest excludes current user", %{conn: conn, user: user, article: article} do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      render_hook(lv, "mention_suggest", %{"prefix" => String.slice(user.username, 0, 4)})

      assert_push_event(lv, "mention_suggestions", %{users: users})
      usernames = Enum.map(users, & &1.username)
      refute user.username in usernames
    end
  end

  describe "forwarded PubSub messages from count hooks" do
    test "survives a DM event broadcast to the logged-in viewer", %{
      conn: conn,
      user: user,
      article: article
    } do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      # The unread DM/notification count hooks forward these events to the
      # underlying LiveView; without a catch-all handle_info the view crashes.
      Baudrate.Messaging.PubSub.broadcast_to_user(user.id, :dm_received, %{conversation_id: 1})
      Baudrate.Notification.PubSub.broadcast_to_user(user.id, :notification_created, %{id: 1})

      # Process is still alive and rendering — no FunctionClauseError.
      assert render(lv) =~ "Test Article"
    end
  end

  describe "editing a comment" do
    setup %{user: user, article: article} do
      {:ok, comment} =
        Content.create_comment(%{
          "body" => "what I said at first",
          "article_id" => article.id,
          "user_id" => user.id
        })

      {:ok, comment: comment}
    end

    test "the author is offered the control", %{conn: conn, article: article, comment: comment} do
      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")

      assert html =~ "comment-edit-button"
      assert html =~ ~s(phx-value-id="#{comment.id}")
    end

    test "nobody else is, not even an admin", %{article: article} do
      for role <- ["user", "admin"] do
        other = setup_user(role)
        conn = log_in_user(build_conn(), other)
        {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")

        refute html =~ "comment-edit-button",
               "#{role} was offered an edit control on somebody else's comment"
      end
    end

    test "a guest is not", %{article: article} do
      {:ok, _lv, html} = live(build_conn(), "/articles/#{article.slug}")
      refute html =~ "comment-edit-button"
    end

    test "opening the form, saving, and seeing the result", %{
      conn: conn,
      article: article,
      comment: comment
    } do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      html =
        lv
        |> element(~s|button[phx-click="edit_comment"][phx-value-id="#{comment.id}"]|)
        |> render_click()

      assert html =~ "comment-edit-form-#{comment.id}"

      html =
        lv
        |> form("#comment-edit-form-#{comment.id}", comment_edit: %{body: "what I meant"})
        |> render_submit()

      assert html =~ "what I meant"
      refute html =~ "comment-edit-form-#{comment.id}"
      assert Repo.get!(Content.Comment, comment.id).body == "what I meant"
    end

    test "the form renders its value back after a change, so typing is not erased", %{
      conn: conn,
      article: article,
      comment: comment
    } do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      lv
      |> element(~s|button[phx-click="edit_comment"][phx-value-id="#{comment.id}"]|)
      |> render_click()

      # LiveView patches every input in a `phx-change` form back to the value
      # the server rendered. A handler that does not assign the params back
      # wipes what was typed the moment a sibling field changes.
      html =
        lv
        |> form("#comment-edit-form-#{comment.id}", comment_edit: %{body: "half a thought"})
        |> render_change()

      assert html =~ "half a thought"
    end

    test "saving works without the form's hidden id, from the open editor alone", %{
      conn: conn,
      article: article,
      comment: comment
    } do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      lv
      |> element(~s|button[phx-click="edit_comment"][phx-value-id="#{comment.id}"]|)
      |> render_click()

      # `@editing` holds an integer and `parse_id/1` takes only a binary, so
      # this path was silently dead until it was read as the integer it is.
      render_submit(lv, "save_comment_edit", %{"comment_edit" => %{"body" => "no hidden id"}})

      assert Repo.get!(Content.Comment, comment.id).body == "no hidden id"
    end

    test "cancelling leaves the comment alone", %{conn: conn, article: article, comment: comment} do
      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      lv
      |> element(~s|button[phx-click="edit_comment"][phx-value-id="#{comment.id}"]|)
      |> render_click()

      html = lv |> element(~s|button[phx-click="cancel_comment_edit"]|) |> render_click()

      refute html =~ "comment-edit-form-#{comment.id}"
      assert Repo.get!(Content.Comment, comment.id).body == "what I said at first"
    end

    test "a client-supplied id for a comment on another article is refused", %{
      conn: conn,
      user: user,
      board: board,
      article: article
    } do
      {:ok, %{article: elsewhere}} =
        Content.create_article(
          %{title: "Elsewhere", body: "Body", slug: "elsewhere-edit", user_id: user.id},
          [board.id]
        )

      {:ok, other_comment} =
        Content.create_comment(%{
          "body" => "not on this page",
          "article_id" => elsewhere.id,
          "user_id" => user.id
        })

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      render_click(lv, "edit_comment", %{"id" => to_string(other_comment.id)})

      render_submit(lv, "save_comment_edit", %{
        "comment_id" => to_string(other_comment.id),
        "comment_edit" => %{"body" => "reached across"}
      })

      assert Repo.get!(Content.Comment, other_comment.id).body == "not on this page"
    end

    test "a guest sending the events by hand changes nothing", %{
      article: article,
      comment: comment
    } do
      # The page is `:optional_auth`, so a guest holds a live socket and can
      # push any event name at it.
      {:ok, lv, _html} = live(build_conn(), "/articles/#{article.slug}")

      render_click(lv, "edit_comment", %{"id" => to_string(comment.id)})

      render_submit(lv, "save_comment_edit", %{
        "comment_id" => to_string(comment.id),
        "comment_edit" => %{"body" => "a guest wrote this"}
      })

      render_blur(lv, "save_image_alt", %{"id" => "1", "value" => "a guest wrote this"})

      assert Repo.get!(Content.Comment, comment.id).body == "what I said at first"
    end

    test "an edited comment shows the marker and links to its history", %{
      conn: conn,
      user: user,
      article: article,
      comment: comment
    } do
      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
      refute html =~ "comment-edited-link"

      {:ok, _} = Content.update_comment(comment, %{"body" => "revised"}, user)

      {:ok, _lv, html} = live(conn, "/articles/#{article.slug}")
      assert html =~ "comment-edited-link"
      assert html =~ "/comments/#{comment.id}/history"
    end
  end

  # ADR 0081: a syndicated article shows its first paragraph and collapses the
  # rest, pointing the reader at the source.
  describe "syndicated article body" do
    defp syndicated_article(board, body, slug) do
      bot = setup_user("user")
      Repo.update_all(from(u in Baudrate.Setup.User, where: u.id == ^bot.id), set: [is_bot: true])

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Feed entry",
            body: body,
            slug: slug,
            user_id: bot.id,
            url: "https://news.example/posts/1"
          },
          [board.id],
          trusted: true
        )

      article
    end

    test "shows the first paragraph and collapses the rest", %{conn: conn, board: board} do
      article =
        syndicated_article(board, "First paragraph.\n\nSecond paragraph.\n\nThird.", "feed-multi")

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      assert has_element?(lv, ".article-body", "First paragraph.")
      refute has_element?(lv, ".article-body:not(#article-body-rest *)", "Second paragraph.")
      assert has_element?(lv, "details#article-body-rest", "Second paragraph.")
      assert has_element?(lv, "details#article-body-rest", "Third.")
      assert has_element?(lv, "#article-body-rest-toggle", "Show the rest")

      assert has_element?(
               lv,
               ~s(#article-source-link[href="https://news.example/posts/1"]),
               "news.example"
             )
    end

    test "a single paragraph has nothing to collapse", %{conn: conn, board: board} do
      article = syndicated_article(board, "Only one paragraph.", "feed-single")

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      assert has_element?(lv, ".article-body", "Only one paragraph.")
      refute has_element?(lv, "#article-body-rest")
      refute has_element?(lv, "#article-source-notice")
    end

    test "a member's article is never collapsed", %{conn: conn, user: user, board: board} do
      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Mine",
            body: "One.\n\nTwo.\n\nThree.",
            slug: "member-multi",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      assert has_element?(lv, ".article-body", "Three.")
      refute has_element?(lv, "#article-body-rest")
    end
  end

  describe "a page open while the article is locked" do
    test "loses its comment form, and gets it back", %{conn: conn} do
      author = setup_user("user")

      board =
        Repo.insert!(
          Baudrate.Content.Board.changeset(%Baudrate.Content.Board{}, %{
            name: "Lock",
            slug: "lock-live"
          })
        )

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "T", body: "B", slug: "lock-live-a", user_id: author.id},
          [board.id]
        )

      admin = setup_user("admin")
      {:ok, locked} = Content.toggle_lock_article(article, admin)

      # Opened on a locked article: the upload the form needs is not there yet.
      {:ok, lv, _html} = conn |> log_in_user(author) |> live("/articles/#{article.slug}")
      refute has_element?(lv, ".article-comment-form-wrapper")

      {:ok, open} = Content.toggle_lock_article(locked, admin)
      assert has_element?(lv, ".article-comment-form-wrapper")

      {:ok, _} = Content.toggle_lock_article(open, admin)
      refute has_element?(lv, ".article-comment-form-wrapper")
    end
  end

  test "a thread too large for one page offers the rest of its replies", %{conn: conn} do
    author = setup_user("user")
    now = DateTime.utc_now(:second)

    article =
      Repo.insert!(%Baudrate.Content.Article{
        title: "T",
        body: "B",
        slug: "many-replies",
        user_id: author.id
      })

    root =
      Repo.insert!(%Baudrate.Content.Comment{
        body: "root",
        article_id: article.id,
        user_id: author.id
      })

    row = %{
      body: "reply",
      article_id: article.id,
      user_id: author.id,
      parent_id: root.id,
      inserted_at: now,
      updated_at: now
    }

    Repo.insert_all(Baudrate.Content.Comment, List.duplicate(row, 120))
    {:ok, lv, _html} = live(conn, "/articles/many-replies")

    assert has_element?(lv, "#comments-more-replies")
    lv |> element("#comments-show-more-replies") |> render_click()
    refute has_element?(lv, "#comments-more-replies")
    assert_push_event(lv, "focus", %{id: "comment-" <> _})
  end

  test "the header names the author, the board and the date", %{conn: conn} do
    author = setup_user("user")
    slug = "header-#{System.unique_integer([:positive])}"

    boards =
      for n <- 1..2 do
        Baudrate.Repo.insert!(%Baudrate.Content.Board{name: "Board #{n}", slug: "#{slug}-#{n}"})
      end

    for {count, label} <- [{1, "Board"}, {2, "Boards"}] do
      {:ok, %{article: article}} =
        Baudrate.Content.create_article(
          %{title: "T", body: "B", slug: "#{slug}-in-#{count}", user_id: author.id},
          boards |> Enum.take(count) |> Enum.map(& &1.id)
        )

      {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

      assert has_element?(lv, "dl#article-meta dt.article-author-label", "Author")
      assert has_element?(lv, "dl#article-meta dd .article-author", author.username)
      assert lv |> element("dt.article-boards-label") |> render() =~ ~r/>\s*#{label}\s*</
      assert has_element?(lv, "dl#article-meta dd #article-board-#{slug}-1", "Board 1")
      assert has_element?(lv, "dl#article-meta dd time[datetime]")
    end
  end
end
