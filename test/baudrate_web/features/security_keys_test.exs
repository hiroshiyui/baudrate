defmodule BaudrateWeb.Features.SecurityKeysTest do
  use BaudrateWeb.FeatureCase, async: false

  @moduletag :feature

  feature "an admin registers a security key and uses it for sudo verification", %{
    session: session
  } do
    {session, admin, secret} = log_in_admin_via_browser(session)
    {session, _authenticator} = add_virtual_authenticator(session)

    session
    |> visit("/profile/security")
    |> fill_in(Query.css("#security_reauth_password"), with: "Password123!x")
    |> fill_in(Query.css("#security_reauth_code"), with: totp_code(admin, secret))
    |> click(Query.css("#profile-security-reauth-submit"))
    |> click(Query.css("#profile-security-key-register"))
    |> assert_has(Query.css(".security-key", count: 1))

    session
    |> visit("/admin/settings")
    |> click(Query.css("#admin-totp-verify-webauthn-button"))
    |> assert_has(Query.css("#eua-form"))
  end

  # ADR 0093: a key is a second factor on its own, with the password.
  feature "a member with only a security key signs in and confirms with it", %{
    session: session
  } do
    user = setup_user("user")
    session = log_in_via_browser(session, user)
    {session, _authenticator} = add_virtual_authenticator(session)

    session
    |> visit("/profile/security")
    |> fill_in(Query.css("#security_reauth_password"), with: "Password123!x")
    |> click(Query.css("#profile-security-reauth-submit"))
    |> click(Query.css("#profile-security-key-register"))
    |> assert_has(Query.css(".security-key", count: 1))
    |> log_out_via_browser()

    session
    |> submit_login_form(user, "Password123!x")
    |> wait_for_path("/totp/verify")
    |> refute_has(Query.css("#totp-code-form"))
    |> click(Query.css("#totp-verify-webauthn-button"))
    |> assert_has(Query.css("h1", text: "Welcome, #{user.username}!"))

    # Step-up from the signed-in session: the key, then the password.
    session
    |> visit("/profile/security")
    |> click(Query.css("#profile-security-reauth-key-button"))
    |> assert_has(
      Query.css("#profile-security-reauth-key-button", text: "Security key confirmed")
    )
    |> fill_in(Query.css("#security_reauth_password"), with: "Password123!x")
    |> click(Query.css("#profile-security-reauth-submit"))
    |> assert_has(Query.css("#profile-security-key-register"))
  end
end
