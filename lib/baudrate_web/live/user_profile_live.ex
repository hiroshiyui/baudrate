defmodule BaudrateWeb.UserProfileLive do
  @moduledoc """
  LiveView for public user profile pages.

  Displays a user's avatar, role, join date, content stats,
  recent articles & comments, and boosted articles & comments. Redirects if
  the user doesn't exist or is banned. Authenticated users can follow/unfollow,
  mute/unmute and block/unblock other users. Blocking removes the follows
  between the two accounts, so the follow state is reset.
  """

  use BaudrateWeb, :live_view

  alias Baudrate.Auth
  alias Baudrate.Content
  alias Baudrate.Federation
  alias Baudrate.Moderation
  alias BaudrateWeb.LinkedData
  alias BaudrateWeb.OpenGraph
  alias BaudrateWeb.RateLimits
  alias BaudrateWeb.SafetyActions
  import BaudrateWeb.Helpers, only: [translate_role: 1]

  @per_page 10
  # Each "load more" reads and renders the list from its start, and a guest may
  # send it. The full lists are paginated at /users/:name/articles and /comments.
  @max_items 100

  @impl true
  def mount(%{"username" => username}, _session, socket) do
    case Auth.get_user_by_username(username) do
      nil ->
        raise BaudrateWeb.NotFoundError

      # A banned or deleted account answers exactly as one that never
      # existed does (ADR 0057, ADR 0072).
      %{status: status} when status in ["banned", "deleted"] ->
        raise BaudrateWeb.NotFoundError

      user ->
        # What staff actually checked: that this account controls an OpenPGP
        # key (ADR 0068). Never "verified", which would claim an identity
        # check nobody here performed.
        key_confirmed_at = Auth.recovery_key_confirmed_at(user)

        current_user = socket.assigns.current_user
        article_count = Content.count_articles_by_user(user.id, viewer: current_user)
        comment_count = Content.count_comments_by_user(user.id, viewer: current_user)

        is_muted =
          if current_user && current_user.id != user.id do
            Auth.muted?(current_user, user)
          else
            false
          end

        is_blocked =
          if current_user && current_user.id != user.id do
            Auth.blocked?(current_user, user)
          else
            false
          end

        # "pending" when the member approves followers manually (ADR 0073).
        follow_state =
          if current_user && current_user.id != user.id do
            Federation.local_follow_state(current_user.id, user.id)
          end

        is_following = follow_state == "accepted"

        jsonld = LinkedData.user_jsonld(user) |> LinkedData.encode_jsonld()
        dc_meta = LinkedData.dublin_core_meta(:user, user)

        {:ok,
         socket
         |> assign(
           profile_user: user,
           # A member who opted out of discovery is not indexed (ADR 0073);
           # the page itself stays public (ADR 0057).
           noindex: not user.discoverable,
           moved_to: Baudrate.AccountMigration.moved_target(user),
           federation_enabled: Baudrate.Setup.federation_enabled?(),
           key_confirmed_at: key_confirmed_at,
           article_count: article_count,
           comment_count: comment_count,
           is_muted: is_muted,
           is_blocked: is_blocked,
           is_following: is_following,
           is_requested: follow_state == "pending",
           page_title: user.username,
           syndication_user_username: user.username,
           linked_data_json: jsonld,
           dc_meta: dc_meta,
           og_meta: OpenGraph.user_tags(user, article_count, comment_count),
           show_report_modal: false,
           report_target_type: nil,
           report_target_id: nil,
           report_target_label: nil,
           activity_limit: @per_page,
           boosted_limit: @per_page
         )
         |> load_activity(user.id, @per_page)
         |> load_boosted(user.id, @per_page)}
    end
  end

  @impl true
  def handle_event("follow_user", _params, socket) do
    current_user = socket.assigns.current_user

    if current_user do
      case RateLimits.check_outbound_follow(current_user.id) do
        {:error, :rate_limited} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Follow rate limit exceeded. Please try again later.")
           )}

        :ok ->
          profile_user = socket.assigns.profile_user

          case Federation.create_local_follow(current_user, profile_user) do
            {:ok, %{state: "pending"}} ->
              {:noreply,
               socket
               |> assign(:is_requested, true)
               |> put_flash(
                 :info,
                 gettext("Follow request sent. %{name} approves followers.",
                   name: display_name(profile_user)
                 )
               )
               |> push_event("focus", %{id: "user-profile-follow-requested"})}

            {:ok, _follow} ->
              {:noreply,
               socket
               |> assign(:is_following, true)
               |> put_flash(:info, gettext("Followed successfully."))
               |> push_event("focus", %{id: "user-profile-unfollow"})}

            {:error, :self_follow} ->
              {:noreply, put_flash(socket, :error, gettext("You cannot follow yourself."))}

            # This is the *followed* account: a moved follower may still
            # follow people (ADR 0025), so `:account_moved` here can only mean
            # the target moved.
            {:error, :account_moved} ->
              {:noreply,
               put_flash(
                 socket,
                 :error,
                 gettext("This account has moved. Follow its new account instead.")
               )}

            {:error, :blocked} ->
              {:noreply,
               put_flash(socket, :error, BaudrateWeb.Helpers.blocked_interaction_message())}

            {:error, reason} ->
              {:noreply,
               put_flash(
                 socket,
                 :error,
                 BaudrateWeb.Helpers.refusal_message(
                   reason,
                   socket.assigns[:current_user],
                   gettext("Already following this user.")
                 )
               )}
          end
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("unfollow_user", _params, socket) do
    current_user = socket.assigns.current_user

    if current_user do
      profile_user = socket.assigns.profile_user

      case Federation.delete_local_follow(current_user, profile_user) do
        {:ok, _} ->
          {:noreply,
           socket
           |> assign(is_following: false, is_requested: false)
           |> put_flash(:info, gettext("Unfollowed successfully."))
           |> push_event("focus", %{id: after_unfollow_focus(socket.assigns)})}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Could not unfollow user."))}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("mute_user", _params, socket) do
    current_user = socket.assigns.current_user

    if current_user do
      case RateLimits.check_mute_user(current_user.id) do
        {:error, :rate_limited} ->
          {:noreply,
           put_flash(socket, :error, gettext("Too many actions. Please try again later."))}

        :ok ->
          profile_user = socket.assigns.profile_user

          case Auth.mute_user(current_user, profile_user) do
            {:ok, _} ->
              {:noreply,
               socket
               |> assign(:is_muted, true)
               |> put_flash(:info, gettext("User muted."))
               |> push_event("focus", %{id: "user-profile-unmute"})}

            {:error, _} ->
              {:noreply, put_flash(socket, :error, gettext("Failed to mute user."))}
          end
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("unmute_user", _params, socket) do
    current_user = socket.assigns.current_user

    if current_user do
      profile_user = socket.assigns.profile_user

      Auth.unmute_user(current_user, profile_user)

      {:noreply,
       socket
       |> assign(:is_muted, false)
       |> put_flash(:info, gettext("User unmuted."))
       |> push_event("focus", %{id: "user-profile-mute"})}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("block_user", _params, socket) do
    current_user = socket.assigns.current_user

    if current_user do
      case RateLimits.check_mute_user(current_user.id) do
        {:error, :rate_limited} ->
          {:noreply,
           put_flash(socket, :error, gettext("Too many actions. Please try again later."))}

        :ok ->
          case Auth.block_user(current_user, socket.assigns.profile_user) do
            {:ok, _} ->
              {:noreply,
               socket
               |> assign(is_blocked: true, is_following: false, is_requested: false)
               |> put_flash(:info, gettext("User blocked."))
               |> push_event("focus", %{id: "user-profile-more-actions"})}

            {:error, _} ->
              {:noreply, put_flash(socket, :error, gettext("Failed to block user."))}
          end
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("unblock_user", _params, socket) do
    current_user = socket.assigns.current_user

    if current_user do
      Auth.unblock_user(current_user, socket.assigns.profile_user)

      {:noreply,
       socket
       |> assign(:is_blocked, false)
       |> put_flash(:info, gettext("User unblocked."))
       |> push_event("focus", %{id: "user-profile-more-actions"})}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("load_more_activity", _params, %{assigns: %{has_more_activity: true}} = socket) do
    new_limit = socket.assigns.activity_limit + @per_page
    user_id = socket.assigns.profile_user.id

    {:noreply,
     socket
     |> assign(:activity_limit, new_limit)
     |> load_activity(user_id, new_limit)
     |> focus_first_new(:recent_activity, new_limit - @per_page)}
  end

  # The button is gone, but anyone may still send the event.
  def handle_event("load_more_activity", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("load_more_boosted", _params, %{assigns: %{has_more_boosted: true}} = socket) do
    new_limit = socket.assigns.boosted_limit + @per_page
    user_id = socket.assigns.profile_user.id

    {:noreply,
     socket
     |> assign(:boosted_limit, new_limit)
     |> load_boosted(user_id, new_limit)
     |> focus_first_new(:boosted_activity, new_limit - @per_page)}
  end

  # The button is gone, but anyone may still send the event.
  def handle_event("load_more_boosted", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("open_report_modal", %{"type" => type, "id" => id} = params, socket) do
    label = params["label"]

    {:noreply,
     socket
     |> assign(:show_report_modal, true)
     |> assign(:report_target_type, type)
     |> assign(:report_target_id, id)
     |> assign(:report_target_label, label)}
  end

  @impl true
  def handle_event("close_report_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_report_modal, false)
     |> assign(:report_target_type, nil)
     |> assign(:report_target_id, nil)
     |> assign(:report_target_label, nil)}
  end

  @impl true
  def handle_event("submit_report", %{"reason" => _} = params, socket) do
    user = socket.assigns.current_user
    profile_user = socket.assigns.profile_user

    case RateLimits.check_create_report(user.id) do
      {:error, :rate_limited} ->
        {:noreply,
         socket
         |> assign(:show_report_modal, false)
         |> put_flash(:error, gettext("Too many reports. Please try again later."))}

      :ok ->
        target_attrs = %{reported_user_id: profile_user.id}

        if Moderation.has_open_report?(user.id, target_attrs) do
          {:noreply,
           socket
           |> assign(:show_report_modal, false)
           |> put_flash(:error, gettext("You have already reported this."))}
        else
          attrs =
            target_attrs
            |> Map.merge(SafetyActions.report_details(params))
            |> Map.put(:reporter_id, user.id)

          case Moderation.create_report(attrs) do
            {:ok, _report} ->
              {:noreply,
               socket
               |> assign(:show_report_modal, false)
               |> put_flash(:info, gettext("Report submitted. Thank you."))}

            {:error, _changeset} ->
              {:noreply, put_flash(socket, :error, gettext("Failed to submit report."))}
          end
        end
    end
  end

  # The button moves below the new items, and is gone after the last of them, so
  # focus goes to the first one the click brought in.
  defp focus_first_new(socket, list, shown) do
    case Enum.at(socket.assigns[list], shown) do
      nil -> socket
      entry -> push_event(socket, "focus", %{id: entry_dom_id(list, entry)})
    end
  end

  defp entry_dom_id(:recent_activity, {:article, article}), do: "article-#{article.slug}"
  defp entry_dom_id(:recent_activity, {:comment, comment}), do: "comment-#{comment.id}"
  defp entry_dom_id(:boosted_activity, {:article, _at, a}), do: "boosted-article-#{a.id}"
  defp entry_dom_id(:boosted_activity, {:comment, _at, c}), do: "boosted-comment-#{c.id}"

  defp load_activity(socket, user_id, limit) do
    viewer = socket.assigns[:current_user]
    results = Content.list_recent_activity_by_user(user_id, limit + 1, viewer: viewer)
    has_more = length(results) > limit and limit < @max_items

    assign(socket,
      recent_activity: Enum.take(results, limit),
      has_more_activity: has_more
    )
  end

  defp load_boosted(socket, user_id, limit) do
    viewer = socket.assigns[:current_user]
    results = Content.list_recent_boosted_by_user(user_id, limit + 1, viewer: viewer)
    has_more = length(results) > limit and limit < @max_items

    assign(socket,
      boosted_activity: Enum.take(results, limit),
      has_more_boosted: has_more
    )
  end

  # The bio is plain text, never Markdown: escaped first, then line breaks and
  # hashtag links (a fixed tag charset) are added. No user HTML reaches `raw/1`.
  # sobelow_skip ["XSS.Raw"]
  defp bio_html(bio) do
    bio
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.safe_to_string()
    |> String.replace("\n", "<br>")
    |> Baudrate.Content.Markdown.linkify_hashtags()
    |> raw()
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  # A moved account has no Follow button to go back to.
  defp after_unfollow_focus(%{moved_to: nil}), do: "user-profile-follow"
  defp after_unfollow_focus(_assigns), do: "user-profile-heading"
end
