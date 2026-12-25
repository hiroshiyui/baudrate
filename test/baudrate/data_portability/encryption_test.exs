defmodule Baudrate.DataPortability.EncryptionTest do
  @moduledoc """
  Encrypted data exports (ADR 0103). The keys in `test/support/fixtures/pgp` are
  public blocks whose secret halves were thrown away. That an archive opens again
  is shown here with `gpg` where it is installed, and by the crate's own tests
  everywhere.
  """
  use Baudrate.DataCase, async: true

  import Ecto.Query

  alias Baudrate.{Auth, DataPortability, PGPKeys, Repo}
  alias Baudrate.Auth.RecoveryContact
  alias Baudrate.DataPortability.{Archive, Encryption, ExportRequest}
  alias Baudrate.Setup.User

  @password "Password123!x"

  setup do
    role = Repo.one!(from(r in Baudrate.Setup.Role, where: r.name == "user"))

    {:ok, user} =
      %User{}
      |> User.registration_changeset(%{
        "username" => "enc_#{System.unique_integer([:positive])}",
        "password" => @password,
        "password_confirmation" => @password,
        "role_id" => role.id
      })
      |> Repo.insert()

    secret = Auth.generate_totp_secret()
    {:ok, _} = Auth.enable_totp(user, secret)
    old = DateTime.add(DateTime.utc_now(:second), -8 * 86_400)
    Repo.update_all(from(u in User, where: u.id == ^user.id), set: [totp_enabled_at: old])

    %{user: Repo.reload!(user), secret: secret}
  end

  defp request(user, secret, opts \\ []) do
    result =
      DataPortability.request_export(
        user,
        %{password: @password, code: totp_code(secret)},
        [ip_address: "203.0.113.9"] ++ opts
      )

    forget_totp_use(user)
    result
  end

  defp notice(user) do
    Repo.one!(
      from(n in Baudrate.Notification.Notification,
        where: n.user_id == ^user.id and n.type == "data_export_requested",
        select: n.data
      )
    )
  end

  test "an export is encrypted to the verified key, and only that file is left",
       %{user: user, secret: secret} do
    PGPKeys.contact!(user, PGPKeys.fixture("good"))

    assert {:ok, %ExportRequest{encrypted: true} = request} = request(user, secret)
    assert %{"encryption" => "on"} = notice(user)

    assert {:ok, [encrypt_to: [_]] = options} = DataPortability.archive_options(request, user)
    assert {:ok, info} = Archive.build(user, [base_url: "https://bbs.example"] ++ options)

    assert info.extension == ".zip.pgp"
    assert File.ls!(info.dir) == [Path.basename(info.path)]
    assert File.stat!(info.path).mode |> Bitwise.band(0o777) == 0o600
    refute File.read!(info.path) =~ "profile.json"

    Archive.cleanup(info)
  end

  @tag :gpg
  test "gpg opens the archive with the member's secret key", %{user: user} do
    home = PGPKeys.keyring()
    key = PGPKeys.generate(home, "me@example.org")
    {:ok, info} = Archive.build(user, base_url: "https://bbs.example", encrypt_to: [key])

    {:ok, entries} = home |> PGPKeys.decrypt!(info.path) |> :zip.unzip([:memory])
    assert List.keymember?(entries, ~c"profile.json", 0)
    Archive.cleanup(info)
  end

  test "a pending key is never used", %{user: user, secret: secret} do
    PGPKeys.contact!(user, PGPKeys.fixture("good"), "pending")

    assert Encryption.recipients(user) == :none
    assert {:ok, %{encrypted: false}} = request(user, secret)
    assert %{"encryption" => "none"} = notice(user)
  end

  test "turning encryption off is the member's choice, and the notice says so",
       %{user: user, secret: secret} do
    PGPKeys.contact!(user, PGPKeys.fixture("good"))

    assert {:ok, %{encrypted: false}} = request(user, secret, encrypt: false)
    assert %{"encryption" => "off"} = notice(user)
  end

  test "a key removed or changed after the request stops the download",
       %{user: user, secret: secret} do
    contact = PGPKeys.contact!(user, PGPKeys.fixture("good"))
    {:ok, request} = request(user, secret)

    past = DateTime.add(DateTime.utc_now(:second), -60)
    Repo.update_all(from(r in ExportRequest, where: r.id == ^request.id), set: [ready_at: past])

    {:ok, _} =
      contact
      |> RecoveryContact.changeset(
        %{"pgp_public_key" => PGPKeys.fixture("other")},
        user
      )
      |> Repo.update()

    assert DataPortability.archive_options(request, user) == {:error, :no_verified_key}

    assert {:error, :no_verified_key} =
             DataPortability.authorize_download(
               user,
               request.id,
               %{password: @password, code: totp_code(secret)},
               ip_address: "203.0.113.9"
             )
  end

  test "keys that cannot be encrypted to are refused, with the reason",
       %{user: user, secret: secret} do
    for {armored, reason} <- [
          {PGPKeys.fixture("signing"), :cannot_encrypt},
          {PGPKeys.fixture("expired"), :expired},
          # A newer signature that only names a revoker does not lift the expiry.
          {PGPKeys.fixture("expired_with_revoker"), :expired},
          {PGPKeys.fixture("revoked"), :revoked},
          {"-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nAAAA\n-----END PGP PUBLIC KEY BLOCK-----",
           :invalid}
        ] do
      contact = PGPKeys.contact!(user, armored)
      assert Encryption.recipients(user) == {:error, reason}
      assert {:error, {:key_unusable, ^reason}} = request(user, secret)
      Repo.delete!(contact)
    end

    # One usable key is enough.
    PGPKeys.contact!(user, PGPKeys.fixture("signing"))
    good = PGPKeys.contact!(user, PGPKeys.fixture("good"))
    assert {:ok, [%{armored: armored}]} = Encryption.recipients(user)
    assert armored == good.pgp_public_key
  end
end
