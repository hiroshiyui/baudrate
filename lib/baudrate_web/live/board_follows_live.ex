defmodule BaudrateWeb.BoardFollowsLive do
  @moduledoc """
  LiveView for managing board-level outbound follows to remote ActivityPub actors.

  Board moderators and admins can:
  - Toggle the board's accept policy (`open` / `followers_only`)
  - View current board follows with state badges (pending/accepted/rejected)
  - Search for and follow remote actors (`@user@domain` format)
  - Unfollow remote actors

  Accessible at `/boards/:slug/follows` within the `:authenticated` live_session.
  Only board moderators and admins can access this page.
  The board must be federated (`ap_enabled == true` and `min_role_to_view == "guest"`)
  to ensure remote instances can fetch the board actor for signature verification.
  """

  use BaudrateWeb, :live_view

  import BaudrateWeb.Helpers, only: [parse_id: 1]

  alias Baudrate.Content
  alias Baudrate.Content.Board
  alias Baudrate.Federation
  alias Baudrate.Federation.KeyStore
  alias BaudrateWeb.RateLimits

  @impl true
  def mount(%{"slug" => slug}, _session, socket) do
    board = Content.get_board_by_slug(slug)

    cond do
      is_nil(board) ->
        {:ok,
         socket
         |> put_flash(:error, gettext("Board not found."))
         |> redirect(to: ~p"/")}

      not Content.board_moderator?(board, socket.assigns.current_user) ->
        {:ok,
         socket
         |> put_flash(:error, gettext("You don't have permission to manage this board."))
         |> redirect(to: ~p"/boards/#{slug}")}

      not Board.federated?(board) ->
        {:ok,
         socket
         |> put_flash(
           :error,
           gettext(
             "This board is not federated. Enable federation and set visibility to public first."
           )
         )
         |> redirect(to: ~p"/boards/#{slug}")}

      true ->
        follows = Federation.list_board_follows(board.id)

        {:ok,
         socket
         |> attach_hook(:board_authority, :handle_event, &recheck_authority/3)
         |> assign(:board, board)
         |> assign(:follows, follows)
         |> assign(:search_query, "")
         |> assign(:search_result, nil)
         |> assign(:search_loading, false)
         |> assign(:search_error, nil)
         |> assign(:page_title, gettext("Board Follows"))}
    end
  end

  # Read again before every event, from a fresh board row: removing a board
  # moderator revokes no session, so an open tab used to keep changing the
  # board's accept policy and its follows. A board that stopped federating
  # meanwhile is refused the same way mount refuses it.
  defp recheck_authority(_event, _params, socket) do
    board = Content.get_board_by_slug(socket.assigns.board.slug)

    if board && Content.board_moderator?(board, socket.assigns.current_user) &&
         Board.federated?(board) do
      {:cont, assign(socket, :board, board)}
    else
      {:halt,
       socket
       |> put_flash(:error, gettext("You don't have permission to manage this board."))
       |> push_navigate(to: ~p"/boards/#{socket.assigns.board.slug}")}
    end
  end

  @impl true
  def handle_event("update_policy", %{"policy" => policy}, socket) do
    board = socket.assigns.board

    case Content.update_board(board, %{ap_accept_policy: policy}) do
      {:ok, updated_board} ->
        Baudrate.Moderation.log_action(
          socket.assigns.current_user.id,
          "update_board_accept_policy",
          target_type: "board",
          target_id: board.id,
          details: %{from: board.ap_accept_policy, to: updated_board.ap_accept_policy}
        )

        {:noreply,
         socket
         |> assign(:board, updated_board)
         |> put_flash(:info, gettext("Accept policy updated."))}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update accept policy."))}
    end
  end

  @impl true
  def handle_event("search", %{"query" => query}, socket) do
    query = String.trim(query)

    cond do
      local_actor_query?(query) ->
        {:noreply,
         socket
         |> assign(:search_query, query)
         |> assign(:search_loading, false)
         |> assign(:search_result, nil)
         |> assign(
           :search_error,
           gettext(
             "This is a local user. To have a bot post to this board, configure the bot's target boards in Admin → Bots."
           )
         )}

      remote_actor_query?(query) and
          RateLimits.check_search(socket.assigns.current_user.id) != :ok ->
        {:noreply,
         socket
         |> assign(:search_query, query)
         |> assign(:search_error, gettext("Too many searches. Please try again later."))}

      remote_actor_query?(query) ->
        send(self(), {:lookup_remote_actor, query})

        {:noreply,
         socket
         |> assign(:search_query, query)
         |> assign(:search_loading, true)
         |> assign(:search_result, nil)
         |> assign(:search_error, nil)}

      true ->
        {:noreply,
         socket
         |> assign(:search_query, query)
         |> assign(:search_loading, false)
         |> assign(:search_result, nil)
         |> assign(:search_error, nil)}
    end
  end

  @impl true
  def handle_event("follow", %{"id" => id}, socket) do
    board = socket.assigns.board

    with {:ok, actor_id} <- parse_id(id),
         remote_actor when not is_nil(remote_actor) <-
           Federation.get_remote_actor(actor_id),
         {:ok, board} <- KeyStore.ensure_board_keypair(board),
         {:ok, _board_follow} <-
           Federation.follow_remote_actor_as_board(
             board,
             remote_actor,
             socket.assigns.current_user
           ) do
      follows = Federation.list_board_follows(board.id)

      {:noreply,
       socket
       |> assign(:board, board)
       |> assign(:follows, follows)
       |> assign(:search_result, nil)
       |> assign(:search_query, "")
       |> put_flash(:info, gettext("Board follow request sent."))
       |> push_event("focus", %{id: "current-follows-heading"})}
    else
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Remote actor not found."))}

      {:error, reason} when is_atom(reason) ->
        {:noreply,
         put_flash(
           socket,
           :error,
           BaudrateWeb.Helpers.interaction_refused_message(reason, socket.assigns.current_user)
         )}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to create board follow."))}
    end
  end

  @impl true
  def handle_event("unfollow", %{"id" => id}, socket) do
    board = socket.assigns.board

    with {:ok, actor_id} <- parse_id(id),
         remote_actor when not is_nil(remote_actor) <-
           Federation.get_remote_actor(actor_id),
         {:ok, board} <- KeyStore.ensure_board_keypair(board),
         {:ok, _follow} <- Federation.unfollow_remote_actor_as_board(board, remote_actor) do
      follows = Federation.list_board_follows(board.id)

      {:noreply,
       socket
       |> assign(:board, board)
       |> assign(:follows, follows)
       |> put_flash(:info, gettext("Board follow removed."))
       |> push_event("focus", %{id: "board-follows-heading"})}
    else
      _ ->
        {:noreply, put_flash(socket, :error, gettext("Could not unfollow actor."))}
    end
  end

  @impl true
  def handle_info({:lookup_remote_actor, query}, socket) do
    case Federation.lookup_remote_actor(query) do
      {:ok, remote_actor} ->
        {:noreply,
         socket
         |> assign(:search_result, remote_actor)
         |> assign(:search_loading, false)
         |> assign(:search_error, nil)}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:search_result, nil)
         |> assign(:search_loading, false)
         |> assign(:search_error, gettext("Could not find remote actor."))}
    end
  end

  # Ignore PubSub messages forwarded by the unread DM / notification count
  # hooks (e.g. :dm_received, :notification_created) for logged-in viewers.
  def handle_info(_msg, socket), do: {:noreply, socket}

  defp remote_actor_query?(query) do
    String.starts_with?(query, "https://") ||
      (String.contains?(query, "@") && !String.contains?(query, "/"))
  end

  # Returns true when the query refers to a local user account:
  # - bare "@username" with no domain component
  # - "@username@<local_host>" where local_host matches this instance
  defp local_actor_query?(query) do
    local_host = URI.parse(BaudrateWeb.Endpoint.url()).host

    cond do
      # "@username" — no domain at all
      Regex.match?(~r/^@[a-zA-Z0-9_]+$/, query) ->
        true

      # "@username@local_host"
      Regex.match?(~r/^@[a-zA-Z0-9_]+@.+$/, query) ->
        [_username, domain] = query |> String.trim_leading("@") |> String.split("@", parts: 2)
        domain == local_host

      true ->
        false
    end
  end

  defp already_following?(follows, remote_actor_id) do
    Enum.any?(follows, &(&1.remote_actor_id == remote_actor_id))
  end
end
