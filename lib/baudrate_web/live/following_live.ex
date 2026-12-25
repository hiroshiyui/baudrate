defmodule BaudrateWeb.FollowingLive do
  @moduledoc """
  LiveView for managing outbound follows to remote ActivityPub actors
  and local users.

  Authenticated users can view their followed actors/users with state badges
  (pending/accepted/rejected) and unfollow them. Accessible at `/following`
  within the `:authenticated` live_session.
  """

  use BaudrateWeb, :live_view

  alias Baudrate.Auth
  alias Baudrate.Federation
  import BaudrateWeb.Helpers, only: [parse_id: 1, translate_role: 1]

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    follows = Federation.list_user_follows(user.id)

    {:ok,
     socket
     |> assign(:follows, follows)
     |> assign(:page_title, gettext("Following"))}
  end

  @impl true
  def handle_event("unfollow", %{"id" => id}, socket) do
    user = socket.assigns.current_user

    with {:ok, remote_actor_id} <- parse_id(id),
         remote_actor when not is_nil(remote_actor) <-
           Federation.get_remote_actor(remote_actor_id),
         {:ok, _follow} <- Federation.unfollow_remote_actor(user, remote_actor) do
      follows = Federation.list_user_follows(user.id)

      {:noreply,
       socket
       |> assign(:follows, follows)
       |> put_flash(:info, gettext("Unfollowed successfully."))
       |> push_event("focus", %{id: "following-heading"})}
    else
      _ ->
        {:noreply, put_flash(socket, :error, gettext("Could not unfollow actor."))}
    end
  end

  @impl true
  def handle_event("unfollow_user", %{"id" => id}, socket) do
    user = socket.assigns.current_user

    with {:ok, followed_user_id} <- parse_id(id),
         followed_user when not is_nil(followed_user) <-
           Auth.get_user(followed_user_id),
         {:ok, _follow} <- Federation.delete_local_follow(user, followed_user) do
      follows = Federation.list_user_follows(user.id)

      {:noreply,
       socket
       |> assign(:follows, follows)
       |> put_flash(:info, gettext("Unfollowed successfully."))
       |> push_event("focus", %{id: "following-heading"})}
    else
      _ ->
        {:noreply, put_flash(socket, :error, gettext("Could not unfollow user."))}
    end
  end

  attr :state, :string, required: true

  defp follow_state_badge(assigns) do
    ~H"""
    <span class={[
      "follow-state badge badge-sm",
      @state == "accepted" && "badge-success",
      @state == "pending" && "badge-warning",
      @state == "rejected" && "badge-error"
    ]}>
      {case @state do
        "accepted" -> gettext("Accepted")
        "pending" -> gettext("Pending")
        "rejected" -> gettext("Rejected")
      end}
    </span>
    """
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}
end
