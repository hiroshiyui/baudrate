defmodule Baudrate.Federation.KeyStore do
  @moduledoc """
  Generates and manages RSA-2048 keypairs for ActivityPub actors.

  Each actor (user, board, site) gets a unique RSA-2048 keypair.
  Public keys are stored as PEM-encoded text; private keys are
  encrypted at rest using `Baudrate.Federation.KeyVault` (AES-256-GCM).

  Site-level keys are stored in the `settings` table via `Setup.set_setting/2`,
  with the encrypted private key Base64-encoded for string storage.

  This module is the only caller of `KeyVault`, so every actor private key is
  encrypted and decrypted in one place. Each key is bound to its actor
  (ADR 0038): the value stored for a user does not decrypt for a board or for
  another user.
  """

  import Ecto.Query

  alias Baudrate.Repo
  alias Baudrate.Setup
  alias Baudrate.Setup.Setting
  alias Baudrate.Federation.KeyVault

  # Arbitrary, stable: held while the site's first keypair is made.
  @site_key_lock 0x42_61_75_64_4B_65_79

  @doc """
  Generates an RSA-2048 keypair and returns `{public_pem, private_pem}`.
  """
  def generate_keypair do
    rsa_key = :public_key.generate_key({:rsa, 2048, 65_537})

    private_pem =
      :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, rsa_key)])

    # Extract public key from private key
    {:RSAPrivateKey, :"two-prime", n, e, _, _, _, _, _, _, _} = rsa_key
    public_key = {:RSAPublicKey, n, e}

    public_pem =
      :public_key.pem_encode([:public_key.pem_entry_encode(:SubjectPublicKeyInfo, public_key)])

    {public_pem, private_pem}
  end

  @doc """
  Ensures the user has an ActivityPub keypair. If `ap_public_key` is nil,
  generates a new keypair, encrypts the private key, and stores both.

  Returns `{:ok, user}` with the updated user, or `{:error, :account_deleted}`
  for a deleted account without a key: its key was cleared once its last
  deliveries were out (ADR 0072), and a new one would only be a key that every
  server holding the old one rejects.
  """
  def ensure_user_keypair(%{ap_public_key: key} = user) when is_binary(key), do: {:ok, user}

  def ensure_user_keypair(%{status: "deleted"}), do: {:error, :account_deleted}

  def ensure_user_keypair(user), do: create_once(user, &rotate_user_keypair/1)

  # Two processes can both find no key: the second would replace the one the
  # first has already published and signed with. The row is locked, and read
  # again, before a key is made. `NO KEY UPDATE` is the lock the update takes
  # anyway; the stronger one would wait for every insert that references it.
  defp create_once(%schema{id: id} = actor, create) do
    {:ok, result} =
      Repo.transaction(fn ->
        case Repo.one(from(a in schema, where: a.id == ^id, lock: "FOR NO KEY UPDATE")) do
          nil ->
            {:error, :not_found}

          %{status: "deleted"} ->
            {:error, :account_deleted}

          %{ap_public_key: key} = row when is_binary(key) ->
            {:ok, Map.merge(actor, Map.take(row, [:ap_public_key, :ap_private_key_encrypted]))}

          _row ->
            create.(actor)
        end
      end)

    result
  end

  @doc """
  Ensures the board has an ActivityPub keypair. If `ap_public_key` is nil,
  generates a new keypair, encrypts the private key, and stores both.

  Returns `{:ok, board}` with the updated board.
  """
  def ensure_board_keypair(%{ap_public_key: key} = board) when is_binary(key), do: {:ok, board}

  def ensure_board_keypair(board), do: create_once(board, &rotate_board_keypair/1)

  @doc """
  Ensures the site has an ActivityPub keypair stored in the settings table.

  Returns `{:ok, %{public_pem: public_pem}}`.
  """
  def ensure_site_keypair do
    case Setup.get_setting("ap_site_public_key") do
      nil -> create_site_keypair_once()
      public_pem -> {:ok, %{public_pem: public_pem}}
    end
  end

  # There is no row to lock yet, so the lock is a name; the setting is read
  # from the database under it, because the cache may be older.
  defp create_site_keypair_once do
    {:ok, result} =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock($1)", [@site_key_lock])

        case Repo.one(from(s in Setting, where: s.key == "ap_site_public_key", select: s.value)) do
          nil -> rotate_site_keypair()
          public_pem -> {:ok, %{public_pem: public_pem}}
        end
      end)

    Baudrate.Setup.SettingsCache.refresh()
    result
  end

  # --- Key Rotation ---

  @doc """
  Rotates the RSA keypair for a user actor.

  Generates a new keypair, encrypts the private key, and stores both.
  Returns `{:ok, user}` with the updated user.
  """
  def rotate_user_keypair(user) do
    {public_pem, private_pem} = generate_keypair()
    encrypted = KeyVault.encrypt(private_pem, user)

    user
    |> Baudrate.Setup.User.ap_key_changeset(%{
      ap_public_key: public_pem,
      ap_private_key_encrypted: encrypted
    })
    |> Repo.update()
  end

  @doc """
  Rotates the RSA keypair for a board actor.

  Generates a new keypair, encrypts the private key, and stores both.
  Returns `{:ok, board}` with the updated board.
  """
  def rotate_board_keypair(board) do
    {public_pem, private_pem} = generate_keypair()
    encrypted = KeyVault.encrypt(private_pem, board)

    board
    |> Baudrate.Content.Board.ap_key_changeset(%{
      ap_public_key: public_pem,
      ap_private_key_encrypted: encrypted
    })
    |> Repo.update()
  end

  @doc """
  Rotates the RSA keypair for the site actor.

  Generates a new keypair and stores it in the settings table.
  Returns `{:ok, %{public_pem: public_pem}}`.
  """
  def rotate_site_keypair do
    {public_pem, private_pem} = generate_keypair()
    encrypted = KeyVault.encrypt(private_pem, :site)
    encoded = Base.encode64(encrypted)

    {:ok, _} = Setup.set_setting("ap_site_public_key", public_pem)
    {:ok, _} = Setup.set_setting(KeyVault.site_setting(), encoded)
    Baudrate.Setup.SettingsCache.refresh()
    {:ok, %{public_pem: public_pem}}
  end

  @doc """
  Returns the PEM-encoded public key for a user or board.
  """
  def get_public_key_pem(%{ap_public_key: pem}) when is_binary(pem), do: pem
  def get_public_key_pem(_), do: nil

  @doc """
  Returns the site's PEM-encoded public key from settings.
  """
  def get_site_public_key_pem do
    Setup.get_setting("ap_site_public_key")
  end

  @doc """
  Decrypts and returns the PEM-encoded private key for a user or board.

  Returns `{:ok, private_pem}` or `:error`.
  """
  def decrypt_private_key(%{ap_private_key_encrypted: encrypted} = actor)
      when is_binary(encrypted) do
    KeyVault.decrypt(encrypted, actor)
  end

  def decrypt_private_key(_), do: :error

  @doc """
  Decrypts and returns the site's PEM-encoded private key from settings.

  Returns `{:ok, private_pem}` or `:error`.
  """
  def decrypt_site_private_key do
    case Setup.get_setting(KeyVault.site_setting()) do
      nil ->
        :error

      encoded ->
        case Base.decode64(encoded) do
          {:ok, encrypted} -> KeyVault.decrypt(encrypted, :site)
          :error -> :error
        end
    end
  end
end
