defmodule Baudrate.Auth.WebAuthn do
  @moduledoc """
  WebAuthn (FIDO2) credential management, registration, and authentication.

  Wraps the `wax_` library for all relying-party operations. All public
  functions are delegated through `Baudrate.Auth`.

  ## Registration flow

  1. `begin_registration/1` — generates a `Wax.Challenge`, stores it in ETS,
     and returns `{token, creation_options_json}` for the browser.
  2. Browser calls `navigator.credentials.create(options)` and POSTs the result.
  3. `finish_registration/4` — verifies attestation via `Wax.register/3` and
     returns the extracted credential attributes.
  4. `create_webauthn_credential/2` — persists the credential to the DB.

  ## Authentication flow

  1. `begin_authentication/1` — generates a challenge with `allowCredentials`
     populated from the user's enrolled keys.
  2. Browser calls `navigator.credentials.get(options)` and POSTs the result.
  3. `finish_authentication/6` — verifies the assertion via `Wax.authenticate/6`,
     checks the sign count, and updates `sign_count` + `last_used_at`.

  `verify_assertion/2` does steps 3 and the challenge lookup from one map, for
  the callers that receive the browser's response as form fields: the
  sign-in step and step-up re-authentication (ADR 0093).

  ## A key is a factor on its own (ADR 0093)

  A security key or passkey is used with the password, never instead of it.
  It answers the sign-in second-factor step by itself, so the last key of an
  account whose role requires a second factor cannot be removed while TOTP is
  off (`delete_webauthn_credential/2`).
  """

  import Ecto.Query
  require Logger

  alias Baudrate.Repo
  alias Baudrate.Auth.{WebAuthnCredential, WebAuthnChallenges}
  alias Baudrate.Setup.User

  # ---------------------------------------------------------------------------
  # CRUD
  # ---------------------------------------------------------------------------

  @doc "Lists all enrolled WebAuthn credentials for a user, ordered by enrolment date."
  @spec list_webauthn_credentials(User.t()) :: [WebAuthnCredential.t()]
  def list_webauthn_credentials(%User{} = user) do
    Repo.all(
      from c in WebAuthnCredential,
        where: c.user_id == ^user.id,
        order_by: [asc: :inserted_at, asc: :id]
    )
  end

  @doc """
  A digest of the account's enrolled credential ids, for binding state to the
  set of keys it was created under (`BaudrateWeb.HalfLogin`). Changes whenever
  a key is added or removed.
  """
  @spec credentials_fingerprint(User.t()) :: binary()
  def credentials_fingerprint(%User{} = user) do
    ids =
      Repo.all(
        from c in WebAuthnCredential,
          where: c.user_id == ^user.id,
          order_by: [asc: c.id],
          select: c.credential_id
      )

    :crypto.hash(:sha256, Enum.map_intersperse(ids, "|", &Base.url_encode64(&1, padding: false)))
  end

  @doc "Returns true if the user has at least one WebAuthn credential enrolled."
  @spec webauthn_enabled?(User.t()) :: boolean()
  def webauthn_enabled?(%User{} = user) do
    Repo.exists?(from c in WebAuthnCredential, where: c.user_id == ^user.id)
  end

  @doc """
  Persists a new WebAuthn credential for a user and sends the user a
  `security_key_added` notice.
  """
  @spec create_webauthn_credential(User.t(), map()) ::
          {:ok, WebAuthnCredential.t()} | {:error, Ecto.Changeset.t()}
  def create_webauthn_credential(%User{} = user, attrs) do
    %WebAuthnCredential{user_id: user.id}
    |> WebAuthnCredential.changeset(attrs)
    |> Repo.insert()
    |> tap(fn
      {:ok, credential} -> notify(user, "security_key_added", credential)
      _ -> :ok
    end)
  end

  @doc """
  Deletes a WebAuthn credential by ID, scoped to the owning user, and sends the
  user a `security_key_removed` notice.

  Returns `{:ok, credential}` on success, `{:error, :not_found}` if the
  credential does not exist or does not belong to the user, and
  `{:error, :last_factor}` when it is the account's only second factor and the
  role requires one (ADR 0093).
  """
  @spec delete_webauthn_credential(User.t(), integer()) ::
          {:ok, WebAuthnCredential.t()}
          | {:error, :not_found | :last_factor | Ecto.Changeset.t()}
  def delete_webauthn_credential(%User{} = user, id) do
    case Repo.get_by(WebAuthnCredential, id: id, user_id: user.id) do
      nil ->
        {:error, :not_found}

      credential ->
        if last_required_factor?(user) do
          {:error, :last_factor}
        else
          delete_credential(user, credential)
        end
    end
  end

  # The account would be left without a second factor its role requires.
  defp last_required_factor?(%User{totp_enabled: true}), do: false

  defp last_required_factor?(%User{} = user) do
    %User{role: role} = Repo.preload(user, :role)

    Baudrate.Auth.SecondFactor.totp_policy(role.name) == :required and
      Repo.aggregate(from(c in WebAuthnCredential, where: c.user_id == ^user.id), :count) <= 1
  end

  defp delete_credential(user, credential) do
    credential
    |> Repo.delete()
    |> tap(fn
      {:ok, deleted} -> notify(user, "security_key_removed", deleted)
      _ -> :ok
    end)
  end

  @doc """
  Removes every security key on an account, sending one `security_key_removed`
  notice per key.

  Used by the admin-assisted reset when the issuing admin ticked "clear second
  factors" (ADR 0058). Deliberately not reachable from any member-facing
  surface: `/profile` removes keys one at a time behind step-up, so there is no
  single click that leaves an account with one factor by accident.

  Returns the number removed.
  """
  @spec delete_all_credentials(User.t()) :: non_neg_integer()
  def delete_all_credentials(%User{} = user) do
    user
    |> list_webauthn_credentials()
    |> Enum.reduce(0, fn credential, count ->
      case Repo.delete(credential) do
        {:ok, deleted} ->
          notify(user, "security_key_removed", deleted)
          count + 1

        _ ->
          count
      end
    end)
  end

  # Account security notice (ADR 0022). The label is display-only context.
  defp notify(%User{id: user_id}, type, %WebAuthnCredential{label: label}) do
    Baudrate.Notification.Hooks.notify_account_security(user_id, type, %{
      "label" => label || ""
    })
  end

  # ---------------------------------------------------------------------------
  # Registration
  # ---------------------------------------------------------------------------

  @doc """
  Begins WebAuthn registration for an authenticated user.

  Generates a `Wax.Challenge`, stores it in ETS, and returns
  `{challenge_token, creation_options_json}`. The token is stored in a hidden
  form field and sent back to the controller with the attestation response.
  """
  @spec begin_registration(User.t()) :: {String.t(), String.t()}
  def begin_registration(%User{} = user) do
    challenge =
      Wax.new_registration_challenge(
        origin: origin(),
        rp_id: rp_id()
      )

    token = WebAuthnChallenges.put(user.id, challenge)

    options = %{
      challenge: Base.url_encode64(challenge.bytes, padding: false),
      rp: %{name: "Baudrate", id: rp_id()},
      user: %{
        id: Base.url_encode64(Integer.to_string(user.id), padding: false),
        name: user.username,
        displayName: user.username
      },
      pubKeyCredParams: [
        %{type: "public-key", alg: -7},
        %{type: "public-key", alg: -257}
      ],
      timeout: 60_000,
      attestation: "none",
      # A passkey (a discoverable credential, synced or on a phone) is welcome
      # but not required; either way it is a second factor beside the password.
      authenticatorSelection: %{
        residentKey: "preferred",
        userVerification: "preferred"
      },
      # The same authenticator twice would be one factor listed as two.
      excludeCredentials:
        Enum.map(list_webauthn_credentials(user), fn c ->
          %{type: "public-key", id: Base.url_encode64(c.credential_id, padding: false)}
        end)
    }

    {token, Jason.encode!(options)}
  end

  @doc """
  Verifies a WebAuthn attestation response and extracts credential attributes.

  Called from the controller after the browser POSTs the attestation response.
  Returns `{:ok, attrs}` where `attrs` can be passed to `create_webauthn_credential/2`.
  """
  @spec finish_registration(User.t(), String.t(), String.t(), Wax.Challenge.t()) ::
          {:ok, map()} | {:error, any()}
  def finish_registration(_user, att_obj_b64, cdj_b64, challenge) do
    with {:ok, attestation_object} <- url_decode64(att_obj_b64),
         {:ok, client_data_json} <- url_decode64(cdj_b64) do
      case Wax.register(attestation_object, client_data_json, challenge) do
        {:ok, {authenticator_data, _result}} ->
          {:ok,
           %{
             credential_id: authenticator_data.attested_credential_data.credential_id,
             public_key_cbor:
               CBOR.encode(authenticator_data.attested_credential_data.credential_public_key),
             aaguid: authenticator_data.attested_credential_data.aaguid,
             sign_count: authenticator_data.sign_count
           }}

        {:error, _} = err ->
          err
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Authentication
  # ---------------------------------------------------------------------------

  @doc """
  Begins WebAuthn authentication for a user.

  Looks up enrolled credentials, generates a challenge, and returns
  `{challenge_token, request_options_json}`.
  """
  @spec begin_authentication(User.t()) :: {String.t(), String.t()}
  def begin_authentication(%User{} = user) do
    credentials = list_webauthn_credentials(user)

    challenge =
      Wax.new_authentication_challenge(
        origin: origin(),
        rp_id: rp_id()
      )

    token = WebAuthnChallenges.put(user.id, challenge)

    options = %{
      challenge: Base.url_encode64(challenge.bytes, padding: false),
      rpId: rp_id(),
      allowCredentials:
        Enum.map(credentials, fn c ->
          %{type: "public-key", id: Base.url_encode64(c.credential_id, padding: false)}
        end),
      timeout: 60_000,
      userVerification: "preferred"
    }

    {token, Jason.encode!(options)}
  end

  @doc """
  Verifies a WebAuthn assertion response and updates the sign count.

  Returns `{:ok, credential}` on success. Rejects cloned authenticators
  (sign count not advancing), unknown credentials, and invalid signatures.
  """
  @spec finish_authentication(
          User.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          Wax.Challenge.t()
        ) ::
          {:ok, WebAuthnCredential.t()} | {:error, any()}
  def finish_authentication(%User{} = user, cid_b64, ad_b64, cdj_b64, sig_b64, challenge) do
    with {:ok, credential_id} <- url_decode64(cid_b64),
         {:ok, authenticator_data} <- url_decode64(ad_b64),
         {:ok, client_data_json} <- url_decode64(cdj_b64),
         {:ok, signature} <- url_decode64(sig_b64) do
      case Repo.get_by(WebAuthnCredential, credential_id: credential_id, user_id: user.id) do
        nil ->
          {:error, :unknown_credential}

        credential ->
          credentials = [{credential_id, decode_public_key(credential.public_key_cbor)}]

          case Wax.authenticate(
                 credential_id,
                 authenticator_data,
                 signature,
                 client_data_json,
                 challenge,
                 credentials
               ) do
            {:ok, auth_data} ->
              if sign_count_advanced?(credential.sign_count, auth_data.sign_count) do
                now = DateTime.utc_now() |> DateTime.truncate(:second)

                credential
                |> WebAuthnCredential.update_changeset(%{
                  sign_count: auth_data.sign_count,
                  last_used_at: now
                })
                |> Repo.update()
              else
                Logger.warning(
                  "auth.webauthn_clone_suspected: user_id=#{user.id} credential_id=#{Base.url_encode64(credential_id, padding: false)} stored=#{credential.sign_count} presented=#{auth_data.sign_count}"
                )

                {:error, :sign_count_regressed}
              end

            {:error, _} = err ->
              Logger.warning(
                "auth.webauthn_authenticate_failed: user_id=#{user.id} credential_id=#{Base.url_encode64(credential_id, padding: false)}"
              )

              err
          end
      end
    end
  end

  @assertion_fields ~w(challenge_token credential_id authenticator_data client_data_json signature)

  @doc """
  Verifies a browser assertion given as a map of the base64url fields
  `"credential_id"`, `"authenticator_data"`, `"client_data_json"` and
  `"signature"`, plus the `"challenge_token"` from `begin_authentication/1`.

  The challenge is single-use and bound to `user` and to authentication, so an
  assertion answers exactly one check. Returns what `finish_authentication/6`
  returns, or `{:error, :invalid_assertion}` for a malformed map and
  `{:error, :challenge_not_found}` for an unknown, spent or expired challenge.
  """
  @spec verify_assertion(User.t(), map()) :: {:ok, WebAuthnCredential.t()} | {:error, any()}
  def verify_assertion(%User{} = user, %{} = assertion) do
    [token, cid, ad, cdj, sig] = fields = Enum.map(@assertion_fields, &Map.get(assertion, &1))

    if Enum.all?(fields, &(is_binary(&1) and &1 != "")) do
      case WebAuthnChallenges.pop(token, user.id, :authentication) do
        {:ok, challenge} -> finish_authentication(user, cid, ad, cdj, sig, challenge)
        {:error, :not_found} -> {:error, :challenge_not_found}
      end
    else
      {:error, :invalid_assertion}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp rp_id, do: Application.get_env(:wax_, :rp_id, "localhost")
  defp origin, do: Application.get_env(:wax_, :origin, "https://localhost:4001")

  # Decodes a CBOR-encoded public key back to a Wax.CoseKey.t() map.
  # CBOR byte strings decode to %CBOR.Tag{tag: :bytes, value: <<...>>}; we
  # unwrap those to plain binaries so the map matches the format Wax expects.
  defp decode_public_key(cbor) do
    {:ok, decoded, _rest} = CBOR.decode(cbor)
    reduce_cbor_binaries(decoded)
  end

  defp reduce_cbor_binaries(%CBOR.Tag{tag: :bytes, value: bytes}), do: bytes

  defp reduce_cbor_binaries(%{} = map) do
    Map.new(map, fn {k, v} -> {k, reduce_cbor_binaries(v)} end)
  end

  defp reduce_cbor_binaries([_ | _] = list), do: Enum.map(list, &reduce_cbor_binaries/1)
  defp reduce_cbor_binaries(v), do: v

  @doc """
  WebAuthn signature-counter check (WebAuthn L2 §6.1.1 / §7.2 step 21).

  Returns `false` when the counter presented by the authenticator has not
  advanced past the stored one, which is the specified signal that a
  credential's private key has been cloned. `Wax.authenticate/6` returns the
  counter but leaves this comparison to the caller.

  Authenticators that do not implement a counter always report `0`; while
  both sides are `0` the check is skipped, exactly as the spec allows.
  """
  @spec sign_count_advanced?(non_neg_integer(), non_neg_integer()) :: boolean()
  def sign_count_advanced?(0, 0), do: true
  def sign_count_advanced?(stored, presented), do: presented > stored

  defp url_decode64(b64) when is_binary(b64) do
    case Base.url_decode64(b64, padding: false) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, :invalid_base64}
    end
  end
end
