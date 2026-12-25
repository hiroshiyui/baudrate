defmodule Baudrate.DataPortability.Encryption do
  @moduledoc """
  Which OpenPGP keys a member's data export is encrypted to (ADR 0103).

  Only a recovery contact an admin has **verified** counts (ADR 0058). A pending
  one may have been added with a stolen session, and encrypting to it would hand
  the archive to whoever added it.

  An unusable key is an error and never a reason to send the archive in the
  clear.
  """

  import Ecto.Query

  alias Baudrate.Auth.RecoveryContact
  alias Baudrate.DataPortability.PGP
  alias Baudrate.Repo
  alias Baudrate.Setup.User

  @type key :: %{armored: String.t(), fingerprint: String.t()}

  @doc """
  The keys to encrypt `user`'s archive to.

    * `{:ok, keys}` — every verified key that can be encrypted to
    * `:none` — no verified key
    * `{:error, reason}` — there are verified keys and none can be used
  """
  @spec recipients(User.t()) :: {:ok, [key(), ...]} | :none | {:error, PGP.key_error()}
  def recipients(%User{id: user_id}) do
    now = System.os_time(:second)

    from(c in RecoveryContact,
      where: c.user_id == ^user_id and c.status == "verified",
      order_by: [asc: c.id],
      select: c.pgp_public_key
    )
    |> Repo.all()
    |> Enum.map(fn armored ->
      with {:ok, fingerprint} <- PGP.check_key(armored, now),
           do: {:ok, %{armored: armored, fingerprint: fingerprint}}
    end)
    |> choose()
  end

  defp choose([]), do: :none

  defp choose([first | _] = results) do
    case for({:ok, key} <- results, do: key) do
      [] -> first
      keys -> {:ok, Enum.uniq_by(keys, & &1.fingerprint)}
    end
  end
end
