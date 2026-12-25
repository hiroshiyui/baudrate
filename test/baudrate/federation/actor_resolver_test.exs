defmodule Baudrate.Federation.ActorResolverTest do
  use Baudrate.DataCase, async: false

  alias Baudrate.Federation.{ActorResolver, HTTPClient, KeyStore, RemoteActor}
  alias Baudrate.Setup

  describe "resolve/1 caching" do
    test "returns cached actor within TTL" do
      {public_pem, _private_pem} = KeyStore.generate_keypair()

      {:ok, actor} =
        %RemoteActor{}
        |> RemoteActor.changeset(%{
          ap_id: "https://remote.example/users/cached",
          username: "cached",
          domain: "remote.example",
          public_key_pem: public_pem,
          inbox: "https://remote.example/users/cached/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()

      # Resolving should return the cached actor without making HTTP calls
      assert {:ok, resolved} = ActorResolver.resolve("https://remote.example/users/cached")
      assert resolved.id == actor.id
      assert resolved.ap_id == "https://remote.example/users/cached"
      assert resolved.username == "cached"
    end

    test "returns cached actor by key ID (strips fragment)" do
      {public_pem, _private_pem} = KeyStore.generate_keypair()

      {:ok, actor} =
        %RemoteActor{}
        |> RemoteActor.changeset(%{
          ap_id: "https://remote.example/users/keyed",
          username: "keyed",
          domain: "remote.example",
          public_key_pem: public_pem,
          inbox: "https://remote.example/users/keyed/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()

      assert {:ok, resolved} =
               ActorResolver.resolve_by_key_id("https://remote.example/users/keyed#main-key")

      assert resolved.id == actor.id
    end

    test "stale actor triggers refetch" do
      {public_pem, _private_pem} = KeyStore.generate_keypair()
      uid = System.unique_integer([:positive])
      ap_id = "https://remote.example/users/stale-#{uid}"

      # Insert with a very old fetched_at to ensure staleness
      {:ok, _actor} =
        %RemoteActor{}
        |> RemoteActor.changeset(%{
          ap_id: ap_id,
          username: "stale-#{uid}",
          domain: "remote.example",
          public_key_pem: public_pem,
          inbox: "https://remote.example/users/stale-#{uid}/inbox",
          actor_type: "Person",
          fetched_at: ~U[2020-01-01 00:00:00Z]
        })
        |> Repo.insert()

      # Stale actor will attempt HTTP fetch — stub returns 500 to simulate failure
      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 500, "")
      end)

      assert {:error, _reason} = ActorResolver.resolve(ap_id)
    end

    # A list or scalar body raised in `json[key]`; from the inbound worker a
    # raise is a retry (review finding, 2026-11-02).
    test "a document that is not a JSON object is refused" do
      ap_id = "https://remote.example/users/not-an-object-#{System.unique_integer([:positive])}"

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 200, ~s(["not", "an", "actor"]))
      end)

      assert {:error, :not_an_object} = ActorResolver.resolve(ap_id)
    end
  end

  describe "resolve/1 remote fetch" do
    test "fetches and caches new actor" do
      {public_pem, _private_pem} = KeyStore.generate_keypair()

      actor_json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/new-actor",
          "type" => "Person",
          "preferredUsername" => "new-actor",
          "inbox" => "https://remote.example/users/new-actor/inbox",
          "publicKey" => %{
            "id" => "https://remote.example/users/new-actor#main-key",
            "publicKeyPem" => public_pem
          }
        })

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 200, actor_json)
      end)

      assert {:ok, actor} = ActorResolver.resolve("https://remote.example/users/new-actor")
      assert actor.ap_id == "https://remote.example/users/new-actor"
      assert actor.username == "new-actor"
      assert actor.domain == "remote.example"
      assert actor.public_key_pem == public_pem

      # Verify it's cached in DB
      assert Repo.get_by(RemoteActor, ap_id: "https://remote.example/users/new-actor")
    end

    # Sanitizing first and cutting after could store half a tag: the link
    # straddling the bound came out as `<a href="…" rel="nof`. Cutting the
    # source first leaves the sanitizer to repair it, so what is stored is
    # well-formed, which sanitizing it again leaves unchanged.
    test "bounds summary and profile-field HTML without storing a cut tag" do
      {public_pem, _private_pem} = KeyStore.generate_keypair()

      link =
        ~s(<a href="https://elsewhere.example/a/long/path">a link that straddles the bound</a>)

      actor_json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/long-bio",
          "type" => "Person",
          "preferredUsername" => "long-bio",
          "inbox" => "https://remote.example/users/long-bio/inbox",
          "summary" => "<p>" <> String.duplicate("a", 4_960) <> link <> "</p>",
          "attachment" => [
            %{
              "type" => "PropertyValue",
              "name" => "Site",
              "value" => String.duplicate("b", 960) <> link
            }
          ],
          "publicKey" => %{
            "id" => "https://remote.example/users/long-bio#main-key",
            "publicKeyPem" => public_pem
          }
        })

      Req.Test.stub(HTTPClient, fn conn -> Plug.Conn.send_resp(conn, 200, actor_json) end)

      assert {:ok, actor} = ActorResolver.resolve("https://remote.example/users/long-bio")
      [%{"value" => value}] = actor.profile_fields

      for html <- [actor.summary, value] do
        assert Baudrate.Federation.Sanitizer.sanitize(html) == html
        refute html =~ ~r/<[^>]*\z/
      end
    end

    test "extracts and stores url from actor JSON" do
      {public_pem, _private_pem} = KeyStore.generate_keypair()

      actor_json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/with-url",
          "type" => "Person",
          "preferredUsername" => "with-url",
          "url" => "https://remote.example/@with-url",
          "inbox" => "https://remote.example/users/with-url/inbox",
          "publicKey" => %{
            "id" => "https://remote.example/users/with-url#main-key",
            "publicKeyPem" => public_pem
          }
        })

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 200, actor_json)
      end)

      assert {:ok, actor} = ActorResolver.resolve("https://remote.example/users/with-url")
      assert actor.url == "https://remote.example/@with-url"
    end

    test "stores nil url when not present in actor JSON" do
      {public_pem, _private_pem} = KeyStore.generate_keypair()

      actor_json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/no-url",
          "type" => "Person",
          "preferredUsername" => "no-url",
          "inbox" => "https://remote.example/users/no-url/inbox",
          "publicKey" => %{
            "id" => "https://remote.example/users/no-url#main-key",
            "publicKeyPem" => public_pem
          }
        })

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 200, actor_json)
      end)

      assert {:ok, actor} = ActorResolver.resolve("https://remote.example/users/no-url")
      assert actor.url == nil
    end

    test "rejects non-HTTPS url in actor JSON" do
      {public_pem, _private_pem} = KeyStore.generate_keypair()

      actor_json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/http-url",
          "type" => "Person",
          "preferredUsername" => "http-url",
          "url" => "http://remote.example/@http-url",
          "inbox" => "https://remote.example/users/http-url/inbox",
          "publicKey" => %{
            "id" => "https://remote.example/users/http-url#main-key",
            "publicKeyPem" => public_pem
          }
        })

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 200, actor_json)
      end)

      assert {:ok, actor} = ActorResolver.resolve("https://remote.example/users/http-url")
      assert actor.url == nil
    end

    test "returns error on invalid JSON response" do
      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 200, ~s({"invalid": "no id field"}))
      end)

      assert {:error, _} = ActorResolver.resolve("https://remote.example/users/bad-json")
    end

    test "names the required field an actor document lacks" do
      {public_pem, _private_pem} = KeyStore.generate_keypair()
      ap_id = "https://remote.example/users/incomplete"

      complete = %{
        "id" => ap_id,
        "type" => "Person",
        "inbox" => "#{ap_id}/inbox",
        "publicKey" => %{"id" => "#{ap_id}#main-key", "publicKeyPem" => public_pem}
      }

      for {field, reason} <- [
            {"id", :missing_id},
            {"type", :missing_type},
            {"inbox", :missing_inbox}
          ] do
        body = complete |> Map.put(field, "") |> Jason.encode!()
        Req.Test.stub(HTTPClient, fn conn -> Plug.Conn.send_resp(conn, 200, body) end)

        assert {:error, ^reason} = ActorResolver.resolve(ap_id), "blank #{field}"
      end
    end

    test "returns error on HTTP failure" do
      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 500, "Internal Server Error")
      end)

      assert {:error, _} = ActorResolver.resolve("https://remote.example/users/server-error")
    end
  end

  describe "refresh/1" do
    test "updates cached actor with fresh data" do
      {public_pem, _private_pem} = KeyStore.generate_keypair()
      {new_public_pem, _} = KeyStore.generate_keypair()

      {:ok, _original} =
        %RemoteActor{}
        |> RemoteActor.changeset(%{
          ap_id: "https://remote.example/users/refresh-me",
          username: "refresh-me",
          domain: "remote.example",
          display_name: "Old Name",
          public_key_pem: public_pem,
          inbox: "https://remote.example/users/refresh-me/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()

      updated_json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/refresh-me",
          "type" => "Person",
          "preferredUsername" => "refresh-me",
          "name" => "New Name",
          "inbox" => "https://remote.example/users/refresh-me/inbox",
          "publicKey" => %{
            "id" => "https://remote.example/users/refresh-me#main-key",
            "publicKeyPem" => new_public_pem
          }
        })

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 200, updated_json)
      end)

      assert {:ok, refreshed} = ActorResolver.refresh("https://remote.example/users/refresh-me")
      assert refreshed.display_name == "New Name"
      assert refreshed.public_key_pem == new_public_pem
    end
  end

  describe "resolve/1 validation" do
    test "rejects non-HTTPS URL" do
      assert {:error, :invalid_actor_url} =
               ActorResolver.resolve("http://remote.example/users/alice")
    end
  end

  describe "resolve/1 signed GET fallback" do
    test "falls back to signed GET when remote returns 401" do
      Setup.seed_roles_and_permissions()
      KeyStore.ensure_site_keypair()

      {public_pem, _private_pem} = KeyStore.generate_keypair()

      actor_json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/auth-required",
          "type" => "Person",
          "preferredUsername" => "auth-required",
          "inbox" => "https://remote.example/users/auth-required/inbox",
          "publicKey" => %{
            "id" => "https://remote.example/users/auth-required#main-key",
            "publicKeyPem" => public_pem
          }
        })

      Req.Test.stub(HTTPClient, fn conn ->
        if Plug.Conn.get_req_header(conn, "signature") != [] do
          # Signed request — return success
          Plug.Conn.send_resp(conn, 200, actor_json)
        else
          # Unsigned request — reject with 401
          Plug.Conn.send_resp(conn, 401, "Unauthorized")
        end
      end)

      assert {:ok, actor} =
               ActorResolver.resolve("https://remote.example/users/auth-required")

      assert actor.ap_id == "https://remote.example/users/auth-required"
      assert actor.username == "auth-required"
      assert actor.domain == "remote.example"
      assert actor.public_key_pem == public_pem

      # Verify it's cached in DB
      assert Repo.get_by(RemoteActor, ap_id: "https://remote.example/users/auth-required")
    end

    test "returns error when signed GET also fails" do
      Setup.seed_roles_and_permissions()
      KeyStore.ensure_site_keypair()

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 401, "Unauthorized")
      end)

      assert {:error, {:http_error, 401, _}} =
               ActorResolver.resolve("https://remote.example/users/always-401")
    end

    test "returns error when site private key is missing" do
      # Set only the public key so ensure_site_keypair thinks keys exist,
      # but decrypt_site_private_key fails (no private key setting)
      Setup.set_setting("ap_site_public_key", "fake-public-key")

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 401, "Unauthorized")
      end)

      assert {:error, :no_site_key} =
               ActorResolver.resolve("https://remote.example/users/no-keys")
    end
  end

  describe "resolve_by_key_id/1 is the unauthenticated fetch, and is bounded" do
    # The inbox reads `keyId` before any signature can be checked, so an
    # unknown key is a request this instance sends on a stranger's say-so.
    setup do
      BaudrateWeb.RateLimiter.Sandbox.set_global_response({:allow, 1})
      :ok
    end

    test "a keyId that failed recently is not fetched again" do
      {:ok, agent} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(HTTPClient, fn conn ->
        Agent.update(agent, &(&1 + 1))
        Plug.Conn.send_resp(conn, 500, "")
      end)

      key_id = "https://flaky.example/users/x-#{System.unique_integer([:positive])}#main-key"

      assert {:error, {:http_error, 500, _}} = ActorResolver.resolve_by_key_id(key_id)
      assert {:error, :actor_fetch_failed_recently} = ActorResolver.resolve_by_key_id(key_id)
      assert Agent.get(agent, & &1) == 1
    end

    test "fetches are bounded per target host" do
      Req.Test.stub(HTTPClient, fn _conn -> flunk("must not fetch a limited host") end)

      BaudrateWeb.RateLimiter.Sandbox.set_fun(fn bucket, _scale, _limit ->
        if String.starts_with?(bucket, "actor_fetch:target.example"),
          do: {:deny, 60},
          else: {:allow, 1}
      end)

      assert {:error, :rate_limited} =
               ActorResolver.resolve_by_key_id("https://target.example/users/anyone#main-key")

      # A URI a peer names, in a relayed activity or a Move's target.
      assert {:error, :rate_limited} =
               ActorResolver.resolve_bounded("https://target.example/users/anyone")

      assert {:error, :rate_limited} =
               ActorResolver.refresh_bounded("https://target.example/users/anyone")

      # ...and both callers ask the bounded functions.
      origin =
        Repo.insert!(%RemoteActor{
          ap_id: "https://origin.example/users/mover",
          username: "mover",
          domain: "origin.example",
          public_key_pem: "x",
          inbox: "https://origin.example/inbox",
          actor_type: "Group",
          fetched_at: DateTime.utc_now(:second)
        })

      target = "https://target.example/users/anyone"
      assert :ok = Baudrate.AccountMigration.handle_inbound_move(origin, target)

      relayed = %{
        "id" => "https://origin.example/announce/1",
        "type" => "Announce",
        "actor" => origin.ap_id,
        "object" => %{
          "id" => "https://target.example/activities/1",
          "type" => "Like",
          "actor" => target,
          "object" => "https://target.example/notes/1"
        }
      }

      assert :ok = Baudrate.Federation.InboxHandler.handle(relayed, origin, :shared)
    end

    test "a stale actor is a fetch like any other: once, then not again" do
      {:ok, agent} = Agent.start_link(fn -> 0 end)
      {public_pem, _} = KeyStore.generate_keypair()
      ap_id = "https://gone.example/users/stale-#{System.unique_integer([:positive])}"

      Repo.insert!(%RemoteActor{
        ap_id: ap_id,
        username: "stale",
        domain: "gone.example",
        public_key_pem: public_pem,
        inbox: ap_id <> "/inbox",
        actor_type: "Person",
        fetched_at: ~U[2020-01-01 00:00:00Z]
      })

      Req.Test.stub(HTTPClient, fn conn ->
        Agent.update(agent, &(&1 + 1))
        Plug.Conn.send_resp(conn, 500, "")
      end)

      assert {:error, {:http_error, 500, _}} =
               ActorResolver.resolve_by_key_id(ap_id <> "#main-key")

      assert {:error, :actor_fetch_failed_recently} =
               ActorResolver.resolve_by_key_id(ap_id <> "#main-key")

      assert Agent.get(agent, & &1) == 1
    end

    test "a cached actor costs no fetch and no bucket" do
      {public_pem, _} = KeyStore.generate_keypair()

      Repo.insert!(%RemoteActor{
        ap_id: "https://remote.example/users/known",
        username: "known",
        domain: "remote.example",
        public_key_pem: public_pem,
        inbox: "https://remote.example/users/known/inbox",
        actor_type: "Person",
        fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

      BaudrateWeb.RateLimiter.Sandbox.set_fun(fn _b, _s, _l -> flunk("no bucket for a hit") end)
      Req.Test.stub(HTTPClient, fn _conn -> flunk("no fetch for a hit") end)

      assert {:ok, %RemoteActor{username: "known"}} =
               ActorResolver.resolve_by_key_id("https://remote.example/users/known#main-key")
    end
  end

  test "over-long addresses are dropped and long ones kept; the actor is stored" do
    {public_pem, _} = KeyStore.generate_keypair()
    id = "https://remote.example/users/long-#{System.unique_integer([:positive])}"
    long = "https://remote.example/" <> String.duplicate("a", 400)

    Req.Test.stub(HTTPClient, fn conn ->
      Plug.Conn.send_resp(
        conn,
        200,
        Jason.encode!(%{
          "id" => id,
          "type" => "Person",
          "preferredUsername" => "long",
          "inbox" => id <> "/inbox",
          "url" => long <> String.duplicate("b", 3000),
          "movedTo" => long,
          "alsoKnownAs" => [long, String.duplicate("c", 3000), 1],
          "publicKey" => %{"id" => id <> "#main-key", "owner" => id, "publicKeyPem" => public_pem}
        })
      )
    end)

    assert {:ok, %RemoteActor{url: nil, moved_to_ap_id: ^long, also_known_as: [^long]}} =
             ActorResolver.resolve(id)
  end

  describe "actor id / fetch-origin binding (anti-forgery)" do
    test "rejects a document whose id is on a different host than the fetched URL" do
      {attacker_pem, _} = KeyStore.generate_keypair()

      # Document served from attacker.example but claiming a victim id elsewhere,
      # carrying the attacker's public key (key-confusion / actor-forgery attempt).
      forged_json =
        Jason.encode!(%{
          "id" => "https://victim.example/users/victim",
          "type" => "Person",
          "preferredUsername" => "victim",
          "inbox" => "https://victim.example/users/victim/inbox",
          "publicKey" => %{
            "id" => "https://attacker.example/users/x#main-key",
            "publicKeyPem" => attacker_pem
          }
        })

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 200, forged_json)
      end)

      assert {:error, :actor_id_origin_mismatch} =
               ActorResolver.resolve("https://attacker.example/users/x")
    end

    test "does not poison an existing victim actor's cached key" do
      {victim_pem, _} = KeyStore.generate_keypair()
      {attacker_pem, _} = KeyStore.generate_keypair()

      {:ok, _victim} =
        %RemoteActor{}
        |> RemoteActor.changeset(%{
          ap_id: "https://victim.example/users/victim",
          username: "victim",
          domain: "victim.example",
          public_key_pem: victim_pem,
          inbox: "https://victim.example/users/victim/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()

      forged_json =
        Jason.encode!(%{
          "id" => "https://victim.example/users/victim",
          "type" => "Person",
          "preferredUsername" => "victim",
          "inbox" => "https://victim.example/users/victim/inbox",
          "publicKey" => %{"publicKeyPem" => attacker_pem}
        })

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 200, forged_json)
      end)

      assert {:error, :actor_id_origin_mismatch} =
               ActorResolver.resolve_by_key_id("https://attacker.example/users/x#main-key")

      # The genuine victim row is untouched — its key was not overwritten.
      reloaded = Repo.get_by(RemoteActor, ap_id: "https://victim.example/users/victim")
      assert reloaded.public_key_pem == victim_pem
    end

    test "rejects a document whose id is another path on the fetched host" do
      # Anyone who can place a file on the victim's origin (an upload path, a
      # static directory) could otherwise mint the victim's key.
      {attacker_pem, _} = KeyStore.generate_keypair()

      forged_json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/victim",
          "type" => "Person",
          "preferredUsername" => "victim",
          "inbox" => "https://remote.example/users/victim/inbox",
          "publicKey" => %{"publicKeyPem" => attacker_pem}
        })

      Req.Test.stub(HTTPClient, fn conn -> Plug.Conn.send_resp(conn, 200, forged_json) end)

      assert {:error, :actor_id_origin_mismatch} =
               ActorResolver.resolve_by_key_id(
                 "https://remote.example/media/upload.json#main-key"
               )

      refute Repo.get_by(RemoteActor, ap_id: "https://remote.example/users/victim")
    end

    test "rejects a document served after a redirect to another host" do
      # An open redirect on the victim's host: the id matches the URL asked
      # for, but the body came from somewhere else.
      {attacker_pem, _} = KeyStore.generate_keypair()

      forged_json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/hopped",
          "type" => "Person",
          "preferredUsername" => "hopped",
          "inbox" => "https://remote.example/users/hopped/inbox",
          "publicKey" => %{"publicKeyPem" => attacker_pem}
        })

      Req.Test.stub(HTTPClient, fn conn ->
        case Plug.Conn.get_req_header(conn, "host") do
          ["remote.example"] ->
            conn
            |> Plug.Conn.put_resp_header("location", "https://attacker.example/doc")
            |> Plug.Conn.send_resp(302, "")

          _ ->
            Plug.Conn.send_resp(conn, 200, forged_json)
        end
      end)

      assert {:error, :actor_id_origin_mismatch} =
               ActorResolver.resolve("https://remote.example/users/hopped")

      refute Repo.get_by(RemoteActor, ap_id: "https://remote.example/users/hopped")
    end

    test "rejects a key whose owner is another actor" do
      {pem, _} = KeyStore.generate_keypair()

      json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/lender",
          "type" => "Person",
          "preferredUsername" => "lender",
          "inbox" => "https://remote.example/users/lender/inbox",
          "publicKey" => %{
            "id" => "https://remote.example/users/lender#main-key",
            "owner" => "https://remote.example/users/someone-else",
            "publicKeyPem" => pem
          }
        })

      Req.Test.stub(HTTPClient, fn conn -> Plug.Conn.send_resp(conn, 200, json) end)

      assert {:error, :key_owner_mismatch} =
               ActorResolver.resolve("https://remote.example/users/lender")
    end

    test "accepts a same-host id (normal path) and stores alsoKnownAs" do
      {public_pem, _} = KeyStore.generate_keypair()

      actor_json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/aka",
          "type" => "Person",
          "preferredUsername" => "aka",
          "inbox" => "https://remote.example/users/aka/inbox",
          "alsoKnownAs" => ["https://old.example/users/aka"],
          "publicKey" => %{"publicKeyPem" => public_pem}
        })

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 200, actor_json)
      end)

      assert {:ok, actor} = ActorResolver.resolve("https://remote.example/users/aka")
      assert actor.also_known_as == ["https://old.example/users/aka"]
    end
  end

  describe "public key strength at ingest" do
    test "refuses to cache an actor advertising a 512-bit key" do
      rsa = :public_key.generate_key({:rsa, 512, 65_537})
      {:RSAPrivateKey, :"two-prime", n, e, _, _, _, _, _, _, _} = rsa

      weak_pem =
        :public_key.pem_encode([
          :public_key.pem_entry_encode(:SubjectPublicKeyInfo, {:RSAPublicKey, n, e})
        ])

      actor_json =
        Jason.encode!(%{
          "id" => "https://remote.example/users/weak",
          "type" => "Person",
          "preferredUsername" => "weak",
          "inbox" => "https://remote.example/users/weak/inbox",
          "publicKey" => %{"publicKeyPem" => weak_pem}
        })

      Req.Test.stub(HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 200, actor_json)
      end)

      assert {:error, :public_key_too_weak} =
               ActorResolver.resolve("https://remote.example/users/weak")

      # The weak key must never reach the cache — otherwise every later
      # signature verification pays the cost of rejecting it.
      refute Repo.get_by(RemoteActor, ap_id: "https://remote.example/users/weak")
    end
  end
end
