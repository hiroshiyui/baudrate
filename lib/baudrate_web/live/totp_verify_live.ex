defmodule BaudrateWeb.TotpVerifyLive do
  @moduledoc """
  LiveView for the second-factor step of sign-in.

  Shown after password auth when the account has a second factor
  (`login_next_step/1` returned `:totp_verify`). It offers what the account
  has enrolled (ADR 0093):

  1. **TOTP** — validates the 6-digit format, then uses `phx-trigger-action`
     to POST the code to `SessionController.totp_verify/2`.

  2. **Security key or passkey** — "Use security key" starts an
     authentication challenge for the half-login user; the
     `WebAuthnAuthenticate` hook calls the browser WebAuthn API and submits
     the assertion to `SessionController.webauthn_verify/2`.

  An account with both sees both; one with only keys sees only the key.
  """

  use BaudrateWeb, :live_view

  alias Baudrate.Auth

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user

    socket =
      socket
      |> assign(:form, to_form(%{"code" => ""}, as: :totp))
      |> assign(:trigger_action, false)
      |> assign(:totp_enabled, user.totp_enabled == true)
      |> assign(:webauthn_enabled, Auth.webauthn_enabled?(user))
      |> assign(:webauthn_challenge_token, nil)
      |> assign(:page_title, gettext("Two-Factor Authentication"))

    {:ok, socket}
  end

  @impl true
  def handle_event("validate", %{"totp" => params}, socket) do
    {:noreply, assign(socket, :form, to_form(params, as: :totp))}
  end

  @impl true
  def handle_event("submit", %{"totp" => %{"code" => code}}, socket) do
    code = String.trim(code)

    if String.match?(code, ~r/^\d{6}$/) do
      socket =
        socket
        |> assign(:code, code)
        |> assign(:trigger_action, true)

      {:noreply, socket}
    else
      socket =
        socket
        |> put_flash(:error, gettext("Please enter a 6-digit code."))
        |> assign(:form, to_form(%{"code" => ""}, as: :totp))

      {:noreply, socket}
    end
  end

  def handle_event("begin_webauthn", _params, socket) do
    if socket.assigns.webauthn_enabled do
      {challenge_token, options_json} = Auth.begin_authentication(socket.assigns.current_user)

      {:noreply,
       socket
       |> assign(:webauthn_challenge_token, challenge_token)
       |> push_event("webauthn_authenticate", %{options: options_json})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("webauthn_error", %{"reason" => reason}, socket) do
    {:noreply, put_flash(socket, :error, BaudrateWeb.ReauthKeyHook.error_message(reason))}
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}
end
