defmodule BaudrateWeb.SessionControllerWebAuthnLoginTest do
  @moduledoc """
  The sign-in second-factor step answered with a security key or passkey
  (ADR 0093): `POST /auth/webauthn-verify`, and the recovery code standing in
  for a key.
  """

  use BaudrateWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Baudrate.Auth
  alias Baudrate.Repo
  alias Baudrate.Setup.Setting
  alias Baudrate.WebAuthnKeys
  alias BaudrateWeb.HalfLogin

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    BaudrateWeb.RateLimit.reset_all()
    {:ok, conn: conn}
  end

  defp half_login(conn, user, extra \\ %{}) do
    Plug.Test.init_test_session(conn, Map.merge(HalfLogin.session(Repo.reload!(user)), extra))
  end

  describe "POST /auth/webauthn-verify" do
    test "a key-only account signs in with its key", %{conn: conn} do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)

      conn =
        conn
        |> half_login(user)
        |> post("/auth/webauthn-verify", WebAuthnKeys.assertion(user, key))

      assert redirected_to(conn) == "/"
      assert get_session(conn, :session_token)
      assert is_nil(get_session(conn, :user_id))
    end

    test "an admin with a key and no TOTP signs in with the key", %{conn: conn} do
      admin = setup_user("admin")
      key = WebAuthnKeys.enroll(admin)

      conn =
        conn
        |> half_login(admin)
        |> post("/auth/webauthn-verify", WebAuthnKeys.assertion(admin, key))

      assert redirected_to(conn) == "/"
      assert get_session(conn, :session_token)
    end

    test "a bad assertion is counted and sends the member back", %{conn: conn} do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)
      bad = %{WebAuthnKeys.assertion(user, key) | "signature" => "AAAA"}

      conn = conn |> half_login(user) |> post("/auth/webauthn-verify", bad)

      assert redirected_to(conn) == "/totp/verify"
      assert get_session(conn, :totp_attempts) == 1
      refute get_session(conn, :session_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Security key verification failed"
    end

    test "a replayed assertion does not sign in twice", %{conn: conn} do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)
      assertion = WebAuthnKeys.assertion(user, key)

      first = conn |> half_login(user) |> post("/auth/webauthn-verify", assertion)
      assert redirected_to(first) == "/"

      second = build_conn() |> half_login(user) |> post("/auth/webauthn-verify", assertion)
      assert redirected_to(second) == "/totp/verify"
      refute get_session(second, :session_token)
    end

    test "locks out at the attempt limit and drops the half-login", %{conn: conn} do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)

      conn =
        conn
        |> half_login(user, %{totp_attempts: 5})
        |> post("/auth/webauthn-verify", WebAuthnKeys.assertion(user, key))

      assert redirected_to(conn) == "/login"
      refute get_session(conn, :session_token)
    end

    test "without a half-login there is nothing to answer", %{conn: conn} do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)

      conn = post(conn, "/auth/webauthn-verify", WebAuthnKeys.assertion(user, key))

      assert redirected_to(conn) == "/login"
      refute get_session(conn, :session_token)
    end

    test "adding a key ends a half-login started before it", %{conn: conn} do
      user = setup_user("user")
      first = WebAuthnKeys.enroll(user)
      conn = half_login(conn, user)
      WebAuthnKeys.enroll(user, "planted")

      conn = post(conn, "/auth/webauthn-verify", WebAuthnKeys.assertion(user, first))

      assert redirected_to(conn) == "/login"
      refute get_session(conn, :session_token)
    end
  end

  describe "POST /auth/recovery-verify" do
    test "a recovery code stands in for a key on a key-only account", %{conn: conn} do
      user = setup_user("user")
      WebAuthnKeys.enroll(user)
      [code | _] = Auth.generate_recovery_codes(user)

      conn = conn |> half_login(user) |> post("/auth/recovery-verify", %{"code" => code})

      assert redirected_to(conn) == "/"
      assert get_session(conn, :session_token)
    end

    test "is still refused to an account with no second factor", %{conn: conn} do
      user = setup_user("user")
      [code | _] = Auth.generate_recovery_codes(user)

      conn = conn |> half_login(user) |> post("/auth/recovery-verify", %{"code" => code})

      assert redirected_to(conn) == "/login"
      refute get_session(conn, :session_token)
    end
  end

  describe "/totp/verify" do
    test "a key-only account is offered the key and no code field", %{conn: conn} do
      user = setup_user("user")
      WebAuthnKeys.enroll(user)

      {:ok, lv, _html} = conn |> half_login(user) |> live("/totp/verify")

      assert has_element?(lv, "#totp-verify-webauthn-button")
      refute has_element?(lv, "#totp-code-form")

      render_click(lv, "begin_webauthn", %{})
      assert_push_event(lv, "webauthn_authenticate", %{options: options})
      assert %{"allowCredentials" => [_]} = Jason.decode!(options)
    end

    test "an account with both is offered both", %{conn: conn} do
      user = setup_user("user")
      WebAuthnKeys.enroll(user)
      {:ok, _} = Auth.enable_totp(user, Auth.generate_totp_secret())

      {:ok, lv, _html} = conn |> half_login(user) |> live("/totp/verify")

      assert has_element?(lv, "#totp-code-form")
      assert has_element?(lv, "#totp-verify-webauthn-button")
    end

    test "a TOTP-only account sees no key option", %{conn: conn} do
      user = setup_user("user")
      {:ok, _} = Auth.enable_totp(user, Auth.generate_totp_secret())

      {:ok, lv, _html} = conn |> half_login(user) |> live("/totp/verify")

      assert has_element?(lv, "#totp-code-form")
      refute has_element?(lv, "#totp-verify-webauthn-section")
      render_click(lv, "begin_webauthn", %{})
      refute_push_event(lv, "webauthn_authenticate", %{})
    end
  end
end
