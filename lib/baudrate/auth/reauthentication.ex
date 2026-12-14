defmodule Baudrate.Auth.Reauthentication do
  @moduledoc """
  Step-up re-authentication for sensitive actions taken from an
  already-authenticated session, such as managing security keys or resetting
  TOTP.

  A session cookie alone must never be enough to change how an account
  authenticates. Otherwise whoever holds a stolen cookie could enrol their own
  second factor, then use it to pass admin sudo mode or any later step-up
  check (see ADR 0022). Callers re-verify the account password, plus a second
  factor when the account has one: a current TOTP code, or an assertion from
  one of its security keys or passkeys (ADR 0093). An account with both may
  give either; an account with only keys must give an assertion.

  ## Assertions

  An assertion is the map `Baudrate.Auth.WebAuthn.verify_assertion/2` takes:
  the browser's response fields plus the token of a challenge issued to this
  user for authentication. The challenge is single-use, so one key press
  answers one check. It is verified in full even when the password is wrong
  (the challenge is spent and the user presses the key again), because
  skipping it would make a wrong password answer measurably faster.

  ## Throttling

  Failed attempts are recorded in `login_attempts` under the account's
  username, so the per-account login throttle
  (`Baudrate.Auth.Sessions.check_login_throttle/1`) applies here too. It is
  enforced before any credential is checked and survives page reloads.
  Without it, a stolen session could guess the password through a
  re-authentication form and never hit the login throttle. Web-layer callers
  must also apply `BaudrateWeb.RateLimits.check_reauth/1` first.

  ## Codes are consumed

  A TOTP code accepted here is used up (`SecondFactor.verify_totp_code/3`,
  ADR 0024), so two checks within the same 30 seconds need two different
  codes. The code is consumed only when the password is also correct. A wrong
  password never burns the user's current code.

  Failures here never send the `totp_login_failed` notice: this form does not
  say which factor was wrong, and the notice would.

  ## Not accepted

  Recovery codes are deliberately not accepted. They exist to recover a lost
  device, and a leaked recovery sheet must not authorize changes to an
  account's factors.
  """

  require Logger

  alias Baudrate.Auth.{Passwords, SecondFactor, Sessions, WebAuthn}
  alias Baudrate.Setup.User

  @doc """
  Verifies `password`, and the second factor `proof` when the user has one,
  for `user`. `proof` is a TOTP code (a string) or a security-key assertion
  (a map, see the moduledoc).

  `ip_address` is recorded with failed attempts. `purpose` is an atom used only
  for logging (e.g. `:security_keys`, `:totp_reset`).

  Returns `:ok`, `{:error, :invalid_credentials}`, or
  `{:error, {:throttled, seconds_remaining}}` when the account is currently
  throttled by recent failures. A throttled call checks no credentials and
  records no attempt.
  """
  @spec verify(User.t(), String.t() | nil, String.t() | map() | nil, String.t() | nil, atom()) ::
          :ok | {:error, :invalid_credentials} | {:error, {:throttled, pos_integer()}}
  def verify(%User{} = user, password, proof, ip_address, purpose) when is_atom(purpose) do
    case Sessions.check_login_throttle(user.username) do
      {:delay, seconds} ->
        Logger.warning(
          "auth.reauth_throttled: user_id=#{user.id} purpose=#{purpose} ip=#{ip_address}"
        )

        {:error, {:throttled, seconds}}

      :ok ->
        do_verify(user, normalize(password), normalize_proof(proof), ip_address, purpose)
    end
  end

  defp do_verify(user, password, proof, ip_address, purpose) do
    # Evaluate both factors unconditionally so response timing does not reveal
    # which one was wrong.
    password_valid = Passwords.verify_password(user, password)
    factor_valid = factor_valid?(user, proof, password_valid)

    if password_valid and factor_valid do
      Logger.info("auth.reauth_success: user_id=#{user.id} purpose=#{purpose} ip=#{ip_address}")
      :ok
    else
      Sessions.record_login_attempt(user.username, ip_address, false, "reauth")

      Logger.warning(
        "auth.reauth_failure: user_id=#{user.id} purpose=#{purpose} ip=#{ip_address}"
      )

      {:error, :invalid_credentials}
    end
  end

  # An assertion answers for an account with keys. Otherwise an account with
  # TOTP enabled must present an unused code for the current or previous time
  # step (a secret that cannot be decrypted fails closed; the code is consumed
  # only when the password was right). An account with only keys must present
  # an assertion, and one with no second factor needs none.
  defp factor_valid?(user, proof, _password_valid) when is_map(proof) do
    match?({:ok, _}, WebAuthn.verify_assertion(user, proof))
  end

  defp factor_valid?(%User{totp_enabled: true} = user, code, password_valid) do
    SecondFactor.verify_totp_code(user, String.trim(code), claim: password_valid)
  end

  defp factor_valid?(%User{} = user, _code, _password_valid) do
    not WebAuthn.webauthn_enabled?(user)
  end

  defp normalize(value) when is_binary(value), do: value
  defp normalize(_), do: ""

  defp normalize_proof(%{} = assertion), do: assertion
  defp normalize_proof(code), do: normalize(code)
end
