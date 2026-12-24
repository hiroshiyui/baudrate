defmodule Baudrate.TestSignInTokens do
  @moduledoc """
  Mints the single-use sign-in tokens the way `LoginLive`, `RegisterLive` and
  `TotpResetLive` do, nonce included (`Baudrate.Auth.SignInNonces`).
  """

  @doc "A `user_auth` token for `user_id`, as issued after a password check."
  def user_auth(user_id) do
    Phoenix.Token.sign(BaudrateWeb.Endpoint, "user_auth", %{
      user_id: user_id,
      stamp: stamp(user_id),
      nonce: Baudrate.Auth.issue_sign_in_nonce(user_id, :user_auth)
    })
  end

  @doc "A `totp_reset` token for `user_id` and `mode` (`:reset` or `:enable`)."
  def totp_reset(user_id, mode) do
    Phoenix.Token.sign(BaudrateWeb.Endpoint, "totp_reset", %{
      user_id: user_id,
      stamp: stamp(user_id),
      mode: mode,
      nonce: Baudrate.Auth.issue_sign_in_nonce(user_id, :totp_reset)
    })
  end

  defp stamp(user_id),
    do: BaudrateWeb.HalfLogin.stamp(Baudrate.Repo.get!(Baudrate.Setup.User, user_id))
end
