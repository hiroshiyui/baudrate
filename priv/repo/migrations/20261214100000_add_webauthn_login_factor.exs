defmodule Baudrate.Repo.Migrations.AddWebauthnLoginFactor do
  use Ecto.Migration

  # ADR 0093: a security key answers the sign-in second-factor step, and its
  # failures count toward the per-account login throttle under their own name.
  def up do
    drop constraint(:login_attempts, :login_attempts_factor_check)

    create constraint(:login_attempts, :login_attempts_factor_check,
             check: "factor IN ('password', 'totp', 'reauth', 'webauthn')"
           )
  end

  def down do
    execute "UPDATE login_attempts SET factor = 'totp' WHERE factor = 'webauthn'"
    drop constraint(:login_attempts, :login_attempts_factor_check)

    create constraint(:login_attempts, :login_attempts_factor_check,
             check: "factor IN ('password', 'totp', 'reauth')"
           )
  end
end
