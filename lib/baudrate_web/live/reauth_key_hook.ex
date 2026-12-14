defmodule BaudrateWeb.ReauthKeyHook do
  @moduledoc """
  LiveView `attach_hook` that lets a step-up form be answered with a security
  key or passkey instead of a TOTP code (ADR 0093).

  The forms that call `Baudrate.Auth.verify_reauthentication/5` render
  `BaudrateWeb.CoreComponents.reauth_key/1`, whose button and
  `WebAuthnAuthenticate` hook (in event mode) drive three events, handled here
  once for every authenticated LiveView:

    * `"reauth_webauthn_begin"` — issues an authentication challenge for the
      signed-in user, keeps its token in `:reauth_webauthn_token` and sends the
      request options to the hook;
    * `"reauth_webauthn_assertion"` — the browser's response. It is kept,
      unverified, with that token in `:reauth_assertion`;
    * `"reauth_webauthn_error"` — a cancelled or failed key press.

  The form's own submit handler passes `proof/2` to the context, which
  verifies the assertion against the single-use challenge with the password,
  then calls `clear/1`. Nothing is decided here: an assertion held in assigns
  authorizes nothing until a context function checks it.
  """

  use Gettext, backend: BaudrateWeb.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView

  alias Baudrate.Auth

  @assertion_fields ~w(credential_id authenticator_data client_data_json signature)

  @doc """
  Attaches the hook and its assigns. Returns the socket unchanged when the
  lifecycle is not initialized (bare sockets in unit tests).
  """
  def attach(%{private: %{lifecycle: _}} = socket) do
    socket
    |> assign(:reauth_assertion, nil)
    |> assign(:reauth_webauthn_token, nil)
    |> assign(:reauth_focus_after, nil)
    |> attach_hook(:reauth_key, :handle_event, &handle_event/3)
  end

  def attach(socket), do: socket

  @doc """
  The second-factor proof for a step-up form: the security-key assertion when
  the member pressed their key, otherwise the TOTP `code` they typed.
  """
  @spec proof(Phoenix.LiveView.Socket.t(), String.t() | nil) :: map() | String.t() | nil
  def proof(socket, code) do
    socket.assigns[:reauth_assertion] || code
  end

  @doc "Forgets a held assertion: each one answers one attempt."
  @spec clear(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def clear(socket) do
    socket
    |> assign(:reauth_assertion, nil)
    |> assign(:reauth_webauthn_token, nil)
  end

  # `target` is the component's id: a page can hold more than one step-up
  # form, and only the hook that asked may prompt for the key.
  defp handle_event("reauth_webauthn_begin", params, socket) do
    user = socket.assigns[:current_user]

    if user && Auth.webauthn_enabled?(user) do
      {token, options_json} = Auth.begin_authentication(user)

      {:halt,
       socket
       |> assign(:reauth_assertion, nil)
       |> assign(:reauth_webauthn_token, token)
       |> assign(:reauth_focus_after, params["focus"])
       |> push_event("reauth_webauthn_options", %{
         options: options_json,
         target: params["target"]
       })}
    else
      {:halt, socket}
    end
  end

  defp handle_event("reauth_webauthn_assertion", params, socket) do
    token = socket.assigns[:reauth_webauthn_token]
    fields = Map.take(params, @assertion_fields)

    if is_binary(token) and map_size(fields) == length(@assertion_fields) and
         Enum.all?(fields, fn {_k, v} -> is_binary(v) and byte_size(v) <= 8192 end) do
      socket =
        socket
        |> assign(:reauth_assertion, Map.put(fields, "challenge_token", token))
        |> assign(:reauth_webauthn_token, nil)

      # The password comes earlier in the form; take the member to it.
      socket =
        case socket.assigns[:reauth_focus_after] do
          id when is_binary(id) -> push_event(socket, "focus", %{id: id})
          _ -> socket
        end

      {:halt, socket}
    else
      {:halt, socket}
    end
  end

  defp handle_event("reauth_webauthn_error", params, socket) do
    {:halt,
     socket
     |> clear()
     |> put_flash(:error, error_message(params["reason"]))}
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  @doc "The flash for a `reason` the WebAuthn hook reports (`err.name`)."
  @spec error_message(term()) :: String.t()
  def error_message("NotAllowedError"),
    do: gettext("Security key verification was cancelled or timed out.")

  def error_message("not_supported"), do: gettext("WebAuthn is not supported by this browser.")
  def error_message(_), do: gettext("Security key verification failed. Please try again.")
end
