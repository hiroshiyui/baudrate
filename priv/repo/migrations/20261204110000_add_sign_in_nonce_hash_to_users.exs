defmodule Baudrate.Repo.Migrations.AddSignInNonceHashToUsers do
  use Ecto.Migration

  # The `user_auth` and `totp_reset` tokens were bearer Phoenix.Tokens good
  # for any number of uses within their 60 seconds. Each now carries a nonce
  # whose hash is stored here and cleared by the conditional UPDATE that
  # redeems it, so a token works once.
  def change do
    alter table(:users) do
      add :sign_in_nonce_hash, :binary
    end
  end
end
