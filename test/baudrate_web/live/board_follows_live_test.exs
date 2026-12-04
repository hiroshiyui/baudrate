defmodule BaudrateWeb.BoardFollowsLiveTest do
  use BaudrateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Baudrate.Repo
  alias Baudrate.Content
  alias Baudrate.Federation
  alias Baudrate.Federation.RemoteActor
  alias Baudrate.Setup.Setting

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    {:ok, conn: conn}
  end

  defp create_board(attrs \\ %{}) do
    uid = System.unique_integer([:positive])

    default = %{
      name: "Board #{uid}",
      slug: "board-#{uid}",
      min_role_to_view: "guest",
      ap_enabled: true,
      ap_accept_policy: "followers_only"
    }

    %Content.Board{}
    |> Content.Board.changeset(Map.merge(default, attrs))
    |> Repo.insert!()
  end

  defp create_remote_actor(attrs \\ %{}) do
    uid = System.unique_integer([:positive])

    default = %{
      ap_id: "https://remote.example/users/actor-#{uid}",
      username: "actor_#{uid}",
      domain: "remote.example",
      display_name: "Actor #{uid}",
      public_key_pem: "-----BEGIN PUBLIC KEY-----\nfake\n-----END PUBLIC KEY-----",
      inbox: "https://remote.example/users/actor-#{uid}/inbox",
      actor_type: "Person",
      fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
    }

    {:ok, actor} =
      %RemoteActor{}
      |> RemoteActor.changeset(Map.merge(default, attrs))
      |> Repo.insert()

    actor
  end

  describe "access control" do
    test "moderator can access the page", %{conn: conn} do
      user = setup_user("moderator")
      user = Repo.preload(user, :role)
      board = create_board()

      conn = log_in_user(conn, user)
      {:ok, lv, html} = live(conn, ~p"/boards/#{board.slug}/follows")
      assert html =~ "Board Follows"
      assert has_element?(lv, "#board-follows-breadcrumb [aria-current='page']")
      assert has_element?(lv, "#board-follows-search-status[role='status']")
    end

    test "admin can access the page", %{conn: conn} do
      user = setup_user("admin")
      user = Repo.preload(user, :role)
      board = create_board()

      conn = log_in_user(conn, user)
      {:ok, _lv, html} = live(conn, ~p"/boards/#{board.slug}/follows")
      assert html =~ "Board Follows"
    end

    test "regular user is redirected", %{conn: conn} do
      user = setup_user("user")
      user = Repo.preload(user, :role)
      board = create_board()

      conn = log_in_user(conn, user)
      {:ok, conn} = live(conn, ~p"/boards/#{board.slug}/follows") |> follow_redirect(conn)
      assert conn.request_path == "/boards/#{board.slug}"
    end

    test "guest is redirected to login", %{conn: conn} do
      board = create_board()
      {:error, {:redirect, %{to: path}}} = live(conn, ~p"/boards/#{board.slug}/follows")
      assert path =~ "/login"
    end

    test "board moderator (non-admin) can access", %{conn: conn} do
      user = setup_user("user")
      user = Repo.preload(user, :role)
      board = create_board()
      Content.add_board_moderator(board.id, user.id)

      conn = log_in_user(conn, user)
      {:ok, _lv, html} = live(conn, ~p"/boards/#{board.slug}/follows")
      assert html =~ "Board Follows"
    end

    test "non-federated board (ap_enabled false) redirects with error", %{conn: conn} do
      user = setup_user("admin")
      user = Repo.preload(user, :role)
      board = create_board(%{ap_enabled: false})

      conn = log_in_user(conn, user)
      {:ok, conn} = live(conn, ~p"/boards/#{board.slug}/follows") |> follow_redirect(conn)
      assert conn.request_path == "/boards/#{board.slug}"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "not federated"
    end

    test "non-public board (min_role_to_view user) redirects with error", %{conn: conn} do
      user = setup_user("admin")
      user = Repo.preload(user, :role)
      board = create_board(%{min_role_to_view: "user"})

      conn = log_in_user(conn, user)
      {:ok, conn} = live(conn, ~p"/boards/#{board.slug}/follows") |> follow_redirect(conn)
      assert conn.request_path == "/boards/#{board.slug}"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "not federated"
    end
  end

  describe "accept policy change" do
    test "moderator can update accept policy", %{conn: conn} do
      user = setup_user("moderator")
      user = Repo.preload(user, :role)
      board = create_board(%{ap_accept_policy: "followers_only"})

      conn = log_in_user(conn, user)
      {:ok, lv, _html} = live(conn, ~p"/boards/#{board.slug}/follows")

      lv |> element("button", "Open") |> render_click()

      updated_board = Content.get_board!(board.id)
      assert updated_board.ap_accept_policy == "open"
    end
  end

  describe "unfollow" do
    test "moderator can unfollow a remote actor", %{conn: conn} do
      user = setup_user("moderator")
      user = Repo.preload(user, :role)
      board = create_board()
      remote_actor = create_remote_actor()

      {:ok, follow} = Federation.create_board_follow(board, remote_actor)
      Federation.accept_board_follow(follow.ap_id)

      conn = log_in_user(conn, user)
      {:ok, lv, html} = live(conn, ~p"/boards/#{board.slug}/follows")

      assert html =~ remote_actor.username

      lv |> element("button", "Unfollow") |> render_click()

      assert is_nil(Federation.get_board_follow(board.id, remote_actor.id))
      assert_push_event(lv, "focus", %{id: "board-follows-heading"})
    end
  end

  # Removing a board moderator revokes no session; the page re-reads the
  # member's authority before every event.
  describe "a board moderator whose role was taken away" do
    test "cannot change the accept policy from a tab opened before", %{conn: conn} do
      board = create_board(%{ap_accept_policy: "followers_only"})
      user = setup_user("user")
      {:ok, _} = Content.add_board_moderator(board.id, user.id)

      {:ok, lv, _html} = live(log_in_user(conn, user), ~p"/boards/#{board.slug}/follows")
      {1, _} = Content.remove_board_moderator(board.id, user.id)

      assert {:error, {:live_redirect, %{to: to}}} =
               render_click(lv, "update_policy", %{"policy" => "open"})

      assert to == "/boards/#{board.slug}"
      assert Repo.reload!(board).ap_accept_policy == "followers_only"
    end

    test "cannot follow a remote actor as the board", %{conn: conn} do
      board = create_board()
      user = setup_user("user")
      actor = create_remote_actor()
      {:ok, _} = Content.add_board_moderator(board.id, user.id)

      {:ok, lv, _html} = live(log_in_user(conn, user), ~p"/boards/#{board.slug}/follows")
      {1, _} = Content.remove_board_moderator(board.id, user.id)

      assert {:error, {:live_redirect, _}} =
               render_click(lv, "follow", %{"id" => to_string(actor.id)})

      assert Federation.list_board_follows(board.id) == []
    end
  end

  # ADR 0029: a silenced account makes no follows, a board follow included —
  # it publishes a Follow and routes the actor's posts into the board.
  describe "a silenced board moderator" do
    test "cannot follow a remote actor as the board, and can still unfollow", %{conn: conn} do
      board = create_board()
      user = setup_user("user")
      admin = setup_user("admin")
      actor = create_remote_actor()
      followed = create_remote_actor()
      {:ok, _} = Content.add_board_moderator(board.id, user.id)
      {:ok, _} = Federation.follow_remote_actor_as_board(board, followed, admin)

      {:ok, _} =
        Baudrate.Auth.issue_sanction(admin, user, "silence",
          reason: "Spam",
          expires_at: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
        )

      {:ok, lv, _html} = live(log_in_user(conn, user), ~p"/boards/#{board.slug}/follows")

      html = render_click(lv, "follow", %{"id" => to_string(actor.id)})
      refute html =~ "Board follow request sent."
      refute Enum.any?(Federation.list_board_follows(board.id), &(&1.remote_actor_id == actor.id))

      assert {:error, :account_silenced} =
               Federation.follow_remote_actor_as_board(board, actor, user)

      render_click(lv, "unfollow", %{"id" => to_string(followed.id)})
      assert Federation.list_board_follows(board.id) == []
    end
  end
end
