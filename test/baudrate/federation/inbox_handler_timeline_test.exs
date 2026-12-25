defmodule Baudrate.Federation.InboxHandlerFeedTest do
  use Baudrate.DataCase, async: false

  alias Baudrate.Federation
  alias Baudrate.Federation.AttachmentExtractor
  alias Baudrate.Federation.{InboxHandler, RemoteActor}
  alias Baudrate.Repo

  setup do
    user = setup_user_with_role("user")
    actor = create_remote_actor()
    {:ok, user: user, actor: actor}
  end

  defp setup_user_with_role(role_name) do
    alias Baudrate.Setup
    alias Baudrate.Setup.User
    import Ecto.Query

    unless Repo.exists?(from(r in Baudrate.Setup.Role, where: r.name == "admin")) do
      Setup.seed_roles_and_permissions()
    end

    role = Repo.one!(from(r in Baudrate.Setup.Role, where: r.name == ^role_name))

    {:ok, user} =
      %User{}
      |> User.registration_changeset(%{
        "username" => "feed_#{System.unique_integer([:positive])}",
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
      display_name: "Remote Actor #{uid}",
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

  defp create_accepted_follow(user, actor) do
    {:ok, follow} = Federation.create_user_follow(user, actor)
    {:ok, _follow} = Federation.accept_user_follow(follow.ap_id)
  end

  defp note_activity(actor, extra \\ %{}) do
    uid = System.unique_integer([:positive])

    object =
      Map.merge(
        %{
          "type" => "Note",
          "id" => "https://remote.example/notes/#{uid}",
          "content" => "<p>Hello from remote</p>",
          "attributedTo" => actor.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "published" => DateTime.to_iso8601(DateTime.utc_now())
        },
        extra
      )

    %{
      "type" => "Create",
      "id" => "https://remote.example/activities/#{uid}",
      "actor" => actor.ap_id,
      "object" => object
    }
  end

  defp article_activity(actor, extra \\ %{}) do
    uid = System.unique_integer([:positive])

    object =
      Map.merge(
        %{
          "type" => "Article",
          "id" => "https://remote.example/articles/#{uid}",
          "name" => "Test Article #{uid}",
          "content" => "<p>Article content</p>",
          "attributedTo" => actor.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "published" => DateTime.to_iso8601(DateTime.utc_now())
        },
        extra
      )

    %{
      "type" => "Create",
      "id" => "https://remote.example/activities/article-#{uid}",
      "actor" => actor.ap_id,
      "object" => object
    }
  end

  describe "Create(Note) timeline item fallback" do
    test "creates timeline item from followed actor without inReplyTo", %{
      user: user,
      actor: actor
    } do
      create_accepted_follow(user, actor)
      activity = note_activity(actor)
      ap_id = activity["object"]["id"]

      assert :ok = InboxHandler.handle(activity, actor, :shared)
      assert Federation.get_timeline_item_by_ap_id(ap_id) != nil
    end

    test "drops a non-https object url instead of storing it as source_url", %{
      user: user,
      actor: actor
    } do
      create_accepted_follow(user, actor)
      activity = note_activity(actor, %{"url" => "javascript:alert(1)"})
      ap_id = activity["object"]["id"]

      assert :ok = InboxHandler.handle(activity, actor, :shared)
      item = Federation.get_timeline_item_by_ap_id(ap_id)
      assert item.source_url == ap_id

      list_activity =
        article_activity(actor, %{
          "url" => [%{"mediaType" => "text/html", "href" => "data:text/html,<script>1</script>"}]
        })

      assert :ok = InboxHandler.handle(list_activity, actor, :shared)
      item = Federation.get_timeline_item_by_ap_id(list_activity["object"]["id"])
      assert item.source_url == list_activity["object"]["id"]
    end

    test "silently drops note from unfollowed actor", %{actor: actor} do
      activity = note_activity(actor)
      ap_id = activity["object"]["id"]

      assert :ok = InboxHandler.handle(activity, actor, :shared)
      assert Federation.get_timeline_item_by_ap_id(ap_id) == nil
    end

    test "clamps a future published date to now", %{user: user, actor: actor} do
      # `published_at` is peer-supplied and the timeline orders on it, so
      # `"published": "2099-01-01T00:00:00Z"` pinned the item to slot one of
      # every follower's timeline — outranking local articles and comments in
      # the same merge — and stayed there, because retention ages rows by
      # `inserted_at` and so never reached it.
      create_accepted_follow(user, actor)
      activity = note_activity(actor, %{"published" => "2099-01-01T00:00:00Z"})
      ap_id = activity["object"]["id"]

      assert :ok = InboxHandler.handle(activity, actor, :shared)

      item = Federation.get_timeline_item_by_ap_id(ap_id)
      assert item != nil, "the item must be stored, with a date we can honour"

      assert item.published_at.year == DateTime.utc_now().year,
             "a future date is clamped to now, not stored as given"

      assert abs(DateTime.diff(DateTime.utc_now(), item.published_at)) <= 60
    end

    test "keeps a published date in the past", %{user: user, actor: actor} do
      # The clamp is one-sided: a genuinely older post keeps its date.
      create_accepted_follow(user, actor)

      then = DateTime.utc_now() |> DateTime.add(-2, :day) |> DateTime.truncate(:second)
      activity = note_activity(actor, %{"published" => DateTime.to_iso8601(then)})

      assert :ok = InboxHandler.handle(activity, actor, :shared)

      item = Federation.get_timeline_item_by_ap_id(activity["object"]["id"])
      assert DateTime.compare(item.published_at, then) == :eq
    end

    test "note replying to local article becomes comment, not timeline item", %{
      user: user,
      actor: actor
    } do
      create_accepted_follow(user, actor)

      # The board must be AP-enabled: inbound replies are gated on the article
      # participating in federation, the same way Like/Announce are.
      board = create_board(%{ap_enabled: true})

      {:ok, multi} =
        Baudrate.Content.create_article(
          %{
            title: "Local Article",
            body: "Content",
            slug: "local-article-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      article = multi.article

      article_ap_id = Federation.actor_uri(:article, article.slug)

      activity =
        note_activity(actor, %{
          "inReplyTo" => article_ap_id
        })

      assert :ok = InboxHandler.handle(activity, actor, :shared)

      # Should be a comment, not a timeline item
      assert Federation.get_timeline_item_by_ap_id(activity["object"]["id"]) == nil
      assert Baudrate.Content.get_comment_by_ap_id(activity["object"]["id"]) != nil
    end

    test "DM note becomes DM, not timeline item", %{user: user, actor: actor} do
      create_accepted_follow(user, actor)
      user_uri = Federation.actor_uri(:user, user.username)

      activity =
        note_activity(actor, %{
          "to" => [user_uri],
          "cc" => []
        })

      assert :ok = InboxHandler.handle(activity, actor, :shared)
      assert Federation.get_timeline_item_by_ap_id(activity["object"]["id"]) == nil
    end
  end

  describe "Create(Article) timeline item fallback" do
    test "creates timeline item when no board audience from followed actor", %{
      user: user,
      actor: actor
    } do
      create_accepted_follow(user, actor)
      activity = article_activity(actor)
      ap_id = activity["object"]["id"]

      assert :ok = InboxHandler.handle(activity, actor, :shared)
      assert item = Federation.get_timeline_item_by_ap_id(ap_id)
      assert item.object_type == "Article"
      assert item.title =~ "Test Article"
    end

    test "truncates an oversized name instead of dropping the item", %{user: user, actor: actor} do
      # `name` never passes through the content-size validator, so without a
      # bound a remote actor could park a payload-sized string in the title
      # column and have it rendered on every follower's /feed.
      create_accepted_follow(user, actor)
      activity = article_activity(actor, %{"name" => String.duplicate("漢", 10_000)})
      ap_id = activity["object"]["id"]

      assert :ok = InboxHandler.handle(activity, actor, :shared)
      assert item = Federation.get_timeline_item_by_ap_id(ap_id)
      assert String.length(item.title) <= 255
      assert String.ends_with?(item.title, "…")
    end

    test "article addressed to local board goes to board, not feed", %{user: user, actor: actor} do
      create_accepted_follow(user, actor)
      board = create_board(%{ap_enabled: true, min_role_to_view: "guest"})
      board_uri = Federation.actor_uri(:board, board.slug)

      activity =
        article_activity(actor, %{
          "audience" => [board_uri],
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "cc" => [board_uri]
        })

      assert :ok = InboxHandler.handle(activity, actor, :shared)

      # Should be a board article, not a timeline item
      assert Federation.get_timeline_item_by_ap_id(activity["object"]["id"]) == nil
      assert Baudrate.Content.get_article_by_ap_id(activity["object"]["id"]) != nil
    end
  end

  describe "Delete for timeline items" do
    test "soft-deletes timeline item by ap_id", %{user: user, actor: actor} do
      create_accepted_follow(user, actor)
      activity = note_activity(actor)
      ap_id = activity["object"]["id"]

      :ok = InboxHandler.handle(activity, actor, :shared)
      assert Federation.get_timeline_item_by_ap_id(ap_id) != nil

      delete_activity = %{
        "type" => "Delete",
        "id" => "https://remote.example/activities/delete-#{System.unique_integer([:positive])}",
        "actor" => actor.ap_id,
        "object" => ap_id
      }

      assert :ok = InboxHandler.handle(delete_activity, actor, :shared)

      item = Federation.get_timeline_item_by_ap_id(ap_id)
      assert item.deleted_at != nil
    end
  end

  describe "Delete(actor) cleans up timeline items" do
    test "soft-deletes all timeline items from actor", %{user: user, actor: actor} do
      create_accepted_follow(user, actor)

      activity1 = note_activity(actor)
      activity2 = note_activity(actor)

      :ok = InboxHandler.handle(activity1, actor, :shared)
      :ok = InboxHandler.handle(activity2, actor, :shared)

      delete_activity = %{
        "type" => "Delete",
        "id" =>
          "https://remote.example/activities/delete-actor-#{System.unique_integer([:positive])}",
        "actor" => actor.ap_id,
        "object" => actor.ap_id
      }

      assert :ok = InboxHandler.handle(delete_activity, actor, :shared)

      item1 = Federation.get_timeline_item_by_ap_id(activity1["object"]["id"])
      item2 = Federation.get_timeline_item_by_ap_id(activity2["object"]["id"])
      assert item1.deleted_at != nil
      assert item2.deleted_at != nil
    end
  end

  describe "Announce timeline item" do
    test "creates timeline item when followed actor boosts content", %{user: user, actor: actor} do
      create_accepted_follow(user, actor)
      Baudrate.Federation.KeyStore.ensure_site_keypair()

      content_author = create_remote_actor(%{display_name: "Content Author"})
      uid = System.unique_integer([:positive])
      object_uri = "https://remote.example/notes/boosted-#{uid}"
      announce_ap_id = "https://remote.example/activities/announce-#{uid}"

      # Stub HTTP client to return the boosted object
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/activity+json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "type" => "Note",
            "id" => object_uri,
            "content" => "<p>Boosted content</p>",
            "attributedTo" => content_author.ap_id,
            "to" => ["https://www.w3.org/ns/activitystreams#Public"],
            "published" => DateTime.to_iso8601(DateTime.utc_now()),
            "url" => "https://remote.example/@author/#{uid}"
          })
        )
      end)

      announce_activity = %{
        "id" => announce_ap_id,
        "type" => "Announce",
        "actor" => actor.ap_id,
        "object" => object_uri
      }

      assert :ok = InboxHandler.handle(announce_activity, actor, :shared)

      # Should create both announce record and timeline item
      assert Federation.count_announces(object_uri) == 1
      item = Federation.get_timeline_item_by_ap_id(announce_ap_id)
      assert item != nil
      assert item.activity_type == "Announce"
      assert item.boosted_by_actor_id == actor.id
      assert item.remote_actor_id == content_author.id
      assert item.source_url == "https://remote.example/@author/#{uid}"
    end

    test "a boost is told apart from the post, and goes with either", ctx do
      create_accepted_follow(ctx.user, ctx.actor)
      author = create_remote_actor()
      activity = boost_activity(ctx.actor, author)
      object_id = activity["object"]["id"]

      assert :ok = InboxHandler.handle(activity, ctx.actor, :shared)
      item = Federation.get_timeline_item_by_ap_id(activity["id"])
      assert Baudrate.Federation.TimelineItem.object_uri(item) == object_id

      # The author deletes the post.
      delete = %{
        "id" => "https://remote.example/activities/d-#{item.id}",
        "type" => "Delete",
        "actor" => author.ap_id,
        "object" => object_id
      }

      # Nobody else can.
      stranger = create_remote_actor()
      forged = %{delete | "actor" => stranger.ap_id}
      InboxHandler.handle(forged, stranger, :shared)
      refute Repo.reload!(item).deleted_at

      assert :ok = InboxHandler.handle(delete, author, :shared)
      assert Repo.reload!(item).deleted_at
    end

    test "Undo(Announce) takes the boost out of the timeline", ctx do
      create_accepted_follow(ctx.user, ctx.actor)
      activity = boost_activity(ctx.actor, create_remote_actor())
      assert :ok = InboxHandler.handle(activity, ctx.actor, :shared)
      item = Federation.get_timeline_item_by_ap_id(activity["id"])

      undo = %{
        "id" => activity["id"] <> "/undo",
        "type" => "Undo",
        "actor" => ctx.actor.ap_id,
        "object" => %{
          "id" => activity["id"],
          "type" => "Announce",
          "actor" => ctx.actor.ap_id,
          "object" => activity["object"]["id"]
        }
      }

      assert :ok = InboxHandler.handle(undo, ctx.actor, :shared)
      assert Repo.reload!(item).deleted_at
    end

    defp boost_activity(booster, author) do
      uid = System.unique_integer([:positive])

      %{
        "id" => "https://remote.example/activities/boost-#{uid}",
        "type" => "Announce",
        "actor" => booster.ap_id,
        "object" => %{
          "type" => "Note",
          "id" => "https://remote.example/notes/boosted-#{uid}",
          "content" => "<p>Boosted</p>",
          "attributedTo" => author.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "published" => DateTime.to_iso8601(DateTime.utc_now())
        }
      }
    end

    test "extracts image attachments from boosted content", %{user: user, actor: actor} do
      create_accepted_follow(user, actor)

      content_author = create_remote_actor()
      uid = System.unique_integer([:positive])
      object_id = "https://remote.example/notes/with-images-#{uid}"
      announce_ap_id = "https://remote.example/activities/announce-img-#{uid}"

      announce_activity = %{
        "id" => announce_ap_id,
        "type" => "Announce",
        "actor" => actor.ap_id,
        "object" => %{
          "type" => "Note",
          "id" => object_id,
          "content" => "<p>Check out these photos</p>",
          "attributedTo" => content_author.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "published" => DateTime.to_iso8601(DateTime.utc_now()),
          "attachment" => [
            %{
              "type" => "Document",
              "mediaType" => "image/jpeg",
              "url" => "https://remote.example/media/photo1.jpg",
              "name" => "A nice photo"
            },
            %{
              "type" => "Document",
              "mediaType" => "image/png",
              "url" => "https://remote.example/media/photo2.png",
              "name" => ""
            }
          ]
        }
      }

      assert :ok = InboxHandler.handle(announce_activity, actor, :shared)

      item = Federation.get_timeline_item_by_ap_id(announce_ap_id)
      assert item != nil
      assert length(item.attachments) == 2
      assert Enum.at(item.attachments, 0)["url"] == "https://remote.example/media/photo1.jpg"
      assert Enum.at(item.attachments, 0)["name"] == "A nice photo"
      assert Enum.at(item.attachments, 1)["url"] == "https://remote.example/media/photo2.png"
    end

    test "extracts image attachments from Create timeline items", %{user: user, actor: actor} do
      create_accepted_follow(user, actor)

      activity =
        note_activity(actor, %{
          "attachment" => [
            %{
              "type" => "Document",
              "mediaType" => "image/webp",
              "url" => "https://remote.example/media/img.webp",
              "name" => "WebP image"
            },
            %{
              "type" => "Document",
              "mediaType" => "video/mp4",
              "url" => "https://remote.example/media/video.mp4",
              "name" => "A video"
            }
          ]
        })

      assert :ok = InboxHandler.handle(activity, actor, :shared)

      item = Federation.get_timeline_item_by_ap_id(activity["object"]["id"])
      assert item != nil

      # Both kinds are stored, told apart by `media_type` (ADR 0052): an image
      # is proxied, a video is a link. Video used to be dropped, so a post
      # whose point was a video looked empty.
      assert length(item.attachments) == 2

      {media, images} =
        Enum.split_with(item.attachments, &AttachmentExtractor.playable?(&1["media_type"]))

      assert Enum.map(images, & &1["url"]) == ["https://remote.example/media/img.webp"]
      assert Enum.map(media, & &1["url"]) == ["https://remote.example/media/video.mp4"]
      assert Enum.map(media, & &1["name"]) == ["A video"]
    end

    test "does not create timeline item when booster is not followed", %{actor: actor} do
      announce_ap_id =
        "https://remote.example/activities/announce-#{System.unique_integer([:positive])}"

      object_uri = "https://remote.example/notes/some-post"

      announce_activity = %{
        "id" => announce_ap_id,
        "type" => "Announce",
        "actor" => actor.ap_id,
        "object" => object_uri
      }

      assert :ok = InboxHandler.handle(announce_activity, actor, :shared)

      # Announce record created but no timeline item (no followers)
      assert Federation.count_announces(object_uri) == 1
      assert Federation.get_timeline_item_by_ap_id(announce_ap_id) == nil
    end

    test "creates timeline item from embedded Announce object (Lemmy interop)", %{
      user: user,
      actor: actor
    } do
      create_accepted_follow(user, actor)

      content_author = create_remote_actor()
      uid = System.unique_integer([:positive])
      object_id = "https://remote.example/notes/embedded-#{uid}"
      announce_ap_id = "https://remote.example/activities/announce-embedded-#{uid}"

      announce_activity = %{
        "id" => announce_ap_id,
        "type" => "Announce",
        "actor" => actor.ap_id,
        "object" => %{
          "type" => "Note",
          "id" => object_id,
          "content" => "<p>Embedded boosted content</p>",
          "attributedTo" => content_author.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "published" => DateTime.to_iso8601(DateTime.utc_now())
        }
      }

      assert :ok = InboxHandler.handle(announce_activity, actor, :shared)

      # Should create a timeline item with Announce type
      item = Federation.get_timeline_item_by_ap_id(announce_ap_id)
      assert item != nil
      assert item.activity_type == "Announce"
      assert item.boosted_by_actor_id == actor.id
      assert item.remote_actor_id == content_author.id
    end

    test "an author-less object on another host is not credited to the booster",
         %{user: user, actor: actor} do
      create_accepted_follow(user, actor)
      uid = System.unique_integer([:positive])
      object_uri = "https://victim.example/notes/unsigned-#{uid}"
      announce_ap_id = "https://remote.example/activities/announce-foreign-#{uid}"

      # Fetched from its own host, but it names no author we can read: a bare
      # map without `id`, or nothing at all.
      for attributed <- [nil, %{"type" => "Person"}] do
        Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/activity+json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(
              %{
                "type" => "Note",
                "id" => object_uri,
                "content" => "<p>Not the booster's</p>",
                "to" => ["https://www.w3.org/ns/activitystreams#Public"]
              }
              |> then(&if(attributed, do: Map.put(&1, "attributedTo", attributed), else: &1))
            )
          )
        end)

        activity = %{
          "id" => announce_ap_id,
          "type" => "Announce",
          "actor" => actor.ap_id,
          "object" => object_uri
        }

        assert :ok = InboxHandler.handle(activity, actor, :shared)
        assert Federation.get_timeline_item_by_ap_id(announce_ap_id) == nil
      end
    end

    test "an author-less object on the booster's own host is credited to the booster",
         %{user: user, actor: actor} do
      create_accepted_follow(user, actor)
      uid = System.unique_integer([:positive])
      announce_ap_id = "https://remote.example/activities/announce-own-#{uid}"

      activity = %{
        "id" => announce_ap_id,
        "type" => "Announce",
        "actor" => actor.ap_id,
        "object" => %{
          "type" => "Note",
          "id" => "https://remote.example/notes/own-#{uid}",
          "content" => "<p>Mine</p>",
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, actor, :shared)
      assert Federation.get_timeline_item_by_ap_id(announce_ap_id).remote_actor_id == actor.id
    end

    test "a bare-map attributedTo names the author", %{user: user, actor: actor} do
      create_accepted_follow(user, actor)
      author = create_remote_actor()
      uid = System.unique_integer([:positive])
      announce_ap_id = "https://remote.example/activities/announce-map-#{uid}"

      activity = %{
        "id" => announce_ap_id,
        "type" => "Announce",
        "actor" => actor.ap_id,
        "object" => %{
          "type" => "Note",
          "id" => "https://remote.example/notes/map-#{uid}",
          "content" => "<p>Theirs</p>",
          "attributedTo" => %{"type" => "Person", "id" => author.ap_id},
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert :ok = InboxHandler.handle(activity, actor, :shared)
      assert Federation.get_timeline_item_by_ap_id(announce_ap_id).remote_actor_id == author.id
    end

    test "Announce timeline item appears in user's feed", %{user: user, actor: actor} do
      create_accepted_follow(user, actor)

      content_author = create_remote_actor()
      uid = System.unique_integer([:positive])
      announce_ap_id = "https://remote.example/activities/announce-feed-#{uid}"

      # Directly create an Announce timeline item
      {:ok, _timeline_item} =
        Federation.create_timeline_item(%{
          remote_actor_id: content_author.id,
          boosted_by_actor_id: actor.id,
          activity_type: "Announce",
          object_type: "Note",
          ap_id: announce_ap_id,
          title: nil,
          body: "Boosted content",
          body_html: "<p>Boosted content</p>",
          source_url: "https://remote.example/notes/#{uid}",
          published_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      result = Federation.list_timeline_items(user)

      assert Enum.any?(result.items, fn item ->
               item.source == :remote and item.timeline_item.ap_id == announce_ap_id
             end)

      # Verify boost attribution is preloaded
      boost_item =
        Enum.find(result.items, fn item ->
          item.source == :remote and item.timeline_item.ap_id == announce_ap_id
        end)

      assert boost_item.timeline_item.boosted_by_actor != nil
      assert boost_item.timeline_item.boosted_by_actor.id == actor.id
    end
  end

  describe "Announce board routing" do
    test "routes boosted Article to boards following the booster", %{actor: actor} do
      board = create_board(%{ap_enabled: true, min_role_to_view: "guest"})

      # Board follows the booster actor
      {:ok, follow} = Federation.create_board_follow(board, actor)
      {:ok, _} = Federation.accept_board_follow(follow.ap_id)

      content_author = create_remote_actor()
      uid = System.unique_integer([:positive])
      object_id = "https://remote.example/articles/boosted-#{uid}"
      announce_ap_id = "https://remote.example/activities/announce-board-#{uid}"

      announce_activity = %{
        "id" => announce_ap_id,
        "type" => "Announce",
        "actor" => actor.ap_id,
        "object" => %{
          "type" => "Article",
          "id" => object_id,
          "name" => "Boosted Article #{uid}",
          "content" => "<p>Boosted article content</p>",
          "attributedTo" => content_author.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "published" => DateTime.to_iso8601(DateTime.utc_now()),
          "url" => "https://remote.example/@author/articles/#{uid}"
        }
      }

      assert :ok = InboxHandler.handle(announce_activity, actor, :shared)

      # Article should be created and linked to the board
      article = Baudrate.Content.get_article_by_ap_id(object_id)
      assert article != nil
      assert article.remote_actor_id == content_author.id
      assert article.url == "https://remote.example/@author/articles/#{uid}"

      # Article should be in the board
      board_articles = Baudrate.Content.list_articles_for_board(board)
      assert Enum.any?(board_articles, &(&1.id == article.id))
    end

    test "does not route boosted Note to boards (Notes are feed-only)", %{actor: actor} do
      board = create_board(%{ap_enabled: true, min_role_to_view: "guest"})

      {:ok, follow} = Federation.create_board_follow(board, actor)
      {:ok, _} = Federation.accept_board_follow(follow.ap_id)

      content_author = create_remote_actor()
      uid = System.unique_integer([:positive])
      object_id = "https://remote.example/notes/boosted-note-#{uid}"
      announce_ap_id = "https://remote.example/activities/announce-note-#{uid}"

      announce_activity = %{
        "id" => announce_ap_id,
        "type" => "Announce",
        "actor" => actor.ap_id,
        "object" => %{
          "type" => "Note",
          "id" => object_id,
          "content" => "<p>Boosted note</p>",
          "attributedTo" => content_author.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "published" => DateTime.to_iso8601(DateTime.utc_now())
        }
      }

      assert :ok = InboxHandler.handle(announce_activity, actor, :shared)

      # Note should NOT become a board article
      assert Baudrate.Content.get_article_by_ap_id(object_id) == nil
    end

    test "deduplicates — does not create duplicate article from repeated boost", %{actor: actor} do
      board = create_board(%{ap_enabled: true, min_role_to_view: "guest"})

      {:ok, follow} = Federation.create_board_follow(board, actor)
      {:ok, _} = Federation.accept_board_follow(follow.ap_id)

      # Create a second booster also followed by the board
      booster2 = create_remote_actor()
      {:ok, follow2} = Federation.create_board_follow(board, booster2)
      {:ok, _} = Federation.accept_board_follow(follow2.ap_id)

      content_author = create_remote_actor()
      uid = System.unique_integer([:positive])
      object_id = "https://remote.example/articles/dedup-#{uid}"

      embedded_article = %{
        "type" => "Article",
        "id" => object_id,
        "name" => "Dedup Article",
        "content" => "<p>Content</p>",
        "attributedTo" => content_author.ap_id,
        "to" => ["https://www.w3.org/ns/activitystreams#Public"],
        "published" => DateTime.to_iso8601(DateTime.utc_now())
      }

      # First boost
      announce1 = %{
        "id" => "https://remote.example/activities/announce-dedup1-#{uid}",
        "type" => "Announce",
        "actor" => actor.ap_id,
        "object" => embedded_article
      }

      assert :ok = InboxHandler.handle(announce1, actor, :shared)
      article = Baudrate.Content.get_article_by_ap_id(object_id)
      assert article != nil

      # Second boost of the same article by different actor
      announce2 = %{
        "id" => "https://remote.example/activities/announce-dedup2-#{uid}",
        "type" => "Announce",
        "actor" => booster2.ap_id,
        "object" => embedded_article
      }

      assert :ok = InboxHandler.handle(announce2, booster2, :shared)

      # Should still be the same single article (not duplicated)
      import Ecto.Query

      count =
        Repo.aggregate(from(a in Baudrate.Content.Article, where: a.ap_id == ^object_id), :count)

      assert count == 1
    end
  end

  defp create_board(attrs) do
    uid = System.unique_integer([:positive])

    default = %{
      name: "Board #{uid}",
      slug: "board-#{uid}",
      description: "Test board",
      position: uid,
      min_role_to_view: "guest",
      min_role_to_post: "user",
      ap_enabled: false,
      ap_accept_policy: "open"
    }

    {:ok, board} =
      %Baudrate.Content.Board{}
      |> Baudrate.Content.Board.changeset(Map.merge(default, attrs))
      |> Repo.insert()

    board
  end
end
