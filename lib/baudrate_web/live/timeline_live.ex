defmodule BaudrateWeb.TimelineLive do
  @moduledoc """
  LiveView for the personal timeline page.

  Displays incoming posts from remote actors the user follows, local articles
  from followed users, and comments (both local and from remote actors) on
  articles the user authored or previously commented on. Includes a personal
  info sidebar, a full-featured post composer (markdown toolbar, image uploads
  up to 4 images, optional polls, and a search-based multi-board picker
  backed by `Content.search_boards/2`) that can either cross-post to one or
  more boards or, when no board is selected, create a board-less personal
  article. Also provides inline reply forms for responding to remote timeline
  items via ActivityPub. Subscribes to `Federation.PubSub` for real-time
  updates.

  Each remote timeline item has a "More actions" menu to report the post, and to
  mute, block or report its author (`BaudrateWeb.SafetyActions`).
  """

  use BaudrateWeb, :live_view

  alias Baudrate.Auth
  alias Baudrate.Content
  alias Baudrate.Content.Article
  alias Baudrate.Federation
  alias Baudrate.Federation.TimelineItemReply
  alias Baudrate.Federation.PubSub, as: FederationPubSub
  alias BaudrateWeb.{PollComposer, RateLimits}
  alias BaudrateWeb.InteractionHelpers
  alias BaudrateWeb.SafetyActions

  import BaudrateWeb.Helpers,
    only: [parse_page: 1, parse_id: 1, translate_role: 1, translate_object_type: 1]

  def mount(_params, _session, socket) do
    user = socket.assigns.current_user

    if connected?(socket) do
      FederationPubSub.subscribe_user_timeline(user.id)
    end

    can_post = Auth.can_create_content?(user)

    {article_count, comment_count} = Content.count_user_content_stats(user.id)

    socket =
      socket
      |> assign(
        page_title: gettext("Timeline"),
        wide_layout: true,
        article_count: article_count,
        comment_count: comment_count,
        can_post: can_post,
        replying_to: nil,
        reply_form: to_form(TimelineItemReply.changeset(%TimelineItemReply{}, %{}), as: :reply),
        reply_counts: %{},
        replies: %{},
        forwarding_item_id: nil,
        forwarding_item_type: nil,
        forward_search_results: [],
        forward_search_query: "",
        uploaded_reply_images: [],
        timeline_live_status: "",
        timeline_arrived: 0
      )
      |> SafetyActions.assign_report_modal()
      |> then(fn s ->
        if can_post do
          s
          |> assign(:form, to_form(Content.change_article(), as: :article))
          |> assign(:uploaded_images, [])
          |> assign(:poll_enabled, false)
          |> assign(:poll_options, ["", ""])
          |> assign(:poll_mode, "single")
          |> assign(:poll_expires, "")
          |> assign(:selected_post_boards, [])
          |> assign(:post_board_search_query, "")
          |> assign(:post_board_search_results, [])
          |> allow_upload(:article_images,
            accept: ~w(.jpg .jpeg .png .webp .gif),
            max_entries: 4,
            max_file_size: 8_000_000,
            auto_upload: true,
            progress: &handle_progress/3
          )
        else
          s
        end
      end)
      |> allow_upload(:reply_images,
        accept: ~w(.jpg .jpeg .png .webp .gif),
        max_entries: 4,
        max_file_size: 8_000_000,
        auto_upload: true,
        progress: &handle_reply_image_progress/3
      )

    {:ok, socket}
  end

  def handle_params(params, _uri, socket) do
    user = socket.assigns.current_user
    page = parse_page(params["page"])
    result = Federation.list_timeline_items(user, page: page)

    {:noreply,
     socket |> assign_items(result) |> assign(:replies, %{}) |> assign(:replying_to, nil)}
  end

  def handle_info({:timeline_item_created, _payload}, socket) do
    user = socket.assigns.current_user
    page = socket.assigns.page
    result = Federation.list_timeline_items(user, page: page)

    new_count = result.total - Map.get(socket.assigns, :total, result.total)
    {:noreply, socket |> assign_items(result) |> announce_new_items(new_count)}
  end

  # Defensive catch-all so an unexpected message (e.g. a late task reply or
  # monitor :DOWN) never crashes the LiveView.
  def handle_info(_msg, socket), do: {:noreply, socket}

  # A page of items and the reader's own likes, boosts and counts on them.
  defp assign_items(socket, result) do
    user = socket.assigns.current_user

    # Collect remote timeline item IDs for reply counts
    remote_timeline_item_ids =
      result.items
      |> Enum.filter(&(&1.source == :remote))
      |> Enum.map(& &1.timeline_item.id)

    reply_counts = Federation.count_timeline_item_replies(remote_timeline_item_ids)

    # Collect article IDs for like/boost state
    local_article_ids =
      result.items
      |> Enum.filter(&(&1.source == :local))
      |> Enum.map(& &1.article.id)

    # Collect comment IDs for like/boost state
    local_comment_ids =
      result.items
      |> Enum.filter(&(&1.source == :local_comment))
      |> Enum.map(& &1.comment.id)

    socket
    |> assign(:items, result.items)
    |> assign(:page, result.page)
    |> assign(:total_pages, result.total_pages)
    |> assign(:total, result.total)
    # `aria-setsize`/`aria-posinset` on the feed articles need the page size.
    |> assign(:per_page, result.per_page)
    |> assign(:reply_counts, reply_counts)
    |> assign(:article_liked_ids, Content.article_likes_by_user(user.id, local_article_ids))
    |> assign(:article_boosted_ids, Content.article_boosts_by_user(user.id, local_article_ids))
    |> assign(:article_like_counts, Content.article_like_counts(local_article_ids))
    |> assign(:article_boost_counts, Content.article_boost_counts(local_article_ids))
    |> assign(:comment_liked_ids, Content.comment_likes_by_user(user.id, local_comment_ids))
    |> assign(:comment_boosted_ids, Content.comment_boosts_by_user(user.id, local_comment_ids))
    |> assign(:comment_like_counts, Content.comment_like_counts(local_comment_ids))
    |> assign(:comment_boost_counts, Content.comment_boost_counts(local_comment_ids))
    |> assign(
      :timeline_item_liked_ids,
      Federation.timeline_item_likes_by_user(user.id, remote_timeline_item_ids)
    )
    |> assign(
      :timeline_item_boosted_ids,
      Federation.timeline_item_boosts_by_user(user.id, remote_timeline_item_ids)
    )
  end

  # One identifier per item across the three sources, for its DOM id and its
  # comprehension `:key` (Phase 8D, P8-D6): keyed, a new page or arrival
  # re-renders only the items that changed rather than every one after it.
  defp item_key(%{source: :remote, timeline_item: item}), do: "fi-#{item.id}"
  defp item_key(%{source: :local, article: article}), do: "a-#{article.id}"
  defp item_key(%{source: :local_comment, comment: comment}), do: "c-#{comment.id}"

  # `#timeline-items` is deliberately not a live region (a whole re-rendered feed
  # would be read out); arrivals are summarised in `#timeline-live-status` instead.
  # The count adds up: the same sentence twice would not be announced again.
  defp announce_new_items(socket, new) when new > 0 do
    count = socket.assigns.timeline_arrived + new

    assign(socket,
      timeline_arrived: count,
      timeline_live_status:
        ngettext("%{count} new timeline item", "%{count} new timeline items", count, count: count)
    )
  end

  defp announce_new_items(socket, _count), do: socket

  def handle_event("validate_post", %{"article" => params} = all_params, socket) do
    changeset =
      Content.change_article(%Article{}, params)
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:form, to_form(changeset, as: :article))
     |> PollComposer.assign_poll_params(all_params)}
  end

  def handle_event("submit_post", %{"article" => params} = all_params, socket) do
    user = socket.assigns.current_user

    if user.role.name == "admin" do
      do_create_post(socket, user, params, all_params)
    else
      case RateLimits.check_create_article(user.id) do
        {:error, :rate_limited} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("You are posting too frequently. Please try again later.")
           )}

        :ok ->
          do_create_post(socket, user, params, all_params)
      end
    end
  end

  def handle_event("search_post_boards", %{"value" => query}, socket) do
    selected_ids = MapSet.new(socket.assigns.selected_post_boards, & &1.id)

    results =
      if String.length(String.trim(query)) >= 2 do
        Content.search_boards(query, socket.assigns.current_user)
        |> Enum.reject(&MapSet.member?(selected_ids, &1.id))
      else
        []
      end

    {:noreply,
     socket
     |> assign(:post_board_search_query, query)
     |> assign(:post_board_search_results, results)}
  end

  def handle_event("add_post_board", %{"board-id" => board_id}, socket) do
    with {:ok, id} <- parse_id(board_id),
         %Baudrate.Content.Board{} = board <-
           Enum.find(socket.assigns.post_board_search_results, &(&1.id == id)),
         true <- Content.can_post_in_board?(board, socket.assigns.current_user) do
      selected = socket.assigns.selected_post_boards
      already? = Enum.any?(selected, &(&1.id == board.id))

      new_selected = if already?, do: selected, else: selected ++ [board]

      {:noreply,
       socket
       |> assign(:selected_post_boards, new_selected)
       |> assign(:post_board_search_query, "")
       |> assign(:post_board_search_results, [])
       |> push_event("focus", %{id: "post-board-search-input"})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("remove_post_board", %{"board-id" => board_id}, socket) do
    case parse_id(board_id) do
      {:ok, id} ->
        selected = Enum.reject(socket.assigns.selected_post_boards, &(&1.id == id))

        {:noreply,
         socket
         |> assign(:selected_post_boards, selected)
         |> push_event("focus", %{id: "post-board-search-input"})}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("save_image_alt", %{"id" => image_id} = params, socket) do
    case Content.update_article_image_alt(
           image_id,
           socket.assigns.current_user.id,
           params["value"]
         ) do
      {:ok, image} ->
        {:noreply, replace_image(socket, :uploaded_images, image)}

      {:error, reason} when is_atom(reason) and reason != :not_found ->
        # Refused by the sanction gate or a filter (ADR 0029, ADR 0065): the
        # description is published text once its image is.
        {:noreply,
         put_flash(
           socket,
           :error,
           refusal(socket, reason, gettext("The image description could not be saved."))
         )}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  def handle_event("save_reply_image_alt", %{"id" => image_id} = params, socket) do
    case Federation.update_reply_image_alt(
           image_id,
           socket.assigns.current_user.id,
           params["value"]
         ) do
      {:ok, image} ->
        {:noreply, replace_image(socket, :uploaded_reply_images, image)}

      {:error, reason} when is_atom(reason) and reason != :not_found ->
        # Refused by the sanction gate or a filter (ADR 0029, ADR 0065): the
        # description is published text once its image is.
        {:noreply,
         put_flash(
           socket,
           :error,
           refusal(socket, reason, gettext("The image description could not be saved."))
         )}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  def handle_event("remove_image", %{"id" => id}, socket) do
    uploaded_ids = Enum.map(socket.assigns.uploaded_images, & &1.id)

    with {:ok, image_id} <- parse_id(id),
         true <- image_id in uploaded_ids do
      image = Content.get_article_image!(image_id)
      Content.delete_article_image(image)

      updated = Enum.reject(socket.assigns.uploaded_images, &(&1.id == image_id))

      {:noreply,
       socket
       |> assign(:uploaded_images, updated)
       |> BaudrateWeb.Helpers.focus_upload(:article_images)}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Image not found."))}
    end
  end

  def handle_event("cancel_image_upload", %{"ref" => ref}, socket) do
    {:noreply,
     socket
     |> cancel_upload(:article_images, ref)
     |> BaudrateWeb.Helpers.focus_upload(:article_images)}
  end

  def handle_event("toggle_poll", _params, socket) do
    {:noreply, assign(socket, :poll_enabled, !socket.assigns.poll_enabled)}
  end

  def handle_event("add_poll_option", _params, socket) do
    options = socket.assigns.poll_options

    if length(options) < PollComposer.max_options() do
      {:noreply,
       socket
       |> assign(:poll_options, options ++ [""])
       |> push_event("focus", %{id: "timeline-poll-option-#{length(options)}"})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("remove_poll_option", %{"index" => index}, socket) do
    options = socket.assigns.poll_options

    idx =
      case Integer.parse(index) do
        {n, ""} -> n
        _ -> -1
      end

    if length(options) > 2 do
      # The next option takes the place of the removed one.
      next = idx |> min(length(options) - 2) |> max(0)

      {:noreply,
       socket
       |> assign(:poll_options, List.delete_at(options, idx))
       |> push_event("focus", %{id: "timeline-poll-option-#{next}"})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_reply", %{"id" => timeline_item_id_str}, socket) do
    case parse_id(timeline_item_id_str) do
      :error ->
        {:noreply, socket}

      {:ok, timeline_item_id} ->
        if socket.assigns.replying_to == timeline_item_id do
          socket = clear_uploaded_reply_images(socket)

          {:noreply,
           socket
           |> assign(:replying_to, nil)
           |> assign(:replies, %{})}
        else
          socket = clear_uploaded_reply_images(socket)
          replies = accessible_replies(socket.assigns.current_user, timeline_item_id)

          {:noreply,
           socket
           |> assign(:replying_to, timeline_item_id)
           |> assign(
             :reply_form,
             to_form(TimelineItemReply.changeset(%TimelineItemReply{}, %{}), as: :reply)
           )
           |> assign(:replies, %{timeline_item_id => replies})}
        end
    end
  end

  def handle_event("validate_reply", %{"reply" => params}, socket) do
    changeset =
      TimelineItemReply.changeset(%TimelineItemReply{}, params)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :reply_form, to_form(changeset, as: :reply))}
  end

  def handle_event("submit_reply", %{"reply" => params, "timeline_item_id" => fi_id_str}, socket) do
    case parse_id(fi_id_str) do
      :error ->
        {:noreply, socket}

      {:ok, timeline_item_id} ->
        user = socket.assigns.current_user

        case RateLimits.check_timeline_reply(user.id) do
          {:error, :rate_limited} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               gettext("You are replying too frequently. Please try again later.")
             )}

          :ok ->
            case Baudrate.Repo.get(Federation.TimelineItem, timeline_item_id) do
              nil ->
                {:noreply, put_flash(socket, :error, gettext("Timeline item not found."))}

              timeline_item ->
                do_create_reply(socket, timeline_item, user, params["body"] || "",
                  image_ids: Enum.map(socket.assigns.uploaded_reply_images, & &1.id),
                  summary: params["summary"]
                )
            end
        end
    end
  end

  def handle_event("open_report_modal", params, socket),
    do: {:noreply, SafetyActions.open_report_modal(socket, params)}

  def handle_event("close_report_modal", _params, socket),
    do: {:noreply, SafetyActions.assign_report_modal(socket)}

  def handle_event("submit_report", %{"reason" => _} = params, socket),
    do: {:noreply, SafetyActions.submit_report(socket, params)}

  # Blocking or muting hides the account's items, so the page is reloaded and
  # focus moves to the timeline heading (the control that had focus is gone).
  def handle_event(event, %{"id" => id}, socket)
      when event in ["block_remote_actor", "mute_remote_actor"] do
    action = if event == "block_remote_actor", do: :block, else: :mute

    case SafetyActions.remote_actor_action(socket, action, id) do
      {:ok, socket} ->
        {:noreply,
         socket
         |> push_patch(to: ~p"/timeline?page=#{socket.assigns.page}")
         |> push_event("focus", %{id: "timeline-heading"})}

      {:error, socket} ->
        {:noreply, socket}
    end
  end

  def handle_event("toggle_article_like", %{"id" => id}, socket) do
    InteractionHelpers.handle_toggle_with_counts(
      socket,
      id,
      &Content.toggle_article_like/2,
      &Content.article_like_counts/1,
      :article_liked_ids,
      :article_like_counts,
      InteractionHelpers.article_like_opts()
    )
  end

  def handle_event("toggle_article_boost", %{"id" => id}, socket) do
    InteractionHelpers.handle_toggle_with_counts(
      socket,
      id,
      &Content.toggle_article_boost/2,
      &Content.article_boost_counts/1,
      :article_boosted_ids,
      :article_boost_counts,
      InteractionHelpers.article_boost_opts()
    )
  end

  def handle_event("toggle_comment_like", %{"id" => id}, socket) do
    InteractionHelpers.handle_toggle_with_counts(
      socket,
      id,
      &Content.toggle_comment_like/2,
      &Content.comment_like_counts/1,
      :comment_liked_ids,
      :comment_like_counts,
      InteractionHelpers.comment_like_opts()
    )
  end

  def handle_event("toggle_comment_boost", %{"id" => id}, socket) do
    InteractionHelpers.handle_toggle_with_counts(
      socket,
      id,
      &Content.toggle_comment_boost/2,
      &Content.comment_boost_counts/1,
      :comment_boosted_ids,
      :comment_boost_counts,
      InteractionHelpers.comment_boost_opts()
    )
  end

  def handle_event("toggle_timeline_item_like", %{"id" => id}, socket) do
    InteractionHelpers.handle_toggle_mapset(
      socket,
      id,
      &Federation.toggle_timeline_item_like/2,
      :timeline_item_liked_ids,
      gettext("Failed to toggle like.")
    )
  end

  def handle_event("toggle_timeline_item_boost", %{"id" => id}, socket) do
    InteractionHelpers.handle_toggle_mapset(
      socket,
      id,
      &Federation.toggle_timeline_item_boost/2,
      :timeline_item_boosted_ids,
      gettext("Failed to toggle boost.")
    )
  end

  def handle_event("cancel_reply", _params, socket) do
    socket = clear_uploaded_reply_images(socket)

    {:noreply,
     socket
     |> focus_reply_button(socket.assigns.replying_to)
     |> assign(:replying_to, nil)
     |> assign(:replies, %{})}
  end

  def handle_event("remove_reply_image", %{"id" => id}, socket) do
    uploaded_ids = Enum.map(socket.assigns.uploaded_reply_images, & &1.id)

    with {:ok, image_id} <- parse_id(id),
         true <- image_id in uploaded_ids do
      image = Federation.get_reply_image!(image_id)
      Federation.delete_reply_image(image)

      updated = Enum.reject(socket.assigns.uploaded_reply_images, &(&1.id == image_id))

      {:noreply,
       socket
       |> assign(:uploaded_reply_images, updated)
       |> BaudrateWeb.Helpers.focus_upload(:reply_images)}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Image not found."))}
    end
  end

  def handle_event("cancel_reply_image_upload", %{"ref" => ref}, socket) do
    {:noreply,
     socket
     |> cancel_upload(:reply_images, ref)
     |> BaudrateWeb.Helpers.focus_upload(:reply_images)}
  end

  def handle_event(
        "toggle_forward_search",
        %{"id" => id_str, "type" => type},
        socket
      ) do
    case parse_id(id_str) do
      {:ok, id} ->
        if socket.assigns.forwarding_item_id == id and socket.assigns.forwarding_item_type == type do
          {:noreply,
           socket
           |> close_forward_search()}
        else
          {:noreply,
           socket
           |> assign(:forwarding_item_id, id)
           |> assign(:forwarding_item_type, type)
           |> assign(:forward_search_results, [])
           |> assign(:forward_search_query, "")
           |> push_event("focus", %{id: forward_input_id(type, id)})}
        end

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("cancel_forward_search", _params, socket) do
    {:noreply, close_forward_search(socket)}
  end

  def handle_event("search_forward_board", %{"query" => query}, socket) do
    results =
      if String.length(String.trim(query)) >= 2 do
        Content.search_boards(query, socket.assigns.current_user)
      else
        []
      end

    {:noreply,
     socket
     |> assign(:forward_search_query, query)
     |> assign(:forward_search_results, results)}
  end

  def handle_event("forward_to_board", %{"board-id" => board_id_str}, socket) do
    user = socket.assigns.current_user
    item_id = socket.assigns.forwarding_item_id
    item_type = socket.assigns.forwarding_item_type

    with {:ok, board_id} <- parse_id(board_id_str),
         {:ok, board} <- Content.get_board(board_id) do
      result =
        case {BaudrateWeb.ArticleHelpers.check_forward_rate_limit(user), item_type} do
          {{:error, :rate_limited} = limited, _} ->
            limited

          {:ok, "timeline_item"} ->
            case Baudrate.Repo.get(Federation.TimelineItem, item_id) do
              nil -> {:error, :not_found}
              timeline_item -> Content.forward_timeline_item_to_board(timeline_item, board, user)
            end

          {:ok, "comment"} ->
            case Baudrate.Repo.get(Baudrate.Content.Comment, item_id) do
              nil -> {:error, :not_found}
              comment -> Content.forward_comment_to_board(comment, board, user)
            end

          {:ok, _} ->
            {:error, :unknown_type}
        end

      case result do
        {:ok, _article} ->
          {:noreply,
           socket
           |> close_forward_search()
           |> put_flash(:info, gettext("Forwarded to board."))}

        {:error, :rate_limited} ->
          {:noreply,
           put_flash(socket, :error, gettext("Too many actions. Please try again later."))}

        {:error, :unauthorized} ->
          {:noreply, put_flash(socket, :error, gettext("Not authorized."))}

        {:error, :cannot_post} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("You do not have permission to post in this board.")
           )}

        _ ->
          {:noreply, put_flash(socket, :error, gettext("Failed to forward."))}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Board not found."))}
    end
  end

  # Defence in depth, not a fix for a live leak: the id comes from the client,
  # and although the template only renders replies for items on the viewer's
  # own page — so nothing loaded for an inaccessible id reaches the browser
  # today — that is a property of the template, not of this handler. Applying
  # the same gate as liking, boosting and replying
  # (`Federation.timeline_item_accessible?/2`) keeps the invariant local, so a
  # future template that does render `@replies` cannot turn this into one.
  defp accessible_replies(user, timeline_item_id) do
    case Baudrate.Repo.get(Federation.TimelineItem, timeline_item_id) do
      nil ->
        []

      timeline_item ->
        if Federation.timeline_item_accessible?(user, timeline_item) do
          Federation.list_timeline_item_replies(timeline_item_id)
        else
          []
        end
    end
  end

  # Closing the reply form removes the button that had focus.
  defp focus_reply_button(socket, nil), do: socket

  defp focus_reply_button(socket, id),
    do: push_event(socket, "focus", %{id: "timeline-item-reply-#{id}"})

  defp do_create_reply(socket, timeline_item, user, body, opts) do
    case Federation.create_timeline_item_reply(timeline_item, user, body, opts) do
      {:ok, _reply} ->
        replies = Federation.list_timeline_item_replies(timeline_item.id)
        count = length(replies)

        {:noreply,
         socket
         |> put_flash(:info, gettext("Reply sent!"))
         |> focus_reply_button(timeline_item.id)
         |> assign(:replying_to, nil)
         |> assign(:replies, %{})
         |> assign(:uploaded_reply_images, [])
         |> update(:reply_counts, &Map.put(&1, timeline_item.id, count))}

      # The context refuses replies to soft-deleted items and to items outside
      # the user's timeline; both surface as `:not_found` so neither confirms the
      # existence of an item the user cannot reach.
      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, gettext("Timeline item not found."))}

      {:error, :blocked} ->
        {:noreply, put_flash(socket, :error, BaudrateWeb.Helpers.blocked_interaction_message())}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, refusal(socket, reason, gettext("Failed to send reply.")))}
    end
  end

  defp do_create_post(socket, user, params, all_params) do
    board_ids = Enum.map(socket.assigns.selected_post_boards, & &1.id)

    # Re-authorize every selected board server-side at submit time. The
    # search+add flow already checks permissions, but a permission could
    # have been revoked between selection and submission, and this guard
    # also protects future refactors that might accept client-submitted
    # board IDs directly.
    case Content.authorize_post_in_boards(user, board_ids) do
      {:ok, _boards} ->
        finish_create_post(socket, user, params, board_ids, all_params)

      {:error, :forbidden} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("You are not allowed to post in one or more of the selected boards.")
         )}

      {:error, :not_found} ->
        {:noreply,
         put_flash(socket, :error, gettext("One of the selected boards no longer exists."))}
    end
  end

  defp finish_create_post(socket, user, params, board_ids, all_params) do
    slug = Content.generate_slug(params["title"] || "")

    # Allow-list the form fields: everything else (`ap_id`, `url`,
    # `published_at`, ...) is server-owned and must not come from the client.
    attrs =
      params
      |> Map.take(~w(title body forwardable visibility summary))
      |> Map.put("slug", slug)
      |> Map.put("user_id", user.id)

    image_ids = Enum.map(socket.assigns.uploaded_images, & &1.id)
    poll_opts = build_poll_opts(socket, all_params)

    case Content.submit_article(attrs, board_ids, [image_ids: image_ids] ++ poll_opts) do
      {:ok, %{article: _article}} ->
        {:noreply, socket |> put_flash(:info, gettext("Article posted!")) |> reset_composer(user)}

      # Waiting for a moderator (ADR 0065). The uploads stay: the held row
      # names them.
      {:held, _held} ->
        {:noreply,
         socket
         |> put_flash(:info, BaudrateWeb.Helpers.held_post_message())
         |> reset_composer(user)}

      {:error, :article, changeset, _} ->
        {:noreply, assign(socket, :form, to_form(changeset, as: :article))}

      {:error, :poll, changeset, _} ->
        {:noreply,
         socket
         |> assign(
           :form,
           to_form(Content.change_article(%Article{}, params), as: :article)
         )
         |> put_flash(:error, format_poll_errors(changeset))}

      # Refused by a gate (ADR 0029, ADR 0064): say why, and keep what was
      # written — a new member told about the link limit has to be able to
      # take a link out rather than type the post again.
      {:error, :account, reason, _} ->
        {:noreply,
         socket
         |> assign(:form, to_form(Content.change_article(%Article{}, params), as: :article))
         |> put_flash(:error, refusal(socket, reason, gettext("Failed to create article.")))}

      {:error, _, _, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to create article."))}
    end
  end

  # After a post is published or held: an empty composer and a fresh page.
  defp reset_composer(socket, user) do
    result = Federation.list_timeline_items(user, page: socket.assigns.page)

    socket
    |> assign(:form, to_form(Content.change_article(), as: :article))
    |> assign(:uploaded_images, [])
    |> assign(:poll_enabled, false)
    |> assign(:poll_options, ["", ""])
    |> assign(:poll_mode, "single")
    |> assign(:poll_expires, "")
    |> assign(:selected_post_boards, [])
    |> assign(:post_board_search_query, "")
    |> assign(:post_board_search_results, [])
    |> assign(:items, result.items)
    |> assign(:total_pages, result.total_pages)
    |> assign(:total, result.total)
    # `aria-setsize`/`aria-posinset` on the feed articles need the page size.
    |> assign(:per_page, result.per_page)
    |> assign(:article_count, elem(Content.count_user_content_stats(user.id), 0))
  end

  # What a remote post shows: its text, images and media links, all of it
  # behind the content warning when there is one (ADR 0052).
  attr :item, :map, required: true
  attr :class, :any, default: nil

  defp remote_post_body(assigns) do
    ~H"""
    <p class={["timeline-item-body text-sm text-base-content/80 break-words", @class]}>
      {BaudrateWeb.LinkedData.excerpt(@item.body_html || @item.body)}
    </p>

    <div
      :if={timeline_images(@item) != []}
      class="timeline-item-images grid grid-cols-2 sm:grid-cols-4 gap-2 mt-2"
    >
      <a
        :for={att <- timeline_images(@item)}
        href={att["url"]}
        target="_blank"
        rel="nofollow noopener noreferrer"
      >
        <img
          src={Baudrate.Media.Proxy.url(att["url"])}
          alt={attachment_name(att) || gettext("Image attachment")}
          class="w-full aspect-square object-cover rounded-lg border border-base-300"
          loading="lazy"
        />
      </a>
    </div>

    <%!-- Video and audio are links, never players: proxying arbitrarily
    large files is not what the media proxy is for, and embedding them
    would be the hotlink it exists to prevent (ADR 0052). --%>
    <div :if={timeline_media(@item) != []} class="timeline-item-media flex flex-col gap-1 mt-2">
      <a
        :for={att <- timeline_media(@item)}
        href={att["url"]}
        target="_blank"
        rel="nofollow noopener noreferrer"
        class="timeline-item-media-link btn btn-ghost btn-xs justify-start gap-2"
      >
        <.icon name="hero-play-circle" class="size-4 shrink-0" />
        <span class="truncate">{attachment_name(att) || gettext("Media attachment")}</span>
      </a>
    </div>
    """
  end

  attr :reply, :map, required: true

  defp reply_body(assigns) do
    ~H"""
    <p class="timeline-reply-body text-sm text-base-content/80 mt-0.5">
      {BaudrateWeb.LinkedData.excerpt(@reply.body_html || @reply.body)}
    </p>
    <div
      :if={is_list(@reply.images) && @reply.images != []}
      class={[
        "timeline-reply-images grid gap-1 mt-1",
        length(@reply.images) == 1 && "grid-cols-1",
        length(@reply.images) >= 2 && "grid-cols-2"
      ]}
    >
      <a
        :for={img <- @reply.images}
        href={Baudrate.Content.ArticleImageStorage.image_url(img.filename)}
        target="_blank"
        rel="noopener"
        class="block overflow-hidden rounded-md"
        aria-label={image_link_label(img, @reply.images)}
      >
        <%!-- alt="" — the link carries the description. --%>
        <img
          src={Baudrate.Content.ArticleImageStorage.image_url(img.filename)}
          width={img.width}
          height={img.height}
          loading="lazy"
          class="w-full h-auto rounded-md border border-base-300"
          alt=""
        />
      </a>
    </div>
    """
  end

  # An `attachments` row carries both kinds since Phase 3E, told apart by
  # `media_type`: an image is proxied, a video or audio file is a link.
  defp timeline_images(%{attachments: attachments}) do
    Enum.reject(attachments, &Baudrate.Federation.AttachmentExtractor.playable?(&1["media_type"]))
  end

  defp timeline_media(%{attachments: attachments}) do
    Enum.filter(attachments, &Baudrate.Federation.AttachmentExtractor.playable?(&1["media_type"]))
  end

  # A row stored before the name was checked may hold anything here.
  defp attachment_name(%{"name" => name}) when is_binary(name), do: name
  defp attachment_name(_), do: nil

  # Focus goes back to the button that opened the panel.
  defp close_forward_search(socket) do
    %{forwarding_item_id: id, forwarding_item_type: type} = socket.assigns

    socket
    |> assign(:forwarding_item_id, nil)
    |> assign(:forwarding_item_type, nil)
    |> assign(:forward_search_results, [])
    |> assign(:forward_search_query, "")
    |> push_event("focus", %{id: forward_button_id(type, id)})
  end

  defp forward_input_id("comment", id), do: "timeline-forward-input-comment-#{id}"
  defp forward_input_id(_type, id), do: "timeline-forward-input-#{id}"

  defp forward_button_id("comment", id), do: "timeline-comment-forward-#{id}"
  defp forward_button_id(_type, id), do: "timeline-item-forward-#{id}"

  defp forwarding?(assigns, type, id),
    do: assigns.forwarding_item_type == type and assigns.forwarding_item_id == id

  # The name a screen reader gives the whole item: who, what, and when. A title
  # the reader's muted words hide on the page is left out here too (ADR 0073).
  defp timeline_item_label(item, matchers, viewer_id) do
    {author, title, texts, at, own?} = label_parts(item, viewer_id)
    title = if muted?(matchers, texts, own?), do: nil, else: title

    [author && display_name(author), title, booster_label(item), format_datetime(at)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" — ")
  end

  defp label_parts(%{source: :remote, timeline_item: post}, _viewer_id) do
    {post.remote_actor, post.title,
     [post.title, post.summary, {:html, post.body_html || post.body}], post.published_at, false}
  end

  defp label_parts(%{source: :local, article: article}, viewer_id) do
    {article.user, article.title, [article.title, article.summary, {:html, article.body}],
     article.inserted_at, article.user_id == viewer_id}
  end

  defp label_parts(%{source: :local_comment, comment: comment}, viewer_id) do
    title = comment.article && comment.article.title

    {comment.user || comment.remote_actor, title && gettext("Comment on %{title}", title: title),
     [title, comment.summary, {:html, comment.body_html || comment.body}], comment.inserted_at,
     comment.user_id == viewer_id}
  end

  defp booster_label(%{
         source: :remote,
         timeline_item: %{activity_type: "Announce", boosted_by_actor: %{} = booster}
       }),
       do: gettext("boosted by %{name}", name: display_name(booster))

  defp booster_label(_item), do: nil

  defp reply_count(assigns, timeline_item_id) do
    Map.get(assigns.reply_counts, timeline_item_id, 0)
  end

  defp handle_reply_image_progress(:reply_images, entry, socket) do
    max = Baudrate.Federation.TimelineItemReplyImage.max_images_per_reply()

    if entry.done? and length(socket.assigns.uploaded_reply_images) < max do
      user = socket.assigns.current_user

      case consume_uploaded_entry(socket, entry, fn %{path: path} ->
             case Content.process_composer_image(user, path) do
               {:ok, file_info} ->
                 attrs = Map.merge(file_info, %{user_id: user.id})

                 case Federation.create_reply_image(attrs) do
                   {:ok, image} -> {:ok, image}
                   {:error, _} -> {:ok, :error}
                 end

               {:error, reason} ->
                 {:ok, {:refused, reason}}
             end
           end) do
        :error ->
          {:noreply, socket}

        # Refused before the decode (the interaction gate or the upload
        # limits), or not an image we can read: say so instead of dropping it.
        {:refused, reason} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             BaudrateWeb.Helpers.refusal_message(
               reason,
               user,
               gettext("The image could not be added.")
             )
           )}

        image ->
          {:noreply,
           assign(socket, :uploaded_reply_images, socket.assigns.uploaded_reply_images ++ [image])}
      end
    else
      {:noreply, socket}
    end
  end

  defp clear_uploaded_reply_images(socket) do
    for image <- socket.assigns.uploaded_reply_images do
      Federation.delete_reply_image(image)
    end

    assign(socket, :uploaded_reply_images, [])
  end

  defp handle_progress(:article_images, entry, socket) do
    max = Baudrate.Content.ArticleImage.max_images_per_article()

    if entry.done? and length(socket.assigns.uploaded_images) < max do
      user = socket.assigns.current_user

      case consume_uploaded_entry(socket, entry, fn %{path: path} ->
             case Content.process_composer_image(user, path) do
               {:ok, file_info} ->
                 attrs = Map.merge(file_info, %{user_id: user.id})

                 case Content.create_article_image(attrs) do
                   {:ok, image} -> {:ok, image}
                   {:error, _} -> {:ok, :error}
                 end

               {:error, reason} ->
                 {:ok, {:refused, reason}}
             end
           end) do
        :error ->
          {:noreply, socket}

        # Refused before the decode (the interaction gate or the upload
        # limits), or not an image we can read: say so instead of dropping it.
        {:refused, reason} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             BaudrateWeb.Helpers.refusal_message(
               reason,
               user,
               gettext("The image could not be added.")
             )
           )}

        image ->
          {:noreply, assign(socket, :uploaded_images, socket.assigns.uploaded_images ++ [image])}
      end
    else
      {:noreply, socket}
    end
  end

  defp build_poll_opts(socket, all_params) do
    if socket.assigns.poll_enabled do
      poll_options = all_params["poll_options"] || %{}
      poll_mode = all_params["poll_mode"] || "single"
      poll_expires = all_params["poll_expires"] || ""

      option_texts =
        poll_options
        |> Enum.sort_by(fn {k, _v} ->
          case Integer.parse(k) do
            {n, ""} -> n
            _ -> 0
          end
        end)
        |> Enum.map(fn {_k, v} -> v end)
        |> Enum.reject(&(String.trim(&1) == ""))

      if option_texts == [] do
        []
      else
        options =
          option_texts
          |> Enum.with_index()
          |> Enum.map(fn {text, idx} -> %{text: text, position: idx} end)

        closes_at = parse_poll_expires(poll_expires)

        poll_attrs = %{mode: poll_mode, closes_at: closes_at, options: options}
        [poll: poll_attrs]
      end
    else
      []
    end
  end

  defp parse_poll_expires(""), do: nil

  defp parse_poll_expires(duration) do
    seconds =
      case duration do
        "1h" -> 3600
        "6h" -> 6 * 3600
        "1d" -> 24 * 3600
        "3d" -> 3 * 24 * 3600
        "7d" -> 7 * 24 * 3600
        _ -> nil
      end

    if seconds do
      DateTime.utc_now()
      |> DateTime.add(seconds, :second)
      |> DateTime.truncate(:second)
    end
  end

  defp format_poll_errors(%Ecto.Changeset{} = changeset) do
    errors = Ecto.Changeset.traverse_errors(changeset, &translate_error/1)

    cond do
      errors[:options] ->
        gettext("Poll: %{error}", error: List.first(List.flatten(List.wrap(errors[:options]))))

      errors[:mode] ->
        gettext("Poll: %{error}", error: List.first(errors[:mode]))

      true ->
        gettext("Failed to create poll.")
    end
  end

  defp upload_error_to_string(err),
    do: BaudrateWeb.Helpers.upload_error_to_string(err, max_size: "8 MB", max_files: 4)

  # A member refused by the interaction gate is told which restriction stands
  # and until when; anything else keeps the caller's own message (ADR 0029).
  defp refusal(socket, reason, fallback) do
    BaudrateWeb.Helpers.refusal_message(reason, socket.assigns[:current_user], fallback)
  end

  # Swap the saved row back into the list the composer renders, so the
  # thumbnail's own alt text matches what was just typed. The input itself is
  # `phx-update="ignore"` and is not patched by this.
  defp replace_image(socket, key, image) do
    updated = Enum.map(socket.assigns[key], fn i -> if i.id == image.id, do: image, else: i end)
    assign(socket, key, updated)
  end
end
