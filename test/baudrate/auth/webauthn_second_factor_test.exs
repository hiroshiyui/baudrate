defmodule Baudrate.Auth.WebAuthnSecondFactorTest do
  @moduledoc """
  Gate for ADR 0093: a security key or passkey is a second factor on its own,
  with the password, at sign-in and at step-up re-authentication.
  """

  use BaudrateWeb.ConnCase

  import Ecto.Query

  alias Baudrate.Auth
  alias Baudrate.Auth.{LoginAttempt, SecondFactor}
  alias Baudrate.Repo
  alias Baudrate.WebAuthnKeys

  @password "Password123!x"
  @ip "203.0.113.9"

  defp enable_totp(user) do
    secret = NimbleTOTP.secret()
    {:ok, user} = Auth.enable_totp(user, secret)
    {user, secret}
  end

  defp webauthn_failures(user) do
    Repo.aggregate(
      from(a in LoginAttempt,
        where:
          a.username == ^String.downcase(user.username) and a.factor == "webauthn" and
            a.success == false
      ),
      :count
    )
  end

  describe "has_second_factor?/1 and login_next_step/1" do
    test "an account with neither factor has none" do
      user = setup_user("user")
      refute Auth.has_second_factor?(user)
      assert Auth.login_next_step(user) == :authenticated
    end

    test "a key alone is a second factor and sends sign-in to the verify step" do
      user = setup_user("user")
      WebAuthnKeys.enroll(user)

      assert Auth.has_second_factor?(user)
      assert Auth.login_next_step(user) == :totp_verify
    end

    test "a key satisfies the mandatory second factor of a privileged role" do
      admin = setup_user("admin")
      assert Auth.login_next_step(admin) == :totp_setup

      WebAuthnKeys.enroll(admin)
      assert Auth.login_next_step(admin) == :totp_verify
    end
  end

  describe "verify_assertion/2" do
    test "a signed assertion verifies once" do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)
      assertion = WebAuthnKeys.assertion(user, key)

      assert {:ok, _} = Auth.verify_assertion(user, assertion)
      assert {:error, :challenge_not_found} = Auth.verify_assertion(user, assertion)
    end

    test "a challenge issued to another account does not answer" do
      user = setup_user("user")
      other = setup_user("user")
      key = WebAuthnKeys.enroll(user)
      WebAuthnKeys.enroll(other)

      {token, json} = Auth.begin_authentication(other)
      %{"challenge" => challenge} = Jason.decode!(json)

      assert {:error, :challenge_not_found} =
               Auth.verify_assertion(user, WebAuthnKeys.sign(key, token, challenge))
    end

    test "another account's key does not answer" do
      user = setup_user("user")
      other = setup_user("user")
      WebAuthnKeys.enroll(user)
      other_key = WebAuthnKeys.enroll(other)

      {token, json} = Auth.begin_authentication(user)
      %{"challenge" => challenge} = Jason.decode!(json)

      assert {:error, :unknown_credential} =
               Auth.verify_assertion(user, WebAuthnKeys.sign(other_key, token, challenge))
    end

    test "a wrong origin, a registration type or a stale counter is refused" do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)

      assert {:error, _} =
               Auth.verify_assertion(
                 user,
                 WebAuthnKeys.assertion(user, key, origin: "https://evil.example")
               )

      assert {:error, _} =
               Auth.verify_assertion(
                 user,
                 WebAuthnKeys.assertion(user, key, type: "webauthn.create")
               )

      assert {:ok, _} = Auth.verify_assertion(user, WebAuthnKeys.assertion(user, key, counter: 5))

      assert {:error, :sign_count_regressed} =
               Auth.verify_assertion(user, WebAuthnKeys.assertion(user, key, counter: 5))
    end

    test "a malformed map is refused without a lookup" do
      user = setup_user("user")
      assert {:error, :invalid_assertion} = Auth.verify_assertion(user, %{})

      assert {:error, :invalid_assertion} =
               Auth.verify_assertion(user, %{"challenge_token" => 1, "signature" => ""})
    end
  end

  describe "verify_login_webauthn/3" do
    test "accepts the account's key" do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)

      assert Auth.verify_login_webauthn(user, WebAuthnKeys.assertion(user, key), @ip) == :ok
      assert webauthn_failures(user) == 0
    end

    test "a failure is recorded under the webauthn factor and feeds the throttle" do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)
      bad = %{WebAuthnKeys.assertion(user, key) | "signature" => "AAAA"}

      assert Auth.verify_login_webauthn(user, bad, @ip) == :invalid
      assert webauthn_failures(user) == 1

      for _ <- 1..10, do: Auth.verify_login_webauthn(user, bad, @ip)

      assert {:delay, _} =
               Auth.verify_login_webauthn(user, WebAuthnKeys.assertion(user, key), @ip)
    end

    test "sends no totp_login_failed notice" do
      user = setup_user("user")
      WebAuthnKeys.enroll(user)
      for _ <- 1..4, do: Auth.verify_login_webauthn(user, %{}, @ip)

      refute Repo.exists?(
               from(n in Baudrate.Notification.Notification,
                 where: n.user_id == ^user.id and n.type == "totp_login_failed"
               )
             )
    end
  end

  describe "verify_reauthentication/5" do
    test "an account with only keys must present an assertion" do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)

      assert {:error, :invalid_credentials} =
               Auth.verify_reauthentication(user, @password, "", @ip, :test)

      assert :ok =
               Auth.verify_reauthentication(
                 user,
                 @password,
                 WebAuthnKeys.assertion(user, key),
                 @ip,
                 :test
               )
    end

    test "a valid assertion with a wrong password fails and spends the challenge" do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)
      assertion = WebAuthnKeys.assertion(user, key)

      assert {:error, :invalid_credentials} =
               Auth.verify_reauthentication(user, "wrong password", assertion, @ip, :test)

      assert {:error, :invalid_credentials} =
               Auth.verify_reauthentication(user, @password, assertion, @ip, :test)
    end

    test "an account with TOTP and a key may answer with either" do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)
      {user, secret} = enable_totp(user)

      assert :ok =
               Auth.verify_reauthentication(
                 user,
                 @password,
                 WebAuthnKeys.assertion(user, key),
                 @ip,
                 :test
               )

      assert :ok =
               Auth.verify_reauthentication(
                 user,
                 @password,
                 NimbleTOTP.verification_code(secret),
                 @ip,
                 :test
               )
    end

    test "an assertion is no answer for an account without keys" do
      user = setup_user("user")
      other = setup_user("user")
      other_key = WebAuthnKeys.enroll(other)

      {token, json} = Auth.begin_authentication(user)
      %{"challenge" => challenge} = Jason.decode!(json)

      assert {:error, :invalid_credentials} =
               Auth.verify_reauthentication(
                 user,
                 @password,
                 WebAuthnKeys.sign(other_key, token, challenge),
                 @ip,
                 :test
               )
    end
  end

  describe "delete_webauthn_credential/2" do
    test "refuses the last key of a role that requires a second factor while TOTP is off" do
      moderator = setup_user("moderator")
      key = WebAuthnKeys.enroll(moderator)

      assert {:error, :last_factor} =
               Auth.delete_webauthn_credential(moderator, key.credential.id)

      assert Auth.webauthn_enabled?(moderator)
    end

    test "allows it beside a second key or TOTP" do
      admin = setup_user("admin")
      first = WebAuthnKeys.enroll(admin, "first")
      second = WebAuthnKeys.enroll(admin, "second")

      assert {:ok, _} = Auth.delete_webauthn_credential(admin, first.credential.id)

      {admin, _secret} = enable_totp(admin)
      assert {:ok, _} = Auth.delete_webauthn_credential(admin, second.credential.id)
    end

    test "a member whose role makes it optional may remove their only key" do
      user = setup_user("user")
      key = WebAuthnKeys.enroll(user)

      assert {:ok, _} = Auth.delete_webauthn_credential(user, key.credential.id)
      refute SecondFactor.has_second_factor?(user)
    end
  end

  test "credentials_fingerprint/1 changes when a key is added or removed" do
    user = setup_user("user")
    empty = Auth.credentials_fingerprint(user)
    key = WebAuthnKeys.enroll(user)
    one = Auth.credentials_fingerprint(user)

    refute one == empty
    {:ok, _} = Auth.delete_webauthn_credential(user, key.credential.id)
    assert Auth.credentials_fingerprint(user) == empty
  end

  test "registration options exclude enrolled keys and invite passkeys" do
    user = setup_user("user")
    key = WebAuthnKeys.enroll(user)
    {_token, json} = Auth.begin_registration(user)
    options = Jason.decode!(json)

    assert options["authenticatorSelection"]["residentKey"] == "preferred"

    assert options["excludeCredentials"] == [
             %{
               "type" => "public-key",
               "id" => Base.url_encode64(key.credential_id, padding: false)
             }
           ]
  end
end
