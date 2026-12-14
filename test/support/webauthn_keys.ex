defmodule Baudrate.WebAuthnKeys do
  @moduledoc """
  A software authenticator for tests: enrols a real P-256 key on an account
  and signs WebAuthn assertions with it exactly as a browser would return
  them, so `Wax.authenticate/6` verifies them for real.

      key = WebAuthnKeys.enroll(user)
      assertion = WebAuthnKeys.assertion(user, key)
      {:ok, _credential} = Baudrate.Auth.verify_assertion(user, assertion)

  `assertion/3` begins a real challenge through `Auth.begin_authentication/1`,
  so the result carries a live single-use `"challenge_token"`.
  """

  import ExUnit.Assertions
  require Phoenix.LiveViewTest

  alias Baudrate.Auth

  defstruct [:credential_id, :private_key, :credential]

  @doc "Enrols a fresh P-256 key on `user` and returns it."
  def enroll(user, label \\ "Test key") do
    private_key = :public_key.generate_key({:namedCurve, :secp256r1})

    {:ECPrivateKey, _version, _priv, _params, <<4, x::binary-32, y::binary-32>>, _attrs} =
      private_key

    cose = %{
      1 => 2,
      3 => -7,
      -1 => 1,
      -2 => %CBOR.Tag{tag: :bytes, value: x},
      -3 => %CBOR.Tag{tag: :bytes, value: y}
    }

    credential_id = :crypto.strong_rand_bytes(32)

    {:ok, credential} =
      Auth.create_webauthn_credential(user, %{
        credential_id: credential_id,
        public_key_cbor: CBOR.encode(cose),
        sign_count: 0,
        label: label
      })

    %__MODULE__{credential_id: credential_id, private_key: private_key, credential: credential}
  end

  @doc """
  A signed assertion map for `key`, answering a new challenge issued to
  `user`. Options: `:counter` (default 1, must advance past the stored count),
  `:origin` (default the configured one), `:type` (default `"webauthn.get"`).
  """
  def assertion(user, %__MODULE__{} = key, opts \\ []) do
    {token, options_json} = Auth.begin_authentication(user)
    %{"challenge" => challenge} = Jason.decode!(options_json)
    sign(key, token, challenge, opts)
  end

  @doc "Signs an assertion for an existing challenge (`token`, base64url `challenge`)."
  def sign(%__MODULE__{} = key, token, challenge, opts \\ []) do
    origin = Keyword.get(opts, :origin, Application.fetch_env!(:wax_, :origin))
    rp_id = Application.fetch_env!(:wax_, :rp_id)
    counter = Keyword.get(opts, :counter, 1)

    client_data_json =
      Jason.encode!(%{
        "type" => Keyword.get(opts, :type, "webauthn.get"),
        "challenge" => challenge,
        "origin" => origin
      })

    # User present (0x01) and verified (0x04).
    authenticator_data = :crypto.hash(:sha256, rp_id) <> <<0x05, counter::32>>

    signature =
      :public_key.sign(
        authenticator_data <> :crypto.hash(:sha256, client_data_json),
        :sha256,
        key.private_key
      )

    %{
      "challenge_token" => token,
      "credential_id" => b64(key.credential_id),
      "authenticator_data" => b64(authenticator_data),
      "client_data_json" => b64(client_data_json),
      "signature" => b64(signature)
    }
  end

  @doc """
  Presses `key` on a step-up form in a LiveView test, as the
  `WebAuthnAuthenticate` hook does in event mode: asks for a challenge for the
  component `target` (its id), signs it, and hands the assertion back.
  The challenge token stays in socket assigns, as it does in the browser.
  Returns the rendered HTML.
  """
  def press(view, %__MODULE__{} = key, target, opts \\ []) do
    # The real button, so the click carries its `phx-value-*` as the browser's does.
    view
    |> Phoenix.LiveViewTest.element("##{target}-button")
    |> Phoenix.LiveViewTest.render_click()

    Phoenix.LiveViewTest.assert_push_event(view, "reauth_webauthn_options", %{
      options: options,
      target: ^target
    })

    %{"challenge" => challenge} = Jason.decode!(options)
    %{socket: socket} = :sys.get_state(view.pid)
    token = socket.assigns.reauth_webauthn_token

    fields = key |> sign(token, challenge, opts) |> Map.delete("challenge_token")
    Phoenix.LiveViewTest.render_hook(view, "reauth_webauthn_assertion", fields)
  end

  defp b64(bin), do: Base.url_encode64(bin, padding: false)
end
