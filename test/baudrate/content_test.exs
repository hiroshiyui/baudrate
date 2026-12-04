defmodule Baudrate.ContentTest do
  use Baudrate.DataCase

  alias Baudrate.Content
  alias Baudrate.Content.{Article, Board}
  alias Baudrate.Setup
  alias Baudrate.Federation.{KeyStore, RemoteActor}

  setup do
    Setup.seed_roles_and_permissions()
    :ok
  end

  defp create_user(role_name) do
    role = Repo.one!(from r in Setup.Role, where: r.name == ^role_name)

    {:ok, user} =
      %Setup.User{}
      |> Setup.User.registration_changeset(%{
        "username" => "user_#{System.unique_integer([:positive])}",
        "password" => "Password123!x",
        "password_confirmation" => "Password123!x",
        "role_id" => role.id
      })
      |> Repo.insert()

    Repo.preload(user, :role)
  end

  defp create_board(attrs) do
    %Board{}
    |> Board.changeset(attrs)
    |> Repo.insert!()
  end

  defp create_feed_remote_actor do
    uid = System.unique_integer([:positive])

    %Baudrate.Federation.RemoteActor{}
    |> Baudrate.Federation.RemoteActor.changeset(%{
      ap_id: "https://remote.example/users/fi-actor-#{uid}",
      username: "fi_actor_#{uid}",
      domain: "remote.example",
      inbox: "https://remote.example/inbox",
      public_key_pem:
        "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA0\n-----END PUBLIC KEY-----",
      actor_type: "Person",
      fetched_at: DateTime.utc_now()
    })
    |> Repo.insert!()
  end

  # Timeline items are only forwardable/repliable when they are reachable from the
  # acting user's feed — i.e. an accepted follow on the source actor.
  defp follow_remote_actor!(user, actor) do
    %Baudrate.Federation.UserFollow{}
    |> Baudrate.Federation.UserFollow.changeset(%{
      user_id: user.id,
      remote_actor_id: actor.id,
      state: "accepted",
      ap_id: "https://local.example/follows/#{System.unique_integer([:positive])}",
      accepted_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })
    |> Repo.insert!()
  end

  defp build_timeline_item!(actor, visibility) do
    {:ok, timeline_item} =
      Baudrate.Federation.create_timeline_item(%{
        remote_actor_id: actor.id,
        activity_type: "Create",
        object_type: "Note",
        ap_id: "https://remote.example/notes/#{System.unique_integer([:positive])}",
        body: "Feed body",
        body_html: "<p>Feed body</p>",
        visibility: visibility,
        published_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    timeline_item
  end

  # --- Boards ---

  describe "list_top_boards/0" do
    test "returns only top-level boards" do
      parent = create_board(%{name: "Parent", slug: "parent"})
      create_board(%{name: "Child", slug: "child", parent_id: parent.id})

      boards = Content.list_top_boards()
      slugs = Enum.map(boards, & &1.slug)

      assert "parent" in slugs
      refute "child" in slugs
    end

    test "returns boards ordered by position" do
      create_board(%{name: "B", slug: "board-b", position: 2})
      create_board(%{name: "A", slug: "board-a", position: 1})

      boards = Content.list_top_boards()
      assert [%{slug: "board-a"}, %{slug: "board-b"}] = boards
    end

    test "returns empty list when no boards exist" do
      assert Content.list_top_boards() == []
    end
  end

  describe "list_sub_boards/1" do
    test "returns child boards of the given parent" do
      parent = create_board(%{name: "Parent", slug: "parent2"})
      create_board(%{name: "Sub1", slug: "sub1", parent_id: parent.id, position: 1})
      create_board(%{name: "Sub2", slug: "sub2", parent_id: parent.id, position: 2})

      subs = Content.list_sub_boards(parent)
      slugs = Enum.map(subs, & &1.slug)

      assert slugs == ["sub1", "sub2"]
    end

    test "returns empty list when board has no children" do
      parent = create_board(%{name: "Lonely", slug: "lonely"})
      assert Content.list_sub_boards(parent) == []
    end
  end

  describe "get_board_by_slug!/1" do
    test "returns board by slug" do
      create_board(%{name: "Test", slug: "test-board"})
      board = Content.get_board_by_slug!("test-board")
      assert board.name == "Test"
    end

    test "raises when slug not found" do
      assert_raise Ecto.NoResultsError, fn ->
        Content.get_board_by_slug!("nonexistent")
      end
    end
  end

  # --- Article Permission Functions ---

  describe "article permission functions" do
    setup do
      admin = create_user("admin")
      author = create_user("user")
      mod = create_user("moderator")
      other = create_user("user")
      board = create_board(%{name: "Perm Board", slug: "perm-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Perm Test", body: "body", slug: "perm-test", user_id: author.id},
          [board.id]
        )

      {:ok, _} = Content.add_board_moderator(board.id, mod.id)

      %{admin: admin, author: author, mod: mod, other: other, article: article, board: board}
    end

    test "can_edit_article? — admin can edit", %{admin: admin, article: article} do
      assert Content.can_edit_article?(admin, article)
    end

    test "can_edit_article? — author can edit", %{author: author, article: article} do
      assert Content.can_edit_article?(author, article)
    end

    test "can_edit_article? — board mod cannot edit", %{mod: mod, article: article} do
      refute Content.can_edit_article?(mod, article)
    end

    test "can_edit_article? — other user cannot edit", %{other: other, article: article} do
      refute Content.can_edit_article?(other, article)
    end

    test "can_delete_article? — admin can delete", %{admin: admin, article: article} do
      assert Content.can_delete_article?(admin, article)
    end

    test "can_delete_article? — author can delete", %{author: author, article: article} do
      assert Content.can_delete_article?(author, article)
    end

    test "can_delete_article? — board mod can delete", %{mod: mod, article: article} do
      assert Content.can_delete_article?(mod, article)
    end

    test "can_delete_article? — other user cannot delete", %{other: other, article: article} do
      refute Content.can_delete_article?(other, article)
    end

    test "can_pin_article? — admin can pin", %{admin: admin, article: article} do
      assert Content.can_pin_article?(admin, article)
    end

    test "can_pin_article? — board mod can pin", %{mod: mod, article: article} do
      assert Content.can_pin_article?(mod, article)
    end

    test "can_pin_article? — author cannot pin", %{author: author, article: article} do
      refute Content.can_pin_article?(author, article)
    end

    test "can_pin_article? — other user cannot pin", %{other: other, article: article} do
      refute Content.can_pin_article?(other, article)
    end

    test "can_lock_article? — admin can lock", %{admin: admin, article: article} do
      assert Content.can_lock_article?(admin, article)
    end

    test "can_lock_article? — board mod can lock", %{mod: mod, article: article} do
      assert Content.can_lock_article?(mod, article)
    end

    test "can_lock_article? — author cannot lock", %{author: author, article: article} do
      refute Content.can_lock_article?(author, article)
    end

    test "can_lock_article? — other user cannot lock", %{other: other, article: article} do
      refute Content.can_lock_article?(other, article)
    end

    test "soft delete records who deleted the article", %{
      author: author,
      mod: mod,
      article: article
    } do
      {:ok, by_author} = Content.soft_delete_article(article, deleted_by: author.id)
      assert by_author.deleted_by_id == author.id

      {:ok, by_mod} = Content.soft_delete_article(article, deleted_by: mod.id)
      assert by_mod.deleted_by_id == mod.id

      # Remote deletions are authorized by the inbox (the signer owns the
      # object), carry no :deleted_by, and stay unattributed.
      {:ok, unattributed} = Content.soft_delete_article(article, remote: true)
      assert is_nil(unattributed.deleted_by_id)
    end

    test "permissions unchanged on soft-deleted article", %{
      admin: admin,
      author: author,
      mod: mod,
      other: other,
      article: article
    } do
      {:ok, deleted} = Content.soft_delete_article(article, deleted_by: article.user_id)

      assert Content.can_edit_article?(admin, deleted)
      assert Content.can_edit_article?(author, deleted)
      refute Content.can_edit_article?(mod, deleted)
      refute Content.can_edit_article?(other, deleted)

      assert Content.can_delete_article?(admin, deleted)
      assert Content.can_delete_article?(mod, deleted)
      refute Content.can_delete_article?(other, deleted)
    end

    test "permissions unchanged on locked article", %{
      admin: admin,
      author: author,
      mod: mod,
      other: other,
      article: article
    } do
      {:ok, locked} = Content.toggle_lock_article(article, admin)

      assert Content.can_edit_article?(admin, locked)
      assert Content.can_edit_article?(author, locked)
      refute Content.can_edit_article?(mod, locked)
      refute Content.can_edit_article?(other, locked)

      assert Content.can_pin_article?(admin, locked)
      assert Content.can_pin_article?(mod, locked)
      refute Content.can_pin_article?(author, locked)
    end
  end

  describe "can_comment_on_article?/2" do
    test "returns true for user on unlocked article" do
      user = create_user("user")
      board = create_board(%{name: "Comment Board", slug: "comment-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Comment Test", body: "body", slug: "comment-test", user_id: user.id},
          [board.id]
        )

      assert Content.can_comment_on_article?(user, article)
    end

    test "returns false when article is locked" do
      user = create_user("user")
      admin = create_user("admin")
      board = create_board(%{name: "Locked Board", slug: "locked-comment-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Locked Art", body: "body", slug: "locked-art", user_id: user.id},
          [board.id]
        )

      {:ok, locked} = Content.toggle_lock_article(article, admin)
      other = create_user("user")

      refute Content.can_comment_on_article?(other, locked)
    end

    test "returns false when user role below board min_role_to_post" do
      guest = create_user("guest")
      user = create_user("user")

      board =
        create_board(%{
          name: "Mod Post Board",
          slug: "mod-post-board",
          min_role_to_post: "moderator"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Mod Post", body: "body", slug: "mod-post", user_id: user.id},
          [board.id]
        )

      refute Content.can_comment_on_article?(guest, article)
    end

    test "returns false for nil user" do
      user = create_user("user")
      board = create_board(%{name: "Nil User Board", slug: "nil-user-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Nil User", body: "body", slug: "nil-user", user_id: user.id},
          [board.id]
        )

      refute Content.can_comment_on_article?(nil, article)
    end
  end

  describe "can_moderate_article?/2" do
    test "returns true for admin" do
      admin = create_user("admin")
      user = create_user("user")
      board = create_board(%{name: "Mod A Board", slug: "mod-a-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Mod A", body: "body", slug: "mod-a", user_id: user.id},
          [board.id]
        )

      assert Content.can_moderate_article?(admin, article)
    end

    test "returns true for board moderator" do
      mod = create_user("user")
      user = create_user("user")
      board = create_board(%{name: "Mod B Board", slug: "mod-b-board"})
      {:ok, _} = Content.add_board_moderator(board.id, mod.id)

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Mod B", body: "body", slug: "mod-b", user_id: user.id},
          [board.id]
        )

      assert Content.can_moderate_article?(mod, article)
    end

    test "returns false for regular user" do
      regular = create_user("user")
      user = create_user("user")
      board = create_board(%{name: "Mod C Board", slug: "mod-c-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Mod C", body: "body", slug: "mod-c", user_id: user.id},
          [board.id]
        )

      refute Content.can_moderate_article?(regular, article)
    end

    test "returns false for nil user" do
      user = create_user("user")
      board = create_board(%{name: "Mod D Board", slug: "mod-d-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Mod D", body: "body", slug: "mod-d", user_id: user.id},
          [board.id]
        )

      refute Content.can_moderate_article?(nil, article)
    end
  end

  # --- Articles ---

  describe "create_article/2" do
    test "creates article and links to boards" do
      user = create_user("user")
      board = create_board(%{name: "Board", slug: "article-board"})

      attrs = %{
        title: "Hello World",
        body: "This is a test article.",
        slug: "hello-world",
        user_id: user.id
      }

      assert {:ok, %{article: article, board_articles: 1}} =
               Content.create_article(attrs, [board.id])

      assert article.title == "Hello World"
      assert article.slug == "hello-world"
    end

    test "creates article linked to multiple boards" do
      user = create_user("user")
      b1 = create_board(%{name: "B1", slug: "b1"})
      b2 = create_board(%{name: "B2", slug: "b2"})

      attrs = %{
        title: "Cross Post",
        body: "Posted in two boards.",
        slug: "cross-post",
        user_id: user.id
      }

      assert {:ok, %{article: _article, board_articles: 2}} =
               Content.create_article(attrs, [b1.id, b2.id])
    end

    test "rejects article with missing title" do
      user = create_user("user")
      board = create_board(%{name: "Board", slug: "val-board"})

      attrs = %{body: "No title", slug: "no-title", user_id: user.id}

      assert {:error, :article, changeset, _} = Content.create_article(attrs, [board.id])
      assert %{title: _} = errors_on(changeset)
    end

    test "ignores pinned and locked params (mass assignment protection)" do
      user = create_user("user")
      board = create_board(%{name: "Board", slug: "mass-assign-board"})

      attrs = %{
        title: "Sneaky",
        body: "Trying to set pinned/locked",
        slug: "sneaky-article",
        user_id: user.id,
        pinned: true,
        locked: true
      }

      assert {:ok, %{article: article}} = Content.create_article(attrs, [board.id])
      assert article.pinned == false
      assert article.locked == false
    end

    test "rejects duplicate slug" do
      user = create_user("user")
      board = create_board(%{name: "Board", slug: "dup-board"})

      attrs = %{
        title: "First",
        body: "First article",
        slug: "dup-slug",
        user_id: user.id
      }

      assert {:ok, _} = Content.create_article(attrs, [board.id])
      assert {:error, :article, _changeset, _} = Content.create_article(attrs, [board.id])
    end

    test "forwardable defaults to true" do
      user = create_user("user")
      board = create_board(%{name: "Board", slug: "fwd-default-board"})

      attrs = %{
        title: "Default Forwardable",
        body: "body",
        slug: "fwd-default-#{System.unique_integer([:positive])}",
        user_id: user.id
      }

      assert {:ok, %{article: article}} = Content.create_article(attrs, [board.id])
      assert article.forwardable == true
    end

    test "forwardable can be set to false" do
      user = create_user("user")
      board = create_board(%{name: "Board", slug: "fwd-false-board"})

      attrs = %{
        title: "Not Forwardable",
        body: "body",
        slug: "fwd-false-#{System.unique_integer([:positive])}",
        user_id: user.id,
        forwardable: false
      }

      assert {:ok, %{article: article}} = Content.create_article(attrs, [board.id])
      assert article.forwardable == false
    end

    test "visibility defaults to public" do
      user = create_user("user")

      attrs = %{
        title: "Default Visibility",
        body: "body",
        slug: "vis-default-#{System.unique_integer([:positive])}",
        user_id: user.id
      }

      assert {:ok, %{article: article}} = Content.create_article(attrs, [])
      assert article.visibility == "public"
    end

    test "visibility can be set to unlisted" do
      user = create_user("user")

      attrs = %{
        title: "Unlisted",
        body: "body",
        slug: "vis-unlisted-#{System.unique_integer([:positive])}",
        user_id: user.id,
        visibility: "unlisted"
      }

      assert {:ok, %{article: article}} = Content.create_article(attrs, [])
      assert article.visibility == "unlisted"
    end

    test "visibility rejects invalid values" do
      changeset =
        Baudrate.Content.Article.changeset(%Baudrate.Content.Article{}, %{
          title: "Bad Vis",
          body: "body",
          slug: "bad-vis",
          visibility: "invalid"
        })

      assert %{visibility: ["is invalid"]} = errors_on(changeset)
    end
  end

  describe "list_articles_for_board/1" do
    test "returns articles in a board, pinned first" do
      user = create_user("user")
      admin = create_user("admin")
      board = create_board(%{name: "Board", slug: "list-board"})

      {:ok, %{article: _normal}} =
        Content.create_article(
          %{title: "Normal", body: "b", slug: "normal", user_id: user.id},
          [board.id]
        )

      {:ok, %{article: pinned}} =
        Content.create_article(
          %{title: "Pinned", body: "b", slug: "pinned", user_id: user.id},
          [board.id]
        )

      Content.toggle_pin_article(pinned, admin)

      articles = Content.list_articles_for_board(board)
      titles = Enum.map(articles, & &1.title)
      assert hd(titles) == "Pinned"
    end

    test "returns empty list for board with no articles" do
      board = create_board(%{name: "Empty", slug: "empty-board"})
      assert Content.list_articles_for_board(board) == []
    end
  end

  describe "get_article_by_slug!/1" do
    test "returns article with boards and user preloaded" do
      user = create_user("user")
      board = create_board(%{name: "Board", slug: "slug-board"})

      {:ok, %{article: _}} =
        Content.create_article(
          %{title: "Find Me", body: "body", slug: "find-me", user_id: user.id},
          [board.id]
        )

      article = Content.get_article_by_slug!("find-me")
      assert article.title == "Find Me"
      assert Ecto.assoc_loaded?(article.boards)
      assert Ecto.assoc_loaded?(article.user)
      assert hd(article.boards).slug == "slug-board"
    end

    test "raises when article slug not found" do
      assert_raise Ecto.NoResultsError, fn ->
        Content.get_article_by_slug!("nonexistent")
      end
    end
  end

  describe "change_article/2" do
    test "returns a changeset" do
      changeset = Content.change_article(%Article{}, %{title: "Test"})
      assert %Ecto.Changeset{} = changeset
    end
  end

  describe "generate_slug/1" do
    test "generates slug from title" do
      slug = Content.generate_slug("Hello World")
      assert String.starts_with?(slug, "hello-world-")
      assert Regex.match?(~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/, slug)
    end

    test "handles special characters" do
      slug = Content.generate_slug("What's New? (2026)")
      assert Regex.match?(~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/, slug)
    end

    test "handles empty title" do
      slug = Content.generate_slug("")
      # Should still produce a valid slug (just the random suffix)
      assert Regex.match?(~r/\A[a-z0-9]+\z/, slug)
    end

    test "produces unique slugs for same title" do
      slug1 = Content.generate_slug("Same Title")
      slug2 = Content.generate_slug("Same Title")
      assert slug1 != slug2
    end
  end

  # --- Cross-post ---

  describe "add_article_to_board/2" do
    test "links article to a new board" do
      user = create_user("user")
      board1 = create_board(%{name: "Board 1", slug: "xp-board-1"})
      board2 = create_board(%{name: "Board 2", slug: "xp-board-2"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Cross-post", body: "body", slug: "xpost", user_id: user.id},
          [board1.id]
        )

      assert {:ok, _} = Content.add_article_to_board(article, board2.id)

      articles = Content.list_articles_for_board(board2)
      assert length(articles) == 1
      assert hd(articles).id == article.id
    end

    test "is idempotent for same board" do
      user = create_user("user")
      board = create_board(%{name: "Idem Board", slug: "idem-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Idem Post", body: "body", slug: "idem-post", user_id: user.id},
          [board.id]
        )

      assert {:ok, _} = Content.add_article_to_board(article, board.id)

      articles = Content.list_articles_for_board(board)
      assert length(articles) == 1
    end
  end

  # --- Remote Articles ---

  defp create_remote_actor do
    uid = System.unique_integer([:positive])
    {public_pem, _} = KeyStore.generate_keypair()

    {:ok, actor} =
      %RemoteActor{}
      |> RemoteActor.changeset(%{
        ap_id: "https://remote.example/users/actor-#{uid}",
        username: "actor_#{uid}",
        domain: "remote.example",
        public_key_pem: public_pem,
        inbox: "https://remote.example/users/actor-#{uid}/inbox",
        actor_type: "Person",
        fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })
      |> Repo.insert()

    actor
  end

  describe "create_remote_article/2" do
    test "creates a remote article linked to a board" do
      board = create_board(%{name: "Remote Board", slug: "remote-board"})
      remote_actor = create_remote_actor()

      attrs = %{
        title: "Remote Post",
        body: "Body from remote",
        slug: "remote-post-#{System.unique_integer([:positive])}",
        ap_id: "https://remote.example/articles/#{System.unique_integer([:positive])}",
        remote_actor_id: remote_actor.id
      }

      assert {:ok, %{article: article}} = Content.create_remote_article(attrs, [board.id])
      assert article.remote_actor_id == remote_actor.id
      assert article.ap_id != nil
    end
  end

  describe "get_article_by_ap_id/1" do
    test "returns article by ap_id" do
      board = create_board(%{name: "AP Board", slug: "ap-board"})
      remote_actor = create_remote_actor()
      ap_id = "https://remote.example/articles/#{System.unique_integer([:positive])}"

      {:ok, %{article: _}} =
        Content.create_remote_article(
          %{
            title: "AP Article",
            body: "Body",
            slug: "ap-art-#{System.unique_integer([:positive])}",
            ap_id: ap_id,
            remote_actor_id: remote_actor.id
          },
          [board.id]
        )

      assert %Article{} = Content.get_article_by_ap_id(ap_id)
    end

    test "returns nil for unknown ap_id" do
      assert Content.get_article_by_ap_id("https://unknown.example/articles/999") == nil
    end
  end

  describe "soft_delete_article/1" do
    test "sets deleted_at on article" do
      user = create_user("user")
      board = create_board(%{name: "Del Board", slug: "del-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "To Delete", body: "body", slug: "to-delete", user_id: user.id},
          [board.id]
        )

      assert {:ok, deleted} = Content.soft_delete_article(article, deleted_by: article.user_id)
      assert deleted.deleted_at != nil
    end

    test "double soft-delete is idempotent" do
      user = create_user("user")
      board = create_board(%{name: "Idem Del Board", slug: "idem-del-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Double Delete", body: "body", slug: "double-del", user_id: user.id},
          [board.id]
        )

      assert {:ok, first_del} = Content.soft_delete_article(article, deleted_by: article.user_id)
      assert first_del.deleted_at != nil

      assert {:ok, second_del} =
               Content.soft_delete_article(first_del, deleted_by: first_del.user_id)

      assert second_del.deleted_at != nil
    end

    test "soft-deleted articles excluded from list_articles_for_board" do
      user = create_user("user")
      board = create_board(%{name: "SD Board", slug: "sd-board"})

      {:ok, %{article: _article}} =
        Content.create_article(
          %{title: "Visible", body: "body", slug: "visible", user_id: user.id},
          [board.id]
        )

      {:ok, %{article: to_delete}} =
        Content.create_article(
          %{title: "Hidden", body: "body", slug: "hidden", user_id: user.id},
          [board.id]
        )

      Content.soft_delete_article(to_delete, deleted_by: to_delete.user_id)

      articles = Content.list_articles_for_board(board)
      titles = Enum.map(articles, & &1.title)
      assert "Visible" in titles
      refute "Hidden" in titles
    end

    test "get_article_by_slug! raises for soft-deleted articles" do
      user = create_user("user")

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Gone", body: "body", slug: "gone-article", user_id: user.id},
          []
        )

      assert Content.get_article_by_slug!("gone-article")
      Content.soft_delete_article(article, deleted_by: article.user_id)

      assert_raise Ecto.NoResultsError, fn ->
        Content.get_article_by_slug!("gone-article")
      end
    end
  end

  # --- Comments ---

  describe "create_remote_comment/1" do
    test "creates a remote comment" do
      user = create_user("user")
      board = create_board(%{name: "Cmt Board", slug: "cmt-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Article", body: "body", slug: "cmt-art", user_id: user.id},
          [board.id]
        )

      remote_actor = create_remote_actor()

      assert {:ok, comment} =
               Content.create_remote_comment(%{
                 body: "Nice post!",
                 body_html: "<p>Nice post!</p>",
                 ap_id: "https://remote.example/notes/#{System.unique_integer([:positive])}",
                 article_id: article.id,
                 remote_actor_id: remote_actor.id
               })

      assert comment.remote_actor_id == remote_actor.id
    end
  end

  describe "list_comments_for_article/1" do
    test "excludes soft-deleted comments" do
      user = create_user("user")
      board = create_board(%{name: "List Cmt Board", slug: "list-cmt-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Article", body: "body", slug: "list-cmt-art", user_id: user.id},
          [board.id]
        )

      remote_actor = create_remote_actor()

      {:ok, c1} =
        Content.create_remote_comment(%{
          body: "Visible comment",
          ap_id: "https://remote.example/notes/visible-#{System.unique_integer([:positive])}",
          article_id: article.id,
          remote_actor_id: remote_actor.id
        })

      {:ok, c2} =
        Content.create_remote_comment(%{
          body: "Deleted comment",
          ap_id: "https://remote.example/notes/deleted-#{System.unique_integer([:positive])}",
          article_id: article.id,
          remote_actor_id: remote_actor.id
        })

      Content.soft_delete_comment(c2, remote: true)

      comments = Content.list_comments_for_article(article)
      assert length(comments) == 1
      assert hd(comments).id == c1.id
    end
  end

  describe "soft_delete_comment/1 idempotency" do
    test "double soft-delete is idempotent" do
      user = create_user("user")
      board = create_board(%{name: "Idem Cmt Board", slug: "idem-cmt-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Idem Cmt Art", body: "body", slug: "idem-cmt-art", user_id: user.id},
          [board.id]
        )

      remote_actor = create_remote_actor()

      {:ok, comment} =
        Content.create_remote_comment(%{
          body: "Will be double deleted",
          ap_id: "https://remote.example/notes/idem-#{System.unique_integer([:positive])}",
          article_id: article.id,
          remote_actor_id: remote_actor.id
        })

      assert {:ok, first_del} = Content.soft_delete_comment(comment, remote: true)
      assert first_del.deleted_at != nil
      assert first_del.body == "[deleted]"

      assert {:ok, second_del} = Content.soft_delete_comment(first_del, remote: true)
      assert second_del.deleted_at != nil
      assert second_del.body == "[deleted]"
    end
  end

  # --- last_activity_at ---

  describe "last_activity_at" do
    setup do
      user = create_user("user")
      board = create_board(%{name: "Activity Board", slug: "activity-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Activity Art", body: "body", slug: "activity-art", user_id: user.id},
          [board.id]
        )

      article = Repo.get!(Article, article.id)
      %{user: user, board: board, article: article}
    end

    test "is set on article creation", %{article: article} do
      assert article.last_activity_at != nil
    end

    test "is updated when a local comment is created", %{article: article, user: user} do
      # Push article's last_activity_at back to ensure a visible difference
      past = DateTime.add(DateTime.utc_now(), -60, :second) |> DateTime.truncate(:second)

      from(a in Article, where: a.id == ^article.id)
      |> Repo.update_all(set: [last_activity_at: past])

      {:ok, _comment} =
        Content.create_comment(%{
          "body" => "A comment",
          "article_id" => article.id,
          "user_id" => user.id
        })

      updated_article = Repo.get!(Article, article.id)
      assert DateTime.compare(updated_article.last_activity_at, past) == :gt
    end

    test "is updated when a remote comment is created", %{article: article} do
      past = DateTime.add(DateTime.utc_now(), -60, :second) |> DateTime.truncate(:second)

      from(a in Article, where: a.id == ^article.id)
      |> Repo.update_all(set: [last_activity_at: past])

      remote_actor = create_remote_actor()

      {:ok, _comment} =
        Content.create_remote_comment(%{
          body: "Remote comment",
          ap_id: "https://remote.example/notes/act-#{System.unique_integer([:positive])}",
          article_id: article.id,
          remote_actor_id: remote_actor.id
        })

      updated_article = Repo.get!(Article, article.id)
      assert DateTime.compare(updated_article.last_activity_at, past) == :gt
    end

    test "is recalculated when a comment is soft-deleted", %{article: article, user: user} do
      # Push article's inserted_at and last_activity_at back
      past = DateTime.add(DateTime.utc_now(), -120, :second) |> DateTime.truncate(:second)

      from(a in Article, where: a.id == ^article.id)
      |> Repo.update_all(set: [last_activity_at: past, inserted_at: past])

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "To be deleted",
          "article_id" => article.id,
          "user_id" => user.id
        })

      after_comment = Repo.get!(Article, article.id)
      assert DateTime.compare(after_comment.last_activity_at, past) == :gt

      {:ok, _} = Content.soft_delete_comment(comment, remote: true)

      after_delete = Repo.get!(Article, article.id)
      # Should fall back to article.inserted_at since no comments remain
      assert DateTime.compare(after_delete.last_activity_at, past) in [:eq, :lt]

      assert DateTime.compare(after_delete.last_activity_at, after_comment.last_activity_at) ==
               :lt
    end
  end

  # --- Article Likes ---

  describe "create_remote_article_like/1" do
    test "creates a remote like" do
      user = create_user("user")
      board = create_board(%{name: "Like Board", slug: "like-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Likeable", body: "body", slug: "likeable", user_id: user.id},
          [board.id]
        )

      remote_actor = create_remote_actor()

      assert {:ok, like} =
               Content.create_remote_article_like(%{
                 ap_id: "https://remote.example/likes/#{System.unique_integer([:positive])}",
                 article_id: article.id,
                 remote_actor_id: remote_actor.id
               })

      assert like.article_id == article.id
    end
  end

  describe "count_article_likes/1" do
    test "counts likes for an article" do
      user = create_user("user")
      board = create_board(%{name: "Count Board", slug: "count-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Popular", body: "body", slug: "popular", user_id: user.id},
          [board.id]
        )

      assert Content.count_article_likes(article) == 0

      actor1 = create_remote_actor()
      actor2 = create_remote_actor()

      Content.create_remote_article_like(%{
        ap_id: "https://remote.example/likes/#{System.unique_integer([:positive])}",
        article_id: article.id,
        remote_actor_id: actor1.id
      })

      Content.create_remote_article_like(%{
        ap_id: "https://remote.example/likes/#{System.unique_integer([:positive])}",
        article_id: article.id,
        remote_actor_id: actor2.id
      })

      assert Content.count_article_likes(article) == 2
    end
  end

  describe "delete_article_like_by_ap_id/1" do
    test "deletes a like by ap_id" do
      user = create_user("user")
      board = create_board(%{name: "Undo Board", slug: "undo-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Undoable", body: "body", slug: "undoable", user_id: user.id},
          [board.id]
        )

      remote_actor = create_remote_actor()
      ap_id = "https://remote.example/likes/#{System.unique_integer([:positive])}"

      Content.create_remote_article_like(%{
        ap_id: ap_id,
        article_id: article.id,
        remote_actor_id: remote_actor.id
      })

      assert Content.count_article_likes(article) == 1
      Content.delete_article_like_by_ap_id(ap_id)
      assert Content.count_article_likes(article) == 0
    end
  end

  describe "delete_article_like_by_ap_id/2 (remote_actor_id guard)" do
    test "deletes when both ap_id and remote_actor_id match" do
      user = create_user("user")
      board = create_board(%{name: "2Arity Board", slug: "two-arity-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "2Arity", body: "body", slug: "two-arity", user_id: user.id},
          [board.id]
        )

      remote_actor = create_remote_actor()
      ap_id = "https://remote.example/likes/#{System.unique_integer([:positive])}"

      Content.create_remote_article_like(%{
        ap_id: ap_id,
        article_id: article.id,
        remote_actor_id: remote_actor.id
      })

      assert Content.count_article_likes(article) == 1
      Content.delete_article_like_by_ap_id(ap_id, remote_actor.id)
      assert Content.count_article_likes(article) == 0
    end

    test "does not delete when remote_actor_id does not match" do
      user = create_user("user")
      board = create_board(%{name: "2A Guard Board", slug: "two-a-guard-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "2A Guard", body: "body", slug: "two-a-guard", user_id: user.id},
          [board.id]
        )

      remote_actor = create_remote_actor()
      other_actor = create_remote_actor()
      ap_id = "https://remote.example/likes/#{System.unique_integer([:positive])}"

      Content.create_remote_article_like(%{
        ap_id: ap_id,
        article_id: article.id,
        remote_actor_id: remote_actor.id
      })

      assert Content.count_article_likes(article) == 1
      # Try to delete with wrong remote_actor_id — should not delete
      assert {0, nil} = Content.delete_article_like_by_ap_id(ap_id, other_actor.id)
      assert Content.count_article_likes(article) == 1
    end
  end

  # --- Local Article Likes ---

  describe "like_article/2 and unlike_article/2" do
    test "creates and removes a local article like" do
      author = create_user("user")
      liker = create_user("user")
      board = create_board(%{name: "Like Board", slug: "like-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Likeable", body: "body", slug: "likeable", user_id: author.id},
          [board.id]
        )

      assert {:ok, _like} = Baudrate.Content.Likes.like_article(liker.id, article.id)
      assert Content.count_article_likes(article) == 1

      assert {1, nil} = Baudrate.Content.Likes.unlike_article(liker.id, article.id)
      assert Content.count_article_likes(article) == 0
    end
  end

  describe "article_liked?/2" do
    test "returns true when user has liked, false otherwise" do
      author = create_user("user")
      liker = create_user("user")
      board = create_board(%{name: "ArtLiked Board", slug: "art-liked-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "ArtLiked", body: "body", slug: "art-liked", user_id: author.id},
          [board.id]
        )

      refute Content.article_liked?(liker.id, article.id)
      Baudrate.Content.Likes.like_article(liker.id, article.id)
      assert Content.article_liked?(liker.id, article.id)
    end
  end

  describe "toggle_article_like/2" do
    test "creates like on first toggle, removes on second" do
      author = create_user("user")
      liker = create_user("user")
      board = create_board(%{name: "Toggle Like Board", slug: "toggle-like-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Toggle Like", body: "body", slug: "toggle-like", user_id: author.id},
          [board.id]
        )

      assert {:ok, %Baudrate.Content.ArticleLike{}} =
               Content.toggle_article_like(liker.id, article.id)

      assert Content.article_liked?(liker.id, article.id)

      assert {:ok, :removed} = Content.toggle_article_like(liker.id, article.id)
      refute Content.article_liked?(liker.id, article.id)
    end

    test "returns :self_like for own article" do
      author = create_user("user")
      board = create_board(%{name: "Self Like Board", slug: "self-like-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Self Like", body: "body", slug: "self-like", user_id: author.id},
          [board.id]
        )

      assert {:error, :self_like} = Content.toggle_article_like(author.id, article.id)
    end

    test "returns :deleted for soft-deleted article" do
      author = create_user("user")
      liker = create_user("user")
      board = create_board(%{name: "Del Like Board", slug: "del-like-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Del Like", body: "body", slug: "del-like", user_id: author.id},
          [board.id]
        )

      Content.soft_delete_article(article, deleted_by: article.user_id)
      article = Repo.get!(Article, article.id)

      assert {:error, :deleted} = Content.toggle_article_like(liker.id, article.id)
    end
  end

  # --- Comment Likes ---

  describe "like_comment/2 and unlike_comment/2" do
    test "creates and removes a local comment like" do
      author = create_user("user")
      liker = create_user("user")
      board = create_board(%{name: "CL Board", slug: "cl-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "CL Art", body: "body", slug: "cl-art", user_id: author.id},
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "A comment",
          "article_id" => article.id,
          "user_id" => author.id
        })

      assert {:ok, _like} = Baudrate.Content.Likes.like_comment(liker.id, comment.id)
      assert Content.count_comment_likes(comment) == 1

      assert {1, nil} = Baudrate.Content.Likes.unlike_comment(liker.id, comment.id)
      assert Content.count_comment_likes(comment) == 0
    end
  end

  describe "comment_liked?/2" do
    test "returns true when user has liked, false otherwise" do
      author = create_user("user")
      liker = create_user("user")
      board = create_board(%{name: "CLiked Board", slug: "cliked-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "CLiked", body: "body", slug: "cliked", user_id: author.id},
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Likeable comment",
          "article_id" => article.id,
          "user_id" => author.id
        })

      refute Content.comment_liked?(liker.id, comment.id)
      Baudrate.Content.Likes.like_comment(liker.id, comment.id)
      assert Content.comment_liked?(liker.id, comment.id)
    end
  end

  describe "toggle_comment_like/2" do
    test "creates like on first toggle, removes on second" do
      author = create_user("user")
      liker = create_user("user")
      board = create_board(%{name: "TCL Board", slug: "tcl-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "TCL Art", body: "body", slug: "tcl-art", user_id: author.id},
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Toggle comment",
          "article_id" => article.id,
          "user_id" => author.id
        })

      assert {:ok, %Baudrate.Content.CommentLike{}} =
               Content.toggle_comment_like(liker.id, comment.id)

      assert Content.comment_liked?(liker.id, comment.id)

      assert {:ok, :removed} = Content.toggle_comment_like(liker.id, comment.id)
      refute Content.comment_liked?(liker.id, comment.id)
    end

    test "returns :self_like for own comment" do
      author = create_user("user")
      board = create_board(%{name: "SCL Board", slug: "scl-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "SCL Art", body: "body", slug: "scl-art", user_id: author.id},
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "My comment",
          "article_id" => article.id,
          "user_id" => author.id
        })

      assert {:error, :self_like} = Content.toggle_comment_like(author.id, comment.id)
    end

    test "returns :deleted for soft-deleted comment" do
      author = create_user("user")
      liker = create_user("user")
      board = create_board(%{name: "DCL Board", slug: "dcl-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "DCL Art", body: "body", slug: "dcl-art", user_id: author.id},
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Deletable comment",
          "article_id" => article.id,
          "user_id" => author.id
        })

      Content.soft_delete_comment(comment, remote: true)

      assert {:error, :deleted} = Content.toggle_comment_like(liker.id, comment.id)
    end
  end

  describe "comment_likes_by_user/2" do
    test "returns MapSet of liked comment IDs" do
      author = create_user("user")
      liker = create_user("user")
      board = create_board(%{name: "CLBU Board", slug: "clbu-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "CLBU Art", body: "body", slug: "clbu-art", user_id: author.id},
          [board.id]
        )

      {:ok, c1} =
        Content.create_comment(%{
          "body" => "Comment 1",
          "article_id" => article.id,
          "user_id" => author.id
        })

      {:ok, c2} =
        Content.create_comment(%{
          "body" => "Comment 2",
          "article_id" => article.id,
          "user_id" => author.id
        })

      {:ok, c3} =
        Content.create_comment(%{
          "body" => "Comment 3",
          "article_id" => article.id,
          "user_id" => author.id
        })

      Baudrate.Content.Likes.like_comment(liker.id, c1.id)
      Baudrate.Content.Likes.like_comment(liker.id, c3.id)

      result = Content.comment_likes_by_user(liker.id, [c1.id, c2.id, c3.id])
      assert MapSet.member?(result, c1.id)
      refute MapSet.member?(result, c2.id)
      assert MapSet.member?(result, c3.id)
    end

    test "returns empty MapSet for empty list" do
      user = create_user("user")
      assert Content.comment_likes_by_user(user.id, []) == MapSet.new()
    end
  end

  describe "comment_like_counts/1" do
    test "returns counts for liked comments" do
      author = create_user("user")
      liker1 = create_user("user")
      liker2 = create_user("user")
      board = create_board(%{name: "CLC Board", slug: "clc-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "CLC Art", body: "body", slug: "clc-art", user_id: author.id},
          [board.id]
        )

      {:ok, c1} =
        Content.create_comment(%{
          "body" => "Comment A",
          "article_id" => article.id,
          "user_id" => author.id
        })

      {:ok, c2} =
        Content.create_comment(%{
          "body" => "Comment B",
          "article_id" => article.id,
          "user_id" => author.id
        })

      Baudrate.Content.Likes.like_comment(liker1.id, c1.id)
      Baudrate.Content.Likes.like_comment(liker2.id, c1.id)
      Baudrate.Content.Likes.like_comment(liker1.id, c2.id)

      counts = Content.comment_like_counts([c1.id, c2.id])
      assert counts[c1.id] == 2
      assert counts[c2.id] == 1
    end
  end

  # --- Search ---

  describe "search_articles/2" do
    test "English query returns matching articles" do
      user = create_user("user")

      board =
        create_board(%{name: "Search Board", slug: "search-board", min_role_to_view: "guest"})

      {:ok, %{article: _}} =
        Content.create_article(
          %{
            title: "Elixir Tutorial",
            body: "Learn Elixir programming",
            slug: "elixir-tut",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, %{article: _}} =
        Content.create_article(
          %{
            title: "Phoenix Guide",
            body: "Building web apps",
            slug: "phoenix-guide",
            user_id: user.id
          },
          [board.id]
        )

      result = Content.search_articles("Elixir", user: user)
      assert result.total >= 1
      assert Enum.any?(result.articles, &(&1.title == "Elixir Tutorial"))
    end

    test "CJK query returns matching articles" do
      user = create_user("user")
      board = create_board(%{name: "CJK Board", slug: "cjk-board", min_role_to_view: "guest"})

      {:ok, %{article: _}} =
        Content.create_article(
          %{title: "Elixir入門ガイド", body: "Elixirの基本", slug: "elixir-cjk", user_id: user.id},
          [board.id]
        )

      result = Content.search_articles("入門", user: user)
      assert result.total >= 1
      assert Enum.any?(result.articles, &(&1.title == "Elixir入門ガイド"))
    end

    test "respects board visibility for guests" do
      user = create_user("user")

      public_board =
        create_board(%{name: "Public", slug: "pub-search", min_role_to_view: "guest"})

      private_board =
        create_board(%{name: "Private", slug: "priv-search", min_role_to_view: "user"})

      {:ok, %{article: _}} =
        Content.create_article(
          %{title: "Public Article", body: "visible content", slug: "pub-art", user_id: user.id},
          [public_board.id]
        )

      {:ok, %{article: _}} =
        Content.create_article(
          %{title: "Private Article", body: "hidden content", slug: "priv-art", user_id: user.id},
          [private_board.id]
        )

      # Guest search — should only see public board articles
      result = Content.search_articles("Article", user: nil)
      titles = Enum.map(result.articles, & &1.title)
      assert "Public Article" in titles
      refute "Private Article" in titles
    end

    test "returns empty for non-matching query" do
      user = create_user("user")

      board =
        create_board(%{name: "Empty Search", slug: "empty-search", min_role_to_view: "guest"})

      {:ok, _} =
        Content.create_article(
          %{title: "Some Title", body: "Some body", slug: "some-art", user_id: user.id},
          [board.id]
        )

      result = Content.search_articles("zzzznonexistent", user: user)
      assert result.total == 0
      assert result.articles == []
    end

    test "pagination works" do
      user = create_user("user")

      board =
        create_board(%{name: "Paginated", slug: "paginated-search", min_role_to_view: "guest"})

      for i <- 1..5 do
        {:ok, _} =
          Content.create_article(
            %{
              title: "Batch Article #{i}",
              body: "batch content",
              slug: "batch-#{i}",
              user_id: user.id
            },
            [board.id]
          )
      end

      result = Content.search_articles("batch", user: user, per_page: 2, page: 1)
      assert length(result.articles) == 2
      assert result.total == 5
      assert result.total_pages == 3

      result2 = Content.search_articles("batch", user: user, per_page: 2, page: 3)
      assert length(result2.articles) == 1
    end
  end

  describe "search_articles/2 with operators" do
    test "author: filters by username (case-insensitive)" do
      alice = create_user("user")
      bob = create_user("user")
      board = create_board(%{name: "OpAuth", slug: "op-auth", min_role_to_view: "guest"})

      {:ok, _} =
        Content.create_article(
          %{title: "Alice Post", body: "content", slug: "alice-op", user_id: alice.id},
          [board.id]
        )

      {:ok, _} =
        Content.create_article(
          %{title: "Bob Post", body: "content", slug: "bob-op", user_id: bob.id},
          [board.id]
        )

      username = String.upcase(alice.username)
      result = Content.search_articles("author:#{username}", user: alice)
      assert result.total == 1
      assert hd(result.articles).title == "Alice Post"
    end

    test "author: with non-existent user returns empty" do
      user = create_user("user")
      board = create_board(%{name: "OpNoAuth", slug: "op-no-auth", min_role_to_view: "guest"})

      {:ok, _} =
        Content.create_article(
          %{title: "Some Post", body: "content", slug: "no-auth-op", user_id: user.id},
          [board.id]
        )

      result = Content.search_articles("author:nonexistentuser999", user: user)
      assert result.total == 0
      assert result.articles == []
    end

    test "board: filters by board slug" do
      user = create_user("user")
      board1 = create_board(%{name: "Board One", slug: "op-board-one", min_role_to_view: "guest"})
      board2 = create_board(%{name: "Board Two", slug: "op-board-two", min_role_to_view: "guest"})

      {:ok, _} =
        Content.create_article(
          %{title: "In Board One", body: "content", slug: "in-b1-op", user_id: user.id},
          [board1.id]
        )

      {:ok, _} =
        Content.create_article(
          %{title: "In Board Two", body: "content", slug: "in-b2-op", user_id: user.id},
          [board2.id]
        )

      result = Content.search_articles("board:op-board-one", user: user)
      assert result.total == 1
      assert hd(result.articles).title == "In Board One"
    end

    test "tag: filters by single tag" do
      user = create_user("user")
      board = create_board(%{name: "OpTag", slug: "op-tag", min_role_to_view: "guest"})

      {:ok, %{article: _}} =
        Content.create_article(
          %{
            title: "Tagged Post",
            body: "content #elixirtag",
            slug: "tagged-op",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, _} =
        Content.create_article(
          %{title: "Untagged Post", body: "content", slug: "untagged-op", user_id: user.id},
          [board.id]
        )

      result = Content.search_articles("tag:elixirtag", user: user)
      assert result.total == 1
      assert hd(result.articles).title == "Tagged Post"
    end

    test "tag: with multiple tags uses AND" do
      user = create_user("user")
      board = create_board(%{name: "OpMultiTag", slug: "op-multi-tag", min_role_to_view: "guest"})

      {:ok, %{article: _}} =
        Content.create_article(
          %{
            title: "Both Tags",
            body: "content #alphatag #betatag",
            slug: "both-tags-op",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, %{article: _}} =
        Content.create_article(
          %{
            title: "One Tag",
            body: "content #alphatag",
            slug: "one-tag-op",
            user_id: user.id
          },
          [board.id]
        )

      result = Content.search_articles("tag:alphatag tag:betatag", user: user)
      assert result.total == 1
      assert hd(result.articles).title == "Both Tags"
    end

    test "has:images filters articles with images" do
      user = create_user("user")
      board = create_board(%{name: "OpHas", slug: "op-has", min_role_to_view: "guest"})

      {:ok, %{article: art_with_img}} =
        Content.create_article(
          %{title: "With Image", body: "content", slug: "with-img-op", user_id: user.id},
          [board.id]
        )

      {:ok, _} =
        Content.create_article(
          %{title: "Without Image", body: "content", slug: "no-img-op", user_id: user.id},
          [board.id]
        )

      Repo.insert!(%Content.ArticleImage{
        article_id: art_with_img.id,
        user_id: user.id,
        filename: "test.webp",
        storage_path: "/uploads/test.webp",
        width: 100,
        height: 100
      })

      result = Content.search_articles("board:op-has has:images", user: user)
      assert result.total == 1
      assert hd(result.articles).title == "With Image"
    end

    test "has:images excludes articles without images" do
      user = create_user("user")
      board = create_board(%{name: "OpNoImg", slug: "op-no-img", min_role_to_view: "guest"})

      {:ok, _} =
        Content.create_article(
          %{title: "No Images Here", body: "content", slug: "no-images-op", user_id: user.id},
          [board.id]
        )

      result = Content.search_articles("board:op-no-img has:images", user: user)
      assert result.total == 0
    end

    test "before: and after: date filtering" do
      user = create_user("user")
      board = create_board(%{name: "OpDate", slug: "op-date", min_role_to_view: "guest"})

      {:ok, %{article: old_art}} =
        Content.create_article(
          %{title: "Old Post", body: "content", slug: "old-op", user_id: user.id},
          [board.id]
        )

      {:ok, %{article: new_art}} =
        Content.create_article(
          %{title: "New Post", body: "content", slug: "new-op", user_id: user.id},
          [board.id]
        )

      # Set explicit timestamps for deterministic tests
      old_dt = ~U[2026-01-10 12:00:00Z]
      new_dt = ~U[2026-02-20 12:00:00Z]

      Repo.update_all(from(a in Article, where: a.id == ^old_art.id),
        set: [inserted_at: old_dt]
      )

      Repo.update_all(from(a in Article, where: a.id == ^new_art.id),
        set: [inserted_at: new_dt]
      )

      # before: exclusive — articles before end of 2026-01-15
      result = Content.search_articles("board:op-date before:2026-01-15", user: user)
      titles = Enum.map(result.articles, & &1.title)
      assert "Old Post" in titles
      refute "New Post" in titles

      # after: inclusive — articles on or after 2026-02-01
      result2 = Content.search_articles("board:op-date after:2026-02-01", user: user)
      titles2 = Enum.map(result2.articles, & &1.title)
      assert "New Post" in titles2
      refute "Old Post" in titles2
    end

    test "before: + after: date range" do
      user = create_user("user")
      board = create_board(%{name: "OpRange", slug: "op-range", min_role_to_view: "guest"})

      {:ok, %{article: art}} =
        Content.create_article(
          %{title: "In Range", body: "content", slug: "range-op", user_id: user.id},
          [board.id]
        )

      {:ok, %{article: art_out}} =
        Content.create_article(
          %{title: "Out Range", body: "content", slug: "out-range-op", user_id: user.id},
          [board.id]
        )

      Repo.update_all(from(a in Article, where: a.id == ^art.id),
        set: [inserted_at: ~U[2026-01-15 12:00:00Z]]
      )

      Repo.update_all(from(a in Article, where: a.id == ^art_out.id),
        set: [inserted_at: ~U[2026-03-01 12:00:00Z]]
      )

      result =
        Content.search_articles("board:op-range after:2026-01-01 before:2026-02-01", user: user)

      titles = Enum.map(result.articles, & &1.title)
      assert "In Range" in titles
      refute "Out Range" in titles
    end

    test "invalid date silently ignored" do
      user = create_user("user")
      board = create_board(%{name: "OpBadDate", slug: "op-bad-date", min_role_to_view: "guest"})

      {:ok, _} =
        Content.create_article(
          %{title: "Any Post", body: "content", slug: "bad-date-op", user_id: user.id},
          [board.id]
        )

      # An unparsable date is dropped rather than raising. On its own it
      # leaves the query with nothing to search within, so the board is what
      # makes this a search at all.
      result = Content.search_articles("board:op-bad-date before:not-a-date", user: user)
      assert result.total >= 1
    end

    test "operators + free text combined" do
      user = create_user("user")
      board = create_board(%{name: "OpCombo", slug: "op-combo", min_role_to_view: "guest"})

      {:ok, %{article: _}} =
        Content.create_article(
          %{
            title: "Elixir Tutorial",
            body: "Learn Elixir programming #combotag",
            slug: "combo-op",
            user_id: user.id
          },
          [board.id]
        )

      result =
        Content.search_articles("tag:combotag Elixir", user: user)

      assert result.total == 1
      assert hd(result.articles).title == "Elixir Tutorial"
    end

    test "operators only (no free text) returns results" do
      user = create_user("user")
      board = create_board(%{name: "OpOnly", slug: "op-only", min_role_to_view: "guest"})

      {:ok, _} =
        Content.create_article(
          %{title: "Board Only", body: "content", slug: "op-only-art", user_id: user.id},
          [board.id]
        )

      result = Content.search_articles("board:op-only", user: user)
      assert result.total == 1
      assert hd(result.articles).title == "Board Only"
    end

    test "operators respect board visibility" do
      user = create_user("user")
      admin_board = create_board(%{name: "Admin", slug: "op-admin", min_role_to_view: "admin"})

      {:ok, _} =
        Content.create_article(
          %{title: "Secret", body: "content", slug: "op-secret", user_id: user.id},
          [admin_board.id]
        )

      # Guest cannot see admin-only board articles
      result = Content.search_articles("board:op-admin", user: nil)
      assert result.total == 0
    end
  end

  describe "search_comments/2" do
    test "English query matches comment body" do
      user = create_user("user")
      board = create_board(%{name: "Cmt Search", slug: "cmt-search", min_role_to_view: "guest"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Article With Comments",
            body: "body",
            slug: "cmt-search-art",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, _} =
        Content.create_comment(%{
          "body" => "This is a great discussion about testing",
          "article_id" => article.id,
          "user_id" => user.id
        })

      result = Content.search_comments("discussion", user: user)
      assert result.total >= 1
      assert Enum.any?(result.comments, &String.contains?(&1.body, "discussion"))
    end

    test "CJK query matches comment body" do
      user = create_user("user")
      board = create_board(%{name: "CJK Cmt", slug: "cjk-cmt", min_role_to_view: "guest"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "CJK Article", body: "body", slug: "cjk-cmt-art", user_id: user.id},
          [board.id]
        )

      {:ok, _} =
        Content.create_comment(%{
          "body" => "これは素晴らしい記事です",
          "article_id" => article.id,
          "user_id" => user.id
        })

      result = Content.search_comments("素晴らしい", user: user)
      assert result.total >= 1
      assert Enum.any?(result.comments, &String.contains?(&1.body, "素晴らしい"))
    end

    test "respects board visibility" do
      user = create_user("user")

      public_board =
        create_board(%{name: "Pub Cmt", slug: "pub-cmt-search", min_role_to_view: "guest"})

      private_board =
        create_board(%{name: "Priv Cmt", slug: "priv-cmt-search", min_role_to_view: "user"})

      {:ok, %{article: pub_article}} =
        Content.create_article(
          %{title: "Pub Art", body: "body", slug: "pub-cmt-art", user_id: user.id},
          [public_board.id]
        )

      {:ok, %{article: priv_article}} =
        Content.create_article(
          %{title: "Priv Art", body: "body", slug: "priv-cmt-art", user_id: user.id},
          [private_board.id]
        )

      {:ok, _} =
        Content.create_comment(%{
          "body" => "Public board comment searchable",
          "article_id" => pub_article.id,
          "user_id" => user.id
        })

      {:ok, _} =
        Content.create_comment(%{
          "body" => "Private board comment searchable",
          "article_id" => priv_article.id,
          "user_id" => user.id
        })

      # Guest search — should only see comments in public boards
      result = Content.search_comments("searchable", user: nil)
      assert result.total == 1
      assert hd(result.comments).body =~ "Public"
    end

    test "excludes soft-deleted comments" do
      user = create_user("user")

      board =
        create_board(%{name: "Del Cmt Search", slug: "del-cmt-search", min_role_to_view: "guest"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Art Del Cmt", body: "body", slug: "del-cmt-art", user_id: user.id},
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "This comment will be deleted searchterm",
          "article_id" => article.id,
          "user_id" => user.id
        })

      Content.soft_delete_comment(comment, remote: true)

      result = Content.search_comments("searchterm", user: user)
      assert result.total == 0
    end

    test "returns empty for non-matching query" do
      result = Content.search_comments("zzzznonexistent", user: nil)
      assert result.total == 0
      assert result.comments == []
    end
  end

  # --- PubSub Broadcasts ---

  describe "PubSub broadcasts" do
    alias Baudrate.Content.PubSub, as: ContentPubSub

    test "create_article/2 broadcasts :article_created to board topic" do
      user = create_user("user")
      board = create_board(%{name: "PubSub Board", slug: "pubsub-board"})
      ContentPubSub.subscribe_board(board.id)

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "PubSub Article", body: "body", slug: "pubsub-art", user_id: user.id},
          [board.id]
        )

      article_id = article.id
      assert_receive {:article_created, %{article_id: ^article_id}}
    end

    test "soft_delete_article/1 broadcasts :article_deleted to board and article topics" do
      user = create_user("user")
      board = create_board(%{name: "Del PubSub", slug: "del-pubsub"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "To Delete", body: "body", slug: "del-pubsub-art", user_id: user.id},
          [board.id]
        )

      article_id = article.id
      ContentPubSub.subscribe_board(board.id)
      ContentPubSub.subscribe_article(article.id)

      {:ok, _} = Content.soft_delete_article(article, deleted_by: article.user_id)

      assert_receive {:article_deleted, %{article_id: ^article_id}}
      assert_receive {:article_deleted, %{article_id: ^article_id}}
    end

    test "create_comment/1 broadcasts :comment_created to article topic" do
      user = create_user("user")
      board = create_board(%{name: "Cmt PubSub", slug: "cmt-pubsub"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Comment Article", body: "body", slug: "cmt-pubsub-art", user_id: user.id},
          [board.id]
        )

      ContentPubSub.subscribe_article(article.id)

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Hello!",
          "article_id" => article.id,
          "user_id" => user.id
        })

      comment_id = comment.id
      assert_receive {:comment_created, %{comment_id: ^comment_id}}
    end

    test "create_remote_comment/1 broadcasts :comment_created to article topic" do
      user = create_user("user")
      board = create_board(%{name: "Remote Cmt PS", slug: "remote-cmt-ps"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Remote Cmt Art", body: "body", slug: "remote-cmt-ps-art", user_id: user.id},
          [board.id]
        )

      remote_actor = create_remote_actor()
      ContentPubSub.subscribe_article(article.id)

      {:ok, comment} =
        Content.create_remote_comment(%{
          body: "Remote comment!",
          body_html: "<p>Remote comment!</p>",
          ap_id: "https://remote.example/notes/ps-#{System.unique_integer([:positive])}",
          article_id: article.id,
          remote_actor_id: remote_actor.id
        })

      comment_id = comment.id
      assert_receive {:comment_created, %{comment_id: ^comment_id}}
    end

    test "soft_delete_comment/1 broadcasts :comment_deleted to article topic" do
      user = create_user("user")
      board = create_board(%{name: "Del Cmt PS", slug: "del-cmt-ps"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Del Cmt Art", body: "body", slug: "del-cmt-ps-art", user_id: user.id},
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "To delete",
          "article_id" => article.id,
          "user_id" => user.id
        })

      comment_id = comment.id
      ContentPubSub.subscribe_article(article.id)

      {:ok, _} = Content.soft_delete_comment(comment, remote: true)

      assert_receive {:comment_deleted, %{comment_id: ^comment_id}}
    end

    test "toggle_pin_article/1 broadcasts :article_pinned/:article_unpinned to board topic" do
      user = create_user("user")
      admin = create_user("admin")
      board = create_board(%{name: "Pin PubSub", slug: "pin-pubsub"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Pin Article", body: "body", slug: "pin-pubsub-art", user_id: user.id},
          [board.id]
        )

      article_id = article.id
      ContentPubSub.subscribe_board(board.id)

      {:ok, _} = Content.toggle_pin_article(article, admin)
      assert_receive {:article_pinned, %{article_id: ^article_id}}

      # Toggle again — should be unpinned
      pinned_article = %{article | pinned: true}
      {:ok, _} = Content.toggle_pin_article(pinned_article, admin)
      assert_receive {:article_unpinned, %{article_id: ^article_id}}
    end

    test "toggle_lock_article/1 broadcasts :article_locked/:article_unlocked to board topic" do
      user = create_user("user")
      admin = create_user("admin")
      board = create_board(%{name: "Lock PubSub", slug: "lock-pubsub"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Lock Article", body: "body", slug: "lock-pubsub-art", user_id: user.id},
          [board.id]
        )

      article_id = article.id
      ContentPubSub.subscribe_board(board.id)

      {:ok, _} = Content.toggle_lock_article(article, admin)
      assert_receive {:article_locked, %{article_id: ^article_id}}

      # Toggle again — should be unlocked
      locked_article = %{article | locked: true}
      {:ok, _} = Content.toggle_lock_article(locked_article, admin)
      assert_receive {:article_unlocked, %{article_id: ^article_id}}
    end
  end

  # --- SysOp Board ---

  describe "delete_board/1 SysOp protection" do
    test "returns {:error, :protected} for SysOp board" do
      user = create_user("admin")
      {:ok, sysop_board} = Content.seed_sysop_board(user)
      assert {:error, :protected} = Content.delete_board(sysop_board)
    end
  end

  describe "delete_board/1 handle reservation" do
    test "reserves the board slug after deletion" do
      slug = "reserveme#{System.unique_integer([:positive])}"
      board = create_board(%{name: "Reserve Me", slug: slug})
      assert {:ok, _} = Content.delete_board(board)

      assert Repo.exists?(
               from r in "reserved_handles",
                 where: r.handle == ^slug and r.handle_type == "board"
             )
    end

    test "prevents creating a new board with a deleted board's slug" do
      slug = "recycled#{System.unique_integer([:positive])}"
      board = create_board(%{name: "Recycled", slug: slug})
      assert {:ok, _} = Content.delete_board(board)

      changeset =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{name: "New Board", slug: slug})

      refute changeset.valid?
      assert %{slug: [msg]} = errors_on(changeset)
      assert msg =~ "reserved"
    end

    test "prevents registering a username matching a deleted board's slug" do
      slug = "claimme#{System.unique_integer([:positive])}"
      board = create_board(%{name: "Claim Me", slug: slug})
      assert {:ok, _} = Content.delete_board(board)

      role = Repo.one!(from r in Baudrate.Setup.Role, where: r.name == "user")

      changeset =
        %Baudrate.Setup.User{}
        |> Baudrate.Setup.User.registration_changeset(%{
          "username" => slug,
          "password" => "Password123!x",
          "password_confirmation" => "Password123!x",
          "role_id" => role.id
        })

      refute changeset.valid?
      assert %{username: [msg]} = errors_on(changeset)
      assert msg =~ "reserved"
    end
  end

  describe "seed_sysop_board/1" do
    test "creates sysop board and assigns moderator" do
      user = create_user("admin")
      assert {:ok, board} = Content.seed_sysop_board(user)
      assert board.slug == "sysop"
      assert board.name == "SysOp"
    end

    test "fails on duplicate slug" do
      user = create_user("admin")
      assert {:ok, _} = Content.seed_sysop_board(user)
      assert {:error, _} = Content.seed_sysop_board(user)
    end
  end

  # --- Search Boards ---

  describe "search_boards/2" do
    test "returns matching boards" do
      user = create_user("user")
      create_board(%{name: "Elixir Discussion", slug: "elixir-disc"})
      create_board(%{name: "Rust Talk", slug: "rust-talk"})

      results = Content.search_boards("Elix", user)
      assert length(results) == 1
      assert hd(results).slug == "elixir-disc"
    end

    test "respects role permissions" do
      user = create_user("user")
      create_board(%{name: "Admin Only", slug: "admin-only", min_role_to_post: "admin"})
      create_board(%{name: "Open Board", slug: "open-board"})

      results = Content.search_boards("Board", user)
      slugs = Enum.map(results, & &1.slug)
      assert "open-board" in slugs
      refute "admin-only" in slugs
    end

    test "matches by slug" do
      user = create_user("user")
      create_board(%{name: "Elixir Discussion", slug: "elixir-disc"})
      create_board(%{name: "Rust Talk", slug: "rust-talk"})

      results = Content.search_boards("rust-talk", user)
      assert length(results) == 1
      assert hd(results).slug == "rust-talk"
    end

    test "returns empty list when no match" do
      user = create_user("user")
      create_board(%{name: "General", slug: "general-search"})

      assert Content.search_boards("Nonexistent", user) == []
    end
  end

  describe "search_visible_boards/2" do
    test "matches board name" do
      user = create_user("user")
      create_board(%{name: "Elixir Discussion", slug: "elixir-vis-search"})
      create_board(%{name: "Rust Talk", slug: "rust-vis-search"})

      result = Content.search_visible_boards("Elix", user: user)
      assert length(result.boards) == 1
      assert hd(result.boards).slug == "elixir-vis-search"
    end

    test "matches board description" do
      user = create_user("user")

      create_board(%{
        name: "General",
        slug: "gen-vis-search",
        description: "A board for general programming topics"
      })

      create_board(%{name: "Off-topic", slug: "offtopic-vis-search"})

      result = Content.search_visible_boards("programming", user: user)
      assert length(result.boards) == 1
      assert hd(result.boards).slug == "gen-vis-search"
    end

    test "respects view role visibility" do
      user = create_user("user")

      create_board(%{
        name: "Admin Vis Board",
        slug: "admin-vis-search",
        min_role_to_view: "admin"
      })

      create_board(%{name: "User Vis Board", slug: "user-vis-search", min_role_to_view: "guest"})

      result = Content.search_visible_boards("Vis Board", user: user)
      slugs = Enum.map(result.boards, & &1.slug)
      assert "user-vis-search" in slugs
      refute "admin-vis-search" in slugs
    end

    test "guest cannot see restricted boards" do
      create_board(%{
        name: "Restricted Board",
        slug: "restricted-vis-search",
        min_role_to_view: "user"
      })

      create_board(%{
        name: "Public Board",
        slug: "public-vis-search",
        min_role_to_view: "guest"
      })

      result = Content.search_visible_boards("Board", user: nil)
      slugs = Enum.map(result.boards, & &1.slug)
      assert "public-vis-search" in slugs
      refute "restricted-vis-search" in slugs
    end

    test "returns empty when no match" do
      user = create_user("user")
      create_board(%{name: "General", slug: "general-vis-search"})

      result = Content.search_visible_boards("Nonexistent", user: user)
      assert result.boards == []
      assert result.total == 0
    end

    test "preloads parent board" do
      user = create_user("user")
      parent = create_board(%{name: "Parent Category", slug: "parent-vis-search"})

      create_board(%{
        name: "Child Board",
        slug: "child-vis-search",
        parent_id: parent.id
      })

      result = Content.search_visible_boards("Child", user: user)
      assert length(result.boards) == 1
      board = hd(result.boards)
      assert board.parent.name == "Parent Category"
    end
  end

  # --- Forward Article to Board ---

  describe "forward_article_to_board/3" do
    setup do
      author = create_user("user")
      admin = create_user("admin")
      other = create_user("user")
      board = create_board(%{name: "Target Board", slug: "target-board"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Boardless Article",
            body: "body",
            slug: "boardless-fwd-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          []
        )

      %{author: author, admin: admin, other: other, board: board, article: article}
    end

    test "forwards board-less article to board", %{
      author: author,
      board: board,
      article: article
    } do
      assert {:ok, updated} = Content.forward_article_to_board(article, board, author)
      assert length(updated.boards) == 1
      assert hd(updated.boards).id == board.id
    end

    test "admin can forward another user's article", %{
      admin: admin,
      board: board,
      article: article
    } do
      assert {:ok, updated} = Content.forward_article_to_board(article, board, admin)
      assert length(updated.boards) == 1
    end

    test "silently succeeds when article already in target board", %{
      author: author,
      board: board
    } do
      {:ok, %{article: posted}} =
        Content.create_article(
          %{
            title: "Posted",
            body: "body",
            slug: "posted-fwd-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [board.id]
        )

      assert {:ok, returned} = Content.forward_article_to_board(posted, board, author)
      assert returned.id == posted.id
    end

    test "any user can forward forwardable article with boards to another board", %{
      author: author,
      board: board,
      other: other
    } do
      {:ok, %{article: posted}} =
        Content.create_article(
          %{
            title: "Forwardable",
            body: "body",
            slug: "fwdable-#{System.unique_integer([:positive])}",
            user_id: author.id,
            forwardable: true
          },
          [board.id]
        )

      board2 =
        create_board(%{name: "Board 2", slug: "board2-fwd-#{System.unique_integer([:positive])}"})

      assert {:ok, updated} = Content.forward_article_to_board(posted, board2, other)
      assert length(updated.boards) == 2
    end

    test "returns error when article is not forwardable", %{author: author, board: board} do
      {:ok, %{article: posted}} =
        Content.create_article(
          %{
            title: "Not Forwardable",
            body: "body",
            slug: "nofwd-#{System.unique_integer([:positive])}",
            user_id: author.id,
            forwardable: false
          },
          [board.id]
        )

      board2 =
        create_board(%{name: "Board NF", slug: "board-nf-#{System.unique_integer([:positive])}"})

      other = create_user("user")
      assert {:error, :unauthorized} = Content.forward_article_to_board(posted, board2, other)
    end

    test "returns error when article visibility is followers_only", %{author: author} do
      board =
        create_board(%{
          name: "Vis Board",
          slug: "vis-board-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Followers Only",
            body: "body",
            slug: "fo-fwd-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [board.id]
        )

      article = force_visibility!(article, "followers_only")

      other = create_user("user")

      board2 =
        create_board(%{
          name: "Board FO",
          slug: "board-fo-#{System.unique_integer([:positive])}"
        })

      assert {:error, :unauthorized} = Content.forward_article_to_board(article, board2, other)
    end

    test "any user can forward public boardless article", %{
      other: other,
      board: board,
      article: article
    } do
      assert {:ok, updated} =
               Content.forward_article_to_board(article, board, other)

      assert length(updated.boards) == 1
    end

    test "returns error when user cannot post in board", %{author: author, article: article} do
      restricted =
        create_board(%{name: "Admin Only", slug: "admin-fwd", min_role_to_post: "admin"})

      assert {:error, :cannot_post} =
               Content.forward_article_to_board(article, restricted, author)
    end

    test "refuses to resurrect a soft-deleted article", %{
      author: author,
      board: board,
      article: article
    } do
      {:ok, deleted} = Content.soft_delete_article(article, deleted_by: article.user_id)

      assert {:error, :not_found} =
               Content.forward_article_to_board(deleted, board, author)
    end

    test "refuses to forward an article out of a board the user cannot view", %{other: other} do
      author = create_user("user")

      private_board =
        create_board(%{
          name: "Private Src",
          slug: "private-src-#{System.unique_integer([:positive])}",
          min_role_to_view: "moderator"
        })

      target =
        create_board(%{
          name: "Public Target",
          slug: "public-target-#{System.unique_integer([:positive])}"
        })

      # Local articles default to visibility "public" regardless of the board's
      # `min_role_to_view`, so the visibility check alone would let a user guess
      # an article ID in a private board and republish it publicly.
      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Confidential",
            body: "secret body",
            slug: "confidential-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [private_board.id]
        )

      assert {:error, :unauthorized} =
               Content.forward_article_to_board(article, target, other)
    end
  end

  # --- Forward Timeline Item to Board ---

  describe "forward_timeline_item_to_board/3" do
    setup do
      user = create_user("user")

      board =
        create_board(%{name: "Target", slug: "fi-target-#{System.unique_integer([:positive])}"})

      remote_actor =
        %Baudrate.Federation.RemoteActor{}
        |> Baudrate.Federation.RemoteActor.changeset(%{
          ap_id: "https://remote.example/users/fi-author-#{System.unique_integer([:positive])}",
          username: "fi_author_#{System.unique_integer([:positive])}",
          domain: "remote.example",
          inbox: "https://remote.example/inbox",
          public_key_pem:
            "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA0\n-----END PUBLIC KEY-----",
          actor_type: "Person",
          fetched_at: DateTime.utc_now()
        })
        |> Baudrate.Repo.insert!()

      follow_remote_actor!(user, remote_actor)

      {:ok, timeline_item} =
        Baudrate.Federation.create_timeline_item(%{
          remote_actor_id: remote_actor.id,
          activity_type: "Create",
          object_type: "Note",
          ap_id: "https://remote.example/notes/#{System.unique_integer([:positive])}",
          body: "Hello from the fediverse!",
          body_html: "<p>Hello from the fediverse!</p>",
          source_url: "https://remote.example/notes/1",
          visibility: "public",
          published_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      %{user: user, board: board, timeline_item: timeline_item, remote_actor: remote_actor}
    end

    test "materializes timeline item as article in board", %{
      user: user,
      board: board,
      timeline_item: timeline_item
    } do
      assert {:ok, article} = Content.forward_timeline_item_to_board(timeline_item, board, user)
      assert article.ap_id == timeline_item.ap_id
      assert article.remote_actor_id == timeline_item.remote_actor_id
      assert article.visibility == "public"

      article = Baudrate.Repo.preload(article, :boards)
      assert length(article.boards) == 1
      assert hd(article.boards).id == board.id
    end

    test "links existing article to board on duplicate ap_id", %{
      user: user,
      board: board,
      timeline_item: timeline_item,
      remote_actor: remote_actor
    } do
      # Pre-create article with same ap_id
      board2 =
        create_board(%{
          name: "Other",
          slug: "fi-other-#{System.unique_integer([:positive])}"
        })

      {:ok, _} =
        Content.create_remote_article(
          %{
            title: "Existing",
            body: "body",
            slug: "existing-fi-#{System.unique_integer([:positive])}",
            ap_id: timeline_item.ap_id,
            remote_actor_id: remote_actor.id
          },
          [board2.id]
        )

      assert {:ok, article} = Content.forward_timeline_item_to_board(timeline_item, board, user)
      article = Baudrate.Repo.preload(article, :boards)
      board_ids = Enum.map(article.boards, & &1.id) |> Enum.sort()
      assert board.id in board_ids
    end

    test "rejects followers_only timeline item for non-admin", %{user: user, board: board} do
      remote_actor =
        %Baudrate.Federation.RemoteActor{}
        |> Baudrate.Federation.RemoteActor.changeset(%{
          ap_id: "https://remote.example/users/fo-author-#{System.unique_integer([:positive])}",
          username: "fo_author_#{System.unique_integer([:positive])}",
          domain: "remote.example",
          inbox: "https://remote.example/inbox",
          public_key_pem:
            "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA0\n-----END PUBLIC KEY-----",
          actor_type: "Person",
          fetched_at: DateTime.utc_now()
        })
        |> Baudrate.Repo.insert!()

      {:ok, fo_item} =
        Baudrate.Federation.create_timeline_item(%{
          remote_actor_id: remote_actor.id,
          activity_type: "Create",
          object_type: "Note",
          ap_id: "https://remote.example/notes/fo-#{System.unique_integer([:positive])}",
          body: "Followers only",
          visibility: "followers_only",
          published_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      assert {:error, :unauthorized} =
               Content.forward_timeline_item_to_board(fo_item, board, user)
    end

    test "refuses to forward a followers_only timeline item, even for an admin", %{board: board} do
      admin = create_user("admin")

      remote_actor =
        %Baudrate.Federation.RemoteActor{}
        |> Baudrate.Federation.RemoteActor.changeset(%{
          ap_id: "https://remote.example/users/admin-fo-#{System.unique_integer([:positive])}",
          username: "admin_fo_#{System.unique_integer([:positive])}",
          domain: "remote.example",
          inbox: "https://remote.example/inbox",
          public_key_pem:
            "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA0\n-----END PUBLIC KEY-----",
          actor_type: "Person",
          fetched_at: DateTime.utc_now()
        })
        |> Baudrate.Repo.insert!()

      {:ok, fo_item} =
        Baudrate.Federation.create_timeline_item(%{
          remote_actor_id: remote_actor.id,
          activity_type: "Create",
          object_type: "Note",
          ap_id: "https://remote.example/notes/admin-fo-#{System.unique_integer([:positive])}",
          body: "Admin can forward this",
          visibility: "followers_only",
          published_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      # `forward_timeline_item_to_board/3` publishes an `Announce` to the
      # board's fediverse followers, so an admin forwarding this would
      # re-publish another instance's non-public content.
      assert {:error, :unauthorized} =
               Content.forward_timeline_item_to_board(fo_item, board, admin)
    end

    test "refuses to forward a timeline item from an actor the user does not follow", %{
      board: board,
      timeline_item: timeline_item
    } do
      stranger = create_user("user")

      assert {:error, :unauthorized} =
               Content.forward_timeline_item_to_board(timeline_item, board, stranger)
    end

    test "refuses to resurrect a soft-deleted timeline item", %{
      user: user,
      board: board,
      timeline_item: timeline_item
    } do
      {:ok, deleted} =
        timeline_item
        |> Ecto.Changeset.change(%{
          deleted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Baudrate.Repo.update()

      assert {:error, :not_found} =
               Content.forward_timeline_item_to_board(deleted, board, user)
    end
  end

  # --- Forward Comment to Board ---

  describe "forward_comment_to_board/3" do
    setup do
      user = create_user("user")

      board =
        create_board(%{name: "Comment Target", slug: "ct-#{System.unique_integer([:positive])}"})

      %{user: user, board: board}
    end

    test "materializes local comment as article", %{user: user, board: board} do
      author = create_user("user")

      article_board =
        create_board(%{
          name: "AB",
          slug: "ab-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Parent Article",
            body: "body",
            slug: "parent-ct-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [article_board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          body: "This is an insightful comment",
          article_id: article.id,
          user_id: author.id
        })

      assert {:ok, new_article} = Content.forward_comment_to_board(comment, board, user)
      assert new_article.user_id == author.id
      assert new_article.visibility == "public"

      new_article = Baudrate.Repo.preload(new_article, :boards)
      assert hd(new_article.boards).id == board.id
    end

    # A local comment's article gets its own ap_id, so the old dedupe (an
    # article whose ap_id is the comment's) never matched it: each repeat of
    # the event minted and federated one more article in the author's name.
    test "forwarding a local comment again reuses its one article", %{user: user, board: board} do
      author = create_user("user")
      thread_board = create_board(%{name: "TB", slug: "tb-#{System.unique_integer([:positive])}"})
      other_board = create_board(%{name: "OB", slug: "ob-#{System.unique_integer([:positive])}"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Parent",
            body: "body",
            slug: "parent-dup-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [thread_board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          body: "Worth a thread",
          article_id: article.id,
          user_id: author.id
        })

      assert {:ok, first} = Content.forward_comment_to_board(comment, board, user)
      assert {:ok, again} = Content.forward_comment_to_board(comment, board, user)
      assert again.id == first.id

      assert {:ok, elsewhere} = Content.forward_comment_to_board(comment, other_board, user)
      assert elsewhere.id == first.id

      assert Baudrate.Repo.preload(elsewhere, :boards, force: true).boards
             |> Enum.map(& &1.id)
             |> Enum.sort() == Enum.sort([board.id, other_board.id])

      count =
        Baudrate.Repo.aggregate(
          from(a in Baudrate.Content.Article, where: a.forwarded_from_comment_id == ^comment.id),
          :count
        )

      assert count == 1

      # A deleted forward stays deleted rather than reappearing elsewhere.
      Baudrate.Repo.update_all(
        from(a in Baudrate.Content.Article, where: a.id == ^first.id),
        set: [deleted_at: DateTime.utc_now() |> DateTime.truncate(:second)]
      )

      third_board = create_board(%{name: "3B", slug: "3b-#{System.unique_integer([:positive])}"})
      assert {:error, :not_found} = Content.forward_comment_to_board(comment, third_board, user)
    end

    # ADR 0085: a local comment forwarded by someone else becomes an article
    # in its author's name. Only words the network already has, from an
    # author who may still act.
    defp comment_in_board(author, board_attrs) do
      thread_board =
        create_board(
          Map.merge(
            %{name: "Thread", slug: "thread-#{System.unique_integer([:positive])}"},
            board_attrs
          )
        )

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Thread",
            body: "body",
            slug: "thread-art-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [thread_board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          body: "Said among members",
          article_id: article.id,
          user_id: author.id
        })

      comment
    end

    test "refuses another member's comment from a members-only thread", %{
      user: user,
      board: board
    } do
      comment = comment_in_board(create_user("user"), %{min_role_to_view: "user"})

      assert {:error, :unauthorized} = Content.forward_comment_to_board(comment, board, user)
    end

    test "refuses another member's comment from a thread that does not federate", %{
      user: user,
      board: board
    } do
      comment = comment_in_board(create_user("user"), %{ap_enabled: false})

      assert {:error, :unauthorized} = Content.forward_comment_to_board(comment, board, user)
    end

    test "holds an admin to the same rule", %{board: board} do
      comment = comment_in_board(create_user("user"), %{min_role_to_view: "user"})

      assert {:error, :unauthorized} =
               Content.forward_comment_to_board(comment, board, create_user("admin"))
    end

    test "refuses a comment whose author may not act", %{user: user, board: board} do
      author = create_user("user")
      comment = comment_in_board(author, %{})
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.insert!(%Baudrate.Auth.Sanction{
        user_id: author.id,
        kind: "suspend",
        reason: "test",
        issued_at: now,
        expires_at: DateTime.add(now, 3600, :second),
        inserted_at: now,
        updated_at: now
      })

      assert {:error, :unauthorized} = Content.forward_comment_to_board(comment, board, user)
    end

    test "lets the author forward their own comment from a members-only thread", %{
      board: board
    } do
      author = create_user("user")
      comment = comment_in_board(author, %{min_role_to_view: "user"})

      assert {:ok, article} = Content.forward_comment_to_board(comment, board, author)
      assert article.user_id == author.id
    end

    test "materializes remote comment as remote article", %{user: user, board: board} do
      remote_actor =
        %Baudrate.Federation.RemoteActor{}
        |> Baudrate.Federation.RemoteActor.changeset(%{
          ap_id: "https://remote.example/users/rc-#{System.unique_integer([:positive])}",
          username: "rc_#{System.unique_integer([:positive])}",
          domain: "remote.example",
          inbox: "https://remote.example/inbox",
          public_key_pem:
            "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA0\n-----END PUBLIC KEY-----",
          actor_type: "Person",
          fetched_at: DateTime.utc_now()
        })
        |> Baudrate.Repo.insert!()

      article_board =
        create_board(%{
          name: "RC Board",
          slug: "rc-board-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Remote Parent",
            body: "body",
            slug: "remote-parent-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [article_board.id]
        )

      {:ok, comment} =
        Content.create_remote_comment(%{
          body: "Remote comment text",
          ap_id: "https://remote.example/notes/rc-#{System.unique_integer([:positive])}",
          article_id: article.id,
          remote_actor_id: remote_actor.id,
          visibility: "public"
        })

      assert {:ok, new_article} = Content.forward_comment_to_board(comment, board, user)
      assert new_article.remote_actor_id == remote_actor.id
      assert new_article.ap_id == comment.ap_id
    end

    test "rejects followers_only comment for non-admin", %{user: user, board: board} do
      author = create_user("user")

      article_board =
        create_board(%{
          name: "FO Board",
          slug: "fo-cb-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "FO Parent",
            body: "body",
            slug: "fo-parent-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [article_board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          body: "Followers only comment",
          article_id: article.id,
          user_id: author.id
        })

      comment = force_visibility!(comment, "followers_only")

      assert {:error, :unauthorized} = Content.forward_comment_to_board(comment, board, user)
    end

    test "rejects forwarding a comment from a board the user cannot view", %{
      user: user,
      board: board
    } do
      author = create_user("admin")

      # Private board that a plain "user" cannot view.
      private_board =
        create_board(%{
          name: "Private",
          slug: "priv-cb-#{System.unique_integer([:positive])}",
          min_role_to_view: "moderator"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Secret Parent",
            body: "body",
            slug: "secret-parent-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [private_board.id]
        )

      # Public-visibility comment living in the private board.
      {:ok, comment} =
        Content.create_comment(%{
          body: "Confidential comment in a private board",
          article_id: article.id,
          user_id: author.id,
          visibility: "public"
        })

      # Even though the comment's visibility is "public", the source board is not
      # viewable by this user, so forwarding it out must be refused.
      assert {:error, :unauthorized} =
               Content.forward_comment_to_board(comment, board, user)
    end

    test "refuses to resurrect a soft-deleted comment", %{user: user, board: board} do
      author = create_user("user")

      article_board =
        create_board(%{name: "AB del", slug: "ab-del-#{System.unique_integer([:positive])}"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Parent Article",
            body: "body",
            slug: "parent-del-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [article_board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          body: "Abusive comment that a moderator removed",
          article_id: article.id,
          user_id: author.id
        })

      {:ok, deleted} = Content.soft_delete_comment(comment, remote: true)

      assert {:error, :not_found} =
               Content.forward_comment_to_board(deleted, board, user)
    end
  end

  # --- Remove Article from Board ---

  describe "remove_article_from_board/3" do
    setup do
      author = create_user("user")
      admin = create_user("admin")
      other = create_user("user")

      board1 =
        create_board(%{name: "Board R1", slug: "board-r1-#{System.unique_integer([:positive])}"})

      board2 =
        create_board(%{name: "Board R2", slug: "board-r2-#{System.unique_integer([:positive])}"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Multi-board Article",
            body: "body",
            slug: "multi-board-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [board1.id, board2.id]
        )

      %{
        author: author,
        admin: admin,
        other: other,
        board1: board1,
        board2: board2,
        article: article
      }
    end

    test "author can remove article from a board", %{
      author: author,
      board1: board1,
      article: article
    } do
      assert {:ok, updated} = Content.remove_article_from_board(article, board1, author)
      assert length(updated.boards) == 1
      refute Enum.any?(updated.boards, &(&1.id == board1.id))
    end

    test "admin can remove article from a board", %{
      admin: admin,
      board1: board1,
      article: article
    } do
      assert {:ok, updated} = Content.remove_article_from_board(article, board1, admin)
      assert length(updated.boards) == 1
    end

    test "other user cannot remove article from a board", %{
      other: other,
      board1: board1,
      article: article
    } do
      assert {:error, :unauthorized} = Content.remove_article_from_board(article, board1, other)
    end

    test "the last board may go when it federates: the article was public already", %{
      author: author,
      board1: board1,
      board2: board2,
      article: article
    } do
      assert Board.federated?(board2)
      assert {:ok, updated} = Content.remove_article_from_board(article, board1, author)
      assert {:ok, final} = Content.remove_article_from_board(updated, board2, author)
      assert final.boards == []
    end

    # A board-less article is public and federates, so leaving any other last
    # board would publish what the board kept in.
    for {label, attrs} <- [
          {"a private board", %{min_role_to_view: "user"}},
          {"a public board that does not federate", %{ap_enabled: false}}
        ] do
      test "the last board is kept when it is #{label}", %{author: author, admin: admin} do
        uid = System.unique_integer([:positive])

        board =
          create_board(
            Map.merge(%{name: "Kept #{uid}", slug: "kept-#{uid}"}, unquote(Macro.escape(attrs)))
          )

        {:ok, %{article: article}} =
          Content.create_article(
            %{title: "Kept #{uid}", body: "body", slug: "kept-#{uid}", user_id: author.id},
            [board.id]
          )

        assert {:error, :last_board} = Content.remove_article_from_board(article, board, author)
        assert {:error, :last_board} = Content.remove_article_from_board(article, board, admin)
        refute Content.may_leave_board?(article, board)

        assert [%{id: id}] = Repo.preload(article, :boards, force: true).boards
        assert id == board.id
      end
    end

    test "a stale article struct cannot race the last board away", %{author: author} do
      uid = System.unique_integer([:positive])
      a = create_board(%{name: "A #{uid}", slug: "race-a-#{uid}", ap_enabled: false})
      b = create_board(%{name: "B #{uid}", slug: "race-b-#{uid}", ap_enabled: false})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Race #{uid}", body: "body", slug: "race-#{uid}", user_id: author.id},
          [a.id, b.id]
        )

      # Both removals start from the same two-board struct; the second must be
      # judged by the rows, not by the boards the struct still lists.
      assert {:ok, _} = Content.remove_article_from_board(article, a, author)
      assert {:error, :last_board} = Content.remove_article_from_board(article, b, author)
    end

    test "a private board's only article stays private" do
      author = create_user("user")
      uid = System.unique_integer([:positive])

      board =
        create_board(%{name: "Staff #{uid}", slug: "staff-#{uid}", min_role_to_view: "moderator"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Staff only #{uid}",
            body: "body",
            slug: "staff-only-#{uid}",
            user_id: author.id
          },
          [board.id]
        )

      assert {:error, :last_board} = Content.remove_article_from_board(article, board, author)

      article = Repo.preload(article, :boards, force: true)
      refute BaudrateWeb.ArticleHelpers.user_can_view_article?(article, nil)
    end

    test "returns error when article is not in the board", %{author: author, article: article} do
      other_board =
        create_board(%{name: "Other", slug: "other-rm-#{System.unique_integer([:positive])}"})

      assert {:error, :not_in_board} =
               Content.remove_article_from_board(article, other_board, author)
    end

    test "forwarded article remains in other board after removal from original" do
      author = create_user("user")
      uid = System.unique_integer([:positive])
      board_a = create_board(%{name: "Board A #{uid}", slug: "board-a-#{uid}"})
      board_b = create_board(%{name: "Board B #{uid}", slug: "board-b-#{uid}"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Forwarded #{uid}", body: "body", slug: "fwd-#{uid}", user_id: author.id},
          [board_a.id]
        )

      {:ok, article} = Content.forward_article_to_board(article, board_b, author)
      assert length(article.boards) == 2

      {:ok, updated} = Content.remove_article_from_board(article, board_a, author)
      board_ids = Enum.map(updated.boards, & &1.id)
      assert board_b.id in board_ids
      refute board_a.id in board_ids

      # Article still appears in board B listing
      articles_b = Content.list_articles_for_board(board_b)
      assert Enum.any?(articles_b, &(&1.id == article.id))

      # Article no longer appears in board A listing
      articles_a = Content.list_articles_for_board(board_a)
      refute Enum.any?(articles_a, &(&1.id == article.id))

      # Article still accessible by slug
      assert Content.get_article_by_slug!("fwd-#{uid}")
    end
  end

  # --- Can Forward Article ---

  describe "can_forward_article?/2" do
    test "author can forward" do
      author = create_user("user")

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Author FWD",
            body: "body",
            slug: "author-fwd-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          []
        )

      assert Content.can_forward_article?(author, article)
    end

    test "admin can forward" do
      author = create_user("user")
      admin = create_user("admin")

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Admin FWD",
            body: "body",
            slug: "admin-fwd-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          []
        )

      assert Content.can_forward_article?(admin, article)
    end

    test "any user can forward public boardless article" do
      author = create_user("user")
      other = create_user("user")

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Other FWD",
            body: "body",
            slug: "other-fwd-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          []
        )

      assert Content.can_forward_article?(other, article)
    end

    test "other user cannot forward followers_only article" do
      author = create_user("user")
      other = create_user("user")

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "FO Article",
            body: "body",
            slug: "fo-art-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          []
        )

      article = force_visibility!(article, "followers_only")

      refute Content.can_forward_article?(other, article)
    end

    test "nil user cannot forward" do
      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Nil FWD",
            body: "body",
            slug: "nil-fwd-#{System.unique_integer([:positive])}",
            user_id: create_user("user").id
          },
          []
        )

      refute Content.can_forward_article?(nil, article)
    end

    test "any user can forward forwardable article with boards" do
      author = create_user("user")
      other = create_user("user")
      uid = System.unique_integer([:positive])

      board =
        create_board(%{
          name: "FWD Board #{uid}",
          slug: "fwd-board-#{uid}",
          position: 0
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Forwardable",
            body: "body",
            slug: "fwd-able-#{uid}",
            user_id: author.id,
            forwardable: true
          },
          [board.id]
        )

      assert Content.can_forward_article?(other, article)
    end

    test "non-forwardable article with boards cannot be forwarded by other user" do
      author = create_user("user")
      other = create_user("user")
      uid = System.unique_integer([:positive])

      board =
        create_board(%{
          name: "NFW Board #{uid}",
          slug: "nfw-board-#{uid}",
          position: 0
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Not Forwardable",
            body: "body",
            slug: "not-fwd-#{uid}",
            user_id: author.id,
            forwardable: false
          },
          [board.id]
        )

      refute Content.can_forward_article?(other, article)
    end

    test "unlisted article can be forwarded by other user" do
      author = create_user("user")
      other = create_user("user")

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Unlisted FWD",
            body: "body",
            slug: "unlisted-fwd-#{System.unique_integer([:positive])}",
            user_id: author.id,
            visibility: "unlisted"
          },
          []
        )

      assert Content.can_forward_article?(other, article)
    end

    test "direct article cannot be forwarded by other user" do
      author = create_user("user")
      other = create_user("user")

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Direct FWD",
            body: "body",
            slug: "direct-fwd-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          []
        )

      article = force_visibility!(article, "direct")

      refute Content.can_forward_article?(other, article)
    end

    test "admin can forward direct article" do
      author = create_user("user")
      admin = create_user("admin")

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Admin Direct FWD",
            body: "body",
            slug: "admin-direct-fwd-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          []
        )

      article = force_visibility!(article, "direct")

      assert Content.can_forward_article?(admin, article)
    end
  end

  # --- can_forward_comment?/2 ---

  describe "can_forward_comment?/2" do
    test "nil user cannot forward" do
      refute Content.can_forward_comment?(nil, %{visibility: "public"})
    end

    test "admin can forward any comment" do
      admin = create_user("admin")
      assert Content.can_forward_comment?(admin, %{visibility: "direct"})
    end

    test "author can forward own comment" do
      user = create_user("user")
      assert Content.can_forward_comment?(user, %{user_id: user.id, visibility: "followers_only"})
    end

    test "other user can forward public comment" do
      user = create_user("user")
      assert Content.can_forward_comment?(user, %{user_id: 0, visibility: "public"})
    end

    test "other user can forward unlisted comment" do
      user = create_user("user")
      assert Content.can_forward_comment?(user, %{user_id: 0, visibility: "unlisted"})
    end

    test "other user cannot forward followers_only comment" do
      user = create_user("user")
      refute Content.can_forward_comment?(user, %{user_id: 0, visibility: "followers_only"})
    end
  end

  # --- can_forward_timeline_item?/2 ---

  describe "can_forward_timeline_item?/2" do
    setup do
      user = create_user("user")
      actor = create_feed_remote_actor()
      follow_remote_actor!(user, actor)

      %{user: user, actor: actor}
    end

    test "nil user cannot forward", %{actor: actor} do
      refute Content.can_forward_timeline_item?(nil, build_timeline_item!(actor, "public"))
    end

    test "not even an admin can forward a non-public timeline item", %{actor: actor} do
      admin = create_user("admin")

      # Forwarding calls `Publisher.publish_article_forwarded/2`, so allowing
      # this re-published another instance's `followers_only`/`direct` content
      # to a board's fediverse followers. CLAUDE.md: the row-level gates refuse
      # non-public remote rows to everyone, admins included.
      refute Content.can_forward_timeline_item?(admin, build_timeline_item!(actor, "direct"))

      refute Content.can_forward_timeline_item?(
               admin,
               build_timeline_item!(actor, "followers_only")
             )
    end

    test "user can forward public timeline item", %{user: user, actor: actor} do
      assert Content.can_forward_timeline_item?(user, build_timeline_item!(actor, "public"))
    end

    test "user can forward unlisted timeline item", %{user: user, actor: actor} do
      assert Content.can_forward_timeline_item?(user, build_timeline_item!(actor, "unlisted"))
    end

    test "user cannot forward followers_only timeline item", %{user: user, actor: actor} do
      refute Content.can_forward_timeline_item?(
               user,
               build_timeline_item!(actor, "followers_only")
             )
    end

    test "user cannot forward direct timeline item", %{user: user, actor: actor} do
      refute Content.can_forward_timeline_item?(user, build_timeline_item!(actor, "direct"))
    end

    test "user cannot forward a public timeline item from an actor they do not follow", %{
      user: user
    } do
      stranger = create_feed_remote_actor()

      refute Content.can_forward_timeline_item?(user, build_timeline_item!(stranger, "public"))
    end

    test "user can forward a boost from a followed booster", %{user: user, actor: booster} do
      author = create_feed_remote_actor()

      {:ok, boost_item} =
        Baudrate.Federation.create_timeline_item(%{
          remote_actor_id: author.id,
          boosted_by_actor_id: booster.id,
          activity_type: "Announce",
          object_type: "Note",
          ap_id: "https://remote.example/notes/bst-#{System.unique_integer([:positive])}",
          body: "Boosted",
          body_html: "<p>Boosted</p>",
          visibility: "public",
          published_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      assert Content.can_forward_timeline_item?(user, boost_item)
    end
  end

  # --- Bookmarks ---

  describe "bookmark_article/2" do
    test "creates a bookmark for an article" do
      user = create_user("user")

      board =
        create_board(%{name: "BM Board", slug: "bm-board-#{System.unique_integer([:positive])}"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Bookmarkable",
            body: "body",
            slug: "bookmarkable-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      assert {:ok, bookmark} = Content.bookmark_article(user.id, article.id)
      assert bookmark.user_id == user.id
      assert bookmark.article_id == article.id
      assert is_nil(bookmark.comment_id)
    end

    test "returns error on duplicate bookmark" do
      user = create_user("user")

      board =
        create_board(%{
          name: "BM Board2",
          slug: "bm-board2-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Dup BM",
            body: "body",
            slug: "dup-bm-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      assert {:ok, _} = Content.bookmark_article(user.id, article.id)
      assert {:error, changeset} = Content.bookmark_article(user.id, article.id)
      assert errors_on(changeset)[:user_id] != nil || errors_on(changeset)[:article_id] != nil
    end
  end

  describe "bookmark_comment/2" do
    test "creates a bookmark for a comment" do
      user = create_user("user")

      board =
        create_board(%{
          name: "BM CBoard",
          slug: "bm-cboard-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Comment Article",
            body: "body",
            slug: "comment-art-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "A comment",
          "article_id" => article.id,
          "user_id" => user.id
        })

      assert {:ok, bookmark} = Content.bookmark_comment(user.id, comment.id)
      assert bookmark.comment_id == comment.id
      assert is_nil(bookmark.article_id)
    end
  end

  describe "delete_bookmark/2" do
    test "removes own bookmark" do
      user = create_user("user")

      board =
        create_board(%{
          name: "Del BM Board",
          slug: "del-bm-board-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Del BM",
            body: "body",
            slug: "del-bm-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, bookmark} = Content.bookmark_article(user.id, article.id)
      assert {:ok, _} = Content.delete_bookmark(user.id, bookmark.id)
      refute Content.article_bookmarked?(user.id, article.id)
    end

    test "ignores other user's bookmark" do
      user1 = create_user("user")
      user2 = create_user("user")

      board =
        create_board(%{
          name: "Oth BM Board",
          slug: "oth-bm-board-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Oth BM",
            body: "body",
            slug: "oth-bm-#{System.unique_integer([:positive])}",
            user_id: user1.id
          },
          [board.id]
        )

      {:ok, bookmark} = Content.bookmark_article(user1.id, article.id)
      assert {:error, :not_found} = Content.delete_bookmark(user2.id, bookmark.id)
      assert Content.article_bookmarked?(user1.id, article.id)
    end
  end

  describe "article_bookmarked?/2" do
    test "returns true/false correctly" do
      user = create_user("user")

      board =
        create_board(%{name: "AB Board", slug: "ab-board-#{System.unique_integer([:positive])}"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "AB Test",
            body: "body",
            slug: "ab-test-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      refute Content.article_bookmarked?(user.id, article.id)
      {:ok, _} = Content.bookmark_article(user.id, article.id)
      assert Content.article_bookmarked?(user.id, article.id)
    end
  end

  describe "toggle_article_bookmark/2" do
    test "creates then removes bookmark" do
      user = create_user("user")

      board =
        create_board(%{
          name: "Toggle Board",
          slug: "toggle-board-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Toggle BM",
            body: "body",
            slug: "toggle-bm-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      # First toggle: creates
      assert {:ok, %Baudrate.Content.Bookmark{}} =
               Content.toggle_article_bookmark(user.id, article.id)

      assert Content.article_bookmarked?(user.id, article.id)

      # Second toggle: removes
      assert {:ok, :removed} = Content.toggle_article_bookmark(user.id, article.id)
      refute Content.article_bookmarked?(user.id, article.id)
    end

    test "refuses an article in a board the user cannot view" do
      user = create_user("user")
      author = create_user("admin")

      board =
        create_board(%{
          name: "Private BM Board",
          slug: "private-bm-#{System.unique_integer([:positive])}",
          min_role_to_view: "admin"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Secret",
            body: "secret body",
            slug: "secret-bm-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [board.id]
        )

      assert {:error, :not_found} = Content.toggle_article_bookmark(user.id, article.id)
      refute Content.article_bookmarked?(user.id, article.id)
    end

    test "refuses a soft-deleted article and a nonexistent id" do
      user = create_user("user")

      board =
        create_board(%{
          name: "Deleted BM Board",
          slug: "deleted-bm-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Gone",
            body: "body",
            slug: "gone-bm-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, _} = Content.soft_delete_article(article, deleted_by: article.user_id)

      assert {:error, :not_found} = Content.toggle_article_bookmark(user.id, article.id)
      assert {:error, :not_found} = Content.toggle_article_bookmark(user.id, -1)
    end

    test "an existing bookmark stays removable after the board is locked down" do
      user = create_user("user")

      board =
        create_board(%{
          name: "Locked Later Board",
          slug: "locked-later-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Was Public",
            body: "body",
            slug: "was-public-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      assert {:ok, %Baudrate.Content.Bookmark{}} =
               Content.toggle_article_bookmark(user.id, article.id)

      {:ok, _} = Content.update_board(board, %{min_role_to_view: "admin"})

      assert {:ok, :removed} = Content.toggle_article_bookmark(user.id, article.id)
      refute Content.article_bookmarked?(user.id, article.id)
    end
  end

  describe "toggle_comment_bookmark/2 and comment_bookmarked?/2" do
    test "creates then removes comment bookmark" do
      user = create_user("user")
      author = create_user("user")

      board =
        create_board(%{
          name: "CB Board",
          slug: "cb-board-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "CB Art",
            body: "body",
            slug: "cb-art-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Bookmarkable comment",
          "article_id" => article.id,
          "user_id" => author.id
        })

      refute Content.comment_bookmarked?(user.id, comment.id)

      # First toggle: creates
      assert {:ok, %Baudrate.Content.Bookmark{}} =
               Content.toggle_comment_bookmark(user.id, comment.id)

      assert Content.comment_bookmarked?(user.id, comment.id)

      # Second toggle: removes
      assert {:ok, :removed} = Content.toggle_comment_bookmark(user.id, comment.id)
      refute Content.comment_bookmarked?(user.id, comment.id)
    end

    test "refuses a comment on an article the user cannot view" do
      user = create_user("user")
      author = create_user("admin")

      board =
        create_board(%{
          name: "Private CB Board",
          slug: "private-cb-#{System.unique_integer([:positive])}",
          min_role_to_view: "admin"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Secret CB",
            body: "body",
            slug: "secret-cb-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Secret comment body",
          "article_id" => article.id,
          "user_id" => author.id
        })

      assert {:error, :not_found} = Content.toggle_comment_bookmark(user.id, comment.id)
      refute Content.comment_bookmarked?(user.id, comment.id)
    end

    test "refuses a soft-deleted comment and a nonexistent id" do
      user = create_user("user")

      board =
        create_board(%{
          name: "Deleted CB Board",
          slug: "deleted-cb-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Del CB",
            body: "body",
            slug: "del-cb-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Doomed comment",
          "article_id" => article.id,
          "user_id" => user.id
        })

      {:ok, _} = Content.soft_delete_comment(comment, remote: true)

      assert {:error, :not_found} = Content.toggle_comment_bookmark(user.id, comment.id)
      assert {:error, :not_found} = Content.toggle_comment_bookmark(user.id, -1)
    end

    test "comment_bookmarks_by_user/2 returns only the user's bookmarked ids" do
      user = create_user("user")
      other = create_user("user")

      board =
        create_board(%{
          name: "Bulk CB Board",
          slug: "bulk-cb-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Bulk CB",
            body: "body",
            slug: "bulk-cb-art-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      comments =
        for n <- 1..3 do
          {:ok, comment} =
            Content.create_comment(%{
              "body" => "Bulk comment #{n}",
              "article_id" => article.id,
              "user_id" => user.id
            })

          comment
        end

      [first, second, third] = comments

      {:ok, _} = Content.toggle_comment_bookmark(user.id, first.id)
      {:ok, _} = Content.toggle_comment_bookmark(user.id, third.id)
      {:ok, _} = Content.toggle_comment_bookmark(other.id, second.id)

      ids = Enum.map(comments, & &1.id)

      assert Content.comment_bookmarks_by_user(user.id, ids) ==
               MapSet.new([first.id, third.id])

      assert Content.comment_bookmarks_by_user(user.id, []) == MapSet.new()
    end

    test "comment_bookmarked? returns false for different user" do
      user = create_user("user")
      other = create_user("user")
      author = create_user("user")

      board =
        create_board(%{
          name: "CB Other Board",
          slug: "cb-other-board-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "CB Other Art",
            body: "body",
            slug: "cb-other-art-#{System.unique_integer([:positive])}",
            user_id: author.id
          },
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Another comment",
          "article_id" => article.id,
          "user_id" => author.id
        })

      {:ok, _} = Content.toggle_comment_bookmark(user.id, comment.id)
      assert Content.comment_bookmarked?(user.id, comment.id)
      refute Content.comment_bookmarked?(other.id, comment.id)
    end
  end

  describe "list_bookmarks/2" do
    # A bookmark renders its target's title (and a comment's first 200
    # characters); it must pass the target page's gates *now*, not only when
    # it was made.
    test "drops an article whose board the member can no longer view" do
      user = create_user("user")

      board =
        create_board(%{name: "Was open", slug: "was-open-#{System.unique_integer([:positive])}"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Now staff only",
            body: "b",
            slug: "nso-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, _} = Content.bookmark_article(user.id, article.id)
      assert length(Content.list_bookmarks(user.id).bookmarks) == 1

      Repo.update_all(from(b in Board, where: b.id == ^board.id),
        set: [min_role_to_view: "moderator"]
      )

      assert %{bookmarks: [], total_pages: 1} = Content.list_bookmarks(user.id)
    end

    test "drops a comment whose article was removed or became unviewable" do
      user = create_user("user")

      board =
        create_board(%{name: "Thread", slug: "bm-thread-#{System.unique_integer([:positive])}"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Removed thread",
            body: "b",
            slug: "rt-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "kept",
          "article_id" => article.id,
          "user_id" => user.id
        })

      {:ok, _} = Content.bookmark_comment(user.id, comment.id)
      assert length(Content.list_bookmarks(user.id).bookmarks) == 1

      Repo.update_all(from(b in Board, where: b.id == ^board.id),
        set: [min_role_to_view: "admin"]
      )

      assert Content.list_bookmarks(user.id).bookmarks == []

      Repo.update_all(from(b in Board, where: b.id == ^board.id),
        set: [min_role_to_view: "guest"]
      )

      assert length(Content.list_bookmarks(user.id).bookmarks) == 1

      Repo.update_all(from(a in Article, where: a.id == ^article.id),
        set: [deleted_at: DateTime.utc_now() |> DateTime.truncate(:second)]
      )

      assert Content.list_bookmarks(user.id).bookmarks == []
    end

    test "returns paginated bookmarks" do
      user = create_user("user")

      board =
        create_board(%{
          name: "List BM Board",
          slug: "list-bm-board-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "List BM",
            body: "body",
            slug: "list-bm-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, _} = Content.bookmark_article(user.id, article.id)
      result = Content.list_bookmarks(user.id)

      assert length(result.bookmarks) == 1
      assert result.page == 1
      assert result.total_pages == 1
      assert hd(result.bookmarks).article.title == "List BM"
    end

    test "excludes soft-deleted articles" do
      user = create_user("user")

      board =
        create_board(%{name: "SD Board", slug: "sd-board-#{System.unique_integer([:positive])}"})

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Will Delete",
            body: "body",
            slug: "will-delete-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, _} = Content.bookmark_article(user.id, article.id)
      Content.soft_delete_article(article, deleted_by: article.user_id)

      result = Content.list_bookmarks(user.id)
      assert result.bookmarks == []
    end

    test "excludes soft-deleted comments" do
      user = create_user("user")

      board =
        create_board(%{
          name: "SDC Board",
          slug: "sdc-board-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "SDC Art",
            body: "body",
            slug: "sdc-art-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Deletable comment",
          "article_id" => article.id,
          "user_id" => user.id
        })

      {:ok, _} = Content.bookmark_comment(user.id, comment.id)
      Content.soft_delete_comment(comment, remote: true)

      result = Content.list_bookmarks(user.id)
      assert result.bookmarks == []
    end
  end

  # --- Remote Poll Operations ---

  describe "remote poll operations" do
    setup do
      user = create_user("user")

      board =
        create_board(%{
          name: "Poll Board",
          slug: "poll-board-#{System.unique_integer([:positive])}"
        })

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "Poll Art",
            body: "body",
            slug: "poll-art-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      # Create poll with options directly
      {:ok, poll} =
        %Baudrate.Content.Poll{}
        |> Baudrate.Content.Poll.changeset(%{
          mode: "single",
          article_id: article.id,
          options: [
            %{text: "Option A", position: 0},
            %{text: "Option B", position: 1}
          ]
        })
        |> Repo.insert()

      poll = Repo.preload(poll, :options)
      [opt_a, opt_b] = Enum.sort_by(poll.options, & &1.position)

      remote_actor = create_remote_actor()

      %{poll: poll, opt_a: opt_a, opt_b: opt_b, remote_actor: remote_actor, article: article}
    end

    test "create_remote_poll_vote/1 creates a remote vote", %{
      poll: poll,
      opt_a: opt_a,
      remote_actor: remote_actor
    } do
      assert {:ok, vote} =
               Content.create_remote_poll_vote(%{
                 poll_id: poll.id,
                 poll_option_id: opt_a.id,
                 remote_actor_id: remote_actor.id
               })

      assert vote.poll_id == poll.id
      assert vote.poll_option_id == opt_a.id
      assert vote.remote_actor_id == remote_actor.id
    end

    test "update_remote_poll_counts/2 updates denormalized counters", %{
      poll: poll,
      opt_a: opt_a,
      opt_b: opt_b
    } do
      {:ok, _} =
        Content.update_remote_poll_counts(poll, %{
          voters_count: 10,
          option_counts: [
            %{text: opt_a.text, votes_count: 7},
            %{text: opt_b.text, votes_count: 3}
          ]
        })

      updated_poll = Repo.get!(Baudrate.Content.Poll, poll.id) |> Repo.preload(:options)
      assert updated_poll.voters_count == 10

      updated_opts = Enum.sort_by(updated_poll.options, & &1.position)
      assert Enum.at(updated_opts, 0).votes_count == 7
      assert Enum.at(updated_opts, 1).votes_count == 3
    end

    test "recalc_poll_counts/1 recalculates from actual votes", %{
      poll: poll,
      opt_a: opt_a,
      opt_b: opt_b,
      remote_actor: remote_actor
    } do
      # Create votes directly
      Content.create_remote_poll_vote(%{
        poll_id: poll.id,
        poll_option_id: opt_a.id,
        remote_actor_id: remote_actor.id
      })

      remote2 = create_remote_actor()

      Content.create_remote_poll_vote(%{
        poll_id: poll.id,
        poll_option_id: opt_b.id,
        remote_actor_id: remote2.id
      })

      {:ok, recalced} = Content.recalc_poll_counts(poll.id)
      assert recalced.voters_count == 2

      opts = Enum.sort_by(recalced.options, & &1.position)
      assert Enum.at(opts, 0).votes_count == 1
      assert Enum.at(opts, 1).votes_count == 1
    end
  end

  describe "read tracking" do
    test "mark_article_read creates a read record" do
      user = create_user("user")
      board = create_board(%{name: "Read Board", slug: "read-board"})

      {:ok, %{article: article}} =
        Content.create_article(%{title: "A1", body: "b", slug: "a1", user_id: user.id}, [
          board.id
        ])

      assert {:ok, read} = Content.mark_article_read(user.id, article.id)
      assert read.user_id == user.id
      assert read.article_id == article.id
      assert read.read_at
    end

    test "mark_article_read upserts on repeated visits" do
      user = create_user("user")
      board = create_board(%{name: "Read Board 2", slug: "read-board-2"})

      {:ok, %{article: article}} =
        Content.create_article(%{title: "A2", body: "b", slug: "a2", user_id: user.id}, [
          board.id
        ])

      {:ok, read1} = Content.mark_article_read(user.id, article.id)
      # Force an earlier read_at so the upsert is visible
      Repo.update_all(
        from(ar in Baudrate.Content.ArticleRead, where: ar.id == ^read1.id),
        set: [read_at: ~U[2020-01-01 00:00:00Z]]
      )

      {:ok, read2} = Content.mark_article_read(user.id, article.id)
      assert read2.id == read1.id
      assert DateTime.compare(read2.read_at, ~U[2020-01-01 00:00:00Z]) == :gt
    end

    test "mark_board_read creates/upserts a board read record" do
      user = create_user("user")
      board = create_board(%{name: "Read Board 3", slug: "read-board-3"})

      assert {:ok, br} = Content.mark_board_read(user.id, board.id)
      assert br.user_id == user.id
      assert br.board_id == board.id
      assert br.read_at

      # Upsert
      Repo.update_all(
        from(b in Baudrate.Content.BoardRead, where: b.id == ^br.id),
        set: [read_at: ~U[2020-01-01 00:00:00Z]]
      )

      {:ok, br2} = Content.mark_board_read(user.id, board.id)
      assert br2.id == br.id
      assert DateTime.compare(br2.read_at, ~U[2020-01-01 00:00:00Z]) == :gt
    end

    test "unread_article_ids returns unread articles" do
      user = create_user("user")
      board = create_board(%{name: "Unread Board", slug: "unread-board"})

      # Move user registration to the past so activity timestamps work reliably
      past_registration = DateTime.add(DateTime.utc_now(), -3600, :second)

      Repo.update_all(
        from(u in Baudrate.Setup.User, where: u.id == ^user.id),
        set: [inserted_at: past_registration]
      )

      user = %{user | inserted_at: past_registration}

      {:ok, %{article: a1}} =
        Content.create_article(%{title: "U1", body: "b", slug: "u1", user_id: user.id}, [
          board.id
        ])

      {:ok, %{article: a2}} =
        Content.create_article(%{title: "U2", body: "b", slug: "u2", user_id: user.id}, [
          board.id
        ])

      # Activity is 30 min ago — after registration (1h ago) but before now
      activity_time =
        DateTime.add(DateTime.utc_now(), -1800, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(a in Article, where: a.id in ^[a1.id, a2.id]),
        set: [last_activity_at: activity_time]
      )

      unread = Content.unread_article_ids(user, [a1.id, a2.id], board.id)
      assert MapSet.member?(unread, a1.id)
      assert MapSet.member?(unread, a2.id)

      # Mark a1 as read — read_at = now() which is after activity_time
      Content.mark_article_read(user.id, a1.id)
      unread = Content.unread_article_ids(user, [a1.id, a2.id], board.id)
      refute MapSet.member?(unread, a1.id)
      assert MapSet.member?(unread, a2.id)
    end

    test "unread_article_ids respects board_read floor" do
      user = create_user("user")
      board = create_board(%{name: "Floor Board", slug: "floor-board"})

      # Move user registration to the past
      past_registration = DateTime.add(DateTime.utc_now(), -3600, :second)

      Repo.update_all(
        from(u in Baudrate.Setup.User, where: u.id == ^user.id),
        set: [inserted_at: past_registration]
      )

      user = %{user | inserted_at: past_registration}

      {:ok, %{article: a1}} =
        Content.create_article(%{title: "F1", body: "b", slug: "f1", user_id: user.id}, [
          board.id
        ])

      # Activity 30 min ago — after registration but before now
      activity_time =
        DateTime.add(DateTime.utc_now(), -1800, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(a in Article, where: a.id == ^a1.id),
        set: [last_activity_at: activity_time]
      )

      unread = Content.unread_article_ids(user, [a1.id], board.id)
      assert MapSet.member?(unread, a1.id)

      # Mark board as read — read_at = now() which is after activity_time
      Content.mark_board_read(user.id, board.id)

      unread = Content.unread_article_ids(user, [a1.id], board.id)
      assert MapSet.equal?(unread, MapSet.new())
    end

    test "unread_article_ids returns empty for guests" do
      assert Content.unread_article_ids(nil, [1, 2, 3], 1) == MapSet.new()
    end

    test "unread_board_ids identifies boards with unread articles" do
      user = create_user("user")
      board1 = create_board(%{name: "BU1", slug: "bu1"})
      board2 = create_board(%{name: "BU2", slug: "bu2"})

      # Move user registration to the past
      past_registration = DateTime.add(DateTime.utc_now(), -3600, :second)

      Repo.update_all(
        from(u in Baudrate.Setup.User, where: u.id == ^user.id),
        set: [inserted_at: past_registration]
      )

      user = %{user | inserted_at: past_registration}

      {:ok, %{article: _a1}} =
        Content.create_article(%{title: "BU1A", body: "b", slug: "bu1a", user_id: user.id}, [
          board1.id
        ])

      # Activity 30 min ago — after registration but before now
      activity_time =
        DateTime.add(DateTime.utc_now(), -1800, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(a in Article,
          join: ba in Baudrate.Content.BoardArticle,
          on: ba.article_id == a.id,
          where: ba.board_id == ^board1.id
        ),
        set: [last_activity_at: activity_time]
      )

      # Board2 has no articles — should not be unread
      unread = Content.unread_board_ids(user, [board1.id, board2.id])
      assert MapSet.member?(unread, board1.id)
      refute MapSet.member?(unread, board2.id)
    end

    test "parent board is unread when sub-board has unread articles" do
      user = create_user("user")
      parent = create_board(%{name: "Parent", slug: "parent-board"})
      child = create_board(%{name: "Child", slug: "child-board", parent_id: parent.id})

      # Move user registration to the past
      past_registration = DateTime.add(DateTime.utc_now(), -3600, :second)

      Repo.update_all(
        from(u in Baudrate.Setup.User, where: u.id == ^user.id),
        set: [inserted_at: past_registration]
      )

      user = %{user | inserted_at: past_registration}

      # Create article in child board only
      {:ok, %{article: _article}} =
        Content.create_article(
          %{title: "Child Art", body: "b", slug: "child-art", user_id: user.id},
          [child.id]
        )

      # Set activity 30 min ago — after registration but before now
      activity_time =
        DateTime.add(DateTime.utc_now(), -1800, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(a in Article,
          join: ba in Baudrate.Content.BoardArticle,
          on: ba.article_id == a.id,
          where: ba.board_id == ^child.id
        ),
        set: [last_activity_at: activity_time]
      )

      # Parent board should be marked unread because child board has unread articles
      unread = Content.unread_board_ids(user, [parent.id])
      assert MapSet.member?(unread, parent.id)
    end

    test "articles before user registration are treated as read" do
      board = create_board(%{name: "Old Board", slug: "old-board"})
      old_user = create_user("user")

      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Old", body: "b", slug: "old-art", user_id: old_user.id},
          [board.id]
        )

      # Set article activity to the past (before any user registration)
      past = ~U[2020-01-01 00:00:00Z]

      Repo.update_all(
        from(a in Article, where: a.id == ^article.id),
        set: [last_activity_at: past]
      )

      # New user registers — article should be read (activity before registration)
      new_user = create_user("user")
      unread = Content.unread_article_ids(new_user, [article.id], board.id)
      assert MapSet.equal?(unread, MapSet.new())
    end
  end

  describe "transactional ap_id stamping" do
    setup do
      user = create_user("user")
      board = create_board(%{name: "AP Stamp Board", slug: "ap-stamp-board"})
      %{user: user, board: board}
    end

    test "create_article persists a non-nil ap_id atomically", %{user: user, board: board} do
      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "Stamped", body: "b", slug: "stamped-1", user_id: user.id},
          [board.id]
        )

      # Returned struct carries the ap_id
      assert is_binary(article.ap_id)
      assert article.ap_id =~ "/ap/articles/stamped-1"

      # And the DB row matches — proves the stamp was committed in the same
      # transaction as the insert, not via a separate post-commit update.
      assert Repo.get!(Article, article.id).ap_id == article.ap_id
    end

    test "create_article with a poll stamps both article and poll inside the tx", %{
      user: user,
      board: board
    } do
      poll_attrs = %{
        question: "Q?",
        mode: "single",
        options: [%{text: "yes", position: 0}, %{text: "no", position: 1}]
      }

      {:ok, %{article: article, poll: poll}} =
        Content.create_article(
          %{title: "Polled", body: "b", slug: "polled-1", user_id: user.id},
          [board.id],
          poll: poll_attrs
        )

      assert is_binary(article.ap_id)
      # ADR 0050: a path of its own, so a remote client has something to
      # address a vote to.
      assert poll.ap_id == Baudrate.Federation.actor_uri(:poll, poll.id)

      # DB row reflects the same ap_id
      assert Repo.get!(Baudrate.Content.Poll, poll.id).ap_id == poll.ap_id
    end

    test "create_article rolls back the article when board linking fails", %{user: user} do
      # Non-existent board id triggers FK violation in `:board_articles`,
      # so the article must NOT be persisted with a nil ap_id (or at all).
      bogus_board_id = -1

      assert_raise Postgrex.Error, fn ->
        Content.create_article(
          %{title: "Rolledback", body: "b", slug: "rolledback-1", user_id: user.id},
          [bogus_board_id]
        )
      end

      # No half-committed row left behind
      refute Repo.get_by(Article, slug: "rolledback-1")
    end

    test "create_comment persists a non-nil ap_id atomically", %{user: user, board: board} do
      {:ok, %{article: article}} =
        Content.create_article(
          %{title: "For Comment", body: "b", slug: "for-comment-1", user_id: user.id},
          [board.id]
        )

      {:ok, comment} =
        Content.create_comment(%{
          body: "hello",
          article_id: article.id,
          user_id: user.id
        })

      assert is_binary(comment.ap_id)
      assert comment.ap_id =~ "/ap/comments/#{comment.id}"
      refute comment.ap_id =~ "#", "a fragment id is unresolvable (ADR 0050)"
      assert is_binary(comment.url)
      # The permalink, which redirects to the page the comment is on (6B).
      assert comment.url =~ "/comments/#{comment.id}"
      refute comment.url =~ "#"

      # DB row matches
      assert Repo.get!(Baudrate.Content.Comment, comment.id).ap_id == comment.ap_id
    end
  end

  # Local composers only offer public/unlisted (D1), but rows written before
  # that, and remote rows, can still carry the other values.
  defp force_visibility!(%schema{id: id} = record, visibility) do
    {1, _} = Repo.update_all(from(r in schema, where: r.id == ^id), set: [visibility: visibility])
    %{record | visibility: visibility}
  end
end
