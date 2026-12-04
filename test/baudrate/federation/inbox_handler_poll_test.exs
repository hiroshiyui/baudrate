defmodule Baudrate.Federation.InboxHandlerPollTest do
  use Baudrate.DataCase, async: false

  alias Baudrate.Content
  alias Baudrate.Content.Board
  alias Baudrate.Federation
  alias Baudrate.Federation.{InboxHandler, KeyStore, RemoteActor}

  setup do
    Baudrate.Setup.seed_roles_and_permissions()
    :ok
  end

  defp create_user do
    role = Repo.one!(from(r in Baudrate.Setup.Role, where: r.name == "user"))

    {:ok, user} =
      %Baudrate.Setup.User{}
      |> Baudrate.Setup.User.registration_changeset(%{
        "username" => "inbox_poll_#{System.unique_integer([:positive])}",
        "password" => "Password123!x",
        "password_confirmation" => "Password123!x",
        "role_id" => role.id
      })
      |> Repo.insert()

    {:ok, user} = KeyStore.ensure_user_keypair(user)
    Repo.preload(user, :role)
  end

  defp create_board do
    slug = "inbox-poll-#{System.unique_integer([:positive])}"

    board =
      %Board{}
      |> Board.changeset(%{
        name: "Inbox Poll Board",
        slug: slug,
        ap_enabled: true,
        min_role_to_view: "guest",
        ap_accept_policy: "open"
      })
      |> Repo.insert!()

    {:ok, board} = KeyStore.ensure_board_keypair(board)
    board
  end

  defp create_remote_actor do
    unique = System.unique_integer([:positive])

    %RemoteActor{}
    |> RemoteActor.changeset(%{
      ap_id: "https://remote.example/users/actor_#{unique}",
      username: "actor_#{unique}",
      domain: "remote.example",
      display_name: "Remote Actor #{unique}",
      inbox: "https://remote.example/users/actor_#{unique}/inbox",
      shared_inbox: "https://remote.example/inbox",
      public_key_pem:
        "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END PUBLIC KEY-----",
      fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })
    |> Repo.insert!()
  end

  # Review finding (2026-11-02): `build_create_vote/3` addressed the vote to
  # `article.user.username`, which an imported article does not have — and
  # imported polls are the only ones whose votes are federated. Every vote on
  # one raised inside `cast_vote/3` and was rolled back.
  describe "a local member votes on an imported poll" do
    test "the vote is recorded and a Create(Note) goes to the poll's author" do
      board = create_board()
      remote_actor = create_remote_actor()
      ap_id = "https://remote.example/articles/vote-#{System.unique_integer([:positive])}"

      :ok =
        InboxHandler.handle(
          %{
            "type" => "Create",
            "id" => "#{ap_id}#create",
            "actor" => remote_actor.ap_id,
            "object" => %{
              "type" => "Question",
              "id" => ap_id,
              "name" => "Tea or coffee?",
              "content" => "<p>Pick</p>",
              "attributedTo" => remote_actor.ap_id,
              "to" => ["https://www.w3.org/ns/activitystreams#Public"],
              "cc" => [Federation.actor_uri(:board, board.slug)],
              "audience" => [Federation.actor_uri(:board, board.slug)],
              "oneOf" => [
                %{"type" => "Note", "name" => "Tea", "replies" => %{"totalItems" => 0}},
                %{"type" => "Note", "name" => "Coffee", "replies" => %{"totalItems" => 0}}
              ]
            }
          },
          remote_actor,
          :shared
        )

      poll = Content.get_poll_for_article(Content.get_article_by_ap_id(ap_id).id)
      tea = Enum.find(poll.options, &(&1.text == "Tea"))
      voter = create_user()

      assert {:ok, _} = Content.Polls.cast_vote(poll, voter, [tea.id])

      [job] =
        Repo.all(
          from(j in Baudrate.Federation.DeliveryJob,
            where: j.inbox_url == ^(remote_actor.shared_inbox || remote_actor.inbox)
          )
        )

      vote = Jason.decode!(job.activity_json)
      assert vote["type"] == "Create"
      assert vote["to"] == [remote_actor.ap_id]
      assert vote["object"]["name"] == "Tea"
      assert vote["object"]["inReplyTo"] == ap_id
    end
  end

  describe "Create(Question) — inbound poll" do
    test "creates article with poll from Question object" do
      board = create_board()
      remote_actor = create_remote_actor()
      ap_id = "https://remote.example/articles/poll-#{System.unique_integer([:positive])}"
      board_uri = Federation.actor_uri(:board, board.slug)

      activity = %{
        "type" => "Create",
        "id" => "#{ap_id}#create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "type" => "Question",
          "id" => ap_id,
          "name" => "What do you prefer?",
          "content" => "<p>Choose one</p>",
          "attributedTo" => remote_actor.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "cc" => [board_uri],
          "audience" => [board_uri],
          "oneOf" => [
            %{"type" => "Note", "name" => "Cats", "replies" => %{"totalItems" => 5}},
            %{"type" => "Note", "name" => "Dogs", "replies" => %{"totalItems" => 3}}
          ],
          "votersCount" => 8,
          "endTime" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 86_400, :second))
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      article = Content.get_article_by_ap_id(ap_id)
      assert article != nil
      assert article.title == "What do you prefer?"

      poll = Content.get_poll_for_article(article.id)
      assert poll != nil
      assert poll.mode == "single"
      assert poll.voters_count == 8
      assert poll.closes_at != nil
      assert length(poll.options) == 2

      cats = Enum.find(poll.options, &(&1.text == "Cats"))
      assert cats.votes_count == 5
    end
  end

  describe "vote Notes — inbound poll votes" do
    test "records vote from remote actor" do
      user = create_user()
      board = create_board()
      remote_actor = create_remote_actor()

      slug = "vote-target-#{System.unique_integer([:positive])}"

      {:ok, %{article: article, poll: _poll}} =
        Content.create_article(
          %{title: "Vote Target", body: "Body", slug: slug, user_id: user.id},
          [board.id],
          poll: %{
            mode: "single",
            options: [
              %{text: "Option 1", position: 0},
              %{text: "Option 2", position: 1}
            ]
          }
        )

      article_uri = Federation.actor_uri(:article, article.slug)

      activity = %{
        "type" => "Create",
        "id" => "#{remote_actor.ap_id}#vote-#{System.unique_integer([:positive])}",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "type" => "Note",
          "id" => "#{remote_actor.ap_id}#vote-note-#{System.unique_integer([:positive])}",
          "name" => "Option 1",
          "inReplyTo" => article_uri,
          "attributedTo" => remote_actor.ap_id,
          "to" => [Federation.actor_uri(:user, user.username)]
        }
      }

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      # Check that the vote was recorded
      updated_poll = Content.get_poll_for_article(article.id)
      assert updated_poll.voters_count == 1
      opt1 = Enum.find(updated_poll.options, &(&1.text == "Option 1"))
      assert opt1.votes_count == 1
    end

    test "one remote actor casts one vote on a single-choice poll" do
      user = create_user()
      board = create_board()
      remote_actor = create_remote_actor()

      {:ok, %{article: article}} =
        Content.create_article(
          %{
            title: "One Choice",
            body: "Body",
            slug: "one-choice-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id],
          poll: %{
            mode: "single",
            options: [%{text: "Option 1", position: 0}, %{text: "Option 2", position: 1}]
          }
        )

      article_uri = Federation.actor_uri(:article, article.slug)

      vote = fn name ->
        %{
          "type" => "Create",
          "id" => "#{remote_actor.ap_id}#vote-#{System.unique_integer([:positive])}",
          "actor" => remote_actor.ap_id,
          "object" => %{
            "type" => "Note",
            "id" => "#{remote_actor.ap_id}#vote-note-#{System.unique_integer([:positive])}",
            "name" => name,
            "inReplyTo" => article_uri,
            "attributedTo" => remote_actor.ap_id,
            "to" => [Federation.actor_uri(:user, user.username)]
          }
        }
      end

      assert :ok = InboxHandler.handle(vote.("Option 1"), remote_actor, :shared)
      assert :ok = InboxHandler.handle(vote.("Option 2"), remote_actor, :shared)

      poll = Content.get_poll_for_article(article.id)
      assert poll.voters_count == 1
      assert Enum.find(poll.options, &(&1.text == "Option 2")).votes_count == 0
    end

    test "a Question with more options than the cap is not created" do
      board = create_board()
      remote_actor = create_remote_actor()
      ap_id = "https://remote.example/articles/many-#{System.unique_integer([:positive])}"
      board_uri = Federation.actor_uri(:board, board.slug)

      activity = %{
        "type" => "Create",
        "id" => "#{ap_id}#create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "type" => "Question",
          "id" => ap_id,
          "name" => "Too many",
          "content" => "<p>Content</p>",
          "attributedTo" => remote_actor.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "cc" => [board_uri],
          "audience" => [board_uri],
          "oneOf" =>
            Enum.map(1..25, fn n ->
              %{"type" => "Note", "name" => "Opt #{n}", "replies" => %{"totalItems" => 0}}
            end),
          "votersCount" => 0
        }
      }

      InboxHandler.handle(activity, remote_actor, :shared)
      refute Content.get_article_by_ap_id(ap_id)
    end

    test "ignores a vote on a closed poll" do
      # `Content.cast_vote/3` refuses local votes after `closes_at`; the
      # federated path must match, otherwise a remote actor can still move the
      # numbers on a finished poll.
      %{article: article, poll: poll, remote_actor: remote_actor, user: user} =
        vote_fixture()

      from(p in Content.Poll, where: p.id == ^poll.id)
      |> Repo.update_all(
        set: [closes_at: DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)]
      )

      activity = vote_activity(remote_actor, user, article, "Option 1")

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      updated_poll = Content.get_poll_for_article(article.id)
      assert updated_poll.voters_count == 0
    end

    test "ignores a vote on a poll in a private board" do
      %{article: article, remote_actor: remote_actor, user: user} =
        vote_fixture(min_role_to_view: "user")

      activity = vote_activity(remote_actor, user, article, "Option 1")

      assert :ok = InboxHandler.handle(activity, remote_actor, :shared)

      updated_poll = Content.get_poll_for_article(article.id)
      assert updated_poll.voters_count == 0
    end
  end

  defp vote_fixture(board_attrs \\ []) do
    user = create_user()

    board =
      %Board{}
      |> Board.changeset(
        Enum.into(board_attrs, %{
          name: "Vote Gate Board",
          slug: "vote-gate-#{System.unique_integer([:positive])}",
          ap_enabled: true,
          min_role_to_view: "guest",
          ap_accept_policy: "open"
        })
      )
      |> Repo.insert!()

    remote_actor = create_remote_actor()

    {:ok, %{article: article, poll: poll}} =
      Content.create_article(
        %{
          title: "Vote Gate",
          body: "Body",
          slug: "vote-gate-art-#{System.unique_integer([:positive])}",
          user_id: user.id
        },
        [board.id],
        poll: %{
          mode: "single",
          options: [
            %{text: "Option 1", position: 0},
            %{text: "Option 2", position: 1}
          ]
        }
      )

    %{user: user, board: board, remote_actor: remote_actor, article: article, poll: poll}
  end

  defp vote_activity(remote_actor, user, article, option_text) do
    %{
      "type" => "Create",
      "id" => "#{remote_actor.ap_id}#vote-#{System.unique_integer([:positive])}",
      "actor" => remote_actor.ap_id,
      "object" => %{
        "type" => "Note",
        "id" => "#{remote_actor.ap_id}#vote-note-#{System.unique_integer([:positive])}",
        "name" => option_text,
        "inReplyTo" => Federation.actor_uri(:article, article.slug),
        "attributedTo" => remote_actor.ap_id,
        "to" => [Federation.actor_uri(:user, user.username)]
      }
    }
  end

  describe "Update(Question) — poll count refresh" do
    test "updates poll counts from remote" do
      board = create_board()
      remote_actor = create_remote_actor()
      ap_id = "https://remote.example/articles/upd-poll-#{System.unique_integer([:positive])}"
      board_uri = Federation.actor_uri(:board, board.slug)

      # Create the remote article with poll
      create_activity = %{
        "type" => "Create",
        "id" => "#{ap_id}#create",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "type" => "Question",
          "id" => ap_id,
          "name" => "Update Poll",
          "content" => "<p>Content</p>",
          "attributedTo" => remote_actor.ap_id,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "cc" => [board_uri],
          "audience" => [board_uri],
          "oneOf" => [
            %{"type" => "Note", "name" => "X", "replies" => %{"totalItems" => 0}},
            %{"type" => "Note", "name" => "Y", "replies" => %{"totalItems" => 0}}
          ],
          "votersCount" => 0
        }
      }

      assert :ok = InboxHandler.handle(create_activity, remote_actor, :shared)

      # Now send an Update(Question) with new counts
      update_activity = %{
        "type" => "Update",
        "id" => "#{ap_id}#update",
        "actor" => remote_actor.ap_id,
        "object" => %{
          "type" => "Question",
          "id" => ap_id,
          "oneOf" => [
            %{"type" => "Note", "name" => "X", "replies" => %{"totalItems" => 10}},
            %{"type" => "Note", "name" => "Y", "replies" => %{"totalItems" => 7}}
          ],
          "votersCount" => 17
        }
      }

      assert :ok = InboxHandler.handle(update_activity, remote_actor, :shared)

      article = Content.get_article_by_ap_id(ap_id)
      poll = Content.get_poll_for_article(article.id)
      assert poll.voters_count == 17

      # Counts off the wire that are not non-negative integers fail the
      # changeset rather than raising in the adapter; the numbers stand.
      bad =
        put_in(update_activity, ["object", "votersCount"], "lots")
        |> put_in(["object", "oneOf"], [
          %{"type" => "Note", "name" => "X", "replies" => %{"totalItems" => -5}}
        ])
        |> Map.put("id", "#{ap_id}#update-bad")

      InboxHandler.handle(bad, remote_actor, :shared)

      poll = Content.get_poll_for_article(article.id)
      assert poll.voters_count == 17
      assert Enum.find(poll.options, &(&1.text == "X")).votes_count == 10

      x_opt = Enum.find(poll.options, &(&1.text == "X"))
      y_opt = Enum.find(poll.options, &(&1.text == "Y"))
      assert x_opt.votes_count == 10
      assert y_opt.votes_count == 7

      # A third host cannot vote on the owner's poll here: its counts come from
      # the owner's Update(Question) alone, and a stored third-party vote made
      # the recount replace 10/7 with 1/0.
      third = create_remote_actor_on("third.example")

      vote = %{
        "type" => "Create",
        "id" => "#{third.ap_id}/votes/#{System.unique_integer([:positive])}",
        "actor" => third.ap_id,
        "object" => %{
          "type" => "Note",
          "id" => "#{third.ap_id}/notes/#{System.unique_integer([:positive])}",
          "name" => "X",
          "inReplyTo" => ap_id,
          "attributedTo" => third.ap_id,
          "to" => [remote_actor.ap_id]
        }
      }

      assert :ok = InboxHandler.handle(vote, third, :shared)

      poll = Content.get_poll_for_article(article.id)
      assert poll.voters_count == 17
      assert Enum.find(poll.options, &(&1.text == "X")).votes_count == 10
      assert Enum.find(poll.options, &(&1.text == "Y")).votes_count == 7
      refute Content.remote_actor_voted?(poll.id, third.id)
      # Dropped as a vote, not handled as a comment on the poll.
      assert Repo.aggregate(
               from(c in Baudrate.Content.Comment, where: c.article_id == ^article.id),
               :count
             ) == 0
    end
  end

  defp create_remote_actor_on(domain) do
    unique = System.unique_integer([:positive])

    %RemoteActor{}
    |> RemoteActor.changeset(%{
      ap_id: "https://#{domain}/users/actor_#{unique}",
      username: "actor_#{unique}",
      domain: domain,
      inbox: "https://#{domain}/users/actor_#{unique}/inbox",
      public_key_pem:
        "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END PUBLIC KEY-----",
      fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })
    |> Repo.insert!()
  end
end
