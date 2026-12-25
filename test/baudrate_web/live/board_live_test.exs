defmodule BaudrateWeb.BoardLiveTest do
  use BaudrateWeb.ConnCase

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Baudrate.Repo
  alias Baudrate.Content
  alias Baudrate.Content.{Article, Board, BoardArticle}
  alias Baudrate.Federation.RemoteActor
  alias Baudrate.Setup.Setting

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    user = setup_user("user")
    conn = log_in_user(conn, user)

    board =
      %Board{}
      |> Board.changeset(%{name: "General", slug: "general"})
      |> Repo.insert!()

    {:ok, conn: conn, user: user, board: board}
  end

  test "renders JSON-LD with sioc:Forum and DC meta", %{conn: conn, board: board} do
    {:ok, _lv, html} = live(conn, "/boards/#{board.slug}")

    assert html =~ "application/ld+json"
    assert html =~ "sioc:Forum"
    assert html =~ "DC.title"
  end

  test "renders board page with pagination", %{conn: conn, user: user, board: board} do
    # Create 25 articles
    for i <- 1..25 do
      Content.create_article(
        %{
          title: "Article #{i}",
          body: "Body",
          slug: "pag-art-#{i}-#{System.unique_integer([:positive])}",
          user_id: user.id
        },
        [board.id]
      )
    end

    {:ok, _lv, html} = live(conn, "/boards/general")

    # Should show pagination
    assert html =~ "General"
    # DaisyUI join buttons
    assert html =~ "join-item"
  end

  describe "a new post while the board is open" do
    # Reloading the list moved every article under the reader, so a new post
    # is offered instead, and the list stays where it was until they ask.
    test "is offered, not inserted under the reader", %{conn: conn, board: board} do
      {:ok, lv, _html} = live(conn, "/boards/general")
      other = setup_user("user")

      post_article(board, other, "PubSub Article")

      html = render(lv)
      refute html =~ "PubSub Article"
      assert has_element?(lv, "#board-new-articles-show", "1 new post. Show it")
      assert has_element?(lv, "#board-new-articles-status", "1 new post in this board.")
    end

    test "is shown when the reader asks, and the offer goes away", %{conn: conn, board: board} do
      {:ok, lv, _html} = live(conn, "/boards/general")
      other = setup_user("user")

      post_article(board, other, "First new")
      post_article(board, other, "Second new")
      render(lv)
      assert has_element?(lv, "#board-new-articles-show", "2 new posts. Show them")

      html = lv |> element("#board-new-articles-show") |> render_click()
      assert html =~ "First new"
      assert html =~ "Second new"
      refute has_element?(lv, "#board-new-articles")
      assert_push_event(lv, "focus", %{id: "articles"})
    end

    test "from a later page, showing them goes back to the first", %{
      conn: conn,
      user: user,
      board: board
    } do
      for i <- 1..25, do: post_article(board, user, "Old #{i}")
      {:ok, lv, _html} = live(conn, "/boards/general?page=2")

      post_article(board, setup_user("user"), "Fresh one")
      render(lv)

      lv |> element("#board-new-articles-show") |> render_click()
      assert_patch(lv, "/boards/general")
      assert render(lv) =~ "Fresh one"
    end

    test "the reader's own post is not offered back to them", %{
      conn: conn,
      user: user,
      board: board
    } do
      {:ok, lv, _html} = live(conn, "/boards/general")

      post_article(board, user, "Mine")
      render(lv)

      refute has_element?(lv, "#board-new-articles")
    end

    # A remote article arriving in a second board used to be linked in
    # silently, so a board page never offered it.
    test "a thread cross-posted in from another board is offered", %{
      conn: conn,
      board: board
    } do
      other_board =
        %Board{}
        |> Board.changeset(%{
          name: "Elsewhere",
          slug: "elsewhere-#{System.unique_integer([:positive])}"
        })
        |> Repo.insert!()

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Cross-posted",
            body: "body",
            slug: "xpost-#{System.unique_integer([:positive])}",
            user_id: setup_user("user").id
          },
          [other_board.id]
        )

      {:ok, lv, _html} = live(conn, "/boards/general")
      :ok = Content.cross_post_article(article, [board.id])
      render(lv)

      assert has_element?(lv, "#board-new-articles-show", "1 new post. Show it")
    end

    test "a post by someone the reader blocked is not counted", %{
      conn: conn,
      user: user,
      board: board
    } do
      blocked = setup_user("user")
      {:ok, _} = Baudrate.Auth.block_user(user, blocked)
      {:ok, lv, _html} = live(conn, "/boards/general")

      post_article(board, blocked, "Hidden one")
      render(lv)

      refute has_element?(lv, "#board-new-articles")
    end
  end

  test "board with children shows sub-board cards", %{conn: conn, board: board} do
    _child =
      %Board{}
      |> Board.changeset(%{name: "Sub Board", slug: "sub-board", parent_id: board.id})
      |> Repo.insert!()

    {:ok, _lv, html} = live(conn, "/boards/general")
    assert html =~ "Sub Board"
  end

  test "breadcrumb navigation on sub-board page", %{conn: conn, board: board} do
    child =
      %Board{}
      |> Board.changeset(%{name: "Child Board", slug: "child-board", parent_id: board.id})
      |> Repo.insert!()

    {:ok, _lv, html} = live(conn, "/boards/#{child.slug}")
    # Breadcrumb should contain parent board link
    assert html =~ "General"
    assert html =~ "Child Board"

    {:ok, lv, _html} = live(conn, "/boards/#{child.slug}")
    assert has_element?(lv, "#board-breadcrumb [aria-current='page']", "Child Board")
  end

  test "article like/boost buttons expose aria-pressed and a count-bearing name", %{
    board: board
  } do
    author = setup_user("user")

    {:ok, %{article: article}} =
      Content.create_article(
        %{
          title: "Likeable Article",
          body: "Body",
          slug: "likeable-art-#{System.unique_integer([:positive])}",
          user_id: author.id
        },
        [board.id]
      )

    viewer = setup_user("user")
    conn = log_in_user(Phoenix.ConnTest.build_conn(), viewer)
    {:ok, lv, _html} = live(conn, "/boards/#{board.slug}")

    assert has_element?(
             lv,
             "#board-article-like-#{article.id}[aria-pressed='false'][aria-label='Like, 0 likes']"
           )

    assert has_element?(lv, "#board-article-boost-#{article.id}[aria-pressed='false']")

    lv |> element("#board-article-like-#{article.id}") |> render_click()

    assert has_element?(
             lv,
             "#board-article-like-#{article.id}[aria-pressed='true'][aria-label='Like, 1 like']"
           )
  end

  test "shows comment count on articles", %{conn: conn, user: user, board: board} do
    {:ok, %{article: article}} =
      Content.create_article(
        %{
          title: "Commented Article",
          body: "Body",
          slug: "commented-art-#{System.unique_integer([:positive])}",
          user_id: user.id
        },
        [board.id]
      )

    other_user = setup_user("user")

    for _ <- 1..3 do
      Content.create_comment(%{
        "body" => "A comment",
        "article_id" => article.id,
        "user_id" => other_user.id
      })
    end

    {:ok, _lv, html} = live(conn, "/boards/general")
    assert html =~ "Commented Article"
    assert html =~ "hero-chat-bubble-left-ellipsis"
    assert html =~ "3"
  end

  test "article with new comment bumps to top", %{conn: conn, user: user, board: board} do
    import Ecto.Query
    alias Baudrate.Content.Article

    {:ok, %{article: old_article}} =
      Content.create_article(
        %{
          title: "Elderberry Pancakes",
          body: "Body",
          slug: "old-art-#{System.unique_integer([:positive])}",
          user_id: user.id
        },
        [board.id]
      )

    {:ok, %{article: new_article}} =
      Content.create_article(
        %{
          title: "Zigzag Waffles",
          body: "Body",
          slug: "new-art-#{System.unique_integer([:positive])}",
          user_id: user.id
        },
        [board.id]
      )

    # Comment on the older article to bump it
    other_user = setup_user("user")

    Content.create_comment(%{
      "body" => "Bumping comment",
      "article_id" => old_article.id,
      "user_id" => other_user.id
    })

    # Ensure deterministic ordering regardless of wall-clock timing:
    # bumped article gets a future timestamp, the other gets a past timestamp.
    {1, _} =
      from(a in Article, where: a.id == ^old_article.id)
      |> Repo.update_all(set: [last_activity_at: ~U[2099-01-01 00:00:00Z]])

    {1, _} =
      from(a in Article, where: a.id == ^new_article.id)
      |> Repo.update_all(set: [last_activity_at: ~U[2000-01-01 00:00:00Z]])

    {:ok, _lv, html} = live(conn, "/boards/general")
    {old_pos, _} = :binary.match(html, "Elderberry Pancakes")
    {new_pos, _} = :binary.match(html, "Zigzag Waffles")
    assert old_pos < new_pos, "Article with new comment should appear before newer article"
  end

  test "navigates between pages", %{conn: conn, user: user, board: board} do
    for i <- 1..25 do
      Content.create_article(
        %{
          title: "Article #{i}",
          body: "Body",
          slug: "nav-art-#{i}-#{System.unique_integer([:positive])}",
          user_id: user.id
        },
        [board.id]
      )
    end

    {:ok, lv, _html} = live(conn, "/boards/general?page=2")

    # Should be on page 2
    assert render(lv) =~ "btn-active"
  end

  test "shows board moderators under description", %{conn: conn, board: board} do
    mod_user = setup_user("user")
    Content.add_board_moderator(board.id, mod_user.id)

    {:ok, _lv, html} = live(conn, "/boards/#{board.slug}")

    assert html =~ "Moderated by"
    assert html =~ mod_user.username
  end

  describe "unread indicators" do
    test "shows unread dot for articles with activity after user registration", %{
      conn: conn,
      user: user,
      board: board
    } do
      # Move user registration to the past
      past = DateTime.add(DateTime.utc_now(), -3600, :second)

      Repo.update_all(
        from(u in Baudrate.Setup.User, where: u.id == ^user.id),
        set: [inserted_at: past]
      )

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "New Post", body: "body", slug: "new-post", user_id: user.id},
          [board.id]
        )

      # Activity 30 min ago — after registration but before now
      activity_time =
        DateTime.add(DateTime.utc_now(), -1800, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(a in Article, where: a.id == ^article.id),
        set: [last_activity_at: activity_time]
      )

      {:ok, _lv, html} = live(conn, "/boards/general")
      assert html =~ "rounded-full bg-primary"
    end

    test "mark all as read clears unread indicators", %{
      conn: conn,
      user: user,
      board: board
    } do
      # Move user registration to the past
      past = DateTime.add(DateTime.utc_now(), -3600, :second)

      Repo.update_all(
        from(u in Baudrate.Setup.User, where: u.id == ^user.id),
        set: [inserted_at: past]
      )

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Unread Post", body: "body", slug: "unread-post", user_id: user.id},
          [board.id]
        )

      # Activity 30 min ago — after registration but before now
      activity_time =
        DateTime.add(DateTime.utc_now(), -1800, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(a in Article, where: a.id == ^article.id),
        set: [last_activity_at: activity_time]
      )

      {:ok, lv, html} = live(conn, "/boards/general")
      assert html =~ "mark_all_read"

      html = lv |> element("button[phx-click=mark_all_read]") |> render_click()
      refute html =~ "rounded-full bg-primary"
    end

    test "guests see no unread indicators", %{board: board} do
      guest_conn = build_conn()
      Repo.insert!(%Setting{key: "setup_completed", value: "true"}, on_conflict: :nothing)

      admin = setup_user("admin")

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Guest Post", body: "body", slug: "guest-post", user_id: admin.id},
          [board.id]
        )

      # Even with activity, guests should see no indicators
      activity_time =
        DateTime.add(DateTime.utc_now(), -1800, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(a in Article, where: a.id == ^article.id),
        set: [last_activity_at: activity_time]
      )

      {:ok, _lv, html} = live(guest_conn, "/boards/general")
      refute html =~ "rounded-full bg-primary"
    end
  end

  describe "article timestamp links" do
    test "local article timestamp links to article page", %{
      conn: conn,
      user: user,
      board: board
    } do
      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Local Post",
            body: "Body",
            slug: "local-ts-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, _lv, html} = live(conn, "/boards/general")

      # The timestamp should be wrapped in a link to the article page
      assert html =~ ~s(href="/articles/#{article.slug}")
      # Should NOT have target="_blank" (it's an internal link)
      refute html =~ ~s(href="/articles/#{article.slug}" target="_blank")
    end

    test "federated article timestamp links to source URL", %{conn: conn, board: board} do
      slug = "remote-ts-#{System.unique_integer([:positive])}"
      source_url = "https://remote.example/articles/#{slug}"

      {:ok, actor} =
        %RemoteActor{}
        |> RemoteActor.changeset(%{
          ap_id: "https://remote.example/actor/#{slug}",
          username: "remote_#{slug}",
          domain: "remote.example",
          public_key_pem: "-----BEGIN PUBLIC KEY-----\nMIIBIjANBg==\n-----END PUBLIC KEY-----",
          inbox: "https://remote.example/inbox",
          shared_inbox: "https://remote.example/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now()
        })
        |> Repo.insert()

      {:ok, article} =
        %Article{}
        |> Article.remote_changeset(%{
          title: "Remote Post",
          body: "Remote body",
          slug: slug,
          ap_id: source_url,
          remote_actor_id: actor.id
        })
        |> Repo.insert()

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.insert!(%BoardArticle{
        board_id: board.id,
        article_id: article.id,
        inserted_at: now,
        updated_at: now
      })

      {:ok, _lv, html} = live(conn, "/boards/general")

      # The timestamp should link to the source URL
      assert html =~ ~s(href="#{source_url}")
      # Should open in a new tab with nofollow
      assert html =~ ~s(target="_blank")
      assert html =~ ~s(rel="nofollow noopener noreferrer")
    end
  end

  defp post_article(board, user, title) do
    {:ok, _} =
      Content.create_article(
        %{
          title: title,
          body: "body",
          slug: "new-post-#{System.unique_integer([:positive])}",
          user_id: user.id
        },
        [board.id]
      )
  end

  test "a row of the article list keeps the excerpt and the thumbnails", %{conn: conn} do
    user = setup_user("user")
    slug = "rows-#{System.unique_integer([:positive])}"
    board = Repo.insert!(%Baudrate.Content.Board{name: "Rows", slug: slug})

    {:ok, %{article: article}} =
      Baudrate.Content.create_article(
        %{title: "A photo", body: "An excerpt to read", slug: "#{slug}-photo", user_id: user.id},
        [board.id]
      )

    Repo.insert!(%Baudrate.Content.ArticleImage{
      filename: "#{slug}.webp",
      storage_path: "#{slug}.webp",
      width: 10,
      height: 10,
      article_id: article.id,
      user_id: user.id
    })

    {:ok, lv, _html} = conn |> log_in_user(user) |> live("/boards/#{slug}")

    row = "#articles.row-list #article-#{article.slug}.row-list-item"
    assert has_element?(lv, "#{row} .board-article-digest", "An excerpt to read")
    assert has_element?(lv, "#{row} img.article-thumbnail")
  end
end
