defmodule BaudrateWeb.GuestEventGuard do
  @moduledoc """
  `on_mount` hook for the pages guests can browse (`live_session
  :public_browsable`): a guest may send only the events a page lists as
  guest events, and anything else is refused with a sign-in flash.

  A LiveView receives any event with any params, whatever the template
  rendered. The handlers on these pages are written for a member and read
  `current_user.id`; a guest sending one by hand crashed the page process
  (`ArticleLive` alone had seven such handlers). Guarding each handler is a
  rule every new handler has to remember; this is one place, and a page added
  to the session is covered with no list at all.

  The shared event hooks `AuthHooks` attaches (announcement and recovery
  notices, Markdown preview, autocomplete) are attached first, so they still
  answer their own events, guests included.
  """

  use Gettext, backend: BaudrateWeb.Gettext

  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3]

  # Events a guest may send, per page. A page not listed allows none.
  @guest_events %{
    BaudrateWeb.SearchLive => ~w(search),
    BaudrateWeb.UserProfileLive => ~w(load_more_activity load_more_boosted),
    BaudrateWeb.BoardLive => ~w(show_new_articles),
    BaudrateWeb.ArticleHistoryLive => ~w(select_revision),
    BaudrateWeb.CommentHistoryLive => ~w(select_version)
  }

  @doc "The events a guest may send to `view`."
  @spec guest_events(module()) :: [String.t()]
  def guest_events(view), do: Map.get(@guest_events, view, [])

  @doc false
  def on_mount(:default, _params, _session, socket) do
    allowed = guest_events(socket.view)
    {:cont, attach_hook(socket, :guest_event_guard, :handle_event, &guard(&1, &2, &3, allowed))}
  end

  defp guard(event, _params, socket, allowed) do
    if is_nil(socket.assigns[:current_user]) and event not in allowed do
      {:halt, put_flash(socket, :error, gettext("Please sign in to do that."))}
    else
      {:cont, socket}
    end
  end
end
