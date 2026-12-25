defmodule Baudrate.DataPortability.ImportTest do
  @moduledoc "Importing follows, blocks, mutes and bookmarks (ADR 0102)."
  use Baudrate.DataCase, async: false

  import Ecto.Query
  import BaudrateWeb.ConnCase, only: [setup_user: 1]

  alias Baudrate.{Auth, Content, Federation, Repo}
  alias Baudrate.Content.Bookmark
  alias Baudrate.DataPortability.{Archive, Import}
  alias Baudrate.DataPortability.Import.{DataImport, Parser, Row}
  alias Baudrate.Federation.{DomainBlocks, HTTPClient, KeyStore, RemoteActor}

  setup do
    {public_pem, _} = KeyStore.generate_keypair()
    %{user: setup_user("user"), pem: public_pem}
  end

  defp host, do: URI.parse(BaudrateWeb.Endpoint.url()).host

  defp start!(user, entries) do
    {:ok, import} = Import.start(user, %{source: "mastodon", entries: entries, invalid: 0})
    import
  end

  defp result(import, target) do
    row = Repo.get_by!(Row, import_id: import.id, target: target)
    {row.status, row.reason}
  end

  # The next run finds every pause over.
  defp skip_pauses do
    past = DateTime.add(DateTime.utc_now(:second), -1)
    Repo.update_all(DataImport, set: [next_fetch_at: past])

    Repo.update_all(from(r in Row, where: not is_nil(r.next_attempt_at)),
      set: [next_attempt_at: past]
    )
  end

  # Follows go one at a time per member, those of members of this site included.
  defp run_all(times) do
    for _ <- 1..times do
      Import.run()
      skip_pauses()
    end
  end

  # Answers WebFinger and actor requests for any name on any host, and tells
  # the test which hosts were asked.
  defp stub_actors(pem) do
    test = self()

    Req.Test.stub(HTTPClient, fn conn ->
      # The connection is pinned to an address; the name is in the header.
      [asked] = Plug.Conn.get_req_header(conn, "host")
      send(test, {:asked, asked})

      if String.contains?(conn.request_path, "webfinger") do
        "acct:" <> address = Plug.Conn.fetch_query_params(conn).query_params["resource"]
        [name, host] = String.split(address, "@")
        path = if host == "bbs.example", do: "/ap/users/", else: "/users/"

        Plug.Conn.send_resp(
          conn,
          200,
          Jason.encode!(%{
            "subject" => "acct:#{address}",
            "links" => [
              %{
                "rel" => "self",
                "type" => "application/activity+json",
                "href" => "https://#{host}#{path}#{name}"
              }
            ]
          })
        )
      else
        uri = "https://#{asked}#{conn.request_path}"

        Plug.Conn.send_resp(
          conn,
          200,
          Jason.encode!(%{
            "id" => uri,
            "type" => "Person",
            "preferredUsername" => Path.basename(conn.request_path),
            "inbox" => uri <> "/inbox",
            "publicKey" => %{"id" => uri <> "#main-key", "owner" => uri, "publicKeyPem" => pem}
          })
        )
      end
    end)
  end

  defp actor!(pem, name, host) do
    Repo.insert!(%RemoteActor{
      ap_id: "https://#{host}/users/#{name}",
      username: name,
      domain: host,
      public_key_pem: pem,
      inbox: "https://#{host}/users/#{name}/inbox",
      actor_type: "Person",
      fetched_at: DateTime.utc_now(:second)
    })
  end

  defp article!(author, role \\ "guest") do
    n = System.unique_integer([:positive])

    board =
      Repo.insert!(%Content.Board{name: "B#{n}", slug: "b-#{n}", min_role_to_view: role})

    {:ok, %{article: article}} =
      Content.create_article(
        %{"title" => "T", "body" => "b", "slug" => "a-#{n}", "user_id" => author.id},
        [board.id]
      )

    article
  end

  describe "rows that need no other server" do
    test "members, mutes and servers are settled with no request", %{
      user: user,
      pem: pem
    } do
      Req.Test.stub(HTTPClient, fn _ -> raise "nothing may be fetched" end)
      other = setup_user("user")
      known = actor!(pem, "loud", "a.example")

      import =
        start!(user, [
          {"follow", "#{String.upcase(other.username)}@#{host()}"},
          {"follow", "#{user.username}@#{host()}"},
          {"follow", "nobody_here@#{host()}"},
          {"mute", "loud@a.example"},
          {"block", "https://b.example/users/unknown"},
          {"mute_domain", "noise.example"}
        ])

      run_all(4)

      assert Federation.local_follows?(user.id, other.id)
      assert Auth.muted?(user, known.ap_id)
      assert Auth.blocked?(user, "https://b.example/users/unknown")
      assert "noise.example" in Auth.muted_domains(user)
      assert result(import, "#{user.username}@#{host()}") == {"skipped", "yourself"}
      assert result(import, "nobody_here@#{host()}") == {"failed", "not_found"}
      assert %{status: "completed", finished_at: %DateTime{}} = Repo.reload!(import)
    end

    test "an import adds and never removes", %{user: user, pem: pem} do
      other = setup_user("user")
      {:ok, _} = Federation.create_local_follow(user, other)
      actor = actor!(pem, "friend", "a.example")
      {:ok, _} = Federation.create_user_follow(user, actor)
      article = article!(other)
      {:ok, _} = Content.toggle_article_bookmark(user.id, article.id)
      uri = "https://#{host()}/ap/articles/#{article.slug}"

      import =
        start!(user, [
          {"follow", "#{other.username}@#{host()}"},
          {"block", "#{other.username}@#{host()}"},
          {"block", actor.ap_id},
          {"bookmark", uri}
        ])

      Import.run()

      assert Federation.local_follows?(user.id, other.id)
      refute Auth.blocked?(user, other)
      refute Auth.blocked?(user, actor.ap_id)
      assert result(import, actor.ap_id) == {"skipped", "following"}
      assert result(import, uri) == {"skipped", "already_there"}
      assert Repo.aggregate(from(b in Bookmark, where: b.user_id == ^user.id), :count) == 1
    end

    test "a bookmark needs the right to read the post", %{user: user} do
      admin = setup_user("admin")
      open = article!(admin)
      closed = article!(admin, "admin")

      import =
        start!(user, [
          {"bookmark", "#{BaudrateWeb.Endpoint.url()}/ap/articles/#{open.slug}" |> https()},
          {"bookmark", "#{BaudrateWeb.Endpoint.url()}/articles/#{closed.slug}" |> https()}
        ])

      Import.run()

      rows = Repo.all(from(r in Row, where: r.import_id == ^import.id, order_by: r.id))
      assert Enum.map(rows, &{&1.status, &1.reason}) == [{"done", nil}, {"failed", "not_found"}]
      assert [%{article_id: id}] = Repo.all(from(b in Bookmark, where: b.user_id == ^user.id))
      assert id == open.id
    end

    test "a blocked server is refused without asking it", %{user: user} do
      Req.Test.stub(HTTPClient, fn _ -> raise "nothing may be fetched" end)
      {:ok, _} = DomainBlocks.block_domain("bad.example")

      import =
        start!(user, [{"follow", "x@bad.example"}, {"bookmark", "https://sub.bad.example/p/1"}])

      Import.run()

      assert result(import, "x@bad.example") == {"failed", "domain_blocked"}
      assert result(import, "https://sub.bad.example/p/1") == {"failed", "domain_blocked"}
    end
  end

  describe "pace" do
    test "a follow of a member of this site waits its turn too", %{user: user} do
      Req.Test.stub(HTTPClient, fn _ -> raise "nothing may be fetched" end)
      [one, two] = [setup_user("user"), setup_user("user")]

      start!(user, [
        {"follow", "#{one.username}@#{host()}"},
        {"follow", "#{two.username}@#{host()}"}
      ])

      Import.run()
      Import.run()
      assert Federation.local_follows?(user.id, one.id)
      refute Federation.local_follows?(user.id, two.id)

      skip_pauses()
      Import.run()
      assert Federation.local_follows?(user.id, two.id)
    end

    test "one request per member every 30 seconds, one per server in a run", %{
      user: user,
      pem: pem
    } do
      stub_actors(pem)
      second = setup_user("user")
      third = setup_user("user")

      first = start!(user, [{"follow", "a@one.example"}, {"follow", "b@two.example"}])
      start!(second, [{"follow", "c@one.example"}])
      start!(third, [{"follow", "d@three.example"}])

      Import.run()
      assert result(first, "a@one.example") == {"done", nil}
      assert result(first, "b@two.example") == {"waiting", nil}
      refute_received {:asked, "two.example"}
      # `one.example` was taken by the first member's row.
      assert Repo.aggregate(from(r in Row, where: r.status == "done"), :count) == 2

      Import.run()
      assert result(first, "b@two.example") == {"waiting", nil}

      skip_pauses()
      Import.run()
      assert result(first, "b@two.example") == {"done", nil}
      assert Repo.reload!(first).status == "completed"
    end

    test "a server that does not answer is tried three times", %{user: user} do
      test = self()

      Req.Test.stub(HTTPClient, fn conn ->
        send(test, :asked)
        Plug.Conn.send_resp(conn, 503, "")
      end)

      import = start!(user, [{"follow", "a@down.example"}])

      for _ <- 1..5 do
        Import.run()
        skip_pauses()
      end

      assert result(import, "a@down.example") == {"failed", "unreachable"}
      assert Repo.get_by!(Row, import_id: import.id).attempts == 3
    end

    test "an account that is gone is not tried again", %{user: user} do
      Req.Test.stub(HTTPClient, &Plug.Conn.send_resp(&1, 404, ""))
      import = start!(user, [{"follow", "a@gone.example"}])
      Import.run()
      assert result(import, "a@gone.example") == {"failed", "not_found"}
    end

    test "rows wait while federation is off", %{user: user} do
      Req.Test.stub(HTTPClient, fn _ -> raise "nothing may be fetched" end)
      {:ok, _} = Baudrate.Setup.set_setting("ap_federation_enabled", "false")
      on_exit(fn -> Baudrate.Setup.SettingsCache.refresh() end)

      import = start!(user, [{"follow", "a@one.example"}])
      Import.run()
      assert result(import, "a@one.example") == {"waiting", nil}
      assert Repo.reload!(import).status == "running"
    end
  end

  describe "limits" do
    test "one at a time, and five in seven days", %{user: user} do
      parsed = %{source: "mastodon", entries: [{"mute_domain", "a.example"}], invalid: 0}
      assert {:ok, first} = Import.start(user, parsed)
      assert Import.start(user, parsed) == {:error, :running}
      # The refused one left nothing behind.
      assert Repo.aggregate(Row, :count) == 1

      for _ <- 2..5 do
        :ok = Import.cancel(user)
        assert {:ok, _} = Import.start(user, parsed)
      end

      :ok = Import.cancel(user)
      assert Import.start(user, parsed) == {:error, :weekly_limit}

      old = DateTime.add(DateTime.utc_now(:second), -8 * 86_400)
      Repo.update_all(from(i in DataImport, where: i.id == ^first.id), set: [started_at: old])
      assert {:ok, _} = Import.start(user, parsed)
    end

    test "the limit of muted servers stays", %{user: user} do
      import = start!(user, for(n <- 1..102, do: {"mute_domain", "d#{n}.example"}))
      Import.run()
      assert %{"done" => 100, "failed" => 2} = Import.counts(import)
      assert result(import, "d102.example") == {"failed", "too_many"}

      %{rows: [first, second, third | _], total: 102, total_pages: 3} = Import.list_rows(import)
      assert ["failed", "failed", "done"] = [first.status, second.status, third.status]
    end
  end

  describe "stopping" do
    test "a sanction stops it where it is, and none can be started", %{user: user} do
      import = start!(user, [{"mute_domain", "a.example"}])

      Repo.update_all(from(u in Baudrate.Setup.User, where: u.id == ^user.id),
        set: [status: "banned"]
      )

      Import.run()

      assert Repo.reload!(import).status == "stopped"
      assert result(import, "a.example") == {"pending", nil}
      assert {:error, _} = Import.start(user, %{source: "x", entries: [{"mute_domain", "a.b"}]})
    end

    test "a cancelled import does nothing more", %{user: user} do
      import = start!(user, [{"mute_domain", "a.example"}])
      assert :ok = Import.cancel(user)
      assert {:error, :not_found} = Import.cancel(user)
      Import.run()
      assert Auth.muted_domains(user) == []
      assert Repo.reload!(import).status == "cancelled"
    end

    test "one that runs for more than 14 days is stopped", %{user: user} do
      import = start!(user, [{"mute_domain", "a.example"}])
      old = DateTime.add(DateTime.utc_now(:second), -15 * 86_400)
      Repo.update_all(DataImport, set: [started_at: old])
      Import.run()
      assert Repo.reload!(import).status == "stopped"
    end

    test "rows are deleted seven days after the end, never while it runs", %{user: user} do
      done = start!(user, [{"mute_domain", "a.example"}])
      Import.run()
      running = start!(user, [{"mute_domain", "b.example"}])
      assert Import.purge() == 0

      old = DateTime.add(DateTime.utc_now(:second), -8 * 86_400)
      Repo.update_all(from(i in DataImport, where: i.id == ^done.id), set: [finished_at: old])
      assert Import.purge() == 1
      assert [%{import_id: id}] = Repo.all(Row)
      assert id == running.id
    end
  end

  test "what one member exports, another can import", %{user: user, pem: pem} do
    friend = setup_user("user")
    {:ok, _} = Federation.create_local_follow(user, friend)
    actor = actor!(pem, "far", "a.example")
    {:ok, _} = Federation.create_user_follow(user, actor)
    {:ok, _} = Auth.block_remote_actor(user, actor!(pem, "bad", "a.example").ap_id)
    {:ok, _} = Auth.mute_domain(user, "noise.example")
    article = article!(friend)
    {:ok, _} = Content.toggle_article_bookmark(user.id, article.id)

    {:ok, info} = Archive.build(user, base_url: "https://bbs.example")
    {:ok, files} = :zip.unzip(String.to_charlist(info.path), [:memory])
    Archive.cleanup(info)
    stub_actors(pem)

    for names <- [
          ~w(mastodon/following_accounts.csv mastodon/blocked_accounts.csv
             mastodon/blocked_domains.csv),
          ~w(relationships.json),
          ~w(lemmy/settings.json)
        ] do
      reader = setup_user("user")

      for name <- names do
        {_, text} = List.keyfind(files, String.to_charlist(name), 0)
        {:ok, %{invalid: 0} = parsed} = Parser.parse(text, Path.basename(name))
        {:ok, _} = Import.start(reader, parsed)

        for _ <- 1..3 do
          Import.run()
          skip_pauses()
        end
      end

      assert Auth.blocked?(reader, "https://a.example/users/bad")
      assert Auth.muted_domains(reader) == ["noise.example"]

      # Lemmy follows communities only.
      if names != ~w(lemmy/settings.json) do
        # To another site, a member of this one is an account elsewhere.
        assert followed_names(reader) == Enum.sort(["far", friend.username])
      end
    end
  end

  defp followed_names(user) do
    Repo.all(
      from(f in Baudrate.Federation.UserFollow,
        join: a in assoc(f, :remote_actor),
        where: f.user_id == ^user.id,
        order_by: a.username,
        select: a.username
      )
    )
  end

  # The test endpoint is http; exported and pasted addresses are https.
  defp https(uri), do: uri |> URI.parse() |> then(&"https://#{&1.host}#{&1.path}")
end
