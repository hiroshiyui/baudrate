defmodule BaudrateWeb.ViewRightsTest do
  @moduledoc """
  What a reader may not open, no other surface may tell them about: the
  findings of the security audit of 2026-12-25 on board view rights. Each test
  is the refusal; the ordinary case is covered beside the feature.
  """
  use BaudrateWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Baudrate.{Content, Federation, Repo}
  alias Baudrate.Content.{Article, Board, BoardArticle, Comment}
  alias Baudrate.Federation.{RemoteActor, TimelineItem, UserFollow}
  alias Baudrate.Setup.Setting

  setup do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    staff_name = "Backroom#{System.unique_integer([:positive])}"

    %{
      user: setup_user("user"),
      open: board("Lobby"),
      staff: board(staff_name, min_role_to_view: "moderator"),
      staff_name: staff_name
    }
  end

  defp board(name, attrs \\ []) do
    %Board{}
    |> Board.changeset(
      Map.merge(
        %{name: name, slug: "vr-#{System.unique_integer([:positive])}"},
        Map.new(attrs)
      )
    )
    |> Repo.insert!()
  end

  defp article(author, boards, attrs \\ %{}) do
    n = System.unique_integer([:positive])

    {:ok, %{article: article}} =
      Content.create_article(
        Map.merge(
          %{title: "Post #{n}", body: "Body #{n}", slug: "vr-#{n}", user_id: author.id},
          attrs
        ),
        Enum.map(boards, & &1.id)
      )

    article
  end

  defp link(article, board),
    do: Repo.insert!(%BoardArticle{article_id: article.id, board_id: board.id})

  defp move_out_of_sight(article, board) do
    Repo.delete_all(from(ba in BoardArticle, where: ba.article_id == ^article.id))
    link(article, board)
  end

  defp remote_actor do
    n = System.unique_integer([:positive])

    Repo.insert!(%RemoteActor{
      ap_id: "https://remote.example/users/v#{n}",
      username: "v#{n}",
      domain: "remote.example",
      public_key_pem: "fake",
      inbox: "https://remote.example/users/v#{n}/inbox",
      actor_type: "Person",
      fetched_at: DateTime.utc_now(:second)
    })
  end

  defp remote_article(actor, boards, visibility) do
    n = System.unique_integer([:positive])

    {:ok, %{article: article}} =
      Content.create_remote_article(
        %{
          title: "Withheld title #{n}",
          body: "Withheld body #{n}",
          slug: "vrr-#{n}",
          ap_id: "https://remote.example/articles/#{n}",
          remote_actor_id: actor.id,
          visibility: visibility
        },
        Enum.map(boards, & &1.id)
      )

    article
  end

  describe "search by address" do
    # The page also asks the address's own server; nobody answers here.
    setup do
      Req.Test.stub(Baudrate.Federation.HTTPClient, &Plug.Conn.send_resp(&1, 404, ""))
      :ok
    end

    test "a stored post its page refuses is not shown", %{conn: conn, user: user, staff: staff} do
      actor = remote_actor()
      conn = log_in_user(conn, user)

      deleted = remote_article(actor, [], "public")

      Repo.update_all(from(a in Article, where: a.id == ^deleted.id),
        set: [deleted_at: DateTime.utc_now(:second)]
      )

      for refused <- [
            remote_article(actor, [], "followers_only"),
            remote_article(actor, [], "direct"),
            remote_article(actor, [staff], "public"),
            deleted
          ] do
        {:ok, lv, _html} = live(conn, "/search?q=#{URI.encode_www_form(refused.ap_id)}")
        html = render_async(lv)

        refute html =~ refused.title
        refute html =~ refused.body
        refute html =~ "/articles/#{refused.slug}"
      end
    end

    test "a stored public post still is", %{conn: conn, user: user} do
      shown = remote_article(remote_actor(), [], "public")

      {:ok, lv, _html} =
        live(log_in_user(conn, user), "/search?q=#{URI.encode_www_form(shown.ap_id)}")

      assert render_async(lv) =~ shown.title
    end
  end

  describe "an open page" do
    test "sends nothing more once the article is out of the reader's sight",
         %{conn: conn, user: user, open: open, staff: staff} do
      article = article(user, [open])
      {:ok, lv, _html} = live(log_in_user(conn, setup_user("user")), "/articles/#{article.slug}")

      move_out_of_sight(article, staff)
      Content.PubSub.broadcast_to_article(article.id, :article_updated, %{article_id: article.id})
      assert_redirect(lv, "/")
    end

    test "refuses the next page of comments too",
         %{conn: conn, user: user, open: open, staff: staff} do
      article = article(user, [open])
      {:ok, lv, _html} = live(log_in_user(conn, setup_user("user")), "/articles/#{article.slug}")

      move_out_of_sight(article, staff)

      assert {:error, {:redirect, %{to: "/"}}} =
               render_patch(lv, "/articles/#{article.slug}?page=2")
    end

    test "moving an article tells the pages open on it",
         %{conn: conn, user: user, open: open, staff: staff} do
      article = article(user, [open])
      {:ok, lv, _html} = live(log_in_user(conn, setup_user("user")), "/articles/#{article.slug}")

      article = Repo.preload(article, :boards)
      assert {:ok, _} = Content.move_article_to_board(article, open, staff, setup_user("admin"))
      assert_redirect(lv, "/")
    end

    test "a board closed to its reader stops updating", %{conn: conn, user: user, open: open} do
      {:ok, lv, _html} = live(log_in_user(conn, setup_user("user")), "/boards/#{open.slug}")

      {:ok, _} = Content.update_board(open, %{min_role_to_view: "moderator"})
      article(user, [open], %{title: "After closing"})
      assert_redirect(lv, "/")
    end
  end

  describe "the names of boards the reader cannot open" do
    test "are left off every page a cross-posted article appears on",
         %{conn: conn, user: user, open: open, staff: staff, staff_name: name} do
      article = article(user, [open], %{title: "Crossposted", body: "Words #crosstag"})
      link(article, staff)

      {:ok, _} =
        Content.create_comment(%{
          "body" => "mine",
          "article_id" => article.id,
          "user_id" => user.id
        })

      {:ok, _} = Content.bookmark_article(user.id, article.id)
      conn = log_in_user(conn, user)

      for path <- [
            "/articles/#{article.slug}",
            "/users/#{user.username}",
            "/users/#{user.username}/articles",
            "/tags/crosstag",
            "/bookmarks",
            "/timeline",
            "/search?q=Crossposted"
          ] do
        {:ok, _lv, html} = live(conn, path)
        assert html =~ "Crossposted", "#{path} does not show the article"
        refute html =~ name, "#{path} names the staff board"
        refute html =~ staff.slug, "#{path} links the staff board"
      end

      moderator = log_in_user(build_conn(), setup_user("moderator"))
      {:ok, _lv, html} = live(moderator, "/articles/#{article.slug}")
      assert html =~ name
    end
  end

  test "a profile counts only the posts its reader may open", %{open: open, staff: staff} do
    author = setup_user("moderator")

    for board <- [open, staff] do
      article = article(author, [board])

      {:ok, _} =
        Content.create_comment(%{
          "body" => "x",
          "article_id" => article.id,
          "user_id" => author.id
        })
    end

    assert Content.count_articles_by_user(author.id) == 1
    assert Content.count_comments_by_user(author.id) == 1
    assert Content.count_articles_by_user(author.id, viewer: author) == 2
    assert Content.count_comments_by_user(author.id, viewer: author) == 2
  end

  test "activity in a private sub-board does not show on its parent", %{user: user, open: open} do
    child = board("Hidden child", parent_id: open.id, min_role_to_view: "moderator")
    author = setup_user("moderator")
    article(author, [child])

    assert Content.last_activity_by_board([open.id], user) == %{}
    assert Content.last_activity_by_board([open.id]) == %{}
    assert Map.has_key?(Content.last_activity_by_board([open.id], author), open.id)

    Repo.update_all(Article, set: [last_activity_at: DateTime.add(DateTime.utc_now(:second), 60)])
    refute open.id in Content.unread_board_ids(user, [open.id])
    assert open.id in Content.unread_board_ids(setup_user("moderator"), [open.id])
  end

  test "comment counts leave out replies nobody is shown", %{user: user, open: open} do
    article = article(user, [open])

    for visibility <- ["public", "followers_only"] do
      Repo.insert!(%Comment{
        body: "reply",
        ap_id: "https://remote.example/c/#{System.unique_integer([:positive])}",
        article_id: article.id,
        remote_actor_id: remote_actor().id,
        visibility: visibility
      })
    end

    %{comment_counts: counts} = Content.paginate_articles_for_board(open)
    assert counts[article.id] == 1
  end

  test "tag suggestions name no tag from a private board or a deleted article",
       %{user: user, open: open, staff: staff} do
    article(user, [open], %{body: "#zqopen"})
    article(user, [staff], %{body: "#zqstaff"})
    gone = article(user, [open], %{body: "#zqgone"})
    {:ok, _} = Content.soft_delete_article(gone, deleted_by: user.id)

    assert Content.search_tags("zq", viewer: user) == ["zqopen"]
    assert Content.search_tags("zq") == ["zqopen"]
    assert Content.search_tags("zq", viewer: setup_user("moderator")) == ["zqopen", "zqstaff"]
  end

  test "the timeline drops replies from a thread its member can no longer open",
       %{user: user, open: open, staff: staff} do
    article = article(user, [open])

    {:ok, _} =
      Content.create_comment(%{
        "body" => "mine",
        "article_id" => article.id,
        "user_id" => user.id
      })

    other = setup_user("user")

    {:ok, _} =
      Content.create_comment(%{
        "body" => "secret reply",
        "article_id" => article.id,
        "user_id" => other.id
      })

    assert %{total: 3, items: items} = Federation.list_timeline_items(user)
    assert Enum.count(items, &(&1.source == :local_comment)) == 2

    # Their own article stays: only the thread around it is out of sight.
    move_out_of_sight(article, staff)
    assert %{total: 1, items: [%{source: :local}]} = Federation.list_timeline_items(user)
  end

  describe "linking an article that already exists into another board" do
    test "a forward does not publish what staff keep in a private board",
         %{user: user, open: open, staff: staff} do
      actor = remote_actor()

      Repo.insert!(%UserFollow{
        user_id: user.id,
        remote_actor_id: actor.id,
        state: "accepted",
        ap_id: "https://local.example/f/#{System.unique_integer([:positive])}"
      })

      kept = remote_article(actor, [staff], "public")

      item =
        Repo.insert!(%TimelineItem{
          remote_actor_id: actor.id,
          activity_type: "Create",
          object_type: "Note",
          ap_id: kept.ap_id,
          body: kept.body,
          body_html: "<p>x</p>",
          visibility: "public",
          published_at: DateTime.utc_now(:second)
        })

      assert Content.forward_timeline_item_to_board(item, open, user) == {:error, :unauthorized}

      # Staff can see it, and still may not widen it by forwarding.
      moderator = setup_user("moderator")

      Repo.insert!(%UserFollow{
        user_id: moderator.id,
        remote_actor_id: actor.id,
        state: "accepted",
        ap_id: "https://local.example/f/#{System.unique_integer([:positive])}"
      })

      assert Content.forward_timeline_item_to_board(item, open, moderator) ==
               {:error, :unauthorized}

      assert board_ids(kept) == [staff.id]

      Repo.update_all(from(a in Article, where: a.id == ^kept.id),
        set: [deleted_at: DateTime.utc_now(:second)]
      )

      assert Content.forward_timeline_item_to_board(item, open, user) == {:error, :not_found}
    end

    test "forwarding the article itself does not widen it, whoever does it", ctx do
      members = board("Members", min_role_to_view: "user")
      kept = article(setup_user("user"), [members])
      author = Repo.get!(Baudrate.Setup.User, kept.user_id) |> Repo.preload(:role)

      for actor <- [ctx.user, author, setup_user("moderator"), setup_user("admin")] do
        assert Content.forward_article_to_board(kept, ctx.open, actor) == {:error, :unauthorized}
      end

      # A page opened while it was public says so no longer.
      stale = %{kept | boards: [ctx.open]}
      other = board("Other lobby")
      assert Content.forward_article_to_board(stale, other, ctx.user) == {:error, :unauthorized}
      assert board_ids(kept) == [members.id]

      # Between boards of the same reach it is allowed as before.
      peers = board("Members too", min_role_to_view: "user")
      assert {:ok, _} = Content.forward_article_to_board(kept, peers, ctx.user)

      {:ok, lv, _} = build_conn() |> log_in_user(ctx.user) |> live("/articles/#{kept.slug}")
      render_click(lv, "toggle_forward_search")
      refute render_change(lv, "search_forward_board", %{"query" => "lobby"}) =~ "Other lobby"
      wide = article(author, [ctx.open])
      {:ok, lv, _} = build_conn() |> log_in_user(ctx.user) |> live("/articles/#{wide.slug}")
      render_click(lv, "toggle_forward_search")
      assert render_change(lv, "search_forward_board", %{"query" => "lobby"}) =~ "Other lobby"
    end

    test "an arriving copy does not either", %{open: open, staff: staff} do
      kept = remote_article(remote_actor(), [staff], "public")
      Content.cross_post_article(kept, [open.id])
      assert board_ids(kept) == [staff.id]

      shared = remote_article(remote_actor(), [], "public")
      Content.cross_post_article(shared, [open.id])
      assert board_ids(shared) == [open.id]
    end

    defp board_ids(article),
      do:
        Repo.all(
          from(ba in BoardArticle, where: ba.article_id == ^article.id, select: ba.board_id)
        )
  end

  test "an article deleted meanwhile cannot be edited back", %{user: user, open: open} do
    stale = article(user, [open])

    {:ok, _} =
      Content.soft_delete_article(Repo.preload(stale, [:boards, :user]), deleted_by: user.id)

    assert Content.update_article(stale, %{body: "again"}, user) == {:error, :not_found}
    refute Repo.reload!(stale).body =~ "again"

    live_one = article(user, [open])

    {:ok, comment} =
      Content.create_comment(%{
        "body" => "said",
        "article_id" => live_one.id,
        "user_id" => user.id
      })

    comment = Repo.preload(comment, [:article, :user])
    {:ok, _} = Content.soft_delete_comment(comment, deleted_by: user.id)
    assert {:error, _} = Content.update_comment(comment, %{"body" => "again"}, user)
    refute Repo.reload!(comment).body =~ "again"
  end

  describe "a moderator's open page" do
    test "gives no right over a board the article has since joined", ctx do
      mod = ctx.user
      {:ok, _} = Content.add_board_moderator(ctx.open.id, mod.id)
      stale = Repo.preload(article(setup_user("user"), [ctx.open]), :boards)

      assert {:ok, _} = Content.toggle_pin_article(stale, mod)
      link(stale, board("Annex"))

      assert {:error, :unauthorized} = Content.toggle_pin_article(stale, mod)
      assert {:error, :unauthorized} = Content.toggle_lock_article(stale, mod)
      assert {:error, :unauthorized} = Content.soft_delete_article(stale, deleted_by: mod)
      refute Repo.reload!(stale).deleted_at
    end
  end

  test "a guest cannot make a profile load more than it offers", ctx do
    article(ctx.user, [ctx.open])
    {:ok, lv, _} = live(build_conn(), "/users/#{ctx.user.username}")

    for event <- ["load_more_activity", "load_more_boosted"],
        _ <- 1..3,
        do: render_click(lv, event)

    assigns = :sys.get_state(lv.pid).socket.assigns
    assert {assigns.activity_limit, assigns.boosted_limit} == {10, 10}
  end

  test "a push does not name an article its reader may no longer open", ctx do
    kept = article(setup_user("user"), [ctx.open], %{title: "Secret title"})

    {:ok, notice} =
      Baudrate.Notification.create_notification(%{
        type: "reply_to_comment",
        user_id: ctx.user.id,
        actor_user_id: kept.user_id,
        article_id: kept.id
      })

    move_out_of_sight(kept, ctx.staff)
    notice = Repo.preload(notice, [:user, :actor_user, :actor_remote_actor, :article, :comment])
    assert Baudrate.Notification.WebPush.build_payload(notice).body == "Secret title"

    shown = Baudrate.Notification.withhold_unviewable_target(notice, ctx.user.id)
    payload = Baudrate.Notification.WebPush.build_payload(shown)
    refute inspect(payload) =~ "Secret" or payload.url =~ kept.slug
  end

  describe "a closed board's name" do
    setup ctx do
      child = board("Annexe", parent_id: ctx.staff.id)
      cross = article(ctx.user, [ctx.open])
      link(cross, ctx.staff)
      Map.merge(ctx, %{child: child, cross: cross})
    end

    test "is not in the breadcrumb, metadata or search result of a board under it", ctx do
      {:ok, _lv, html} = live(ctx.conn, "/boards/#{ctx.child.slug}")
      refute html =~ ctx.staff_name

      page = ctx.conn |> get("/boards/#{ctx.child.slug}") |> html_response(200)
      refute page =~ ctx.staff_name
      refute page =~ ctx.staff.slug

      {:ok, _lv, html} = live(ctx.conn, "/search?tab=boards&q=Annexe")
      assert html =~ "Annexe"
      refute html =~ ctx.staff_name
    end

    test "is not on the edit page of an article filed there too", ctx do
      {:ok, _lv, html} =
        ctx.conn |> log_in_user(ctx.user) |> live("/articles/#{ctx.cross.slug}/edit")

      assert html =~ "Lobby"
      refute html =~ ctx.staff_name
    end

    test "finds nothing as a search filter, unlike an open one's", ctx do
      ids = fn slug, user ->
        "board:#{slug} Post"
        |> Content.search_articles(user: user)
        |> Map.fetch!(:articles)
        |> Enum.map(& &1.id)
      end

      staff = setup_user("moderator") |> Repo.preload(:role)
      assert ctx.cross.id in ids.(ctx.open.slug, nil)
      refute ctx.cross.id in ids.(ctx.staff.slug, nil)
      assert ctx.cross.id in ids.(ctx.staff.slug, staff)

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "needle",
          "article_id" => ctx.cross.id,
          "user_id" => ctx.user.id
        })

      found = fn slug ->
        "board:#{slug} needle" |> Content.search_comments(user: nil) |> Map.fetch!(:comments)
      end

      assert [%{id: id}] = found.(ctx.open.slug)
      assert id == comment.id
      assert [] = found.(ctx.staff.slug)
    end

    test "a board's metadata names its real parent", ctx do
      open_child = board("Annexe two", parent_id: ctx.open.id)
      page = ctx.conn |> get("/boards/#{open_child.slug}") |> html_response(200)
      [_, jsonld] = Regex.run(~r/"sioc:has_parent":(\{[^}]*\})/, page)
      assert jsonld =~ ctx.open.slug
    end
  end

  test "an open board that was closed answers none of the reader's events", ctx do
    article(ctx.user, [ctx.open])
    {:ok, lv, _html} = ctx.conn |> log_in_user(ctx.user) |> live("/boards/#{ctx.open.slug}")
    Repo.update!(Ecto.Changeset.change(ctx.open, min_role_to_view: "moderator"))

    render_hook(lv, "show_new_articles", %{})
    assert_redirect(lv, "/")
  end
end
