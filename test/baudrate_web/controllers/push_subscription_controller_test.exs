defmodule BaudrateWeb.PushSubscriptionControllerTest do
  use BaudrateWeb.ConnCase

  alias Baudrate.Notification.PushSubscription
  alias Baudrate.Repo
  alias Baudrate.Setup.Setting

  import Ecto.Query

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    Repo.insert!(%Setting{key: "site_name", value: "Test Forum"})

    user = setup_user("user")
    conn = log_in_user(conn, user)
    %{conn: conn, user: user}
  end

  describe "POST /api/push-subscriptions" do
    test "creates a new subscription", %{conn: conn, user: user} do
      {pub, _priv} = :crypto.generate_key(:ecdh, :prime256v1)

      params = %{
        "endpoint" => "https://push.example.com/send/test1",
        "p256dh" => Base.url_encode64(pub, padding: false),
        "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      }

      conn = post(conn, ~p"/api/push-subscriptions", params)
      assert json_response(conn, 200)["status"] == "ok"

      sub = Repo.one!(from(s in PushSubscription, where: s.user_id == ^user.id))
      assert sub.endpoint == "https://push.example.com/send/test1"
    end

    test "upserts existing subscription with same endpoint", %{conn: conn, user: user} do
      {pub1, _priv1} = :crypto.generate_key(:ecdh, :prime256v1)
      auth1 = :crypto.strong_rand_bytes(16)

      # Create initial
      {:ok, _sub} =
        %PushSubscription{}
        |> PushSubscription.changeset(%{
          endpoint: "https://push.example.com/send/upsert",
          p256dh: pub1,
          auth: auth1,
          user_id: user.id,
          user_session_id: session_id(user)
        })
        |> Repo.insert()

      # Upsert with new keys
      {pub2, _priv2} = :crypto.generate_key(:ecdh, :prime256v1)

      params = %{
        "endpoint" => "https://push.example.com/send/upsert",
        "p256dh" => Base.url_encode64(pub2, padding: false),
        "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      }

      conn = post(conn, ~p"/api/push-subscriptions", params)
      assert json_response(conn, 200)["status"] == "ok"

      # Should still be one subscription
      count = Repo.aggregate(from(s in PushSubscription, where: s.user_id == ^user.id), :count)
      assert count == 1
    end

    test "returns 401 when not authenticated" do
      # Build a fresh conn with no session auth, but init a test session
      # so the browser pipeline plugs can run (setup_completed is already seeded)
      conn =
        build_conn()
        |> Plug.Test.init_test_session(%{})

      params = %{
        "endpoint" => "https://push.example.com/send/unauth",
        "p256dh" => Base.url_encode64(:crypto.strong_rand_bytes(65), padding: false),
        "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      }

      conn = post(conn, ~p"/api/push-subscriptions", params)
      assert json_response(conn, 401)["error"] == "unauthorized"
    end

    test "returns 422 with missing fields", %{conn: conn} do
      conn = post(conn, ~p"/api/push-subscriptions", %{})
      assert json_response(conn, 422)["errors"]
    end

    test "returns 422 with wrong p256dh size (32 bytes instead of 65)", %{conn: conn} do
      params = %{
        "endpoint" => "https://push.example.com/send/bad-size",
        "p256dh" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false),
        "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      }

      conn = post(conn, ~p"/api/push-subscriptions", params)
      response = json_response(conn, 422)
      assert response["errors"]["p256dh"] == ["invalid size"]
    end

    test "returns 422 with wrong auth size (32 bytes instead of 16)", %{conn: conn} do
      {pub, _priv} = :crypto.generate_key(:ecdh, :prime256v1)

      params = %{
        "endpoint" => "https://push.example.com/send/bad-auth-size",
        "p256dh" => Base.url_encode64(pub, padding: false),
        "auth" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      }

      conn = post(conn, ~p"/api/push-subscriptions", params)
      response = json_response(conn, 422)
      assert response["errors"]["auth"] == ["invalid size"]
    end

    test "returns 422 with invalid base64url encoding", %{conn: conn} do
      params = %{
        "endpoint" => "https://push.example.com/send/bad",
        "p256dh" => "not-valid-base64url!!!",
        "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      }

      conn = post(conn, ~p"/api/push-subscriptions", params)
      assert json_response(conn, 422)
    end

    test "returns 429 when rate limited", %{conn: conn} do
      alias BaudrateWeb.RateLimiter.Sandbox

      Sandbox.set_fun(fn _bucket, _scale, _limit ->
        {:deny, 10}
      end)

      {pub, _priv} = :crypto.generate_key(:ecdh, :prime256v1)

      params = %{
        "endpoint" => "https://push.example.com/send/rate-limited",
        "p256dh" => Base.url_encode64(pub, padding: false),
        "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      }

      conn = post(conn, ~p"/api/push-subscriptions", params)
      assert json_response(conn, 429)["error"] == "Too Many Requests"
    end
  end

  describe "DELETE /api/push-subscriptions" do
    test "deletes own subscription", %{conn: conn, user: user} do
      {pub, _priv} = :crypto.generate_key(:ecdh, :prime256v1)

      {:ok, sub} =
        %PushSubscription{}
        |> PushSubscription.changeset(%{
          endpoint: "https://push.example.com/send/delete-me",
          p256dh: pub,
          auth: :crypto.strong_rand_bytes(16),
          user_id: user.id,
          user_session_id: session_id(user)
        })
        |> Repo.insert()

      conn = delete(conn, ~p"/api/push-subscriptions", %{"endpoint" => sub.endpoint})
      assert json_response(conn, 200)["status"] == "ok"

      refute Repo.get(PushSubscription, sub.id)
    end

    test "returns 404 for non-existent subscription", %{conn: conn} do
      conn =
        delete(conn, ~p"/api/push-subscriptions", %{
          "endpoint" => "https://push.example.com/nonexistent"
        })

      assert json_response(conn, 404)["error"] == "not_found"
    end

    test "cannot delete another user's subscription", %{conn: conn} do
      other_user = setup_user("user")
      {pub, _priv} = :crypto.generate_key(:ecdh, :prime256v1)

      {:ok, sub} =
        %PushSubscription{}
        |> PushSubscription.changeset(%{
          endpoint: "https://push.example.com/send/other-user",
          p256dh: pub,
          auth: :crypto.strong_rand_bytes(16),
          user_id: other_user.id,
          user_session_id: session_id(other_user)
        })
        |> Repo.insert()

      conn = delete(conn, ~p"/api/push-subscriptions", %{"endpoint" => sub.endpoint})
      assert json_response(conn, 404)["error"] == "not_found"

      # Sub should still exist
      assert Repo.get(PushSubscription, sub.id)
    end
  end

  describe "a subscription belongs to the session that made it (ADR 0099)" do
    test "signing out, or being signed out, ends it", %{conn: conn, user: user} do
      assert json_response(post(conn, ~p"/api/push-subscriptions", params("one")), 200)
      other = log_in_user(build_conn(), user)
      assert json_response(post(other, ~p"/api/push-subscriptions", params("two")), 200)

      delete(conn, ~p"/logout")
      assert endpoints(user) == ["https://push.example.com/two"]

      # A password change or an administrator's reset revokes the rest.
      Baudrate.Auth.delete_all_sessions_for_user(user.id)
      assert endpoints(user) == []
    end

    test "a session has one, however many addresses it sends", %{conn: conn, user: user} do
      for i <- 1..5 do
        assert json_response(post(conn, ~p"/api/push-subscriptions", params("n#{i}")), 200)
      end

      assert endpoints(user) == ["https://push.example.com/n5"]
    end

    test "another member's endpoint is not taken over", %{conn: conn, user: user} do
      other = setup_user("user")
      theirs = log_in_user(build_conn(), other)
      assert json_response(post(theirs, ~p"/api/push-subscriptions", params("same")), 200)
      assert json_response(post(conn, ~p"/api/push-subscriptions", params("same")), 409)
      assert {endpoints(other), endpoints(user)} == {["https://push.example.com/same"], []}
    end
  end

  test "values that are not what they should be are refused, not raised", %{conn: conn} do
    good = params("x")

    bad = [
      Map.delete(good, "endpoint"),
      %{good | "endpoint" => ["a"]},
      %{good | "endpoint" => "https://push.example.com/\0"},
      %{good | "p256dh" => Base.url_encode64(:binary.copy(<<4>>, 65), padding: false)}
    ]

    for params <- bad,
        do: assert(json_response(post(conn, ~p"/api/push-subscriptions", params), 422))

    assert json_response(delete(conn, ~p"/api/push-subscriptions", %{}), 404)

    long = Map.put(good, "user_agent", String.duplicate("u", 1_000))
    assert json_response(post(conn, ~p"/api/push-subscriptions", long), 200)
  end

  defp params(name) do
    {pub, _priv} = :crypto.generate_key(:ecdh, :prime256v1)

    %{
      "endpoint" => "https://push.example.com/#{name}",
      "p256dh" => Base.url_encode64(pub, padding: false),
      "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    }
  end

  defp endpoints(user),
    do: Repo.all(from(s in PushSubscription, where: s.user_id == ^user.id, select: s.endpoint))

  defp session_id(user) do
    {:ok, token, _} = Baudrate.Auth.create_user_session(user.id)
    Baudrate.Auth.session_id_by_token(token)
  end
end
