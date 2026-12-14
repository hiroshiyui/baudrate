defmodule BaudrateWeb.ReauthKeyHookTest do
  @moduledoc """
  Step-up forms answered with a security key or passkey (ADR 0093): the
  shared `ReauthKeyHook` events, and each form that offers the key.
  """

  use BaudrateWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Baudrate.Auth
  alias Baudrate.Repo
  alias Baudrate.Setup.Setting
  alias Baudrate.WebAuthnKeys

  @password "Password123!x"
  @new_password "N3w-Passw0rd!long"

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    user = setup_user("user")
    key = WebAuthnKeys.enroll(user)
    {:ok, conn: log_in_user(conn, user), user: user, key: key}
  end

  defp change_password(lv) do
    lv
    |> form("#password-change-form",
      password_change: %{
        current_password: @password,
        password: @new_password,
        password_confirmation: @new_password
      }
    )
    |> render_submit()
  end

  describe "password change" do
    test "a key-only account changes its password with the key", %{conn: conn, key: key} do
      {:ok, lv, _html} = live(conn, "/profile/password")
      assert has_element?(lv, "#password-change-reauth-key")

      WebAuthnKeys.press(lv, key, "password-change-reauth-key")
      assert {:error, {:live_redirect, %{to: "/profile/security"}}} = change_password(lv)
    end

    test "without the key the password alone is refused", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, "/profile/password")
      change_password(lv)

      assert Auth.verify_password(Repo.reload!(user), @password)
    end

    test "a pressed key answers one attempt only", %{conn: conn, key: key, user: user} do
      {:ok, lv, _html} = live(conn, "/profile/password")
      WebAuthnKeys.press(lv, key, "password-change-reauth-key")

      lv
      |> form("#password-change-form",
        password_change: %{
          current_password: "not the password",
          password: @new_password,
          password_confirmation: @new_password
        }
      )
      |> render_submit()

      refute has_element?(lv, "#password-change-reauth-key-button", "Security key confirmed")
      change_password(lv)
      assert Auth.verify_password(Repo.reload!(user), @password)
    end
  end

  describe "the shared events" do
    test "an assertion without a challenge this socket issued is not held", %{conn: conn} do
      {:ok, lv, _html} = live(conn, "/profile/password")

      render_hook(lv, "reauth_webauthn_assertion", %{
        "credential_id" => "AA",
        "authenticator_data" => "AA",
        "client_data_json" => "AA",
        "signature" => "AA"
      })

      refute has_element?(lv, "#password-change-reauth-key-button", "Security key confirmed")
    end

    test "a pressed key is shown as confirmed and announced", %{conn: conn, key: key} do
      {:ok, lv, _html} = live(conn, "/profile/password")
      WebAuthnKeys.press(lv, key, "password-change-reauth-key")

      assert has_element?(lv, "#password-change-reauth-key-button", "Security key confirmed")
      assert has_element?(lv, "#password-change-reauth-key-status[role=status]")
      # The password comes earlier in the form; focus goes back to it.
      assert_push_event(lv, "focus", %{id: "password_change_current_password"})
    end

    test "a cancelled key press flashes and holds nothing", %{conn: conn} do
      {:ok, lv, _html} = live(conn, "/profile/password")
      render_click(lv, "reauth_webauthn_begin", %{"target" => "password-change-reauth-key"})
      html = render_hook(lv, "reauth_webauthn_error", %{"reason" => "NotAllowedError"})

      assert html =~ "cancelled or timed out"
    end

    test "an account without keys is offered nothing and asked for nothing", %{conn: conn} do
      other = setup_user("user")
      {:ok, lv, _html} = conn |> log_in_user(other) |> live("/profile/password")

      refute has_element?(lv, "#password-change-reauth-key")
      render_click(lv, "reauth_webauthn_begin", %{"target" => "password-change-reauth-key"})
      refute_push_event(lv, "reauth_webauthn_options", %{})
    end
  end

  test "TOTP enrolment on a key-only account needs the key", %{conn: conn, key: key} do
    {:ok, lv, _html} = live(conn, "/profile/totp-reset")
    assert has_element?(lv, "#totp-reset-reauth-key")

    lv |> form("#totp-reset-live-form", totp_reset: %{password: @password}) |> render_submit()
    assert render(lv) =~ "Invalid credentials"

    WebAuthnKeys.press(lv, key, "totp-reset-reauth-key")
    lv |> form("#totp-reset-live-form", totp_reset: %{password: @password}) |> render_submit()
    assert has_element?(lv, "#totp-reset-form[phx-trigger-action]")
  end

  test "account deletion on a key-only account needs the key", %{
    conn: conn,
    key: key,
    user: user
  } do
    {:ok, lv, _html} = live(conn, "/profile/account")
    assert has_element?(lv, "#account-deletion-reauth-key")

    WebAuthnKeys.press(lv, key, "account-deletion-reauth-key")
    lv |> form("#account-deletion-form", deletion: %{password: @password}) |> render_submit()

    assert Baudrate.AccountDeletion.open(user.id)
  end

  describe "admin sudo mode" do
    test "an admin with only a key reaches /admin/verify and is offered only the key", %{
      conn: conn
    } do
      admin = setup_user("admin")
      WebAuthnKeys.enroll(admin)
      conn = log_in_user(conn, admin)

      assert {:error, {:redirect, %{to: "/admin/verify" <> _}}} = live(conn, "/admin/settings")

      {:ok, lv, _html} = live(conn, "/admin/verify")
      assert has_element?(lv, "#admin-totp-verify-webauthn-button[autofocus]")
      refute has_element?(lv, "#admin-totp-code-form")
    end

    test "an admin with no second factor is sent to set one up", %{conn: conn} do
      admin = setup_user("admin")
      conn = log_in_user(conn, admin)

      assert {:error, {:redirect, %{to: "/profile/security", flash: flash}}} =
               live(conn, "/admin/settings")

      assert flash["error"] =~ "second factor"
    end
  end
end
