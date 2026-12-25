defmodule BaudrateWeb.PasswordResetLive do
  @moduledoc """
  LiveView for password reset using a recovery code.

  Users enter their username, a single-use recovery code, and a new password.
  Rate limited to 5 attempts per hour per IP to prevent brute-force attacks.
  Lives in the `:public` live_session with `redirect_if_authenticated`.
  """

  use BaudrateWeb, :live_view

  require Logger

  alias Baudrate.Auth
  alias BaudrateWeb.CoreComponents
  import BaudrateWeb.Helpers, only: [password_strength: 1, extract_peer_ip: 1]

  @impl true
  def mount(_params, _session, socket) do
    peer_ip = if connected?(socket), do: extract_peer_ip(socket), else: "unknown"

    socket =
      socket
      |> assign(:form, to_form(%{}, as: :reset))
      |> assign(:password_strength, password_strength(""))
      |> assign(:peer_ip, peer_ip)
      |> assign(:page_title, gettext("Password Reset"))

    {:ok, socket}
  end

  # Every re-render patches the whole form, and LiveView resets an input to its
  # rendered `value`, so the typed values are kept in `:form` and rendered
  # back; otherwise typing the new password erased the username and code.
  @impl true
  def handle_event("validate", %{"reset" => params}, socket) do
    password = params["new_password"] || ""

    {:noreply,
     socket
     |> assign(:form, to_form(params, as: :reset))
     |> assign(:password_strength, password_strength(password))}
  end

  @impl true
  def handle_event("submit", %{"reset" => params}, socket) do
    ip = socket.assigns.peer_ip

    case BaudrateWeb.RateLimiter.check_rate(
           "password_reset:#{BaudrateWeb.RateLimits.ip_bucket(ip)}",
           3_600_000,
           5
         ) do
      {:deny, _limit} ->
        Logger.warning("rate_limit.denied: action=password_reset ip=#{ip}")

        {:noreply,
         put_flash(socket, :error, gettext("Too many attempts. Please try again later."))}

      _ ->
        do_reset(socket, params)
    end
  end

  defp do_reset(socket, params) do
    username = params["username"] || ""
    recovery_code = params["recovery_code"] || ""
    new_password = params["new_password"] || ""
    new_password_confirmation = params["new_password_confirmation"] || ""
    ip = socket.assigns.peer_ip

    case Auth.check_login_throttle(username) do
      {:delay, seconds} ->
        Logger.warning(
          "login_throttle.denied: action=password_reset username=#{username} ip=#{ip} delay=#{seconds}s"
        )

        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Account temporarily locked. Try again in %{seconds} seconds.",
             seconds: seconds
           )
         )}

      :ok ->
        do_reset_attempt(
          socket,
          username,
          recovery_code,
          new_password,
          new_password_confirmation,
          ip
        )
    end
  end

  defp do_reset_attempt(
         socket,
         username,
         recovery_code,
         new_password,
         new_password_confirmation,
         ip
       ) do
    case Auth.reset_password_with_recovery_code(
           username,
           recovery_code,
           new_password,
           new_password_confirmation
         ) do
      {:ok, _user} ->
        Auth.record_login_attempt(username, ip, true)

        {:noreply,
         socket
         |> put_flash(:info, gettext("Password reset successful! You can now sign in."))
         |> redirect(to: ~p"/login")}

      {:error, :invalid_credentials} ->
        Auth.record_login_attempt(username, ip, false)

        {:noreply, put_flash(socket, :error, gettext("Invalid username or recovery code."))}

      {:error, %Ecto.Changeset{} = changeset} ->
        # Through the errors domain, so the policy speaks the reader's
        # language; the confirmation's own error is shown too, which it
        # was not.
        error_msg =
          (CoreComponents.translate_errors(changeset.errors, :password) ++
             CoreComponents.translate_errors(changeset.errors, :password_confirmation))
          |> Enum.join(gettext(", "))

        {:noreply,
         put_flash(
           socket,
           :error,
           if(error_msg != "", do: error_msg, else: gettext("Password reset failed."))
         )}
    end
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}
end
