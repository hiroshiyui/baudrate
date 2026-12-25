defmodule Baudrate.Notification.WebPushTest do
  use Baudrate.DataCase, async: true

  alias Baudrate.Notification.PushSubscription
  alias Baudrate.Notification.WebPush
  alias Baudrate.Notification.VAPID
  alias Baudrate.Setup.Setting

  setup do
    Baudrate.Setup.seed_roles_and_permissions()

    user = create_user("webpush")
    actor = create_user("webpush_actor")

    # Set up VAPID keys
    {public_key_b64, encrypted_private} = VAPID.generate_keypair()
    Repo.insert!(%Setting{key: "vapid_public_key", value: public_key_b64})

    Repo.insert!(%Setting{
      key: "vapid_private_key_encrypted",
      value: Base.encode64(encrypted_private)
    })

    %{user: user, actor: actor}
  end

  describe "encrypt/3" do
    test "returns a binary with aes128gcm wire format" do
      # Generate a subscriber keypair
      {subscriber_pub, _subscriber_priv} = :crypto.generate_key(:ecdh, :prime256v1)
      subscriber_auth = :crypto.strong_rand_bytes(16)

      encrypted = WebPush.encrypt("Hello, world!", subscriber_pub, subscriber_auth)

      assert is_binary(encrypted)
      # Wire format: salt(16) + rs(4) + idlen(1) + keyid(65) + ciphertext + tag(16)
      assert byte_size(encrypted) > 86

      # Verify salt is 16 bytes at the start
      <<salt::binary-16, _rest::binary>> = encrypted
      assert byte_size(salt) == 16

      # Verify record size
      <<_salt::binary-16, rs::unsigned-big-32, _rest::binary>> = encrypted
      assert rs == 4096

      # Verify server public key length
      <<_salt::binary-16, _rs::binary-4, idlen::8, _rest::binary>> = encrypted
      assert idlen == 65
    end

    test "round-trip encrypt/decrypt produces original plaintext (RFC 8291)" do
      # Generate subscriber keypair (simulates browser-side keys)
      {subscriber_pub, subscriber_priv} = :crypto.generate_key(:ecdh, :prime256v1)
      subscriber_auth = :crypto.strong_rand_bytes(16)

      plaintext = ~s({"title":"Hello","body":"RFC 8291 round-trip test"})
      encrypted = WebPush.encrypt(plaintext, subscriber_pub, subscriber_auth)

      # Decrypt: parse aes128gcm wire format
      <<salt::binary-16, _rs::unsigned-big-32, idlen::8, rest::binary>> = encrypted
      <<server_public::binary-size(^idlen), ciphertext_with_tag::binary>> = rest

      # Recompute ECDH shared secret from subscriber's private key + server's public key
      shared_secret = :crypto.compute_key(:ecdh, server_public, subscriber_priv, :prime256v1)

      # Derive IKM (RFC 8291 §3.4)
      auth_info = "WebPush: info\0" <> subscriber_pub <> server_public
      ikm = test_hkdf_sha256(subscriber_auth, shared_secret, auth_info, 32)

      # Derive CEK and nonce (RFC 8291 §3.3)
      cek = test_hkdf_sha256(salt, ikm, "Content-Encoding: aes128gcm\0", 16)
      nonce = test_hkdf_sha256(salt, ikm, "Content-Encoding: nonce\0", 12)

      # Split ciphertext and tag (AES-128-GCM tag is last 16 bytes)
      ct_len = byte_size(ciphertext_with_tag) - 16
      <<ciphertext::binary-size(^ct_len), tag::binary-16>> = ciphertext_with_tag

      # Decrypt
      padded =
        :crypto.crypto_one_time_aead(:aes_128_gcm, cek, nonce, ciphertext, <<>>, tag, false)

      assert is_binary(padded), "Decryption failed (authentication error)"

      # Remove RFC 8188 padding: content ends at delimiter byte 0x02
      # padded = plaintext <> <<2>> (from encrypt/3)
      assert :binary.last(padded) == 2
      decrypted = binary_part(padded, 0, byte_size(padded) - 1)

      assert decrypted == plaintext
    end

    test "round-trip works with various payload sizes" do
      {subscriber_pub, subscriber_priv} = :crypto.generate_key(:ecdh, :prime256v1)
      subscriber_auth = :crypto.strong_rand_bytes(16)

      for size <- [0, 1, 16, 100, 1000, 3900] do
        plaintext = :binary.copy(<<0x41>>, size)
        encrypted = WebPush.encrypt(plaintext, subscriber_pub, subscriber_auth)

        decrypted = test_decrypt(encrypted, subscriber_pub, subscriber_priv, subscriber_auth)
        assert decrypted == plaintext, "Round-trip failed for #{size}-byte payload"
      end
    end

    test "each encryption produces different output" do
      {subscriber_pub, _subscriber_priv} = :crypto.generate_key(:ecdh, :prime256v1)
      subscriber_auth = :crypto.strong_rand_bytes(16)

      encrypted1 = WebPush.encrypt("test", subscriber_pub, subscriber_auth)
      encrypted2 = WebPush.encrypt("test", subscriber_pub, subscriber_auth)

      refute encrypted1 == encrypted2
    end
  end

  describe "every subscription of a member" do
    test "a broken one does not cost the others the notice", %{user: user, actor: actor} do
      broken = create_subscription(user, "https://push.example.com/broken")

      Repo.update_all(from(s in PushSubscription, where: s.id == ^broken.id),
        set: [p256dh: :binary.copy(<<4>>, 65)]
      )

      create_subscription(user, "https://push.example.com/fine")
      test = self()

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        send(test, {:pushed, conn.request_path})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      assert :ok = WebPush.deliver_notification(create_notification(user, actor))
      assert_received {:pushed, "/fine"}
    end
  end

  describe "send_push/2" do
    test "returns :ok on successful delivery (201)", %{user: user} do
      sub = create_subscription(user)

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Req.Test.json(conn, %{"status" => "ok"})
      end)

      assert :ok = WebPush.send_push(sub, ~s({"title":"Test"}))
    end

    test "deletes subscription and returns {:error, :gone} on 410", %{user: user} do
      sub = create_subscription(user)

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 410, "Gone")
      end)

      assert {:error, :gone} = WebPush.send_push(sub, ~s({"title":"Test"}))

      # Subscription should be deleted
      refute Repo.get(PushSubscription, sub.id)
    end

    test "returns {:error, {:http_error, status}} on 500", %{user: user} do
      sub = create_subscription(user)

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Plug.Conn.send_resp(conn, 500, "Server Error")
      end)

      assert {:error, {:http_error, 500}} = WebPush.send_push(sub, ~s({"title":"Test"}))
    end
  end

  describe "deliver_notification/1" do
    test "sends to all subscriptions for the user", %{user: user, actor: actor} do
      _sub1 = create_subscription(user, "https://push.example.com/send/1")
      _sub2 = create_subscription(user, "https://push.example.com/send/2")

      notification = create_notification(user, actor)

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Req.Test.json(conn, %{"status" => "ok"})
      end)

      assert :ok = WebPush.deliver_notification(notification)
    end

    test "returns :ok when user has no subscriptions", %{user: user, actor: actor} do
      notification = create_notification(user, actor)

      assert :ok = WebPush.deliver_notification(notification)
    end
  end

  describe "build_payload/1" do
    defp payload_for(user, actor, type) do
      {:ok, notification} =
        %Baudrate.Notification.Notification{}
        |> Baudrate.Notification.Notification.changeset(%{
          type: type,
          user_id: user.id,
          actor_user_id: actor.id
        })
        |> Repo.insert()

      notification
      |> Repo.preload([:user, :actor_user, :actor_remote_actor, :article], force: true)
      |> WebPush.build_payload()
    end

    test "titles every type from the shared text, including likes and boosts of comments",
         %{user: user, actor: actor} do
      for type <- Baudrate.Notification.Notification.valid_types() do
        payload = payload_for(user, actor, type)
        text = BaudrateWeb.Helpers.notification_text(type)

        expected =
          if type in Baudrate.Notification.Notification.actor_named_types(),
            do: "#{actor.username} #{text}",
            else: text

        assert payload.title == expected, "unexpected push title for #{type}: #{payload.title}"
        refute payload.title =~ "New notification"
      end
    end

    # A fragment ("replied to your article") needs the actor in front of it; a
    # sentence ("A moderator removed your content.") must not get one — that
    # would name the moderator, or read "Someone A poll …".
    test "names the actor exactly for the types whose text is a fragment" do
      for type <- Baudrate.Notification.Notification.valid_types() do
        fragment? = BaudrateWeb.Helpers.notification_text(type) =~ ~r/^[a-z]/

        assert fragment? == type in Baudrate.Notification.Notification.actor_named_types(),
               "#{type}: update Notification.Notification's @actor_named_types"
      end
    end

    # Regression: every always-delivered type was treated as a security
    # notice, so a pending registration opened the admin's own
    # /profile/security instead of the approval queue.
    test "staff notices link to where staff act, never /profile/security",
         %{user: user, actor: actor} do
      base = BaudrateWeb.Endpoint.url()
      security = Baudrate.Notification.Notification.security_types()

      payloads =
        for type <- Baudrate.Notification.Notification.valid_types() -- security,
            into: %{},
            do: {type, payload_for(user, actor, type)}

      assert payloads["pending_registration"].url == base <> "/admin/pending-users"
      assert payloads["pending_registration"].title =~ actor.username
      assert payloads["held_post"].url == base <> "/moderation/held"
      assert payloads["bot_disabled"].url == base <> "/admin/bots"
      assert payloads["post_rejected"].url == base <> "/drafts"

      for {type, payload} <- payloads, do: refute(payload.url =~ "/profile/security", type)
    end

    # A push about a comment opens the comment, on its page, not the top of
    # the thread (6B, 6C).
    test "a notice about a comment links to the comment", %{user: user, actor: actor} do
      board =
        %Baudrate.Content.Board{}
        |> Baudrate.Content.Board.changeset(%{
          name: "Push",
          slug: "push-#{System.unique_integer([:positive])}"
        })
        |> Repo.insert!()

      {:ok, %{article: article}} =
        Baudrate.Content.create_article(
          %{
            title: "Pushed",
            body: "Body",
            slug: "pushed-#{System.unique_integer([:positive])}",
            user_id: user.id
          },
          [board.id]
        )

      {:ok, comment} =
        Baudrate.Content.create_comment(%{
          "body" => "reply",
          "article_id" => article.id,
          "user_id" => actor.id
        })

      {:ok, notification} =
        %Baudrate.Notification.Notification{}
        |> Baudrate.Notification.Notification.changeset(%{
          type: "watched_thread_reply",
          user_id: user.id,
          actor_user_id: actor.id,
          article_id: article.id,
          comment_id: comment.id
        })
        |> Repo.insert()

      payload =
        notification
        |> Repo.preload([:user, :actor_user, :actor_remote_actor, :article, :comment])
        |> WebPush.build_payload()

      assert payload.url =~ ~r|/articles/#{article.slug}#comment-#{comment.id}$|
    end

    test "renders the title in the recipient's preferred locale", %{user: user, actor: actor} do
      {:ok, user} = Baudrate.Auth.update_preferred_locales(user, ["ja_JP"])

      payload = payload_for(user, actor, "comment_boosted")

      expected =
        Gettext.with_locale(BaudrateWeb.Gettext, "ja_JP", fn ->
          BaudrateWeb.Helpers.notification_text("comment_boosted")
        end)

      assert payload.title == "#{actor.username} #{expected}"
      refute expected == "boosted your comment"
    end

    # Regression: the icon pointed at avatars/<id>.webp, but avatars are only
    # stored per size (avatars/<id>/<size>.webp), so it never loaded.
    test "uses a sized avatar path for the actor icon", %{user: user, actor: actor} do
      avatar_id = Baudrate.Avatar.generate_avatar_id()

      Repo.update_all(
        from(u in Baudrate.Setup.User, where: u.id == ^actor.id),
        set: [avatar_id: avatar_id]
      )

      payload = payload_for(user, Repo.reload!(actor), "mention")

      assert payload.icon ==
               BaudrateWeb.Endpoint.url() <> "/uploads/avatars/#{avatar_id}/120.webp"

      # A moderation notice names no moderator (ADR 0076), nor shows one's face.
      refute inspect(payload_for(user, Repo.reload!(actor), "content_removed")) =~ avatar_id
    end
  end

  describe "deliver_notification/1 with soft-deleted article" do
    test "succeeds when article is soft-deleted", %{user: user, actor: actor} do
      _sub = create_subscription(user)

      article = create_article(user)
      notification = create_notification_with_article(user, actor, article)

      # Soft-delete the article
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.update_all(
        from(a in Baudrate.Content.Article, where: a.id == ^article.id),
        set: [deleted_at: now]
      )

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Req.Test.json(conn, %{"status" => "ok"})
      end)

      # Should succeed without crashing — soft-deleted article
      # causes fallback body/url instead of showing deleted content
      assert :ok = WebPush.deliver_notification(notification)
    end
  end

  # --- Helpers ---

  defp create_user(prefix) do
    role = Repo.one!(from(r in Baudrate.Setup.Role, where: r.name == "user"))
    uid = System.unique_integer([:positive])

    {:ok, user} =
      %Baudrate.Setup.User{}
      |> Baudrate.Setup.User.registration_changeset(%{
        "username" => "#{prefix}_#{uid}",
        "password" => "Password123!x",
        "password_confirmation" => "Password123!x",
        "role_id" => role.id
      })
      |> Repo.insert()

    user
  end

  defp create_subscription(user, endpoint \\ nil) do
    endpoint = endpoint || "https://push.example.com/send/#{System.unique_integer([:positive])}"

    {subscriber_pub, _priv} = :crypto.generate_key(:ecdh, :prime256v1)

    {:ok, sub} =
      %PushSubscription{}
      |> PushSubscription.changeset(%{
        endpoint: endpoint,
        p256dh: subscriber_pub,
        auth: :crypto.strong_rand_bytes(16),
        user_id: user.id,
        user_session_id: session_id(user)
      })
      |> Repo.insert()

    sub
  end

  defp create_notification(user, actor) do
    {:ok, notification} =
      %Baudrate.Notification.Notification{}
      |> Baudrate.Notification.Notification.changeset(%{
        type: "article_liked",
        user_id: user.id,
        actor_user_id: actor.id
      })
      |> Repo.insert()

    notification
  end

  defp create_article(user) do
    uid = System.unique_integer([:positive])

    {:ok, article} =
      %Baudrate.Content.Article{}
      |> Baudrate.Content.Article.changeset(%{
        title: "Test Article #{uid}",
        body: "Article body for testing",
        slug: "test-article-#{uid}",
        user_id: user.id
      })
      |> Repo.insert()

    article
  end

  defp create_notification_with_article(user, actor, article) do
    {:ok, notification} =
      %Baudrate.Notification.Notification{}
      |> Baudrate.Notification.Notification.changeset(%{
        type: "reply_to_article",
        user_id: user.id,
        actor_user_id: actor.id,
        article_id: article.id
      })
      |> Repo.insert()

    notification
  end

  # RFC 8291 decryption for round-trip testing
  defp test_decrypt(encrypted, subscriber_pub, subscriber_priv, subscriber_auth) do
    <<salt::binary-16, _rs::unsigned-big-32, idlen::8, rest::binary>> = encrypted
    <<server_public::binary-size(^idlen), ciphertext_with_tag::binary>> = rest

    shared_secret = :crypto.compute_key(:ecdh, server_public, subscriber_priv, :prime256v1)

    auth_info = "WebPush: info\0" <> subscriber_pub <> server_public
    ikm = test_hkdf_sha256(subscriber_auth, shared_secret, auth_info, 32)

    cek = test_hkdf_sha256(salt, ikm, "Content-Encoding: aes128gcm\0", 16)
    nonce = test_hkdf_sha256(salt, ikm, "Content-Encoding: nonce\0", 12)

    ct_len = byte_size(ciphertext_with_tag) - 16
    <<ciphertext::binary-size(^ct_len), tag::binary-16>> = ciphertext_with_tag

    padded = :crypto.crypto_one_time_aead(:aes_128_gcm, cek, nonce, ciphertext, <<>>, tag, false)
    binary_part(padded, 0, byte_size(padded) - 1)
  end

  defp test_hkdf_sha256(salt, ikm, info, length) do
    prk = :crypto.mac(:hmac, :sha256, salt, ikm)
    test_hkdf_expand(prk, info, length, 1, <<>>, <<>>)
  end

  defp test_hkdf_expand(_prk, _info, length, _counter, _prev, acc)
       when byte_size(acc) >= length do
    binary_part(acc, 0, length)
  end

  defp test_hkdf_expand(prk, info, length, counter, prev, acc) do
    t = :crypto.mac(:hmac, :sha256, prk, prev <> info <> <<counter>>)
    test_hkdf_expand(prk, info, length, counter + 1, t, acc <> t)
  end

  defp session_id(user) do
    {:ok, token, _} = Baudrate.Auth.create_user_session(user.id)
    Baudrate.Auth.session_id_by_token(token)
  end
end
