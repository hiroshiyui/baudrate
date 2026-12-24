defmodule BaudrateWeb.HomeLive do
  @moduledoc """
  LiveView for the home page (`/`).

  Accessible to both guests and authenticated users via the `:optional_auth`
  hook. `@current_user` may be `nil` for unauthenticated visitors.
  Board listing is filtered by `min_role_to_view` based on the user's role.
  """

  use BaudrateWeb, :live_view

  alias Baudrate.Content
  alias Baudrate.Content.PubSub, as: ContentPubSub
  alias Baudrate.Setup
  alias BaudrateWeb.LinkedData
  alias BaudrateWeb.OpenGraph

  # `datetime_attr/1` already arrives via CoreComponents.
  import BaudrateWeb.Helpers, only: [translate_role: 1, format_relative_time: 1]

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns.current_user
    boards = Content.list_visible_top_boards(current_user)
    site_name = Setup.get_setting("site_name") || "Baudrate"
    jsonld = site_name |> LinkedData.site_jsonld() |> LinkedData.encode_jsonld()

    board_ids = Enum.map(boards, & &1.id)
    unread_board_ids = Content.unread_board_ids(current_user, board_ids)
    last_activity = Content.last_activity_by_board(board_ids, current_user)

    if connected?(socket) && current_user != nil do
      Enum.each(board_ids, &ContentPubSub.subscribe_board/1)
    end

    {:ok,
     assign(socket,
       boards: boards,
       site_name: site_name,
       site_description: Setup.get_setting("site_description"),
       board_ids: board_ids,
       unread_board_ids: unread_board_ids,
       last_activity: last_activity,
       page_title: gettext("Boards"),
       syndication_site: true,
       linked_data_json: jsonld,
       og_meta: OpenGraph.home_tags(site_name)
     )}
  end

  @impl true
  def handle_info({:article_created, _payload}, socket) do
    board_ids = socket.assigns.board_ids

    {:noreply,
     assign(socket,
       unread_board_ids: Content.unread_board_ids(socket.assigns.current_user, board_ids),
       last_activity: Content.last_activity_by_board(board_ids, socket.assigns.current_user)
     )}
  end

  def handle_info(_event, socket), do: {:noreply, socket}
end
