defmodule BaudrateWeb.SessionControllerTest do
  use BaudrateWeb.ConnCase

  import Ecto.Query

  alias Baudrate.Auth
  alias Baudrate.Repo
  alias Baudrate.Setup.Setting

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    BaudrateWeb.RateLimit.reset_all()
    {:ok, conn: conn}
  end

  describe "POST /auth/session" do
    test "redirects to / for user role (no TOTP needed)", %{conn: conn} do
      user = setup_user("user")
      token = Baudrate.TestSignInTokens.user_auth(user.id)
      conn = post(conn, "/auth/session", %{"token" => token})
      assert redirected_to(conn) == "/"
      assert get_session(conn, :session_token) != nil
      assert get_session(conn, :refresh_token) != nil
      assert is_nil(get_session(conn, :user_id))

      # LiveView sockets of this session are tagged so revocation can close them.
      session_id = Auth.session_id_by_token(get_session(conn, :session_token))
      assert get_session(conn, :live_socket_id) == "user_session:#{session_id}"
    end

    test "redirects to /totp/setup for admin without TOTP", %{conn: conn} do
      user = setup_user("admin")
      token = Baudrate.TestSignInTokens.user_auth(user.id)
      conn = post(conn, "/auth/session", %{"token" => token})
      assert redirected_to(conn) == "/totp/setup"
      assert get_session(conn, :user_id) == user.id
      # Secret should be stored in session for TOTP setup
      assert get_session(conn, :totp_setup_secret) != nil
    end

    test "redirects to /totp/verify for user with TOTP enabled", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)
      token = Baudrate.TestSignInTokens.user_auth(user.id)
      conn = post(conn, "/auth/session", %{"token" => token})
      assert redirected_to(conn) == "/totp/verify"
    end

    test "rejects invalid token", %{conn: conn} do
      conn = post(conn, "/auth/session", %{"token" => "bad_token"})
      assert redirected_to(conn) == "/login"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Invalid or expired token"
    end
  end

  describe "POST /auth/totp-verify" do
    test "verifies valid TOTP code", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)
      code = totp_code(secret)

      conn =
        conn
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/totp-verify", %{"code" => code})

      assert redirected_to(conn) == "/"
      assert get_session(conn, :session_token) != nil
      assert get_session(conn, :refresh_token) != nil
      assert is_nil(get_session(conn, :user_id))
    end

    test "rejects invalid TOTP code", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)

      conn =
        conn
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/totp-verify", %{"code" => "000000"})

      assert redirected_to(conn) == "/totp/verify"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Invalid verification code"
    end

    test "locks out after max failed attempts", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)

      conn =
        conn
        |> Plug.Test.init_test_session(
          Map.put(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)), :totp_attempts, 5)
        )
        |> post("/auth/totp-verify", %{"code" => "000000"})

      assert redirected_to(conn) == "/login"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Too many failed attempts"
    end

    test "redirects to /login without session", %{conn: conn} do
      conn = post(conn, "/auth/totp-verify", %{"code" => "123456"})
      assert redirected_to(conn) == "/login"
    end

    test "a code that already signed in cannot sign in again", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)
      code = totp_code(secret)

      first =
        conn
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/totp-verify", %{"code" => code})

      assert redirected_to(first) == "/"

      replay =
        build_conn()
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/totp-verify", %{"code" => code})

      assert redirected_to(replay) == "/totp/verify"
      assert is_nil(get_session(replay, :session_token))
    end

    test "accepts the code from the previous 30-second period", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)
      code = NimbleTOTP.verification_code(secret, time: System.os_time(:second) - 30)

      conn =
        conn
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/totp-verify", %{"code" => code})

      assert redirected_to(conn) == "/"
    end

    test "records a failed code against the account and warns the owner after 3", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)
      wrong = if totp_code(secret) == "000000", do: "111111", else: "000000"

      for _ <- 1..3 do
        conn
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/totp-verify", %{"code" => wrong})
      end

      assert [%{factor: "totp", success: false} | _] =
               Repo.all(
                 from(a in Baudrate.Auth.LoginAttempt,
                   where: a.username == ^String.downcase(user.username)
                 )
               )

      assert Repo.exists?(
               from(n in Baudrate.Notification.Notification,
                 where: n.user_id == ^user.id and n.type == "totp_login_failed"
               )
             )
    end

    test "honours the per-account login throttle without consuming the code", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.insert_all(
        Baudrate.Auth.LoginAttempt,
        for(
          _ <- 1..15,
          do: %{
            username: String.downcase(user.username),
            success: false,
            factor: "totp",
            inserted_at: now
          }
        )
      )

      conn =
        conn
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/totp-verify", %{"code" => totp_code(secret)})

      assert redirected_to(conn) == "/totp/verify"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Account temporarily locked"
      assert is_nil(get_session(conn, :session_token))
      assert is_nil(Repo.reload!(user).totp_last_used_step)
    end
  end

  # Review finding (2026-11-02): `renew: true` keeps a cookie session's data,
  # so an enrolment secret left in the browser by one account's abandoned TOTP
  # setup survived into another account's sign-in, and `totp_enable/2` took
  # the user and the secret from the session independently. Someone holding
  # only a victim's password could replace the victim's second factor with
  # one they controlled, and sign in as them.
  describe "a TOTP enrolment secret is bound to the account it was issued to" do
    setup do
      attacker = setup_user("user")
      victim = setup_user("user")
      {:ok, victim} = Auth.enable_totp(victim, Auth.generate_totp_secret())
      %{attacker: attacker, victim: victim}
    end

    test "a new sign-in starts without the previous enrolment secret",
         %{conn: conn, attacker: attacker, victim: victim} do
      stale = Auth.generate_totp_secret()

      conn =
        conn
        |> Plug.Test.init_test_session(
          Map.merge(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(attacker)), %{
            totp_setup_secret: stale,
            totp_setup_user_id: attacker.id,
            admin_totp_verified_at: System.system_time(:second)
          })
        )
        |> post("/auth/session", %{
          "token" => Baudrate.TestSignInTokens.user_auth(victim.id)
        })

      assert redirected_to(conn) == "/totp/verify"
      assert get_session(conn, :user_id) == victim.id
      assert is_nil(get_session(conn, :totp_setup_secret))
      assert is_nil(get_session(conn, :totp_setup_user_id))
      assert is_nil(get_session(conn, :admin_totp_verified_at))
    end

    test "enrolling a secret issued to another account is refused",
         %{conn: conn, attacker: attacker, victim: victim} do
      stale = Auth.generate_totp_secret()
      before = Repo.reload!(victim).totp_secret

      conn =
        conn
        |> Plug.Test.init_test_session(
          Map.merge(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(victim)), %{
            totp_setup_secret: stale,
            totp_setup_user_id: attacker.id
          })
        )
        |> post("/auth/totp-enable", %{"code" => totp_code(stale)})

      assert redirected_to(conn) == "/login"
      assert Repo.reload!(victim).totp_secret == before
      assert is_nil(get_session(conn, :session_token))
    end

    test "an account that already has a second factor cannot enrol over it",
         %{conn: conn, victim: victim} do
      fresh = Auth.generate_totp_secret()
      before = Repo.reload!(victim).totp_secret

      conn =
        conn
        |> Plug.Test.init_test_session(
          Map.merge(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(victim)), %{
            totp_setup_secret: fresh,
            totp_setup_user_id: victim.id
          })
        )
        |> post("/auth/totp-enable", %{"code" => totp_code(fresh)})

      assert redirected_to(conn) == "/login"
      assert Repo.reload!(victim).totp_secret == before
      assert is_nil(get_session(conn, :session_token))
    end
  end

  # `Plug.Session.COOKIE` never expires a cookie it can decrypt, so a kept
  # copy of a half-login used to outlive any password change. Every case
  # presents a valid second factor and must still be refused.
  describe "a half-login expires and is bound to the credentials" do
    defp change_hashed_password(user) do
      Repo.update_all(
        from(u in Baudrate.Setup.User, where: u.id == ^user.id),
        set: [hashed_password: Bcrypt.hash_pwd_salt("a different password 123")]
      )
    end

    test "refuses a TOTP code after the password changed", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)
      stale = BaudrateWeb.HalfLogin.session(Repo.reload!(user))

      change_hashed_password(user)

      conn =
        conn
        |> Plug.Test.init_test_session(stale)
        |> post("/auth/totp-verify", %{"code" => totp_code(secret)})

      assert redirected_to(conn) == "/login"
      assert is_nil(get_session(conn, :session_token))
    end

    # A suspension issued between the password step and the second factor:
    # the sessions revoked at issue do not include the one about to be minted.
    test "refuses a TOTP code once the account was suspended after the password step",
         %{conn: conn} do
      user = setup_user("user")
      admin = setup_user("admin")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)
      half = BaudrateWeb.HalfLogin.session(Repo.reload!(user))

      {:ok, _} =
        Auth.issue_sanction(admin, Repo.reload!(user), "suspend",
          reason: "Spam",
          expires_at: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
        )

      conn =
        conn
        |> Plug.Test.init_test_session(half)
        |> post("/auth/totp-verify", %{"code" => totp_code(secret)})

      assert redirected_to(conn) == "/login"
      assert is_nil(get_session(conn, :session_token))
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "suspended"
    end

    test "refuses a TOTP code more than ten minutes after the password step", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)

      old =
        user
        |> Repo.reload!()
        |> BaudrateWeb.HalfLogin.session()
        |> Map.put(:half_login_at, System.system_time(:second) - 601)

      conn =
        conn
        |> Plug.Test.init_test_session(old)
        |> post("/auth/totp-verify", %{"code" => totp_code(secret)})

      assert redirected_to(conn) == "/login"
      assert is_nil(get_session(conn, :session_token))
    end

    test "refuses a session that carries only a user id", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)

      conn =
        conn
        |> Plug.Test.init_test_session(%{user_id: user.id})
        |> post("/auth/totp-verify", %{"code" => totp_code(secret)})

      assert redirected_to(conn) == "/login"
      assert is_nil(get_session(conn, :session_token))
    end

    # The enrolment attack: a half-login kept from before an admin cleared the
    # account's second factor enrols the holder's own secret.
    test "refuses enrolment after the account's second factor changed", %{conn: conn} do
      user = setup_user("user")
      attacker_secret = Auth.generate_totp_secret()

      stale =
        user
        |> Repo.reload!()
        |> BaudrateWeb.HalfLogin.session()
        |> Map.merge(%{totp_setup_secret: attacker_secret, totp_setup_user_id: user.id})

      {:ok, _} = Auth.enable_totp(Repo.reload!(user), Auth.generate_totp_secret())
      {:ok, _} = Auth.disable_totp(Repo.reload!(user))

      change_hashed_password(user)

      conn =
        conn
        |> Plug.Test.init_test_session(stale)
        |> post("/auth/totp-enable", %{"code" => totp_code(attacker_secret)})

      assert redirected_to(conn) == "/login"
      refute Auth.get_user(user.id).totp_enabled
      assert is_nil(get_session(conn, :session_token))
    end

    test "refuses a recovery code after the password changed", %{conn: conn} do
      user = setup_user("user")
      {:ok, _} = Auth.enable_totp(user, Auth.generate_totp_secret())
      [code | _] = Auth.generate_recovery_codes(Repo.reload!(user))
      stale = BaudrateWeb.HalfLogin.session(Repo.reload!(user))

      change_hashed_password(user)

      conn =
        conn
        |> Plug.Test.init_test_session(stale)
        |> post("/auth/recovery-verify", %{"code" => code})

      assert redirected_to(conn) == "/login"
      assert is_nil(get_session(conn, :session_token))
    end
  end

  describe "POST /auth/totp-enable" do
    test "enables TOTP with valid code (secret from session)", %{conn: conn} do
      user = setup_user("admin")
      secret = Auth.generate_totp_secret()
      code = totp_code(secret)

      conn =
        conn
        |> Plug.Test.init_test_session(
          Map.merge(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)), %{
            totp_setup_secret: secret,
            totp_setup_user_id: user.id
          })
        )
        |> post("/auth/totp-enable", %{"code" => code})

      assert redirected_to(conn) == "/profile/security"
      assert get_session(conn, :session_token) != nil
      assert get_session(conn, :refresh_token) != nil
      assert is_nil(get_session(conn, :user_id))
      assert is_nil(get_session(conn, :totp_setup_secret))

      updated_user = Auth.get_user(user.id)
      assert updated_user.totp_enabled == true

      # The enrolment code is used up: it cannot also sign in.
      assert is_integer(updated_user.totp_last_used_step)

      replay =
        build_conn()
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/totp-verify", %{"code" => code})

      assert redirected_to(replay) == "/totp/verify"
    end

    test "rejects invalid code during setup", %{conn: conn} do
      user = setup_user("admin")
      secret = Auth.generate_totp_secret()

      conn =
        conn
        |> Plug.Test.init_test_session(
          Map.merge(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)), %{
            totp_setup_secret: secret,
            totp_setup_user_id: user.id
          })
        )
        |> post("/auth/totp-enable", %{"code" => "000000"})

      assert redirected_to(conn) == "/totp/setup"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Invalid verification code"
    end

    test "redirects to /login without session secret", %{conn: conn} do
      user = setup_user("admin")

      conn =
        conn
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/totp-enable", %{"code" => "123456"})

      assert redirected_to(conn) == "/login"
    end

    test "locks out after max failed attempts", %{conn: conn} do
      user = setup_user("admin")
      secret = Auth.generate_totp_secret()

      conn =
        conn
        |> Plug.Test.init_test_session(
          Map.merge(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)), %{
            totp_setup_secret: secret,
            totp_setup_user_id: user.id,
            totp_attempts: 5
          })
        )
        |> post("/auth/totp-enable", %{"code" => "000000"})

      assert redirected_to(conn) == "/login"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Too many failed attempts"
    end
  end

  describe "POST /auth/totp-reset" do
    test "valid token with mode :reset disables TOTP and redirects to setup", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, user} = Auth.enable_totp(user, secret)
      assert user.totp_enabled

      token =
        Baudrate.TestSignInTokens.totp_reset(user.id, :reset)

      conn = post(conn, "/auth/totp-reset", %{"token" => token})
      assert redirected_to(conn) == "/totp/setup"
      assert get_session(conn, :totp_setup_secret) != nil
      assert get_session(conn, :user_id) == user.id

      updated_user = Auth.get_user(user.id)
      refute updated_user.totp_enabled

      # The half-login it starts is bound to the account after the reset, so
      # enrolling the new secret completes.
      secret = get_session(conn, :totp_setup_secret)

      conn =
        conn
        |> recycle()
        |> post("/auth/totp-enable", %{"code" => NimbleTOTP.verification_code(secret)})

      assert Auth.get_user(user.id).totp_enabled
      assert get_session(conn, :session_token)
    end

    test "valid token with mode :enable redirects to setup without disabling TOTP", %{conn: conn} do
      user = setup_user("user")
      refute user.totp_enabled

      token =
        Baudrate.TestSignInTokens.totp_reset(user.id, :enable)

      conn = post(conn, "/auth/totp-reset", %{"token" => token})
      assert redirected_to(conn) == "/totp/setup"
      assert get_session(conn, :totp_setup_secret) != nil

      updated_user = Auth.get_user(user.id)
      refute updated_user.totp_enabled
    end

    test "invalid/expired token redirects to /profile/security with error", %{conn: conn} do
      conn = post(conn, "/auth/totp-reset", %{"token" => "bad_token"})
      assert redirected_to(conn) == "/profile/security"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Invalid or expired token"
    end

    test "a token for a nonexistent user is refused: no nonce can be outstanding",
         %{conn: conn} do
      token =
        Phoenix.Token.sign(BaudrateWeb.Endpoint, "totp_reset", %{
          user_id: 0,
          mode: :reset,
          nonce: "guess"
        })

      conn = post(conn, "/auth/totp-reset", %{"token" => token})
      assert redirected_to(conn) == "/profile/security"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Invalid or expired token"
    end

    test "a token works once: a replay neither signs out nor disables TOTP again",
         %{conn: conn} do
      user = setup_user("user")
      token = Baudrate.TestSignInTokens.totp_reset(user.id, :reset)

      first = post(conn, "/auth/totp-reset", %{"token" => token})
      assert redirected_to(first) == "/totp/setup"

      {:ok, _} = Auth.enable_totp(Auth.get_user(user.id), Auth.generate_totp_secret())

      replay = post(build_conn(), "/auth/totp-reset", %{"token" => token})
      assert redirected_to(replay) == "/profile/security"
      assert Auth.get_user(user.id).totp_enabled
    end
  end

  describe "the sign-in token is single-use" do
    test "a replayed user_auth token starts no second sign-in", %{conn: conn} do
      user = setup_user("user")
      token = Baudrate.TestSignInTokens.user_auth(user.id)

      first = post(conn, "/auth/session", %{"token" => token})
      assert redirected_to(first) == "/"
      assert get_session(first, :session_token)

      replay = post(build_conn(), "/auth/session", %{"token" => token})
      assert redirected_to(replay) == "/login"
      assert is_nil(get_session(replay, :session_token))
    end

    test "a token without a nonce, as minted before, is refused", %{conn: conn} do
      user = setup_user("user")
      token = Phoenix.Token.sign(BaudrateWeb.Endpoint, "user_auth", user.id)

      conn = post(conn, "/auth/session", %{"token" => token})
      assert redirected_to(conn) == "/login"
      assert is_nil(get_session(conn, :session_token))
    end

    test "issuing a newer token retires the older one", %{conn: conn} do
      user = setup_user("user")
      older = Baudrate.TestSignInTokens.user_auth(user.id)
      newer = Baudrate.TestSignInTokens.user_auth(user.id)

      assert redirected_to(post(conn, "/auth/session", %{"token" => older})) == "/login"
      assert redirected_to(post(build_conn(), "/auth/session", %{"token" => newer})) == "/"
    end

    # The token is proof of the password it was minted with, not of the account.
    test "a token held back over a password change is refused", %{conn: conn} do
      user = setup_user("user")
      sign_in = Baudrate.TestSignInTokens.user_auth(user.id)

      Repo.update_all(
        from(u in Baudrate.Setup.User, where: u.id == ^user.id),
        set: [hashed_password: Bcrypt.hash_pwd_salt("Another1!pass")]
      )

      refused = post(conn, "/auth/session", %{"token" => sign_in})
      assert redirected_to(refused) == "/login"
      assert is_nil(get_session(refused, :session_token))
      assert is_nil(get_session(refused, :user_id))
    end

    test "a TOTP-reset token held back over a password change is refused", %{conn: conn} do
      user = setup_user("user")
      {:ok, _} = Auth.enable_totp(user, Auth.generate_totp_secret())
      reset = Baudrate.TestSignInTokens.totp_reset(user.id, :reset)

      Repo.update_all(
        from(u in Baudrate.Setup.User, where: u.id == ^user.id),
        set: [hashed_password: Bcrypt.hash_pwd_salt("Another1!pass")]
      )

      refused = post(conn, "/auth/totp-reset", %{"token" => reset})
      assert redirected_to(refused) == "/login"
      assert Auth.get_user(user.id).totp_enabled
    end

    test "a token without the credential stamp is refused", %{conn: conn} do
      user = setup_user("user")

      token =
        Phoenix.Token.sign(BaudrateWeb.Endpoint, "user_auth", %{
          user_id: user.id,
          nonce: Auth.issue_sign_in_nonce(user.id, :user_auth)
        })

      assert redirected_to(post(conn, "/auth/session", %{"token" => token})) == "/login"
    end

    test "a nonce issued for one purpose does not redeem the other" do
      user = setup_user("user")
      nonce = Auth.issue_sign_in_nonce(user.id, :totp_reset)

      assert :error = Auth.consume_sign_in_nonce(user.id, :user_auth, nonce)
      assert :ok = Auth.consume_sign_in_nonce(user.id, :totp_reset, nonce)
      assert :error = Auth.consume_sign_in_nonce(user.id, :totp_reset, nonce)
    end
  end

  describe "POST /auth/recovery-verify" do
    test "valid recovery code establishes session", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, user} = Auth.enable_totp(user, secret)
      [code | _] = Auth.generate_recovery_codes(user)

      conn =
        conn
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/recovery-verify", %{"code" => code})

      assert redirected_to(conn) == "/"
      assert get_session(conn, :session_token) != nil
      assert is_nil(get_session(conn, :user_id))
    end

    test "invalid recovery code shows error and increments attempts", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)
      Auth.generate_recovery_codes(user)

      conn =
        conn
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/recovery-verify", %{"code" => "wrong-code-here"})

      assert redirected_to(conn) == "/totp/recovery"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Invalid recovery code"
      assert get_session(conn, :totp_attempts) == 1
    end

    test "locks out at max attempts", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)

      conn =
        conn
        |> Plug.Test.init_test_session(
          Map.put(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)), :totp_attempts, 5)
        )
        |> post("/auth/recovery-verify", %{"code" => "any-code"})

      assert redirected_to(conn) == "/login"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Too many failed attempts"
    end

    test "a recovery code is no answer for an account without TOTP", %{conn: conn} do
      # Otherwise an account whose role requires TOTP but has not enrolled
      # could sign in past `/totp/setup` with the codes minted at registration.
      user = setup_user("user")
      [code | _] = Auth.generate_recovery_codes(user)

      conn =
        conn
        |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
        |> post("/auth/recovery-verify", %{"code" => code})

      assert redirected_to(conn) == "/login"
      assert is_nil(get_session(conn, :session_token))
    end

    test "a wrong code counts against the account, not only the cookie", %{conn: conn} do
      user = setup_user("user")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(user, secret)
      Auth.generate_recovery_codes(user)

      conn
      |> Plug.Test.init_test_session(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)))
      |> post("/auth/recovery-verify", %{"code" => "wrong-code-here"})

      assert Repo.exists?(
               from a in Baudrate.Auth.LoginAttempt,
                 where:
                   a.username == ^String.downcase(user.username) and a.factor == "totp" and
                     a.success == false
             )
    end

    test "redirects to /login without session", %{conn: conn} do
      conn = post(conn, "/auth/recovery-verify", %{"code" => "some-code"})
      assert redirected_to(conn) == "/login"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) != nil
    end
  end

  describe "POST /auth/ack-recovery-codes" do
    test "clears recovery_codes from session and redirects to /", %{conn: conn} do
      user = setup_user("user")

      conn =
        conn
        |> log_in_user(user)
        |> Plug.Test.init_test_session(%{recovery_codes: ["code1", "code2"]})
        |> post("/auth/ack-recovery-codes")

      assert redirected_to(conn) == "/"
      assert is_nil(get_session(conn, :recovery_codes))
    end
  end

  describe "POST /auth/admin-totp-verify" do
    test "valid code sets timestamp and redirects to return_to", %{conn: conn} do
      admin = setup_user("admin")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(admin, secret)
      code = totp_code(secret)

      conn =
        conn
        |> log_in_user(admin)
        |> post("/auth/admin-totp-verify", %{"code" => code, "return_to" => "/admin/users"})

      assert redirected_to(conn) == "/admin/users"
      assert is_integer(get_session(conn, :admin_totp_verified_at))
      assert is_nil(get_session(conn, :admin_totp_attempts))
    end

    test "a code that was already used cannot grant sudo mode", %{conn: conn} do
      admin = setup_user("admin")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(admin, secret)
      code = totp_code(secret)
      logged_in = log_in_user(conn, admin)

      assert logged_in
             |> post("/auth/admin-totp-verify", %{"code" => code, "return_to" => "/admin/users"})
             |> redirected_to() == "/admin/users"

      replay =
        post(logged_in, "/auth/admin-totp-verify", %{
          "code" => code,
          "return_to" => "/admin/users"
        })

      assert redirected_to(replay) =~ "/admin/verify"
      assert is_nil(get_session(replay, :admin_totp_verified_at))
    end

    test "invalid code shows error and increments attempts", %{conn: conn} do
      admin = setup_user("admin")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(admin, secret)

      conn =
        conn
        |> log_in_user(admin)
        |> post("/auth/admin-totp-verify", %{"code" => "000000", "return_to" => "/admin/users"})

      assert redirected_to(conn) =~ "/admin/verify"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Invalid verification code"
      assert get_session(conn, :admin_totp_attempts) == 1
    end

    test "lockout after 5 failures redirects to /", %{conn: conn} do
      admin = setup_user("admin")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(admin, secret)

      conn =
        conn
        |> log_in_user(admin)
        |> put_session(:admin_totp_attempts, 5)
        |> post("/auth/admin-totp-verify", %{"code" => "000000", "return_to" => "/admin/users"})

      assert redirected_to(conn) == "/"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Too many failed attempts"
      # Session is NOT dropped — user remains logged in
      assert get_session(conn, :session_token) != nil
      # Attempts counter is cleared after lockout
      assert is_nil(get_session(conn, :admin_totp_attempts))
    end

    test "per-user sudo bucket locks out even with a fresh attempts counter", %{conn: conn} do
      # The cookie counter used to be the only lockout and was deleted on
      # lockout, so a new POST started at zero again. The per-user bucket
      # must refuse the attempt regardless of what the session says.
      admin = setup_user("admin")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(admin, secret)
      code = totp_code(secret)

      BaudrateWeb.RateLimiter.Sandbox.set_fun(fn
        "admin_sudo:" <> _, _scale, _limit -> {:deny, 900_000}
        _bucket, _scale, _limit -> {:allow, 1}
      end)

      conn =
        conn
        |> log_in_user(admin)
        |> post("/auth/admin-totp-verify", %{"code" => code, "return_to" => "/admin/users"})

      # Even the CORRECT code is refused while locked out.
      assert redirected_to(conn) == "/"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Too many failed attempts"
      assert is_nil(get_session(conn, :admin_totp_verified_at))
      assert get_session(conn, :session_token) != nil
    end

    test "with the real limiter, a correct code is refused after 5 attempts", %{conn: conn} do
      BaudrateWeb.RateLimiter.Sandbox.set_fun(&BaudrateWeb.RateLimiter.Hammer.check_rate/3)
      BaudrateWeb.RateLimit.reset_all()

      admin = setup_user("admin")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(admin, secret)
      code = totp_code(secret)

      for _ <- 1..5 do
        # Each request is a fresh conn (fresh cookie): the session counter
        # never accumulates, exactly like an attacker discarding the cookie.
        c =
          build_conn()
          |> log_in_user(admin)
          |> post("/auth/admin-totp-verify", %{"code" => "000000", "return_to" => "/admin/users"})

        assert redirected_to(c) =~ "/admin/verify"
      end

      conn =
        conn
        |> log_in_user(admin)
        |> post("/auth/admin-totp-verify", %{"code" => code, "return_to" => "/admin/users"})

      assert redirected_to(conn) == "/"
      assert is_nil(get_session(conn, :admin_totp_verified_at))
    end

    test "non-admin gets access denied", %{conn: conn} do
      user = setup_user("user")

      conn =
        conn
        |> log_in_user(user)
        |> post("/auth/admin-totp-verify", %{"code" => "123456"})

      assert redirected_to(conn) == "/"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Access denied"
    end

    test "malicious return_to falls back to /admin", %{conn: conn} do
      admin = setup_user("admin")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(admin, secret)
      code = totp_code(secret)

      conn =
        conn
        |> log_in_user(admin)
        |> post("/auth/admin-totp-verify", %{
          "code" => code,
          "return_to" => "https://evil.com"
        })

      assert redirected_to(conn) == "/admin"
    end

    test "unauthenticated user redirects to login", %{conn: conn} do
      conn = post(conn, "/auth/admin-totp-verify", %{"code" => "123456"})
      assert redirected_to(conn) == "/login"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Session expired"
    end

    test "sanitizes admin return_to with null byte", %{conn: conn} do
      admin = setup_user("admin")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(admin, secret)
      code = totp_code(secret)

      conn =
        conn
        |> log_in_user(admin)
        |> post("/auth/admin-totp-verify", %{
          "code" => code,
          "return_to" => "/admin/users\0malicious"
        })

      assert redirected_to(conn) == "/admin"
    end

    test "sanitizes admin return_to with path traversal", %{conn: conn} do
      admin = setup_user("admin")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(admin, secret)
      code = totp_code(secret)

      conn =
        conn
        |> log_in_user(admin)
        |> post("/auth/admin-totp-verify", %{
          "code" => code,
          "return_to" => "/admin/../../../etc/passwd"
        })

      assert redirected_to(conn) == "/admin"
    end

    test "sanitizes admin return_to with double slashes", %{conn: conn} do
      admin = setup_user("admin")
      secret = Auth.generate_totp_secret()
      {:ok, _} = Auth.enable_totp(admin, secret)
      code = totp_code(secret)

      conn =
        conn
        |> log_in_user(admin)
        |> post("/auth/admin-totp-verify", %{
          "code" => code,
          "return_to" => "/admin//evil.com"
        })

      assert redirected_to(conn) == "/admin"
    end
  end

  describe "establish_session with :return_to" do
    test "redirects to stored return_to path after login", %{conn: conn} do
      user = setup_user("user")
      token = Baudrate.TestSignInTokens.user_auth(user.id)

      conn =
        conn
        |> Plug.Test.init_test_session(%{return_to: "/articles/new?title=Shared"})
        |> post("/auth/session", %{"token" => token})

      assert redirected_to(conn) == "/articles/new?title=Shared"
      assert is_nil(get_session(conn, :return_to))
    end

    test "ignores return_to when explicit redirect_to is provided", %{conn: conn} do
      user = setup_user("admin")
      secret = Auth.generate_totp_secret()
      code = totp_code(secret)

      conn =
        conn
        |> Plug.Test.init_test_session(
          Map.merge(BaudrateWeb.HalfLogin.session(Baudrate.Repo.reload!(user)), %{
            totp_setup_secret: secret,
            totp_setup_user_id: user.id,
            return_to: "/articles/new?title=Shared"
          })
        )
        |> post("/auth/totp-enable", %{"code" => code})

      # totp_enable passes "/profile/security" as redirect_to,
      # so return_to should be ignored
      assert redirected_to(conn) == "/profile/security"
    end

    test "sanitizes malicious return_to with double slashes", %{conn: conn} do
      user = setup_user("user")
      token = Baudrate.TestSignInTokens.user_auth(user.id)

      conn =
        conn
        |> Plug.Test.init_test_session(%{return_to: "//evil.com/steal"})
        |> post("/auth/session", %{"token" => token})

      assert redirected_to(conn) == "/"
    end

    test "sanitizes malicious return_to with path traversal", %{conn: conn} do
      user = setup_user("user")
      token = Baudrate.TestSignInTokens.user_auth(user.id)

      conn =
        conn
        |> Plug.Test.init_test_session(%{return_to: "/foo/../../../etc/passwd"})
        |> post("/auth/session", %{"token" => token})

      assert redirected_to(conn) == "/"
    end

    test "sanitizes malicious return_to with @ authority", %{conn: conn} do
      user = setup_user("user")
      token = Baudrate.TestSignInTokens.user_auth(user.id)

      conn =
        conn
        |> Plug.Test.init_test_session(%{return_to: "/redirect@evil.com"})
        |> post("/auth/session", %{"token" => token})

      assert redirected_to(conn) == "/"
    end

    test "falls back to / when return_to is nil", %{conn: conn} do
      user = setup_user("user")
      token = Baudrate.TestSignInTokens.user_auth(user.id)
      conn = post(conn, "/auth/session", %{"token" => token})
      assert redirected_to(conn) == "/"
    end
  end

  describe "DELETE /logout" do
    test "clears session and redirects to /login", %{conn: conn} do
      user = setup_user("user")

      conn =
        conn
        |> log_in_user(user)
        |> delete("/logout")

      assert redirected_to(conn) == "/login"
    end
  end
end
