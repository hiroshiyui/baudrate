defmodule Baudrate.Federation.InboxHandlerTest do
  use Baudrate.DataCase, async: false

  alias Baudrate.Content
  alias Baudrate.Federation
  alias Baudrate.Federation.{InboxHandler, KeyStore, RemoteActor}

  defp setup_user_with_role(role_name) do
    alias Baudrate.Setup
    alias Baudrate.Setup.{Role, User}

    unless Repo.exists?(from(r in Role, where: r.name == "admin")) do
      Setup.seed_roles_and_permissions()
    end

    role = Repo.one!(from(r in Role, where: r.name == ^role_name))

    {:ok, user} =
      %User{}
      |> User.registration_changeset(%{
        "username" => "test_#{System.unique_integer([:positive])}",
        "password" => "Password123!x",
        "password_confirmation" => "Password123!x",
        "role_id" => role.id
      })
      |> Repo.insert()

    Repo.preload(user, :role)
  end

  defp create_remote_actor(attrs \\ %{}) do
    uid = System.unique_integer([:positive])

    default = %{
      ap_id: "https://remote.example/users/actor-#{uid}",
      username: "actor_#{uid}",
      domain: "remote.example",
      public_key_pem: elem(KeyStore.generate_keypair(), 0),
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

  defp create_board(slug \\ nil) do
    slug = slug || "board-#{System.unique_integer([:positive])}"

    %Baudrate.Content.Board{}
    |> Baudrate.Content.Board.changeset(%{
      name: "Test Board",
      slug: slug,
      ap_accept_policy: "open"
    })
    |> Repo.insert!()
  end

  defp create_article_for_board(user, board) do
    slug = "art-#{System.unique_integer([:positive])}"

    {:ok, %{article: article}} =
      Content.create_article(
        %{title: "Test Article", body: "Body text", slug: slug, user_id: user.id},
        [board.id]
      )

    article
  end

  describe "Follow" do
    setup do
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 202, "Accepted")
      end)

      :ok
    end

    test "creates a follower record" do
      user = setup_user_with_role("user")
      {:ok, user} = KeyStore.ensure_user_keypair(user)
      remote_actor = create_remote_actor()

      actor_uri = Federation.actor_uri(:user, user.username)

      activity = %{
        "id" => "https://remote.example/activities/follow-#{System.unique_integer([:positive])}",
        "type" => "Follow",
        "actor" => remote_actor.ap_id,
        "object" => actor_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, {:user, user})

      # Verify follower was created
      assert Federation.follower_exists?(actor_uri, remote_actor.ap_id)
    end

    # Review finding (2026-11-02): the shared inbox accepted any URI under our
    # host, so a Follow of a name nobody held stored an accepted follower that
    # whoever registered the name later inherited, unapproved.
    test "a shared-inbox Follow of a user or board that does not exist stores nothing" do
      remote_actor = create_remote_actor()

      for target <- [
            Federation.actor_uri(:user, "ghost#{System.unique_integer([:positive])}"),
            Federation.actor_uri(:board, "ghost-#{System.unique_integer([:positive])}")
          ] do
        activity = %{
          "id" =>
            "https://remote.example/activities/follow-#{System.unique_integer([:positive])}",
          "type" => "Follow",
          "actor" => remote_actor.ap_id,
          "object" => target
        }

        assert {:error, :not_found} = InboxHandler.handle(activity, remote_actor, :shared)
        refute Federation.follower_exists?(target, remote_actor.ap_id)
      end
    end

    test "a shared-inbox Follow of an existing user still works" do
      user = setup_user_with_role("user")
      {:ok, _user} = KeyStore.ensure_user_keypair(user)
      remote_actor = create_remote_actor()
      target = Federation.actor_uri(:user, user.username)

      activity = %{
        "id" => "https://remote.example/activities/follow-#{System.unique_integer([:positive])}",
        "type" => "Follow",
        "actor" => remote_actor.ap_id,
        "object" => target
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Federation.follower_exists?(target, remote_actor.ap_id)
    end

    test "idempotent Follow (duplicate) still succeeds" do
      user = setup_user_with_role("user")
      {:ok, user} = KeyStore.ensure_user_keypair(user)
      remote_actor = create_remote_actor()

      actor_uri = Federation.actor_uri(:user, user.username)

      activity = %{
        "id" => "https://remote.example/activities/follow-#{System.unique_integer([:positive])}",
        "type" => "Follow",
        "actor" => remote_actor.ap_id,
        "object" => actor_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, {:user, user})

      # Second follow with different activity_id
      activity2 =
        Map.put(
          activity,
          "id",
          "https://remote.example/activities/follow-#{System.unique_integer([:positive])}"
        )

      assert :ok = InboxHandler.handle(activity2, remote_actor, {:user, user})

      # Still exactly 1 follower
      assert Federation.count_followers(actor_uri) == 1
    end

    test "rejects Follow for non-federated board via shared inbox" do
      board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Private Board",
          slug: "private-#{System.unique_integer([:positive])}",
          ap_enabled: false,
          ap_accept_policy: "open"
        })
        |> Repo.insert!()

      {:ok, board} = Baudrate.Federation.KeyStore.ensure_board_keypair(board)
      remote_actor = create_remote_actor()
      board_uri = Federation.actor_uri(:board, board.slug)

      activity = %{
        "id" => "https://remote.example/activities/follow-#{System.unique_integer([:positive])}",
        "type" => "Follow",
        "actor" => remote_actor.ap_id,
        "object" => board_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      # No follower record should have been created
      refute Federation.follower_exists?(board_uri, remote_actor.ap_id)
    end

    test "accepts Follow for federated board via shared inbox" do
      board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Public Board",
          slug: "pub-#{System.unique_integer([:positive])}",
          ap_enabled: true,
          ap_accept_policy: "open"
        })
        |> Repo.insert!()

      {:ok, board} = Baudrate.Federation.KeyStore.ensure_board_keypair(board)
      remote_actor = create_remote_actor()
      board_uri = Federation.actor_uri(:board, board.slug)

      activity = %{
        "id" => "https://remote.example/activities/follow-#{System.unique_integer([:positive])}",
        "type" => "Follow",
        "actor" => remote_actor.ap_id,
        "object" => board_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Federation.follower_exists?(board_uri, remote_actor.ap_id)
    end
  end

  describe "Undo(Follow)" do
    setup do
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 202, "Accepted")
      end)

      :ok
    end

    test "removes follower record" do
      user = setup_user_with_role("user")
      {:ok, user} = KeyStore.ensure_user_keypair(user)
      remote_actor = create_remote_actor()

      actor_uri = Federation.actor_uri(:user, user.username)

      follow_activity = %{
        "id" => "https://remote.example/activities/follow-#{System.unique_integer([:positive])}",
        "type" => "Follow",
        "actor" => remote_actor.ap_id,
        "object" => actor_uri
      }

      assert :ok = InboxHandler.handle(follow_activity, remote_actor, {:user, user})
      assert Federation.follower_exists?(actor_uri, remote_actor.ap_id)

      # Now undo the follow
      undo_activity = %{
        "id" =>
          "https://remote.example/activities/undo-follow-#{System.unique_integer([:positive])}",
        "type" => "Undo",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "type" => "Follow",
          "actor" => remote_actor.ap_id,
          "object" => actor_uri
        }
      }

      assert :ok = InboxHandler.handle(undo_activity, remote_actor, {:user, user})
      refute Federation.follower_exists?(actor_uri, remote_actor.ap_id)
    end
  end

  describe "Create(Note) — remote comment" do
    test "creates a comment on a local article" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "<p>Nice article!</p>",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      comments = Content.list_comments_for_article(article)
      assert length(comments) == 1
      assert hd(comments).remote_actor_id == remote_actor.id
    end

    test "rejects a comment whose content exceeds the 64 KB cap" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)
      oversized = String.duplicate("a", 65_537)

      activity = %{
        "id" =>
          "https://remote.example/activities/create-big-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => oversized,
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert {:error, :content_too_large} =
               InboxHandler.handle(activity, remote_actor, :shared)

      assert Content.list_comments_for_article(article) == []
    end

    test "stores human-readable url from AP object on comment" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)
      uid = System.unique_integer([:positive])

      activity = %{
        "id" => "https://remote.example/activities/create-url-#{uid}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/ap/notes/#{uid}",
          "type" => "Note",
          "content" => "<p>Comment with URL</p>",
          "url" => "https://remote.example/@user/#{uid}",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      comments = Content.list_comments_for_article(article)
      comment = hd(comments)
      assert comment.url == "https://remote.example/@user/#{uid}"
      assert comment.ap_id == "https://remote.example/ap/notes/#{uid}"
    end

    test "creates a threaded reply to an existing comment" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)
      comment_ap_id = "https://remote.example/notes/parent-#{System.unique_integer([:positive])}"

      # First comment
      activity1 = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => comment_ap_id,
          "type" => "Note",
          "content" => "First comment",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity1, remote_actor, :shared)

      # Reply to first comment
      activity2 = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/reply-#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "Reply to first comment",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => comment_ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity2, remote_actor, :shared)

      comments = Content.list_comments_for_article(article)
      assert length(comments) == 2

      reply = Enum.find(comments, &(&1.body == "Reply to first comment"))
      parent = Enum.find(comments, &(&1.ap_id == comment_ap_id))
      assert reply.parent_id == parent.id
    end

    # A comment minted before ADR 0050 was `<author actor URI>#note-N`. Only
    # that exact id threads a reply under it, and resolving it writes
    # nothing: a URI that merely began with our base URL used to match and
    # was then stored as the comment's ap_id.
    test "a legacy #note-N id threads only when it is exactly the comment's own" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      {:ok, local} =
        Content.create_comment(%{
          "body" => "Local parent",
          "article_id" => article.id,
          "user_id" => user.id
        })

      Repo.update_all(from(c in Baudrate.Content.Comment, where: c.id == ^local.id),
        set: [ap_id: nil]
      )

      reply = fn in_reply_to ->
        uid = System.unique_integer([:positive])

        InboxHandler.handle(
          %{
            "id" => "https://remote.example/activities/create-#{uid}",
            "type" => "Create",
            "actor" => remote_actor.ap_id,
            "object" => %{
              "id" => "https://remote.example/notes/#{uid}",
              "type" => "Note",
              "content" => "Reply #{uid}",
              "attributedTo" => remote_actor.ap_id,
              "inReplyTo" => in_reply_to,
              "to" => ["https://www.w3.org/ns/activitystreams#Public"]
            }
          },
          remote_actor,
          :shared
        )
      end

      # The look-alike is not ours, so the handler walks it as a remote
      # reply chain; that server knows nothing.
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 404, "")
      end)

      lookalike = "#{Federation.base_url()}.evil.example/users/x#note-#{local.id}"
      reply.(lookalike)

      assert is_nil(Repo.get!(Baudrate.Content.Comment, local.id).ap_id)

      refute Repo.exists?(from(c in Baudrate.Content.Comment, where: c.parent_id == ^local.id))

      legacy = "#{Federation.actor_uri(:user, user.username)}#note-#{local.id}"
      assert :ok = reply.(legacy)

      assert Repo.exists?(from(c in Baudrate.Content.Comment, where: c.parent_id == ^local.id))

      assert is_nil(Repo.get!(Baudrate.Content.Comment, local.id).ap_id)
    end

    test "rejects comment with attribution mismatch" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "Impersonated!",
          "attributedTo" => "https://evil.example/users/impersonator",
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert {:error, :attribution_mismatch} =
               InboxHandler.handle(activity, remote_actor, :shared)
    end

    test "idempotent — duplicate ap_id returns :ok" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)
      ap_id = "https://remote.example/notes/idem-#{System.unique_integer([:positive])}"

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Note",
          "content" => "Hello",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      comments = Content.list_comments_for_article(article)
      assert length(comments) == 1
    end

    test "silently drops comment with missing inReplyTo when no followers" do
      remote_actor = create_remote_actor()

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "No reply target",
          "attributedTo" => remote_actor.ap_id
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
    end

    test "walks remote reply chain to resolve intermediate replies as comments" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)
      intermediate_uri = "https://remote.example/notes/intermediate-reply"

      # Stub the HTTP fetch: the intermediate reply points back to our article
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        case conn.request_path do
          "/notes/intermediate-reply" ->
            body = Jason.encode!(%{"id" => intermediate_uri, "inReplyTo" => article_uri})

            conn
            |> Plug.Conn.put_resp_content_type("application/activity+json")
            |> Plug.Conn.send_resp(200, body)

          _ ->
            Plug.Conn.send_resp(conn, 404, "Not Found")
        end
      end)

      # A reply whose inReplyTo points to the intermediate (unknown locally)
      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/deep-reply-#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "<p>Deep reply via chain walk</p>",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => intermediate_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      comments = Content.list_comments_for_article(article)
      assert length(comments) == 1
      assert hd(comments).body == "Deep reply via chain walk"
    end

    test "chain walk stops at max depth and falls through" do
      remote_actor = create_remote_actor()

      # Stub: every fetch returns another inReplyTo, creating an infinite chain
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        next_id = "https://remote.example#{conn.request_path}-next"

        body =
          Jason.encode!(%{
            "id" => "https://remote.example#{conn.request_path}",
            "inReplyTo" => next_id,
            "to" => ["https://www.w3.org/ns/activitystreams#Public"]
          })

        conn
        |> Plug.Conn.put_resp_content_type("application/activity+json")
        |> Plug.Conn.send_resp(200, body)
      end)

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/deep-#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "<p>Infinite chain</p>",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => "https://remote.example/notes/chain-start",
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      # Should not hang — falls through after max depth
      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
    end

    test "appends image attachments to comment body_html" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)
      uid = System.unique_integer([:positive])

      activity = %{
        "id" => "https://remote.example/activities/create-img-#{uid}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/img-#{uid}",
          "type" => "Note",
          "content" => "<p>Check out this image!</p>",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "attachment" => [
            %{
              "type" => "Document",
              "mediaType" => "image/png",
              "url" => "https://remote.example/media/photo.png",
              "name" => "A cool photo"
            }
          ]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      comments = Content.list_comments_for_article(article)
      comment = hd(comments)
      assert comment.body_html =~ "Check out this image!"
      assert comment.body_html =~ ~s(alt="A cool photo")
      assert comment.body_html =~ "loading=\"lazy\""

      # The attachment is emitted as a signed local proxy path, never the
      # remote URL: rendering it must not disclose the viewer's IP to the
      # origin host.
      refute comment.body_html =~ "remote.example/media/photo.png"
      assert [_, sig, encoded] = Regex.run(~r{src="/media/([^/]+)/([^"]+)"}, comment.body_html)

      assert {:ok, "https://remote.example/media/photo.png"} =
               Baudrate.Media.Proxy.verify(sig, encoded)
    end

    test "skips non-HTTPS image attachments in comments" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)
      uid = System.unique_integer([:positive])

      activity = %{
        "id" => "https://remote.example/activities/create-http-img-#{uid}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/http-img-#{uid}",
          "type" => "Note",
          "content" => "<p>HTTP image</p>",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "attachment" => [
            %{
              "type" => "Document",
              "mediaType" => "image/png",
              "url" => "http://insecure.example/media/photo.png",
              "name" => "Insecure image"
            }
          ]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      comments = Content.list_comments_for_article(article)
      comment = hd(comments)
      assert comment.body_html =~ "HTTP image"
      refute comment.body_html =~ "insecure.example"
      # Base64 would hide the hostname, so assert on the tag itself.
      refute comment.body_html =~ "<img"
    end
  end

  describe "Create(Article) — remote article" do
    test "creates a remote article in the target board" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()

      board_uri = Federation.actor_uri(:board, board.slug)

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/articles/#{System.unique_integer([:positive])}",
          "type" => "Article",
          "name" => "Remote Article Title",
          "content" => "<p>Article body from remote</p>",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri],
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      articles = Content.list_articles_for_board(board)
      remote_articles = Enum.filter(articles, &(&1.remote_actor_id == remote_actor.id))
      assert length(remote_articles) == 1
      assert hd(remote_articles).title == "Remote Article Title"
    end

    test "rejects cross-post linking by an actor who is not the article's owner" do
      # When a Create(Article) targets a board for an ap_id that already exists
      # locally, only the original author may link the article to additional
      # boards. Otherwise any verified remote actor could attach another
      # author's article to boards they don't control.
      _user = setup_user_with_role("user")
      board_a = create_board()
      board_b = create_board()
      author = create_remote_actor()
      impostor = create_remote_actor()

      board_a_uri = Federation.actor_uri(:board, board_a.slug)
      board_b_uri = Federation.actor_uri(:board, board_b.slug)
      ap_id = "https://remote.example/articles/#{System.unique_integer([:positive])}"

      original = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => author.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Owned Article",
          "content" => "<p>Body</p>",
          "attributedTo" => author.ap_id,
          "audience" => [board_a_uri],
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(original, author, :shared)

      hijack = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => impostor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Owned Article",
          "content" => "<p>Body</p>",
          "attributedTo" => impostor.ap_id,
          "audience" => [board_b_uri],
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(hijack, impostor, :shared)

      assert Enum.any?(Content.list_articles_for_board(board_a), &(&1.ap_id == ap_id))
      refute Enum.any?(Content.list_articles_for_board(board_b), &(&1.ap_id == ap_id))
    end

    test "stores human-readable url from AP object" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()

      board_uri = Federation.actor_uri(:board, board.slug)
      uid = System.unique_integer([:positive])

      activity = %{
        "id" => "https://remote.example/activities/create-url-#{uid}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/ap/articles/#{uid}",
          "type" => "Article",
          "name" => "Article With URL",
          "content" => "<p>Body</p>",
          "url" => "https://remote.example/@user/#{uid}",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri],
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      articles = Content.list_articles_for_board(board)
      article = Enum.find(articles, &(&1.remote_actor_id == remote_actor.id))
      assert article.url == "https://remote.example/@user/#{uid}"
      assert article.ap_id == "https://remote.example/ap/articles/#{uid}"
    end

    test "silently drops article with no matching board when no followers" do
      remote_actor = create_remote_actor()

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/articles/#{System.unique_integer([:positive])}",
          "type" => "Article",
          "name" => "Orphan Article",
          "content" => "No board target",
          "attributedTo" => remote_actor.ap_id,
          "audience" => ["https://remote.example/communities/nonexistent"],
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
    end

    test "derives title from content body when name is absent" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()

      board_uri = Federation.actor_uri(:board, board.slug)
      ap_id = "https://remote.example/articles/no-name-#{System.unique_integer([:positive])}"

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "content" => "<p>First line of the article</p><p>More content here</p>",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri],
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      article = Content.get_article_by_ap_id(ap_id)
      assert article.title == "First line of the article"
    end

    test "truncates long derived title at word boundary with ellipsis" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()

      board_uri = Federation.actor_uri(:board, board.slug)
      ap_id = "https://remote.example/articles/long-#{System.unique_integer([:positive])}"

      long_content = String.duplicate("word ", 30) |> String.trim()

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "content" => "<p>#{long_content}</p>",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri],
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      article = Content.get_article_by_ap_id(ap_id)
      assert String.ends_with?(article.title, "…")
      assert String.length(article.title) <= 81
    end

    test "truncates long CJK derived title with ellipsis" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()

      board_uri = Federation.actor_uri(:board, board.slug)
      ap_id = "https://remote.example/articles/cjk-#{System.unique_integer([:positive])}"

      cjk_content = String.duplicate("漢", 100)

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "content" => "<p>#{cjk_content}</p>",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri],
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      article = Content.get_article_by_ap_id(ap_id)
      assert String.ends_with?(article.title, "…")
      # The cap is a hard ceiling that includes the ellipsis — it used to be 81
      # here, which at the 255 cap made a long CJK title fail :title validation
      # and drop the article entirely.
      assert String.length(article.title) == 80
    end
  end

  describe "Like" do
    test "creates an article like" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "id" => "https://remote.example/likes/#{System.unique_integer([:positive])}",
        "type" => "Like",
        "actor" => remote_actor.ap_id,
        "object" => article_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.count_article_likes(article) == 1
    end

    # Replies and quotes were refused on a deleted article, likes, boosts and
    # votes were not (review finding, 2026-11-02).
    test "a like on a deleted article is dropped" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      {:ok, _} = Content.soft_delete_article(article, deleted_by: user.id)
      remote_actor = create_remote_actor()

      activity = %{
        "id" => "https://remote.example/likes/#{System.unique_integer([:positive])}",
        "type" => "Like",
        "actor" => remote_actor.ap_id,
        "object" => Federation.actor_uri(:article, article.slug)
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.count_article_likes(article) == 0
    end

    test "idempotent — duplicate like returns :ok" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "id" => "https://remote.example/likes/#{System.unique_integer([:positive])}",
        "type" => "Like",
        "actor" => remote_actor.ap_id,
        "object" => article_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      # Second like with different ap_id but same article/actor
      activity2 = %{
        "id" => "https://remote.example/likes/#{System.unique_integer([:positive])}",
        "type" => "Like",
        "actor" => remote_actor.ap_id,
        "object" => article_uri
      }

      assert :ok = InboxHandler.handle(activity2, remote_actor, :shared)
      assert Content.count_article_likes(article) == 1
    end

    test "ignores like for non-local article" do
      remote_actor = create_remote_actor()

      activity = %{
        "id" => "https://remote.example/likes/#{System.unique_integer([:positive])}",
        "type" => "Like",
        "actor" => remote_actor.ap_id,
        "object" => "https://other.example/articles/something"
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
    end

    test "resolves Like targeting public article URL (without /ap prefix)" do
      # Remote implementations that discovered the article via its human URL
      # may address Like activities at that URL — accept those too.
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      public_url = "#{Federation.base_url()}/articles/#{article.slug}"

      activity = %{
        "id" => "https://remote.example/likes/#{System.unique_integer([:positive])}",
        "type" => "Like",
        "actor" => remote_actor.ap_id,
        "object" => public_url
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.count_article_likes(article) == 1
    end

    test "accepts like for remote article in non-federated board" do
      # Remote articles already exist on the fediverse, so interactions should
      # be accepted even if the board has ap_enabled: false.
      non_fed_board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Non-Fed Board",
          slug: "nonfed-like-#{System.unique_integer([:positive])}",
          ap_enabled: false,
          ap_accept_policy: "open"
        })
        |> Repo.insert!()

      author = create_remote_actor()
      liker = create_remote_actor()

      uid = System.unique_integer([:positive])
      article_ap_id = "https://remote.example/articles/#{uid}"

      {:ok, %{article: article}} =
        Content.create_remote_article(
          %{
            title: "Remote Post",
            body: "<p>body</p>",
            slug: "remote-post-#{uid}",
            ap_id: article_ap_id,
            remote_actor_id: author.id,
            visibility: "public"
          },
          [non_fed_board.id]
        )

      activity = %{
        "id" => "https://remote.example/likes/#{System.unique_integer([:positive])}",
        "type" => "Like",
        "actor" => liker.ap_id,
        "object" => article_ap_id
      }

      assert :ok = InboxHandler.handle(activity, liker, :shared)
      assert Content.count_article_likes(article) == 1
    end

    test "ignores like for local article in non-federated board" do
      user = setup_user_with_role("user")
      remote_actor = create_remote_actor()

      non_fed_board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Non-Fed Board",
          slug: "nonfed-like-local-#{System.unique_integer([:positive])}",
          ap_enabled: false,
          ap_accept_policy: "open"
        })
        |> Repo.insert!()

      article = create_article_for_board(user, non_fed_board)
      article_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "id" => "https://remote.example/likes/#{System.unique_integer([:positive])}",
        "type" => "Like",
        "actor" => remote_actor.ap_id,
        "object" => article_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.count_article_likes(article) == 0
    end

    # ADR 0083: inbound is never wider than outbound. An author's remote
    # followers never received this article, so a follower may not like it.
    test "refuses like for local article in non-federated board even when author has remote followers" do
      user = setup_user_with_role("user")
      remote_actor = create_remote_actor()

      non_fed_board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Non-Fed Board",
          slug: "nonfed-like-with-followers-#{System.unique_integer([:positive])}",
          ap_enabled: false,
          ap_accept_policy: "open"
        })
        |> Repo.insert!()

      article = create_article_for_board(user, non_fed_board)
      article_uri = Federation.actor_uri(:article, article.slug)

      {:ok, _} =
        Federation.create_follower(
          Federation.actor_uri(:user, user.username),
          remote_actor,
          "https://remote.example/follows/#{System.unique_integer([:positive])}"
        )

      activity = %{
        "id" => "https://remote.example/likes/#{System.unique_integer([:positive])}",
        "type" => "Like",
        "actor" => remote_actor.ap_id,
        "object" => article_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.count_article_likes(article) == 0
    end
  end

  describe "Announce" do
    test "creates an announce record" do
      remote_actor = create_remote_actor()
      target_uri = "https://local.example/ap/articles/some-post"

      activity = %{
        "id" =>
          "https://remote.example/activities/announce-#{System.unique_integer([:positive])}",
        "type" => "Announce",
        "actor" => remote_actor.ap_id,
        "object" => target_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Federation.count_announces(target_uri) == 1
    end

    test "idempotent — duplicate announce returns :ok" do
      remote_actor = create_remote_actor()
      target_uri = "https://local.example/ap/articles/some-post"
      ap_id = "https://remote.example/activities/announce-#{System.unique_integer([:positive])}"

      activity = %{
        "id" => ap_id,
        "type" => "Announce",
        "actor" => remote_actor.ap_id,
        "object" => target_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Federation.count_announces(target_uri) == 1
    end
  end

  describe "Undo(Like)" do
    test "removes article like" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)
      like_ap_id = "https://remote.example/likes/#{System.unique_integer([:positive])}"

      # Create the like
      like_activity = %{
        "id" => like_ap_id,
        "type" => "Like",
        "actor" => remote_actor.ap_id,
        "object" => article_uri
      }

      assert :ok = InboxHandler.handle(like_activity, remote_actor, :shared)
      assert Content.count_article_likes(article) == 1

      # Undo the like
      undo_activity = %{
        "id" =>
          "https://remote.example/activities/undo-like-#{System.unique_integer([:positive])}",
        "type" => "Undo",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "type" => "Like",
          "id" => like_ap_id
        }
      }

      assert :ok = InboxHandler.handle(undo_activity, remote_actor, :shared)
      assert Content.count_article_likes(article) == 0
    end
  end

  describe "Undo(Announce)" do
    test "removes announce record" do
      remote_actor = create_remote_actor()
      target_uri = "https://local.example/ap/articles/some-post"

      announce_ap_id =
        "https://remote.example/activities/announce-#{System.unique_integer([:positive])}"

      # Create the announce
      announce_activity = %{
        "id" => announce_ap_id,
        "type" => "Announce",
        "actor" => remote_actor.ap_id,
        "object" => target_uri
      }

      assert :ok = InboxHandler.handle(announce_activity, remote_actor, :shared)
      assert Federation.count_announces(target_uri) == 1

      # Undo the announce
      undo_activity = %{
        "id" =>
          "https://remote.example/activities/undo-announce-#{System.unique_integer([:positive])}",
        "type" => "Undo",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "type" => "Announce",
          "id" => announce_ap_id
        }
      }

      assert :ok = InboxHandler.handle(undo_activity, remote_actor, :shared)
      assert Federation.count_announces(target_uri) == 0
    end
  end

  describe "Like on comment" do
    test "creates a comment like for a local comment" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      # Create a local comment with an ap_id
      {:ok, comment} =
        Content.create_comment(%{
          "body" => "A local comment",
          "article_id" => article.id,
          "user_id" => user.id
        })

      # The comment should have been stamped with an ap_id
      comment = Repo.get!(Baudrate.Content.Comment, comment.id)
      assert comment.ap_id != nil

      activity = %{
        "id" => "https://remote.example/likes/comment-#{System.unique_integer([:positive])}",
        "type" => "Like",
        "actor" => remote_actor.ap_id,
        "object" => comment.ap_id
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.count_comment_likes(comment) == 1
    end
  end

  describe "Announce on local article" do
    test "creates an article boost for a local article" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "id" =>
          "https://remote.example/activities/announce-art-#{System.unique_integer([:positive])}",
        "type" => "Announce",
        "actor" => remote_actor.ap_id,
        "object" => article_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.count_article_boosts(article) == 1
    end

    test "accepts boost for remote article in non-federated board" do
      non_fed_board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Non-Fed Board",
          slug: "nonfed-boost-#{System.unique_integer([:positive])}",
          ap_enabled: false,
          ap_accept_policy: "open"
        })
        |> Repo.insert!()

      author = create_remote_actor()
      booster = create_remote_actor()

      uid = System.unique_integer([:positive])
      article_ap_id = "https://remote.example/articles/#{uid}"

      {:ok, %{article: article}} =
        Content.create_remote_article(
          %{
            title: "Remote Boost Post",
            body: "<p>body</p>",
            slug: "remote-boost-post-#{uid}",
            ap_id: article_ap_id,
            remote_actor_id: author.id,
            visibility: "public"
          },
          [non_fed_board.id]
        )

      activity = %{
        "id" =>
          "https://remote.example/activities/announce-art-#{System.unique_integer([:positive])}",
        "type" => "Announce",
        "actor" => booster.ap_id,
        "object" => article_ap_id
      }

      assert :ok = InboxHandler.handle(activity, booster, :shared)
      assert Content.count_article_boosts(article) == 1
    end

    test "refuses boost for local article in non-federated board even when author has remote followers" do
      user = setup_user_with_role("user")
      booster = create_remote_actor()
      follower_actor = create_remote_actor()

      non_fed_board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Non-Fed Board",
          slug: "nonfed-boost-with-followers-#{System.unique_integer([:positive])}",
          ap_enabled: false,
          ap_accept_policy: "open"
        })
        |> Repo.insert!()

      article = create_article_for_board(user, non_fed_board)
      article_uri = Federation.actor_uri(:article, article.slug)

      {:ok, _} =
        Federation.create_follower(
          Federation.actor_uri(:user, user.username),
          follower_actor,
          "https://remote.example/follows/#{System.unique_integer([:positive])}"
        )

      activity = %{
        "id" =>
          "https://remote.example/activities/announce-art-#{System.unique_integer([:positive])}",
        "type" => "Announce",
        "actor" => booster.ap_id,
        "object" => article_uri
      }

      assert :ok = InboxHandler.handle(activity, booster, :shared)
      assert Content.count_article_boosts(article) == 0
    end
  end

  describe "Announce on local comment" do
    test "creates a comment boost for a local comment" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      # Create a local comment with an ap_id
      {:ok, comment} =
        Content.create_comment(%{
          "body" => "A comment to boost",
          "article_id" => article.id,
          "user_id" => user.id
        })

      comment = Repo.get!(Baudrate.Content.Comment, comment.id)
      assert comment.ap_id != nil

      activity = %{
        "id" =>
          "https://remote.example/activities/announce-cmt-#{System.unique_integer([:positive])}",
        "type" => "Announce",
        "actor" => remote_actor.ap_id,
        "object" => comment.ap_id
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.count_comment_boosts(comment) == 1
    end
  end

  describe "Delete(content)" do
    test "soft-deletes a remote article" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()
      board_uri = Federation.actor_uri(:board, board.slug)

      ap_id = "https://remote.example/articles/to-delete-#{System.unique_integer([:positive])}"

      # Create remote article first
      create_activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "To Be Deleted",
          "content" => "Will be deleted",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri]
        }
      }

      assert :ok = InboxHandler.handle(create_activity, remote_actor, :shared)
      assert Content.get_article_by_ap_id(ap_id) != nil

      # Delete it
      delete_activity = %{
        "id" => "https://remote.example/activities/delete-#{System.unique_integer([:positive])}",
        "type" => "Delete",
        "actor" => remote_actor.ap_id,
        "object" => ap_id
      }

      assert :ok = InboxHandler.handle(delete_activity, remote_actor, :shared)

      article = Content.get_article_by_ap_id(ap_id)
      assert article.deleted_at != nil
    end

    test "soft-deletes a remote comment" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)

      comment_ap_id =
        "https://remote.example/notes/to-delete-#{System.unique_integer([:positive])}"

      # Create remote comment first
      create_activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => comment_ap_id,
          "type" => "Note",
          "content" => "To be deleted",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(create_activity, remote_actor, :shared)

      # Delete it
      delete_activity = %{
        "id" => "https://remote.example/activities/delete-#{System.unique_integer([:positive])}",
        "type" => "Delete",
        "actor" => remote_actor.ap_id,
        "object" => comment_ap_id
      }

      assert :ok = InboxHandler.handle(delete_activity, remote_actor, :shared)

      comment = Content.get_comment_by_ap_id(comment_ap_id)
      assert comment.deleted_at != nil
      assert comment.body == "[deleted]"
    end

    test "rejects delete from non-author" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()
      other_actor = create_remote_actor()
      board_uri = Federation.actor_uri(:board, board.slug)

      ap_id = "https://remote.example/articles/owned-#{System.unique_integer([:positive])}"

      # Create article by remote_actor
      create_activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Owned by actor",
          "content" => "Body",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri]
        }
      }

      assert :ok = InboxHandler.handle(create_activity, remote_actor, :shared)

      # Try to delete as other_actor
      delete_activity = %{
        "id" => "https://remote.example/activities/delete-#{System.unique_integer([:positive])}",
        "type" => "Delete",
        "actor" => other_actor.ap_id,
        "object" => ap_id
      }

      assert {:error, :unauthorized} =
               InboxHandler.handle(delete_activity, other_actor, :shared)

      # Article still exists and is not deleted
      article = Content.get_article_by_ap_id(ap_id)
      assert is_nil(article.deleted_at)
    end
  end

  describe "Update(content)" do
    test "updates a remote article" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()
      board_uri = Federation.actor_uri(:board, board.slug)

      ap_id = "https://remote.example/articles/to-update-#{System.unique_integer([:positive])}"

      # Create remote article
      create_activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Original Title",
          "content" => "Original body",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri]
        }
      }

      assert :ok = InboxHandler.handle(create_activity, remote_actor, :shared)

      # Update it
      update_activity = %{
        "id" => "https://remote.example/activities/update-#{System.unique_integer([:positive])}",
        "type" => "Update",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Updated Title",
          "content" => "Updated body",
          "attributedTo" => remote_actor.ap_id
        }
      }

      assert :ok = InboxHandler.handle(update_activity, remote_actor, :shared)

      article = Content.get_article_by_ap_id(ap_id)
      assert article.title == "Updated Title"
      assert article.body == "Updated body"
    end

    test "a soft-deleted remote article is not rewritten by an Update" do
      board = create_board()
      remote_actor = create_remote_actor()
      board_uri = Federation.actor_uri(:board, board.slug)
      ap_id = "https://remote.example/articles/withdrawn-#{System.unique_integer([:positive])}"

      create_activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Original Title",
          "content" => "Original body",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri]
        }
      }

      assert :ok = InboxHandler.handle(create_activity, remote_actor, :shared)
      {:ok, _} = Content.soft_delete_article(Content.get_article_by_ap_id(ap_id), remote: true)

      update_activity = %{
        "id" => "https://remote.example/activities/update-#{System.unique_integer([:positive])}",
        "type" => "Update",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Brought back",
          "content" => "Brought back",
          "attributedTo" => remote_actor.ap_id
        }
      }

      assert :ok = InboxHandler.handle(update_activity, remote_actor, :shared)

      article = Content.get_article_by_ap_id(ap_id)
      assert article.title == "Original Title"
      assert article.body == "Original body"
    end

    test "updates a remote comment" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)

      comment_ap_id =
        "https://remote.example/notes/to-update-#{System.unique_integer([:positive])}"

      # Create remote comment
      create_activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => comment_ap_id,
          "type" => "Note",
          "content" => "Original comment",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(create_activity, remote_actor, :shared)

      # Update it
      update_activity = %{
        "id" => "https://remote.example/activities/update-#{System.unique_integer([:positive])}",
        "type" => "Update",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => comment_ap_id,
          "type" => "Note",
          "content" => "Updated comment",
          "attributedTo" => remote_actor.ap_id
        }
      }

      assert :ok = InboxHandler.handle(update_activity, remote_actor, :shared)

      comment = Content.get_comment_by_ap_id(comment_ap_id)
      assert comment.body == "Updated comment"
    end

    test "rejects update from non-author" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()
      other_actor = create_remote_actor()
      board_uri = Federation.actor_uri(:board, board.slug)

      ap_id = "https://remote.example/articles/auth-#{System.unique_integer([:positive])}"

      # Create article by remote_actor
      create_activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Owned Article",
          "content" => "Body",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri]
        }
      }

      assert :ok = InboxHandler.handle(create_activity, remote_actor, :shared)

      # Try to update as other_actor
      update_activity = %{
        "id" => "https://remote.example/activities/update-#{System.unique_integer([:positive])}",
        "type" => "Update",
        "actor" => other_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Hacked Title",
          "content" => "Hacked body",
          "attributedTo" => other_actor.ap_id
        }
      }

      # Attribution mismatch since attributedTo != remote_actor who created it
      # The update handler first checks attribution against the actor sending the activity
      # and then checks ownership via remote_actor_id
      assert {:error, :unauthorized} =
               InboxHandler.handle(update_activity, other_actor, :shared)
    end
  end

  describe "Create(Page) — Lemmy interop" do
    test "creates a remote article from a Page object" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()

      board_uri = Federation.actor_uri(:board, board.slug)

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/post/#{System.unique_integer([:positive])}",
          "type" => "Page",
          "name" => "Lemmy Page Title",
          "content" => "<p>Lemmy page body</p>",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri],
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      articles = Content.list_articles_for_board(board)
      remote_articles = Enum.filter(articles, &(&1.remote_actor_id == remote_actor.id))
      assert length(remote_articles) == 1
      assert hd(remote_articles).title == "Lemmy Page Title"
    end
  end

  describe "Update(Page) — Lemmy interop" do
    test "updates a remote article created from a Page" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()
      board_uri = Federation.actor_uri(:board, board.slug)

      ap_id = "https://remote.example/post/page-update-#{System.unique_integer([:positive])}"

      # Create as Page first
      create_activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Page",
          "name" => "Original Page",
          "content" => "Original content",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri]
        }
      }

      assert :ok = InboxHandler.handle(create_activity, remote_actor, :shared)

      # Update as Page
      update_activity = %{
        "id" => "https://remote.example/activities/update-#{System.unique_integer([:positive])}",
        "type" => "Update",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Page",
          "name" => "Updated Page Title",
          "content" => "Updated page content",
          "attributedTo" => remote_actor.ap_id
        }
      }

      assert :ok = InboxHandler.handle(update_activity, remote_actor, :shared)

      article = Content.get_article_by_ap_id(ap_id)
      assert article.title == "Updated Page Title"
      assert article.body == "Updated page content"
    end
  end

  describe "Announce with embedded object (Lemmy interop)" do
    test "records announce from embedded object map" do
      remote_actor = create_remote_actor()
      object_id = "https://remote.example/post/#{System.unique_integer([:positive])}"

      activity = %{
        "id" =>
          "https://remote.example/activities/announce-#{System.unique_integer([:positive])}",
        "type" => "Announce",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => object_id,
          "type" => "Page",
          "name" => "Lemmy Post",
          "content" => "Body"
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Federation.count_announces(object_id) == 1
    end

    test "does not attribute a boosted object to a cross-origin actor (impersonation)" do
      booster = create_remote_actor()

      # Federated board that follows the booster, so announced Article/Page
      # content is routed to it.
      board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Federated",
          slug: "fed-#{System.unique_integer([:positive])}",
          ap_enabled: true,
          min_role_to_view: "guest",
          ap_accept_policy: "open"
        })
        |> Repo.insert!()

      {:ok, _follow} =
        %Baudrate.Federation.BoardFollow{}
        |> Baudrate.Federation.BoardFollow.changeset(%{
          board_id: board.id,
          remote_actor_id: booster.id,
          state: "accepted",
          ap_id: "https://remote.example/follows/#{System.unique_integer([:positive])}",
          accepted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()

      # Embedded object hosted on remote.example but claiming authorship by a
      # victim on a DIFFERENT origin.
      object_id = "https://remote.example/post/#{System.unique_integer([:positive])}"

      activity = %{
        "id" =>
          "https://remote.example/activities/announce-#{System.unique_integer([:positive])}",
        "type" => "Announce",
        "actor" => booster.ap_id,
        "object" => %{
          "id" => object_id,
          "type" => "Page",
          "name" => "Impersonated Post",
          "content" => "Attacker-authored content",
          "attributedTo" => "https://victim.example/users/victim"
        }
      }

      assert :ok = InboxHandler.handle(activity, booster, :shared)

      # The cross-origin attribution must be refused: no remote article is
      # materialized for the boosted object.
      refute Content.get_article_by_ap_id(object_id)
    end

    test "routes a boosted object whose attributedTo shares the object origin" do
      booster = create_remote_actor()

      author =
        create_remote_actor(%{
          ap_id: "https://remote.example/users/author-#{System.unique_integer([:positive])}"
        })

      board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Federated",
          slug: "fed-#{System.unique_integer([:positive])}",
          ap_enabled: true,
          min_role_to_view: "guest",
          ap_accept_policy: "open"
        })
        |> Repo.insert!()

      {:ok, _follow} =
        %Baudrate.Federation.BoardFollow{}
        |> Baudrate.Federation.BoardFollow.changeset(%{
          board_id: board.id,
          remote_actor_id: booster.id,
          state: "accepted",
          ap_id: "https://remote.example/follows/#{System.unique_integer([:positive])}",
          accepted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()

      object_id = "https://remote.example/post/#{System.unique_integer([:positive])}"

      activity = %{
        "id" =>
          "https://remote.example/activities/announce-#{System.unique_integer([:positive])}",
        "type" => "Announce",
        "actor" => booster.ap_id,
        "object" => %{
          "id" => object_id,
          "type" => "Page",
          "name" => "Legit Post",
          "content" => "Author-owned content",
          "attributedTo" => author.ap_id
        }
      }

      assert :ok = InboxHandler.handle(activity, booster, :shared)

      article = Content.get_article_by_ap_id(object_id)
      assert article
      assert article.remote_actor_id == author.id
    end
  end

  describe "attributedTo as array (Mastodon interop)" do
    test "validates correctly when first URI matches" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "Comment with array attribution",
          "attributedTo" => [
            remote_actor.ap_id,
            %{"type" => "Organization", "name" => "Some Org"}
          ],
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      comments = Content.list_comments_for_article(article)
      assert length(comments) == 1
    end

    test "rejects when array URI mismatches" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "Impersonated via array",
          "attributedTo" => [
            "https://evil.example/users/impersonator",
            %{"type" => "Organization"}
          ],
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert {:error, :attribution_mismatch} =
               InboxHandler.handle(activity, remote_actor, :shared)
    end
  end

  describe "sensitive + summary (content warning)" do
    test "stores a content warning in its own fields when sensitive is true" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "<p>Sensitive content here</p>",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "sensitive" => true,
          "summary" => "Content Warning"
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      comments = Content.list_comments_for_article(article)
      assert length(comments) == 1

      comment = hd(comments)

      # ADR 0052: a field, not a prefix. Prefixing made the warning
      # indistinguishable from the thing it was warning about, so nothing
      # could render the body behind it.
      assert comment.summary == "Content Warning"
      assert comment.sensitive
      assert comment.body =~ "Sensitive content here"
      refute comment.body =~ "[CW:"
    end

    test "does not prepend CW when sensitive is false" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "<p>Normal content</p>",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "sensitive" => false,
          "summary" => "Not a CW"
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      comments = Content.list_comments_for_article(article)
      comment = hd(comments)
      refute comment.body =~ "[CW:"
    end
  end

  describe "cross-post deduplication" do
    test "same ap_id arriving for a second board links article to both boards" do
      _user = setup_user_with_role("user")
      board1 = create_board()
      board2 = create_board()
      remote_actor = create_remote_actor()

      board1_uri = Federation.actor_uri(:board, board1.slug)
      board2_uri = Federation.actor_uri(:board, board2.slug)
      ap_id = "https://remote.example/articles/crosspost-#{System.unique_integer([:positive])}"

      # First delivery to board1
      activity1 = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Cross-posted Article",
          "content" => "<p>Body</p>",
          "attributedTo" => remote_actor.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "audience" => [board1_uri]
        }
      }

      assert :ok = InboxHandler.handle(activity1, remote_actor, :shared)

      # Verify article is in board1
      articles1 = Content.list_articles_for_board(board1)
      assert length(Enum.filter(articles1, &(&1.ap_id == ap_id))) == 1

      # Second delivery to board2 (same ap_id)
      activity2 = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Cross-posted Article",
          "content" => "<p>Body</p>",
          "attributedTo" => remote_actor.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "audience" => [board2_uri]
        }
      }

      assert :ok = InboxHandler.handle(activity2, remote_actor, :shared)

      # Article should now appear in both boards
      articles2 = Content.list_articles_for_board(board2)
      assert length(Enum.filter(articles2, &(&1.ap_id == ap_id))) == 1

      # Still only one article record
      article = Content.get_article_by_ap_id(ap_id)
      article = Repo.preload(article, :boards)
      board_ids = Enum.map(article.boards, & &1.id) |> Enum.sort()
      assert board_ids == Enum.sort([board1.id, board2.id])
    end

    test "cross-post to same board is idempotent" do
      _user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()

      board_uri = Federation.actor_uri(:board, board.slug)
      ap_id = "https://remote.example/articles/idem-#{System.unique_integer([:positive])}"

      activity = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => ap_id,
          "type" => "Article",
          "name" => "Same Board Twice",
          "content" => "<p>Body</p>",
          "attributedTo" => remote_actor.ap_id,
          # Real Group posts carry the public collection alongside `audience`;
          # without it the object derives as `direct` and is correctly kept off
          # every listing, which is not what this test is about.
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "audience" => [board_uri]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      articles = Content.list_articles_for_board(board)
      assert length(Enum.filter(articles, &(&1.ap_id == ap_id))) == 1
    end
  end

  describe "domain blocking" do
    test "rejects activities from blocked domains" do
      {:ok, _} = Baudrate.Federation.DomainBlocks.block_domain("blocked-domain.example")

      remote_actor =
        create_remote_actor(%{
          ap_id: "https://blocked-domain.example/users/eve",
          username: "eve",
          domain: "blocked-domain.example",
          inbox: "https://blocked-domain.example/users/eve/inbox"
        })

      activity = %{
        "id" => "https://blocked-domain.example/activities/follow-1",
        "type" => "Follow",
        "actor" => remote_actor.ap_id,
        "object" => "https://local.example/ap/users/bob"
      }

      assert {:error, :domain_blocked} = InboxHandler.handle(activity, remote_actor, :shared)
    end
  end

  describe "self-referencing actors" do
    test "local_actor? correctly identifies local URIs" do
      base = BaudrateWeb.Endpoint.url()
      assert Baudrate.Federation.Validator.local_actor?("#{base}/ap/users/alice")
      refute Baudrate.Federation.Validator.local_actor?("https://remote.example/users/alice")
    end
  end

  describe "Block" do
    test "accepts Block activity" do
      user = setup_user_with_role("user")
      {:ok, user} = KeyStore.ensure_user_keypair(user)
      remote_actor = create_remote_actor()
      actor_uri = Federation.actor_uri(:user, user.username)

      activity = %{
        "type" => "Block",
        "id" => "#{remote_actor.ap_id}#block-1",
        "actor" => remote_actor.ap_id,
        "object" => actor_uri
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
    end
  end

  describe "Undo(Block)" do
    test "accepts Undo(Block) activity" do
      user = setup_user_with_role("user")
      {:ok, user} = KeyStore.ensure_user_keypair(user)
      remote_actor = create_remote_actor()
      actor_uri = Federation.actor_uri(:user, user.username)

      activity = %{
        "type" => "Undo",
        "id" => "#{remote_actor.ap_id}#undo-block-1",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "type" => "Block",
          "actor" => remote_actor.ap_id,
          "object" => actor_uri
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
    end
  end

  describe "Flag" do
    defp flag(remote_actor, objects, extra \\ %{}) do
      Map.merge(
        %{
          "id" => "https://remote.example/activities/flag-#{System.unique_integer([:positive])}",
          "type" => "Flag",
          "actor" => remote_actor.ap_id,
          "content" => "This content violates our rules",
          "object" => [remote_actor.ap_id | objects]
        },
        extra
      )
    end

    defp reports_from(remote_actor) do
      Baudrate.Moderation.list_reports(status: "open")
      |> Enum.filter(&(&1.reporter_remote_actor_id == remote_actor.id))
    end

    test "records the signer as the reporter, not as the reported actor" do
      user = setup_user_with_role("user")
      article = create_article_for_board(user, create_board())
      remote_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)
      assert :ok = InboxHandler.handle(flag(remote_actor, [article_uri]), remote_actor, :shared)

      assert [report] = reports_from(remote_actor)
      assert report.reason == "This content violates our rules"
      assert report.article_id == article.id
      assert is_nil(report.remote_actor_id)
      assert is_nil(report.reporter_id)
    end

    test "records a reported local account" do
      user = setup_user_with_role("user")
      remote_actor = create_remote_actor()
      user_uri = Federation.actor_uri(:user, user.username)

      assert :ok = InboxHandler.handle(flag(remote_actor, [user_uri]), remote_actor, :shared)

      assert [report] = reports_from(remote_actor)
      assert report.reported_user_id == user.id
    end

    test "accepts a Flag without a comment" do
      user = setup_user_with_role("user")
      remote_actor = create_remote_actor()
      user_uri = Federation.actor_uri(:user, user.username)
      activity = flag(remote_actor, [user_uri]) |> Map.delete("content")

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert [%{reason: ""}] = reports_from(remote_actor)
    end

    test "ignores a Flag that names nothing on this instance" do
      remote_actor = create_remote_actor()
      activity = flag(remote_actor, ["https://remote.example/notes/nonexistent"])

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert reports_from(remote_actor) == []
    end

    test "does not duplicate an open report for the same targets" do
      user = setup_user_with_role("user")
      remote_actor = create_remote_actor()
      user_uri = Federation.actor_uri(:user, user.username)

      assert :ok = InboxHandler.handle(flag(remote_actor, [user_uri]), remote_actor, :shared)
      assert :ok = InboxHandler.handle(flag(remote_actor, [user_uri]), remote_actor, :shared)

      assert [_one] = reports_from(remote_actor)
    end

    test "is rate limited per remote domain" do
      user = setup_user_with_role("user")
      remote_actor = create_remote_actor()
      user_uri = Federation.actor_uri(:user, user.username)

      BaudrateWeb.RateLimiter.Sandbox.set_fun(fn bucket, _scale, _limit ->
        if String.starts_with?(bucket, "inbound_flag:"), do: {:deny, 10}, else: {:allow, 1}
      end)

      assert :ok = InboxHandler.handle(flag(remote_actor, [user_uri]), remote_actor, :shared)
      assert reports_from(remote_actor) == []
    end
  end

  describe "actor-signer mismatch validation" do
    test "rejects activity when actor does not match signer" do
      remote_actor = create_remote_actor()

      activity = %{
        "id" => "https://evil.example/activities/follow-1",
        "type" => "Follow",
        "actor" => "https://evil.example/users/impersonator",
        "object" => "https://local.example/ap/users/bob"
      }

      assert {:error, :actor_mismatch} =
               InboxHandler.handle(activity, remote_actor, :shared)
    end

    test "rejects activity with missing actor field" do
      remote_actor = create_remote_actor()

      activity = %{
        "id" => "https://remote.example/activities/follow-#{System.unique_integer([:positive])}",
        "type" => "Follow",
        "object" => "https://local.example/ap/users/bob"
      }

      # Validator rejects missing actor before actor_match check
      assert {:error, :invalid_activity} =
               InboxHandler.handle(activity, remote_actor, :shared)
    end
  end

  describe "Undo(Like) ownership" do
    test "does not delete another actor's like" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      original_actor = create_remote_actor()
      other_actor = create_remote_actor()

      article_uri = Federation.actor_uri(:article, article.slug)
      like_ap_id = "https://remote.example/likes/#{System.unique_integer([:positive])}"

      # Create the like as original_actor
      like_activity = %{
        "id" => like_ap_id,
        "type" => "Like",
        "actor" => original_actor.ap_id,
        "object" => article_uri
      }

      assert :ok = InboxHandler.handle(like_activity, original_actor, :shared)
      assert Content.count_article_likes(article) == 1

      # Try to undo as other_actor — should NOT delete
      undo_activity = %{
        "id" =>
          "https://remote.example/activities/undo-like-#{System.unique_integer([:positive])}",
        "type" => "Undo",
        "actor" => other_actor.ap_id,
        "object" => %{
          "type" => "Like",
          "id" => like_ap_id
        }
      }

      assert :ok = InboxHandler.handle(undo_activity, other_actor, :shared)
      assert Content.count_article_likes(article) == 1
    end
  end

  describe "Undo(Announce) ownership" do
    test "does not delete another actor's announce" do
      original_actor = create_remote_actor()
      other_actor = create_remote_actor()
      target_uri = "https://local.example/ap/articles/some-post"

      announce_ap_id =
        "https://remote.example/activities/announce-#{System.unique_integer([:positive])}"

      # Create the announce as original_actor
      announce_activity = %{
        "id" => announce_ap_id,
        "type" => "Announce",
        "actor" => original_actor.ap_id,
        "object" => target_uri
      }

      assert :ok = InboxHandler.handle(announce_activity, original_actor, :shared)
      assert Federation.count_announces(target_uri) == 1

      # Try to undo as other_actor — should NOT delete
      undo_activity = %{
        "id" =>
          "https://remote.example/activities/undo-announce-#{System.unique_integer([:positive])}",
        "type" => "Undo",
        "actor" => other_actor.ap_id,
        "object" => %{
          "type" => "Announce",
          "id" => announce_ap_id
        }
      }

      assert :ok = InboxHandler.handle(undo_activity, other_actor, :shared)
      assert Federation.count_announces(target_uri) == 1
    end
  end

  describe "Delete(actor)" do
    setup do
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 202, "Accepted")
      end)

      :ok
    end

    test "removes all follower records for the deleted actor" do
      user = setup_user_with_role("user")
      {:ok, user} = KeyStore.ensure_user_keypair(user)
      remote_actor = create_remote_actor()

      actor_uri = Federation.actor_uri(:user, user.username)

      # Create a follower record first
      follow_activity = %{
        "id" => "https://remote.example/activities/follow-#{System.unique_integer([:positive])}",
        "type" => "Follow",
        "actor" => remote_actor.ap_id,
        "object" => actor_uri
      }

      assert :ok = InboxHandler.handle(follow_activity, remote_actor, {:user, user})
      assert Federation.follower_exists?(actor_uri, remote_actor.ap_id)

      # Delete the actor (object == actor_uri)
      delete_activity = %{
        "id" => "https://remote.example/activities/delete-#{System.unique_integer([:positive])}",
        "type" => "Delete",
        "actor" => remote_actor.ap_id,
        "object" => remote_actor.ap_id
      }

      assert :ok = InboxHandler.handle(delete_activity, remote_actor, :shared)
      refute Federation.follower_exists?(actor_uri, remote_actor.ap_id)
    end

    test "soft-deletes remote content when actor is deleted" do
      user = setup_user_with_role("user")
      board = create_board()
      remote_actor = create_remote_actor()

      board_uri = Federation.actor_uri(:board, board.slug)
      # Create remote article
      article_ap_id =
        "https://remote.example/articles/cleanup-#{System.unique_integer([:positive])}"

      create_article = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => article_ap_id,
          "type" => "Article",
          "name" => "Cleanup Article",
          "content" => "Body",
          "attributedTo" => remote_actor.ap_id,
          "audience" => [board_uri]
        }
      }

      assert :ok = InboxHandler.handle(create_article, remote_actor, :shared)
      assert Content.get_article_by_ap_id(article_ap_id) != nil

      # Create remote comment on a local article
      local_article = create_article_for_board(user, board)
      local_article_uri = Federation.actor_uri(:article, local_article.slug)

      comment_ap_id =
        "https://remote.example/notes/cleanup-#{System.unique_integer([:positive])}"

      create_comment = %{
        "id" => "https://remote.example/activities/create-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => comment_ap_id,
          "type" => "Note",
          "content" => "Cleanup comment",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => local_article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(create_comment, remote_actor, :shared)

      # Receive a DM from remote actor
      {:ok, dm_message} =
        Baudrate.Messaging.receive_remote_dm(user, remote_actor, %{
          body: "Cleanup DM",
          body_html: "<p>Cleanup DM</p>",
          ap_id: "https://remote.example/dm/cleanup-#{System.unique_integer([:positive])}"
        })

      # Delete the actor
      delete_activity = %{
        "id" => "https://remote.example/activities/delete-#{System.unique_integer([:positive])}",
        "type" => "Delete",
        "actor" => remote_actor.ap_id,
        "object" => remote_actor.ap_id
      }

      assert :ok = InboxHandler.handle(delete_activity, remote_actor, :shared)

      # All content should be soft-deleted
      article = Content.get_article_by_ap_id(article_ap_id)
      assert article.deleted_at != nil

      comment = Content.get_comment_by_ap_id(comment_ap_id)
      assert comment.deleted_at != nil

      dm = Baudrate.Repo.get!(Baudrate.Messaging.DirectMessage, dm_message.id)
      assert dm.deleted_at != nil
    end
  end

  describe "Accept/Reject(Follow) signer scoping" do
    setup do
      user = setup_user_with_role("user")
      followed = create_remote_actor()
      bystander = create_remote_actor()
      {:ok, follow} = Federation.create_user_follow(user, followed)
      {:ok, follow: follow, followed: followed, bystander: bystander}
    end

    test "a third-party actor cannot accept someone else's pending follow",
         %{follow: follow, bystander: bystander} do
      activity = %{
        "id" => "#{bystander.ap_id}#accept-#{System.unique_integer([:positive])}",
        "type" => "Accept",
        "actor" => bystander.ap_id,
        "object" => %{"type" => "Follow", "id" => follow.ap_id}
      }

      assert :ok = InboxHandler.handle(activity, bystander, :shared)
      assert Repo.get!(Baudrate.Federation.UserFollow, follow.id).state == "pending"
    end

    test "a third-party actor cannot reject someone else's follow",
         %{follow: follow, followed: followed, bystander: bystander} do
      {:ok, _} = Federation.accept_user_follow(follow.ap_id, followed)

      activity = %{
        "id" => "#{bystander.ap_id}#reject-#{System.unique_integer([:positive])}",
        "type" => "Reject",
        "actor" => bystander.ap_id,
        "object" => follow.ap_id
      }

      assert :ok = InboxHandler.handle(activity, bystander, :shared)
      assert Repo.get!(Baudrate.Federation.UserFollow, follow.id).state == "accepted"
    end

    test "the followed actor can still accept", %{follow: follow, followed: followed} do
      activity = %{
        "id" => "#{followed.ap_id}#accept-#{System.unique_integer([:positive])}",
        "type" => "Accept",
        "actor" => followed.ap_id,
        "object" => %{"type" => "Follow", "id" => follow.ap_id, "object" => followed.ap_id}
      }

      assert :ok = InboxHandler.handle(activity, followed, :shared)
      assert Repo.get!(Baudrate.Federation.UserFollow, follow.id).state == "accepted"
    end
  end

  describe "object origin binding" do
    test "Create(Note) whose id is on another host does not squat that ap_id" do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      attacker = create_remote_actor()

      victim_id =
        "https://mastodon.social/users/victim/statuses/#{System.unique_integer([:positive])}"

      activity = %{
        "id" => "#{attacker.ap_id}/activities/#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => attacker.ap_id,
        "object" => %{
          "id" => victim_id,
          "type" => "Note",
          "content" => "<p>squat</p>",
          "attributedTo" => attacker.ap_id,
          "inReplyTo" => Federation.actor_uri(:article, article.slug),
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      InboxHandler.handle(activity, attacker, :shared)
      refute Content.get_comment_by_ap_id(victim_id)
    end
  end

  describe "Announce cannot re-home content it does not own" do
    setup do
      booster = create_remote_actor()

      board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Public Federated",
          slug: "pubfed-#{System.unique_integer([:positive])}",
          ap_enabled: true,
          min_role_to_view: "guest",
          ap_accept_policy: "open"
        })
        |> Repo.insert!()

      {:ok, _} =
        %Baudrate.Federation.BoardFollow{}
        |> Baudrate.Federation.BoardFollow.changeset(%{
          board_id: board.id,
          remote_actor_id: booster.id,
          state: "accepted",
          ap_id: "https://remote.example/follows/#{System.unique_integer([:positive])}",
          accepted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()

      {:ok, booster: booster, board: board}
    end

    test "embedded Announce naming a local private article is refused",
         %{booster: booster, board: board} do
      user = setup_user_with_role("user")

      private =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Private",
          slug: "priv-#{System.unique_integer([:positive])}",
          min_role_to_view: "admin"
        })
        |> Repo.insert!()

      article = create_article_for_board(user, private)
      local_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "id" => "#{booster.ap_id}/announce/#{System.unique_integer([:positive])}",
        "type" => "Announce",
        "actor" => booster.ap_id,
        "object" => %{"id" => local_uri, "type" => "Article", "content" => "x"}
      }

      assert {:error, :invalid_object_id} = InboxHandler.handle(activity, booster, :shared)

      board_ids =
        article |> Repo.preload(:boards, force: true) |> Map.fetch!(:boards) |> Enum.map(& &1.id)

      refute board.id in board_ids
    end

    test "embedded Announce of another author's existing remote article is not linked",
         %{booster: booster, board: board} do
      owner = create_remote_actor()
      ap_id = "https://remote.example/articles/#{System.unique_integer([:positive])}"

      {:ok, %{article: existing}} =
        Content.create_remote_article(
          %{
            title: "Owned",
            body: "b",
            slug: "owned-#{System.unique_integer([:positive])}",
            ap_id: ap_id,
            remote_actor_id: owner.id,
            visibility: "public"
          },
          []
        )

      activity = %{
        "id" => "#{booster.ap_id}/announce/#{System.unique_integer([:positive])}",
        "type" => "Announce",
        "actor" => booster.ap_id,
        # No attributedTo: authorship falls back to the booster, who does not
        # own the existing row.
        "object" => %{"id" => ap_id, "type" => "Article", "content" => "x"}
      }

      assert :ok = InboxHandler.handle(activity, booster, :shared)

      board_ids =
        existing |> Repo.preload(:boards, force: true) |> Map.fetch!(:boards) |> Enum.map(& &1.id)

      refute board.id in board_ids
    end
  end

  describe "Accept(Follow)" do
    test "returns :ok (stub handler)" do
      remote_actor = create_remote_actor()

      activity = %{
        "id" => "#{remote_actor.ap_id}#accept-1",
        "type" => "Accept",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "type" => "Follow",
          "id" => "https://local.example/activities/follow-1",
          "actor" => "https://local.example/ap/users/alice",
          "object" => remote_actor.ap_id
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
    end
  end

  describe "Reject(Follow)" do
    test "returns :ok (stub handler)" do
      remote_actor = create_remote_actor()

      activity = %{
        "id" => "#{remote_actor.ap_id}#reject-1",
        "type" => "Reject",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "type" => "Follow",
          "id" => "https://local.example/activities/follow-1",
          "actor" => "https://local.example/ap/users/alice",
          "object" => remote_actor.ap_id
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
    end
  end

  describe "Move" do
    test "returns :ok and logs when target is unresolvable" do
      remote_actor = create_remote_actor()

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 404, "Not Found")
      end)

      activity = %{
        "id" => "#{remote_actor.ap_id}#move-1",
        "type" => "Move",
        "actor" => remote_actor.ap_id,
        "object" => remote_actor.ap_id,
        "target" => "https://new-instance.example/users/moved"
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
    end
  end

  describe "Create(Note) reply-chain bounds" do
    # Each hop is an outbound request driven purely by an attacker-supplied
    # `inReplyTo`, so the walk must be bounded independently of what the remote
    # side returns.
    setup do
      {:ok, counter} = Agent.start_link(fn -> 0 end)
      {:ok, counter: counter}
    end

    defp stub_infinite_chain(counter, host_for_depth) do
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        n = Agent.get_and_update(counter, &{&1, &1 + 1})

        body =
          Jason.encode!(%{
            "id" => "https://#{host_for_depth.(n)}/notes/#{n}",
            "type" => "Note",
            "inReplyTo" => "https://#{host_for_depth.(n + 1)}/notes/#{n + 1}",
            "to" => ["https://www.w3.org/ns/activitystreams#Public"]
          })

        conn
        |> Plug.Conn.put_resp_content_type("application/activity+json")
        |> Plug.Conn.send_resp(200, body)
      end)
    end

    defp chain_activity(remote_actor, in_reply_to) do
      %{
        "id" => "https://remote.example/activities/chain-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/chain-#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "<p>Chained</p>",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => in_reply_to,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }
    end

    test "stops after the maximum depth", %{counter: counter} do
      remote_actor = create_remote_actor()
      stub_infinite_chain(counter, fn _n -> "evil.example" end)

      activity = chain_activity(remote_actor, "https://evil.example/notes/0")

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Agent.get(counter, & &1) == 5
    end

    test "aborts once the chain spans more than three hosts", %{counter: counter} do
      remote_actor = create_remote_actor()
      hosts = ~w(a.example b.example c.example d.example e.example f.example)
      stub_infinite_chain(counter, fn n -> Enum.at(hosts, n, "z.example") end)

      activity = chain_activity(remote_actor, "https://a.example/notes/0")

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Agent.get(counter, & &1) == 3
    end

    test "does not refetch a URI already seen in the same walk", %{counter: counter} do
      remote_actor = create_remote_actor()

      # a -> b -> a: the cycle must break rather than burn the full depth.
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Agent.update(counter, &(&1 + 1))
        target = if String.contains?(conn.request_path, "/a"), do: "b", else: "a"

        body =
          Jason.encode!(%{
            "id" => "https://cycle.example#{conn.request_path}",
            "type" => "Note",
            "inReplyTo" => "https://cycle.example/#{target}",
            "to" => ["https://www.w3.org/ns/activitystreams#Public"]
          })

        conn
        |> Plug.Conn.put_resp_content_type("application/activity+json")
        |> Plug.Conn.send_resp(200, body)
      end)

      activity = chain_activity(remote_actor, "https://cycle.example/a")

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Agent.get(counter, & &1) == 2
    end

    test "makes no outbound request when the target host is rate limited", %{counter: counter} do
      remote_actor = create_remote_actor()
      stub_infinite_chain(counter, fn _n -> "evil.example" end)

      BaudrateWeb.RateLimiter.Sandbox.set_fun(fn bucket, _scale, _limit ->
        if String.starts_with?(bucket, "reply_chain:"),
          do: {:deny, 0},
          else: {:allow, 1}
      end)

      activity = chain_activity(remote_actor, "https://evil.example/notes/0")

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Agent.get(counter, & &1) == 0
    end

    test "makes no outbound request when the sender domain is rate limited", %{counter: counter} do
      remote_actor = create_remote_actor()
      stub_infinite_chain(counter, fn _n -> "evil.example" end)

      BaudrateWeb.RateLimiter.Sandbox.set_fun(fn bucket, _scale, _limit ->
        if String.starts_with?(bucket, "reply_chain_domain:"),
          do: {:deny, 0},
          else: {:allow, 1}
      end)

      activity = chain_activity(remote_actor, "https://evil.example/notes/0")

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Agent.get(counter, & &1) == 0
    end

    test "still resolves a short chain ending at a local article", %{counter: counter} do
      user = setup_user_with_role("user")
      board = create_board()
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()
      article_uri = Federation.actor_uri(:article, article.slug)

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Agent.update(counter, &(&1 + 1))

        body =
          Jason.encode!(%{
            "id" => "https://remote.example/notes/mid",
            "type" => "Note",
            "inReplyTo" => article_uri,
            "to" => ["https://www.w3.org/ns/activitystreams#Public"]
          })

        conn
        |> Plug.Conn.put_resp_content_type("application/activity+json")
        |> Plug.Conn.send_resp(200, body)
      end)

      activity = chain_activity(remote_actor, "https://remote.example/notes/mid")

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Agent.get(counter, & &1) == 1
      assert length(Content.list_comments_for_article(article)) == 1
    end
  end

  describe "Create(Note) — federation gate on the reply target" do
    # Replies must honor the same gate as Like / Announce: an article that does
    # not participate in federation may not be commented on from the outside.
    # Otherwise a remote actor can guess a slug and inject content plus a
    # notification into an article that lives only in a private or non-AP board.
    defp create_gated_board(attrs) do
      %Baudrate.Content.Board{}
      |> Baudrate.Content.Board.changeset(
        Map.merge(
          %{
            name: "Gated Board",
            slug: "gated-#{System.unique_integer([:positive])}",
            ap_accept_policy: "open"
          },
          attrs
        )
      )
      |> Repo.insert!()
    end

    defp note_reply_activity(remote_actor, article_uri) do
      %{
        "id" => "https://remote.example/activities/gate-#{System.unique_integer([:positive])}",
        "type" => "Create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "id" => "https://remote.example/notes/gate-#{System.unique_integer([:positive])}",
          "type" => "Note",
          "content" => "<p>Injected</p>",
          "attributedTo" => remote_actor.ap_id,
          "inReplyTo" => article_uri,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }
    end

    test "drops a reply to a local article in a private board" do
      user = setup_user_with_role("user")
      board = create_gated_board(%{min_role_to_view: "user"})
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      activity =
        note_reply_activity(remote_actor, Federation.actor_uri(:article, article.slug))

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.list_comments_for_article(article) == []
    end

    test "drops a reply to a local article in an AP-disabled board" do
      user = setup_user_with_role("user")
      board = create_gated_board(%{ap_enabled: false})
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      activity =
        note_reply_activity(remote_actor, Federation.actor_uri(:article, article.slug))

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.list_comments_for_article(article) == []
    end

    # ADR 0083: the author's followers never received an article from a board
    # that does not federate (`Delivery.enqueue_for_article/4`), so following
    # the author first must not open it to replies.
    test "refuses a reply even when the author has remote followers" do
      user = setup_user_with_role("user")
      board = create_gated_board(%{ap_enabled: false})
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      {:ok, _follower} =
        Federation.create_follower(
          Federation.actor_uri(:user, user.username),
          remote_actor,
          "https://remote.example/follows/#{System.unique_integer([:positive])}"
        )

      activity =
        note_reply_activity(remote_actor, Federation.actor_uri(:article, article.slug))

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.list_comments_for_article(article) == []
    end

    test "refuses a reply into a staff-only board when the author has remote followers" do
      user = setup_user_with_role("user")
      board = create_gated_board(%{min_role_to_view: "moderator", ap_enabled: true})
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      {:ok, _follower} =
        Federation.create_follower(
          Federation.actor_uri(:user, user.username),
          remote_actor,
          "https://remote.example/follows/#{System.unique_integer([:positive])}"
        )

      activity =
        note_reply_activity(remote_actor, Federation.actor_uri(:article, article.slug))

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert Content.list_comments_for_article(article) == []
    end

    # Comment ids are sequential, so `/ap/comments/<N>` is an enumerable way in
    # to every thread, with no slug to guess.
    test "refuses a reply addressed to a comment URI in a private board" do
      user = setup_user_with_role("user")
      board = create_gated_board(%{min_role_to_view: "user", ap_enabled: true})
      article = create_article_for_board(user, board)
      remote_actor = create_remote_actor()

      {:ok, comment} =
        Content.create_comment(%{
          "body" => "Members only",
          "article_id" => article.id,
          "user_id" => user.id
        })

      {:ok, _follower} =
        Federation.create_follower(
          Federation.actor_uri(:user, user.username),
          remote_actor,
          "https://remote.example/follows/#{System.unique_integer([:positive])}"
        )

      activity = note_reply_activity(remote_actor, Federation.actor_uri(:comment, comment.id))

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)
      assert [%{id: id}] = Content.list_comments_for_article(article)
      assert id == comment.id
    end
  end

  describe "Create(Note) — locked and withdrawn reply targets" do
    # A lock is a moderation decision and a delete is a withdrawal; both have
    # to hold on the side the traffic comes from. `can_comment_on_article?/2`
    # refuses local members on a locked thread and the lock is even published
    # as `baudrate:locked`, but nothing checked either here — so a moderator
    # who locked a heated thread kept receiving remote replies, each of which
    # rendered and notified the author, and a deleted article still notified
    # its author about a post they had withdrawn.
    #
    # The refusal is `:ok`, not an error: a 4xx would make the sending
    # instance retry the activity forever.
    defp comment_rows(article) do
      Repo.all(from(c in Baudrate.Content.Comment, where: c.article_id == ^article.id))
    end

    defp notification_rows(user) do
      Repo.all(from(n in Baudrate.Notification.Notification, where: n.user_id == ^user.id))
    end

    test "an open article is the control: it takes the comment and notifies" do
      user = setup_user_with_role("user")
      article = create_article_for_board(user, create_board())
      remote_actor = create_remote_actor()

      activity =
        note_reply_activity(remote_actor, Federation.actor_uri(:article, article.slug))

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      assert length(comment_rows(article)) == 1
      assert Enum.any?(notification_rows(user), &(&1.type == "reply_to_article"))
    end

    test "drops a reply to a locked article, with :ok" do
      user = setup_user_with_role("user")
      article = create_article_for_board(user, create_board())
      remote_actor = create_remote_actor()

      article = article |> Ecto.Changeset.change(%{locked: true}) |> Repo.update!()

      activity =
        note_reply_activity(remote_actor, Federation.actor_uri(:article, article.slug))

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared),
             "a refusal must not be an error: the sender would retry forever"

      assert comment_rows(article) == []
      assert notification_rows(user) == []
    end

    test "drops a reply to a soft-deleted article, with :ok" do
      user = setup_user_with_role("user")
      article = create_article_for_board(user, create_board())
      remote_actor = create_remote_actor()

      # The resolvers use a bare `Repo.get`, which does not filter
      # `deleted_at`, so the handler is the only thing that can refuse this.
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      article = article |> Ecto.Changeset.change(%{deleted_at: now}) |> Repo.update!()

      activity =
        note_reply_activity(remote_actor, Federation.actor_uri(:article, article.slug))

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      assert comment_rows(article) == []
      assert notification_rows(user) == []
    end
  end
end
