defmodule BaudrateWeb.PushSubscriptionController do
  @moduledoc """
  API controller for managing Web Push subscriptions.

  Provides create (upsert) and delete endpoints for browser push
  subscriptions. Requires an authenticated session.
  """

  use BaudrateWeb, :controller

  alias Baudrate.Auth
  alias Baudrate.Notification
  alias Baudrate.Notification.PushSubscription
  alias Baudrate.Repo

  import Ecto.Query

  plug :require_session_auth

  @doc """
  Creates or updates the push subscription of the current session (ADR 0099).

  Expects JSON body with:
  - `endpoint` — push service URL
  - `p256dh` — base64url-encoded client ECDH public key
  - `auth` — base64url-encoded client auth secret
  - `user_agent` (optional) — browser user agent string
  """
  def create(conn, params) do
    user = conn.assigns.current_user

    with {:ok, p256dh} <- decode_base64url(params["p256dh"], "p256dh"),
         :ok <- validate_binary_size(p256dh, 65, "p256dh"),
         {:ok, auth} <- decode_base64url(params["auth"], "auth"),
         :ok <- validate_binary_size(auth, 16, "auth"),
         :ok <- validate_curve_point(p256dh) do
      attrs = %{
        endpoint: params["endpoint"],
        p256dh: p256dh,
        auth: auth,
        user_agent: user_agent(params["user_agent"])
      }

      case Notification.save_push_subscription(user, conn.assigns.user_session_id, attrs) do
        {:ok, _sub} ->
          json(conn, %{status: "ok"})

        {:error, :conflict} ->
          conn
          |> put_status(:conflict)
          |> json(%{error: "endpoint_conflict"})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{errors: changeset_errors(changeset)})
      end
    else
      {:error, field} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{errors: %{field => ["invalid base64url encoding"]}})

      {:error, field, :invalid_size} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{errors: %{field => ["invalid size"]}})

      {:error, field, :invalid_key} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{errors: %{field => ["is not a valid key"]}})
    end
  end

  @doc """
  Deletes a push subscription by endpoint, scoped to the current user.

  Expects JSON body with:
  - `endpoint` — the push service URL to unsubscribe
  """
  def delete(conn, params) do
    user = conn.assigns.current_user
    endpoint = if is_binary(params["endpoint"]), do: params["endpoint"], else: ""

    case Repo.one(
           from(s in PushSubscription,
             where: s.endpoint == ^endpoint and s.user_id == ^user.id
           )
         ) do
      nil ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "not_found"})

      sub ->
        Repo.delete!(sub)
        json(conn, %{status: "ok"})
    end
  end

  # --- Private ---

  defp require_session_auth(conn, _opts) do
    session_token = get_session(conn, :session_token)

    if session_token do
      case Auth.get_user_by_session_token(session_token) do
        {:ok, user} ->
          conn
          |> assign(:current_user, user)
          |> assign(:user_session_id, Auth.session_id_by_token(session_token))

        _ ->
          conn
          |> put_status(:unauthorized)
          |> json(%{error: "unauthorized"})
          |> halt()
      end
    else
      conn
      |> put_status(:unauthorized)
      |> json(%{error: "unauthorized"})
      |> halt()
    end
  end

  defp decode_base64url(value, field) when is_binary(value) do
    case Base.url_decode64(value, padding: false) do
      {:ok, decoded} -> {:ok, decoded}
      :error -> {:error, field}
    end
  end

  defp decode_base64url(_, field), do: {:error, field}

  defp validate_binary_size(binary, expected, _field) when byte_size(binary) == expected, do: :ok
  defp validate_binary_size(_binary, _expected, field), do: {:error, field, :invalid_size}

  # 65 bytes that are no point on P-256 raise when a push is encrypted for them.
  defp validate_curve_point(p256dh) do
    {_public, private} = :crypto.generate_key(:ecdh, :prime256v1)
    _secret = :crypto.compute_key(:ecdh, p256dh, private, :prime256v1)
    :ok
  rescue
    _ -> {:error, "p256dh", :invalid_key}
  end

  defp user_agent(value) when is_binary(value), do: Baudrate.Text.truncate(value, 255)
  defp user_agent(_), do: nil

  defp changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
