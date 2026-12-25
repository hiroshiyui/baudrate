defmodule Baudrate.Federation.DeliveryTest do
  use Baudrate.DataCase, async: false

  alias Baudrate.Federation
  alias Baudrate.Federation.{Delivery, DeliveryCircuit, DeliveryJob, KeyStore, RemoteActor}

  setup do
    Baudrate.Setup.seed_roles_and_permissions()
    :ok
  end

  defp create_user do
    role = Repo.one!(from(r in Baudrate.Setup.Role, where: r.name == "user"))

    {:ok, user} =
      %Baudrate.Setup.User{}
      |> Baudrate.Setup.User.registration_changeset(%{
        "username" => "del_#{System.unique_integer([:positive])}",
        "password" => "Password123!x",
        "password_confirmation" => "Password123!x",
        "role_id" => role.id
      })
      |> Repo.insert()

    {:ok, user} = KeyStore.ensure_user_keypair(user)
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

    board =
      %Baudrate.Content.Board{}
      |> Baudrate.Content.Board.changeset(%{name: "Test Board", slug: slug})
      |> Repo.insert!()

    {:ok, board} = KeyStore.ensure_board_keypair(board)
    board
  end

  defp create_follower(actor_uri, remote_actor) do
    Federation.create_follower(
      actor_uri,
      remote_actor,
      "https://remote.example/activities/follow-#{System.unique_integer([:positive])}"
    )
  end

  describe "enqueue/3" do
    test "creates delivery jobs for each inbox" do
      activity = Jason.encode!(%{"type" => "Create", "actor" => "https://local/ap/users/alice"})
      inboxes = ["https://a.example/inbox", "https://b.example/inbox"]

      assert {:ok, 2} = Delivery.enqueue(activity, "https://local/ap/users/alice", inboxes)

      jobs = Repo.all(DeliveryJob)
      assert length(jobs) == 2
      assert Enum.all?(jobs, &(&1.status == "pending"))
    end

    test "deduplicates inbox URLs" do
      activity = Jason.encode!(%{"type" => "Create"})
      inboxes = ["https://a.example/inbox", "https://a.example/inbox", "https://b.example/inbox"]

      assert {:ok, 2} = Delivery.enqueue(activity, "https://local/ap/users/alice", inboxes)

      jobs = Repo.all(DeliveryJob)
      assert length(jobs) == 2
    end

    test "accepts activity as map" do
      activity = %{"type" => "Create", "actor" => "https://local/ap/users/alice"}

      assert {:ok, 1} =
               Delivery.enqueue(activity, "https://local/ap/users/alice", [
                 "https://a.example/inbox"
               ])

      job = Repo.one!(DeliveryJob)
      assert Jason.decode!(job.activity_json) == activity
    end

    test "skips a duplicate pending job for the same activity, inbox and actor" do
      activity = Jason.encode!(%{"type" => "Create", "id" => "1"})
      actor = "https://local/ap/users/dedup"
      inbox = "https://dedup.example/inbox"

      assert {:ok, 1} = Delivery.enqueue(activity, actor, [inbox])
      assert {:ok, 1} = Delivery.enqueue(activity, actor, [inbox])

      jobs =
        Repo.all(from(j in DeliveryJob, where: j.inbox_url == ^inbox and j.actor_uri == ^actor))

      assert length(jobs) == 1
    end

    test "queues different activities from the same actor to the same inbox" do
      # The dedup index once omitted the activity, so while one job was pending
      # or retrying every later activity to that inbox was dropped.
      like = %{"type" => "Like", "id" => "https://local/ap/users/dedup3#like-1"}
      boost = %{"type" => "Announce", "id" => "https://local/ap/users/dedup3#announce-1"}
      actor = "https://local/ap/users/dedup3"
      inbox = "https://dedup3.example/inbox"

      assert {:ok, 1} = Delivery.enqueue(like, actor, [inbox])

      # Even while the first job is failing and waiting to be retried.
      Repo.update_all(from(j in DeliveryJob, where: j.inbox_url == ^inbox),
        set: [status: "failed"]
      )

      assert {:ok, 1} = Delivery.enqueue(boost, actor, [inbox])

      types =
        Repo.all(
          from(j in DeliveryJob,
            where: j.inbox_url == ^inbox and j.actor_uri == ^actor,
            select: j.activity_id
          )
        )

      assert Enum.sort(types) == Enum.sort([like["id"], boost["id"]])
    end

    test "an activity without an id is keyed by a hash of its JSON" do
      actor = "https://local/ap/users/dedup4"
      inbox = "https://dedup4.example/inbox"

      assert {:ok, 1} = Delivery.enqueue(%{"type" => "Update", "n" => 1}, actor, [inbox])
      assert {:ok, 1} = Delivery.enqueue(%{"type" => "Update", "n" => 2}, actor, [inbox])
      assert {:ok, 1} = Delivery.enqueue(%{"type" => "Update", "n" => 2}, actor, [inbox])

      assert Repo.aggregate(from(j in DeliveryJob, where: j.inbox_url == ^inbox), :count) == 2
    end

    test "allows new job after previous one is delivered" do
      activity1 = Jason.encode!(%{"type" => "Create", "id" => "1"})
      activity2 = Jason.encode!(%{"type" => "Create", "id" => "2"})
      actor = "https://local/ap/users/dedup2"
      inbox = "https://dedup2.example/inbox"

      assert {:ok, 1} = Delivery.enqueue(activity1, actor, [inbox])

      # Mark the job as delivered
      job = Repo.one!(from(j in DeliveryJob, where: j.inbox_url == ^inbox))
      job |> DeliveryJob.mark_delivered() |> Repo.update!()

      # Now a new job can be inserted
      assert {:ok, 1} = Delivery.enqueue(activity2, actor, [inbox])

      jobs =
        Repo.all(from(j in DeliveryJob, where: j.inbox_url == ^inbox and j.actor_uri == ^actor))

      assert length(jobs) == 2
    end
  end

  describe "enqueue/3 storage" do
    test "records each inbox's domain, downcased, for the circuit breaker" do
      Delivery.enqueue(%{"type" => "Create", "id" => "https://local/x"}, "https://local/a", [
        "https://Mixed.Example:8443/inbox",
        "https://b.example/users/b/inbox"
      ])

      assert DeliveryJob |> select([j], j.domain) |> Repo.all() |> Enum.sort() ==
               ["b.example", "mixed.example"]
    end

    test "ignores blank and missing inboxes" do
      assert {:ok, 1} =
               Delivery.enqueue(%{"type" => "Create"}, "https://local/a", [
                 nil,
                 "",
                 "https://a.example/inbox"
               ])

      assert {:ok, 0} = Delivery.enqueue(%{"type" => "Create"}, "https://local/a", [nil])
      assert Repo.aggregate(DeliveryJob, :count) == 1
    end
  end

  describe "deliver_one/1 outcomes" do
    setup do
      user = create_user()
      %{actor_uri: Federation.actor_uri(:user, user.username)}
    end

    test "a final 4xx response abandons the job at once", %{actor_uri: actor_uri} do
      stub_status(404)
      job = queued_job(actor_uri, "https://gone.example/inbox")

      assert {:ok, %DeliveryJob{status: "abandoned", attempts: 1}} = Delivery.deliver_one(job)
    end

    test "401, 408 and 429 are retried", %{actor_uri: actor_uri} do
      for status <- [401, 408, 429] do
        stub_status(status)
        job = queued_job(actor_uri, "https://retry-#{status}.example/inbox")

        assert {:ok, %DeliveryJob{status: "failed", attempts: 1}} = Delivery.deliver_one(job),
               "status #{status}"
      end
    end

    test "5xx counts against the domain's circuit and a success clears it",
         %{actor_uri: actor_uri} do
      stub_status(503)
      Delivery.deliver_one(queued_job(actor_uri, "https://wobbly.example/inbox"))

      assert %DeliveryCircuit{failures: 1} = Repo.get(DeliveryCircuit, "wobbly.example")

      stub_status(202)
      Delivery.deliver_one(queued_job(actor_uri, "https://wobbly.example/inbox"))

      refute Repo.get(DeliveryCircuit, "wobbly.example")
    end

    test "a 404 shows the server is up and does not count against it", %{actor_uri: actor_uri} do
      stub_status(404)
      Delivery.deliver_one(queued_job(actor_uri, "https://up.example/inbox"))

      refute Repo.get(DeliveryCircuit, "up.example")
    end
  end

  describe "record_interrupted/2" do
    test "a timed-out delivery uses an attempt and counts against the domain" do
      job = queued_job("https://local.example/ap/users/nobody", "https://hang.example/inbox")

      assert :ok = Delivery.record_interrupted(job.id, :timeout)

      assert %DeliveryJob{status: "failed", attempts: 1, last_error: ":timeout"} =
               Repo.get!(DeliveryJob, job.id)

      assert %DeliveryCircuit{failures: 1} = Repo.get(DeliveryCircuit, "hang.example")
    end

    test "a crash uses an attempt without blaming the domain" do
      job = queued_job("https://local.example/ap/users/nobody", "https://fine.example/inbox")

      assert :ok = Delivery.record_interrupted(job.id, {:crashed, :oops})

      assert %DeliveryJob{status: "failed", attempts: 1} = Repo.get!(DeliveryJob, job.id)
      refute Repo.get(DeliveryCircuit, "fine.example")
    end

    test "a job already finished is left alone" do
      job = queued_job("https://local.example/ap/users/nobody", "https://done.example/inbox")
      job |> DeliveryJob.mark_delivered() |> Repo.update!()

      assert :ok = Delivery.record_interrupted(job.id, :timeout)
      assert %DeliveryJob{status: "delivered", attempts: 1} = Repo.get!(DeliveryJob, job.id)
    end
  end

  describe "expire_held_jobs/0" do
    test "abandons waiting jobs older than the maximum age and nothing else" do
      old = DateTime.utc_now() |> DateTime.add(-8, :day) |> DateTime.truncate(:second)
      actor = "https://local.example/ap/users/nobody"

      stale_pending = queued_job(actor, "https://a.example/inbox")
      stale_failed = queued_job(actor, "https://b.example/inbox")
      stale_delivered = queued_job(actor, "https://c.example/inbox")
      fresh = queued_job(actor, "https://d.example/inbox")

      Repo.update_all(from(j in DeliveryJob, where: j.id == ^stale_failed.id),
        set: [status: "failed"]
      )

      Repo.update_all(from(j in DeliveryJob, where: j.id == ^stale_delivered.id),
        set: [status: "delivered"]
      )

      Repo.update_all(
        from(j in DeliveryJob,
          where: j.id in ^[stale_pending.id, stale_failed.id, stale_delivered.id]
        ),
        set: [inserted_at: old]
      )

      assert Delivery.expire_held_jobs() == 2

      assert %{status: "abandoned", last_error: "expired" <> _} =
               Repo.get!(DeliveryJob, stale_pending.id)

      assert %{status: "abandoned"} = Repo.get!(DeliveryJob, stale_failed.id)
      assert %{status: "delivered"} = Repo.get!(DeliveryJob, stale_delivered.id)
      assert %{status: "pending"} = Repo.get!(DeliveryJob, fresh.id)
    end
  end

  defp queued_job(actor_uri, inbox_url) do
    %DeliveryJob{}
    |> DeliveryJob.create_changeset(%{
      activity_json:
        Jason.encode!(%{"id" => "#{actor_uri}#t-#{System.unique_integer([:positive])}"}),
      inbox_url: inbox_url,
      actor_uri: actor_uri
    })
    |> Repo.insert!()
  end

  defp stub_status(status) do
    Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
      Plug.Conn.send_resp(conn, status, "")
    end)
  end

  describe "resolve_follower_inboxes/1" do
    test "returns individual inbox when no shared inbox" do
      user = create_user()
      actor_uri = Federation.actor_uri(:user, user.username)
      remote = create_remote_actor()
      create_follower(actor_uri, remote)

      inboxes = Delivery.resolve_follower_inboxes(actor_uri)

      assert length(inboxes) == 1
      assert hd(inboxes) == remote.inbox
    end

    test "uses shared inbox when available" do
      user = create_user()
      actor_uri = Federation.actor_uri(:user, user.username)

      remote =
        create_remote_actor(%{
          shared_inbox: "https://remote.example/inbox"
        })

      create_follower(actor_uri, remote)

      inboxes = Delivery.resolve_follower_inboxes(actor_uri)

      assert inboxes == ["https://remote.example/inbox"]
    end

    test "deduplicates shared inboxes across multiple followers" do
      user = create_user()
      actor_uri = Federation.actor_uri(:user, user.username)

      remote1 =
        create_remote_actor(%{
          shared_inbox: "https://remote.example/inbox"
        })

      remote2 =
        create_remote_actor(%{
          shared_inbox: "https://remote.example/inbox"
        })

      create_follower(actor_uri, remote1)
      create_follower(actor_uri, remote2)

      inboxes = Delivery.resolve_follower_inboxes(actor_uri)

      assert length(inboxes) == 1
      assert hd(inboxes) == "https://remote.example/inbox"
    end

    test "returns empty list when no followers" do
      user = create_user()
      actor_uri = Federation.actor_uri(:user, user.username)

      assert Delivery.resolve_follower_inboxes(actor_uri) == []
    end
  end

  describe "enqueue_for_followers/2" do
    test "enqueues jobs for all follower inboxes" do
      user = create_user()
      actor_uri = Federation.actor_uri(:user, user.username)
      remote = create_remote_actor()
      create_follower(actor_uri, remote)

      activity = Jason.encode!(%{"type" => "Create"})
      assert {:ok, 1} = Delivery.enqueue_for_followers(activity, actor_uri)

      job = Repo.one!(DeliveryJob)
      assert job.inbox_url == remote.inbox
    end

    test "returns 0 when no followers" do
      user = create_user()
      actor_uri = Federation.actor_uri(:user, user.username)

      activity = Jason.encode!(%{"type" => "Create"})
      assert {:ok, 0} = Delivery.enqueue_for_followers(activity, actor_uri)
    end
  end

  describe "interactions with remote posts reach their authors" do
    # Federation runs synchronously in tests, so these interactions enqueue
    # their jobs immediately.
    setup do
      board = create_board()
      author = create_remote_actor()
      user = create_user()
      uid = System.unique_integer([:positive])

      {:ok, %{article: article}} =
        Baudrate.Content.create_remote_article(
          %{
            title: "Remote post",
            body: "Body",
            slug: "remote-post-#{uid}",
            ap_id: "https://remote.example/articles/#{uid}",
            remote_actor_id: author.id
          },
          [board.id]
        )

      Repo.delete_all(DeliveryJob)
      %{author: author, user: user, article: article}
    end

    defp inboxes_for(type) do
      from(j in DeliveryJob, select: {j.inbox_url, j.activity_json})
      |> Repo.all()
      |> Enum.filter(fn {_, json} -> Jason.decode!(json)["type"] == type end)
      |> Enum.map(&elem(&1, 0))
    end

    test "a comment, and a like, on a remote article", %{
      author: author,
      user: user,
      article: article
    } do
      {:ok, _} =
        Baudrate.Content.create_comment(%{
          "body" => "Hi",
          "article_id" => article.id,
          "user_id" => user.id
        })

      assert author.inbox in inboxes_for("Create")

      {:ok, _} = Baudrate.Content.toggle_article_like(user.id, article.id)
      assert author.inbox in inboxes_for("Like")
    end

    test "a boost of a remote article", %{author: author, user: user, article: article} do
      {:ok, _} = Baudrate.Content.toggle_article_boost(user.id, article.id)
      assert author.inbox in inboxes_for("Announce")
    end

    test "a reply to a remote comment reaches the comment's author too",
         %{user: user, article: article} do
      commenter = create_remote_actor()
      uid = System.unique_integer([:positive])

      {:ok, parent} =
        Baudrate.Content.create_remote_comment(%{
          body: "Remote comment",
          body_html: "<p>Remote comment</p>",
          ap_id: "https://remote.example/notes/#{uid}",
          article_id: article.id,
          remote_actor_id: commenter.id
        })

      Repo.delete_all(DeliveryJob)

      {:ok, _} =
        Baudrate.Content.create_comment(%{
          "body" => "Reply",
          "article_id" => article.id,
          "user_id" => user.id,
          "parent_id" => parent.id
        })

      assert commenter.inbox in inboxes_for("Create")

      {:ok, _} = Baudrate.Content.toggle_comment_like(user.id, parent.id)
      assert commenter.inbox in inboxes_for("Like")
    end

    test "a local article's interactions do not add any remote author" do
      user = create_user()
      board = create_board()

      {:ok, %{article: article}} =
        Baudrate.Content.create_article(
          %{
            title: "Local",
            body: "B",
            slug: "local-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      Repo.delete_all(DeliveryJob)
      liker = create_user()
      {:ok, _} = Baudrate.Content.toggle_article_like(liker.id, article.id)

      assert inboxes_for("Like") == []
    end
  end

  describe "enqueue_for_article/3" do
    test "collects inboxes from user followers and board followers" do
      user = create_user()
      board = create_board()
      user_uri = Federation.actor_uri(:user, user.username)
      board_uri = Federation.actor_uri(:board, board.slug)

      user_follower = create_remote_actor()
      board_follower = create_remote_actor()
      create_follower(user_uri, user_follower)
      create_follower(board_uri, board_follower)

      slug = "art-#{System.unique_integer([:positive])}"

      {:ok, %{article: article}} =
        Baudrate.Content.create_article(
          %{title: "Test", body: "Body", slug: slug, user_id: user.id},
          [board.id]
        )

      # Clear auto-created jobs (federation runs synchronously in test)
      # to test enqueue_for_article directly
      Repo.delete_all(DeliveryJob)

      article = Repo.preload(article, [:boards, :user])
      activity = Jason.encode!(%{"type" => "Create"})

      assert {:ok, count} = Delivery.enqueue_for_article(activity, user_uri, article)
      assert count == 2

      jobs = Repo.all(DeliveryJob)
      inbox_urls = Enum.map(jobs, & &1.inbox_url) |> Enum.sort()
      expected = [board_follower.inbox, user_follower.inbox] |> Enum.sort()
      assert inbox_urls == expected
    end

    test "deduplicates shared inboxes across user and board followers" do
      user = create_user()
      board = create_board()
      user_uri = Federation.actor_uri(:user, user.username)
      board_uri = Federation.actor_uri(:board, board.slug)

      # Same remote actor follows both user and board
      remote = create_remote_actor(%{shared_inbox: "https://remote.example/inbox"})
      create_follower(user_uri, remote)
      create_follower(board_uri, remote)

      slug = "art-#{System.unique_integer([:positive])}"

      {:ok, %{article: article}} =
        Baudrate.Content.create_article(
          %{title: "Test", body: "Body", slug: slug, user_id: user.id},
          [board.id]
        )

      Repo.delete_all(DeliveryJob)

      article = Repo.preload(article, [:boards, :user])
      activity = Jason.encode!(%{"type" => "Create"})

      assert {:ok, 1} = Delivery.enqueue_for_article(activity, user_uri, article)
    end

    test "skips private boards" do
      user = create_user()
      board_uri_unused = "private-#{System.unique_integer([:positive])}"

      private_board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Private Board",
          slug: board_uri_unused,
          min_role_to_view: "user"
        })
        |> Repo.insert!()

      {:ok, private_board} = KeyStore.ensure_board_keypair(private_board)

      board_uri = Federation.actor_uri(:board, private_board.slug)
      remote = create_remote_actor()
      create_follower(board_uri, remote)

      user_uri = Federation.actor_uri(:user, user.username)

      slug = "art-#{System.unique_integer([:positive])}"

      {:ok, %{article: article}} =
        Baudrate.Content.create_article(
          %{title: "Test", body: "Body", slug: slug, user_id: user.id},
          [private_board.id]
        )

      Repo.delete_all(DeliveryJob)

      article = Repo.preload(article, [:boards, :user])
      activity = Jason.encode!(%{"type" => "Create"})

      # Board is private, so its followers should not be included
      assert {:ok, 0} = Delivery.enqueue_for_article(activity, user_uri, article)
    end

    test "does not deliver a private-board article to the author's own followers" do
      user = create_user()

      private_board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Staff Only",
          slug: "staff-#{System.unique_integer([:positive])}",
          min_role_to_view: "admin"
        })
        |> Repo.insert!()

      {:ok, _} = KeyStore.ensure_board_keypair(private_board)

      # The attack: one unsolicited Follow of the author, no board follow at all.
      user_uri = Federation.actor_uri(:user, user.username)
      remote = create_remote_actor()
      create_follower(user_uri, remote)

      {:ok, %{article: article}} =
        Baudrate.Content.create_article(
          %{
            title: "Internal",
            body: "Body",
            slug: "art-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [private_board.id]
        )

      Repo.delete_all(DeliveryJob)

      article = Repo.preload(article, [:boards, :user])
      activity = Jason.encode!(%{"type" => "Create"})

      assert {:ok, 0} = Delivery.enqueue_for_article(activity, user_uri, article),
             "the board gate applies to the author's followers too, or following " <>
               "any local user leaks every private-board post they write"
    end

    test "still delivers a board-less article to the author's followers" do
      user = create_user()
      user_uri = Federation.actor_uri(:user, user.username)
      remote = create_remote_actor()
      create_follower(user_uri, remote)

      {:ok, %{article: article}} =
        Baudrate.Content.create_article(
          %{
            title: "Personal",
            body: "Body",
            slug: "art-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          []
        )

      Repo.delete_all(DeliveryJob)

      article = Repo.preload(article, [:boards, :user])
      activity = Jason.encode!(%{"type" => "Create"})

      assert {:ok, 1} = Delivery.enqueue_for_article(activity, user_uri, article),
             "a board-less article is public by definition here"
    end

    test "treats a guest-viewable board with ap_enabled: false as non-federated" do
      # `Board.federated?/1` has two halves and only the `min_role_to_view`
      # one was covered here. `ap_enabled: false` is the switch an admin
      # flips to take a board off the fediverse, so an article that lives
      # only there must not reach the author's own followers either.
      user = create_user()

      board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Local Only",
          slug: "localonly-#{System.unique_integer([:positive])}",
          min_role_to_view: "guest",
          ap_enabled: false
        })
        |> Repo.insert!()

      {:ok, _} = KeyStore.ensure_board_keypair(board)

      user_uri = Federation.actor_uri(:user, user.username)
      remote = create_remote_actor()
      create_follower(user_uri, remote)

      {:ok, %{article: article}} =
        Baudrate.Content.create_article(
          %{
            title: "Off the fediverse",
            body: "Body",
            slug: "art-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      Repo.delete_all(DeliveryJob)

      article = Repo.preload(article, [:boards, :user])
      activity = Jason.encode!(%{"type" => "Create"})

      assert {:ok, 0} = Delivery.enqueue_for_article(activity, user_uri, article),
             "ap_enabled: false is half of Board.federated?/1 — a guest-viewable " <>
               "board with federation switched off is not federated"
    end

    test "intent: :withdraw is never gated, so a Delete still leaves the instance" do
      # The regression the `:intent` option fixes. Moderation took the article
      # out of its last public board (or an admin turned `ap_enabled` off), so
      # the gate now answers "no" — and the author's later delete was dropped,
      # leaving the post published on every follower's server forever. A
      # `Delete`/`Undo` carries no content, so refusing to send one cannot
      # protect anything.
      user = create_user()
      public_board = create_board()

      private_board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Staff Only",
          slug: "staff-#{System.unique_integer([:positive])}",
          min_role_to_view: "admin"
        })
        |> Repo.insert!()

      {:ok, _} = KeyStore.ensure_board_keypair(private_board)

      user_uri = Federation.actor_uri(:user, user.username)
      remote = create_remote_actor()
      create_follower(user_uri, remote)

      {:ok, %{article: article}} =
        Baudrate.Content.create_article(
          %{
            title: "Published, then pulled",
            body: "Body",
            slug: "art-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [public_board.id, private_board.id]
        )

      # The last public board is removed: only the private one is left.
      Repo.delete_all(
        from(ba in Baudrate.Content.BoardArticle,
          where: ba.article_id == ^article.id and ba.board_id == ^public_board.id
        )
      )

      Repo.delete_all(DeliveryJob)
      article = Repo.preload(article, [:boards, :user], force: true)

      assert [private_board.id] == Enum.map(article.boards, & &1.id)

      publish = Jason.encode!(%{"type" => "Create", "id" => "https://local.example/act/create-1"})

      assert {:ok, 0} = Delivery.enqueue_for_article(publish, user_uri, article),
             "the default intent is :publish and stays gated"

      withdraw =
        Jason.encode!(%{"type" => "Delete", "id" => "https://local.example/act/delete-1"})

      assert {:ok, 1} =
               Delivery.enqueue_for_article(withdraw, user_uri, article, intent: :withdraw),
             "a withdrawal must reach anyone who may already hold the object"

      assert [job] = Repo.all(DeliveryJob)
      assert job.inbox_url == remote.inbox
    end
  end

  describe "article_boards_federated?/1" do
    test "a board-less article may leave the instance" do
      assert Delivery.article_boards_federated?(%{boards: []})
    end

    test "one federated board is enough" do
      federated = %Baudrate.Content.Board{min_role_to_view: "guest", ap_enabled: true}
      private = %Baudrate.Content.Board{min_role_to_view: "admin", ap_enabled: true}

      assert Delivery.article_boards_federated?(%{boards: [private, federated]})
      refute Delivery.article_boards_federated?(%{boards: [private]})
    end

    test "an AP-disabled board does not count" do
      refute Delivery.article_boards_federated?(%{
               boards: [%Baudrate.Content.Board{min_role_to_view: "guest", ap_enabled: false}]
             })
    end

    test "fails closed when :boards was not preloaded" do
      # A caller that arrives without the association must not be answered
      # "yes, federate it" by default.
      refute Delivery.article_boards_federated?(%Baudrate.Content.Article{}),
             "an unloaded :boards association must fail closed"
    end
  end

  describe "purge_completed_jobs/0" do
    test "deletes old delivered jobs" do
      old = DateTime.utc_now() |> DateTime.add(-8, :day) |> DateTime.truncate(:second)

      %DeliveryJob{}
      |> DeliveryJob.create_changeset(%{
        activity_json: "{}",
        inbox_url: "https://remote.example/inbox",
        actor_uri: "https://local.example/ap/users/alice"
      })
      |> Ecto.Changeset.change(%{status: "delivered", inserted_at: old})
      |> Repo.insert!()

      assert Delivery.purge_completed_jobs() == 1
      assert Repo.all(DeliveryJob) == []
    end

    test "keeps recent delivered jobs" do
      recent = DateTime.utc_now() |> DateTime.add(-1, :day) |> DateTime.truncate(:second)

      %DeliveryJob{}
      |> DeliveryJob.create_changeset(%{
        activity_json: "{}",
        inbox_url: "https://remote.example/inbox",
        actor_uri: "https://local.example/ap/users/alice"
      })
      |> Ecto.Changeset.change(%{status: "delivered", inserted_at: recent})
      |> Repo.insert!()

      assert Delivery.purge_completed_jobs() == 0
      assert length(Repo.all(DeliveryJob)) == 1
    end

    test "deletes old abandoned jobs" do
      old = DateTime.utc_now() |> DateTime.add(-31, :day) |> DateTime.truncate(:second)

      %DeliveryJob{}
      |> DeliveryJob.create_changeset(%{
        activity_json: "{}",
        inbox_url: "https://remote.example/inbox",
        actor_uri: "https://local.example/ap/users/alice"
      })
      |> Ecto.Changeset.change(%{status: "abandoned", inserted_at: old})
      |> Repo.insert!()

      assert Delivery.purge_completed_jobs() == 1
      assert Repo.all(DeliveryJob) == []
    end

    test "keeps pending and failed jobs" do
      old = DateTime.utc_now() |> DateTime.add(-31, :day) |> DateTime.truncate(:second)

      for status <- ["pending", "failed"] do
        %DeliveryJob{}
        |> DeliveryJob.create_changeset(%{
          activity_json: "{}",
          inbox_url: "https://remote.example/inbox-#{status}",
          actor_uri: "https://local.example/ap/users/alice"
        })
        |> Ecto.Changeset.change(%{status: status, inserted_at: old})
        |> Repo.insert!()
      end

      assert Delivery.purge_completed_jobs() == 0
      assert length(Repo.all(DeliveryJob)) == 2
    end
  end

  describe "deliver_flag/2" do
    test "creates a delivery job with site actor URI" do
      remote = create_remote_actor()
      flag_json = Jason.encode!(%{"type" => "Flag", "actor" => "https://local/ap/site"})

      assert {:ok, 1} = Delivery.deliver_flag(flag_json, remote)

      job = Repo.one!(DeliveryJob)
      site_uri = Federation.actor_uri(:site, nil)
      assert job.actor_uri == site_uri
      assert job.inbox_url == remote.inbox
    end

    test "uses shared_inbox when available" do
      remote = create_remote_actor(%{shared_inbox: "https://remote.example/inbox"})
      flag_json = Jason.encode!(%{"type" => "Flag"})

      assert {:ok, 1} = Delivery.deliver_flag(flag_json, remote)

      job = Repo.one!(DeliveryJob)
      assert job.inbox_url == "https://remote.example/inbox"
    end
  end

  describe "deliver_one/1 telemetry" do
    test "emits start and stop telemetry events on delivery attempt" do
      test_pid = self()
      ref = make_ref()

      handler = fn event, measurements, metadata, _ ->
        send(test_pid, {ref, event, measurements, metadata})
      end

      :telemetry.attach_many(
        "test-delivery-telemetry-#{ref |> inspect()}",
        [
          [:baudrate, :federation, :delivery, :start],
          [:baudrate, :federation, :delivery, :stop]
        ],
        handler,
        nil
      )

      on_exit(fn ->
        :telemetry.detach("test-delivery-telemetry-#{ref |> inspect()}")
      end)

      {:ok, job} =
        %DeliveryJob{}
        |> DeliveryJob.create_changeset(%{
          activity_json: ~s({"type":"Create"}),
          inbox_url: "https://telemetry-test.example/inbox",
          actor_uri: "https://local.example/ap/users/test"
        })
        |> Repo.insert()

      # deliver_one will fail (no key found), but telemetry should still fire
      Delivery.deliver_one(job)

      assert_receive {^ref, [:baudrate, :federation, :delivery, :start], %{system_time: _},
                      %{inbox_url: "https://telemetry-test.example/inbox"}}

      assert_receive {^ref, [:baudrate, :federation, :delivery, :stop], %{duration: duration},
                      %{status: :failed}}

      assert is_integer(duration)
    end
  end

  describe "get_private_key/1" do
    test "retrieves user private key" do
      user = create_user()
      actor_uri = Federation.actor_uri(:user, user.username)

      assert {:ok, pem} = Delivery.get_private_key(actor_uri)
      assert pem =~ "BEGIN RSA PRIVATE KEY"
    end

    test "retrieves board private key" do
      board = create_board()
      actor_uri = Federation.actor_uri(:board, board.slug)

      assert {:ok, pem} = Delivery.get_private_key(actor_uri)
      assert pem =~ "BEGIN RSA PRIVATE KEY"
    end

    test "returns error for unknown actor" do
      assert {:error, :unknown_actor} = Delivery.get_private_key("https://unknown.example/actor")
    end

    test "returns error for local user URI with non-existent username" do
      # Ensures no panic (Ecto.NoResultsError) when a user is deleted after a
      # delivery job is created — should gracefully return :unknown_actor.
      actor_uri =
        Federation.actor_uri(:user, "deleted_user_#{System.unique_integer([:positive])}")

      assert {:error, :unknown_actor} = Delivery.get_private_key(actor_uri)
    end

    test "returns error for local board URI with non-existent slug" do
      actor_uri =
        Federation.actor_uri(:board, "deleted-board-#{System.unique_integer([:positive])}")

      assert {:error, :unknown_actor} = Delivery.get_private_key(actor_uri)
    end

    test "lazily generates a keypair for a local user that lacks one" do
      role = Repo.one!(from(r in Baudrate.Setup.Role, where: r.name == "user"))

      {:ok, user} =
        %Baudrate.Setup.User{}
        |> Baudrate.Setup.User.registration_changeset(%{
          "username" => "nokey_#{System.unique_integer([:positive])}",
          "password" => "Password123!x",
          "password_confirmation" => "Password123!x",
          "role_id" => role.id
        })
        |> Repo.insert()

      refute user.ap_public_key
      actor_uri = Federation.actor_uri(:user, user.username)

      assert {:ok, pem} = Delivery.get_private_key(actor_uri)
      assert pem =~ "BEGIN RSA PRIVATE KEY"

      # Keypair is persisted so the actor endpoint serves the matching public key.
      assert Repo.get!(Baudrate.Setup.User, user.id).ap_public_key
    end

    test "lazily generates a keypair for a local board that lacks one" do
      board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "No Key Board",
          slug: "nokey-#{System.unique_integer([:positive])}"
        })
        |> Repo.insert!()

      refute board.ap_public_key
      actor_uri = Federation.actor_uri(:board, board.slug)

      assert {:ok, pem} = Delivery.get_private_key(actor_uri)
      assert pem =~ "BEGIN RSA PRIVATE KEY"
      assert Repo.get!(Baudrate.Content.Board, board.id).ap_public_key
    end
  end

  describe "deliver_one/1 with a keyless local actor" do
    setup do
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 202, "Accepted")
      end)

      :ok
    end

    test "delivers (generating the keypair) instead of crashing" do
      # Regression: a user-signed Like delivered to a board's remote followers
      # could be enqueued before the user's actor was ever fetched, leaving the
      # user without a keypair. do_deliver/1 then hit a bare `:error` and crashed
      # with CaseClauseError, looping the job forever. The keypair is now
      # materialized at signing time so delivery proceeds.
      role = Repo.one!(from(r in Baudrate.Setup.Role, where: r.name == "user"))

      {:ok, user} =
        %Baudrate.Setup.User{}
        |> Baudrate.Setup.User.registration_changeset(%{
          "username" => "nokey_#{System.unique_integer([:positive])}",
          "password" => "Password123!x",
          "password_confirmation" => "Password123!x",
          "role_id" => role.id
        })
        |> Repo.insert()

      refute user.ap_public_key
      actor_uri = Federation.actor_uri(:user, user.username)

      job =
        %DeliveryJob{}
        |> DeliveryJob.create_changeset(%{
          activity_json: ~s({"type":"Like","actor":"#{actor_uri}"}),
          inbox_url: "https://remote.example/inbox",
          actor_uri: actor_uri
        })
        |> Repo.insert!()

      # Should not raise CaseClauseError. Delivery itself will fail (no real
      # remote), but the job is gracefully marked failed rather than crashing.
      assert {:ok, %DeliveryJob{} = updated} = Delivery.deliver_one(job)
      assert updated.status in ["failed", "delivered"]
      assert Repo.get!(Baudrate.Setup.User, user.id).ap_public_key
    end
  end

  describe "enqueue_accept/3 and enqueue_reject/3" do
    test "queue the response to the remote actor's own inbox, embedding the Follow" do
      user = create_user()
      remote = create_remote_actor()
      actor_uri = Federation.actor_uri(:user, user.username)

      follow_activity = %{
        "type" => "Follow",
        "id" => "https://remote.example/activities/follow-#{System.unique_integer([:positive])}",
        "actor" => remote.ap_id,
        "object" => actor_uri
      }

      # What else the peer wrote does not go out under our signature.
      received =
        Map.merge(follow_activity, %{
          "object" => %{"id" => actor_uri, "content" => "spam"},
          "content" => "spam",
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        })

      assert {:ok, 1} = Delivery.enqueue_accept(received, actor_uri, remote)
      assert {:ok, 1} = Delivery.enqueue_reject(received, actor_uri, remote)

      jobs = Repo.all(from(j in DeliveryJob, order_by: j.id))
      assert Enum.map(jobs, & &1.inbox_url) == [remote.inbox, remote.inbox]
      assert Enum.all?(jobs, &(&1.actor_uri == actor_uri and &1.status == "pending"))

      assert [
               %{"type" => "Accept", "actor" => ^actor_uri, "object" => ^follow_activity},
               %{"type" => "Reject", "actor" => ^actor_uri, "object" => ^follow_activity}
             ] = Enum.map(jobs, &Jason.decode!(&1.activity_json))
    end
  end
end
