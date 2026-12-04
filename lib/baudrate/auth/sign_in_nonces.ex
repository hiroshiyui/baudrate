defmodule Baudrate.Auth.SignInNonces do
  @moduledoc """
  Makes the short-lived sign-in tokens single-use.

  `LoginLive`, `RegisterLive` and `TotpResetLive` hand the browser a signed
  `Phoenix.Token` (`"user_auth"`, `"totp_reset"`) that it POSTs to
  `SessionController` to start the session. The signature proves we issued
  it; nothing stopped it being redeemed again within its 60 seconds, so a copy
  (a proxy log, browser devtools) could sign in again, or replay a TOTP reset
  that signs the member out everywhere and disables the factor they had just
  enrolled.

  Each token now carries a random nonce whose hash, tagged with its purpose,
  is stored on the user row (`users.sign_in_nonce_hash`). Redeeming clears it
  in one conditional `UPDATE`, so exactly one request wins. One nonce is
  outstanding per member: issuing another (a second tab) replaces the first,
  which then fails closed and the member signs in again. The state is a
  database column, never ETS (ADR 0033).
  """

  import Ecto.Query

  alias Baudrate.Repo
  alias Baudrate.Setup.User

  @type purpose :: :user_auth | :totp_reset

  @doc "Issues a nonce for `user_id` and `purpose`, replacing any outstanding one."
  @spec issue(integer(), purpose()) :: String.t()
  def issue(user_id, purpose) when is_integer(user_id) and purpose in [:user_auth, :totp_reset] do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    from(u in User, where: u.id == ^user_id)
    |> Repo.update_all(set: [sign_in_nonce_hash: digest(purpose, nonce)])

    nonce
  end

  @doc """
  Redeems `nonce` for `user_id` and `purpose`: `:ok` exactly once, `:error`
  for anything else (wrong purpose, already used, replaced, not a string).
  """
  @spec consume(integer(), purpose(), term()) :: :ok | :error
  def consume(user_id, purpose, nonce)
      when is_integer(user_id) and purpose in [:user_auth, :totp_reset] and is_binary(nonce) do
    hash = digest(purpose, nonce)

    case from(u in User, where: u.id == ^user_id and u.sign_in_nonce_hash == ^hash)
         |> Repo.update_all(set: [sign_in_nonce_hash: nil]) do
      {1, _} -> :ok
      _ -> :error
    end
  end

  def consume(_user_id, _purpose, _nonce), do: :error

  defp digest(purpose, nonce), do: :crypto.hash(:sha256, [Atom.to_string(purpose), ":", nonce])
end
