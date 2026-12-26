defmodule BaudrateWeb.Admin.ModerationLive do
  @moduledoc """
  LiveView for the moderation queue.

  Accessible to both admin and moderator roles. Displays content
  reports with filtering, resolution, and dismissal actions. A moderator does
  not see reports about someone who moderates where the content is, themselves
  included; those wait for an admin (`Baudrate.Moderation.Recusal`).
  """

  use BaudrateWeb, :live_view

  on_mount {BaudrateWeb.AuthHooks, :require_admin_or_moderator}

  alias Baudrate.Content
  alias Baudrate.Moderation
  alias Baudrate.Notification.Hooks
  alias BaudrateWeb.RateLimits

  @statuses ~w(open resolved dismissed)
  import BaudrateWeb.Helpers,
    only: [
      parse_id: 1,
      parse_page: 1,
      translate_report_status: 1
    ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       status_filter: "open",
       page: 1,
       total_pages: 1,
       selected_report_ids: MapSet.new(),
       bulk_resolve_note: "",
       show_bulk_resolve_modal: false,
       held_count: Baudrate.Moderation.HeldPosts.count_pending(socket.assigns.current_user),
       page_title: gettext("Admin Moderation")
     )}
  end

  # Status and page live in the URL, so a moderator can link to a page of the
  # queue and the pager works like every other paginated page.
  @impl true
  def handle_params(params, _uri, socket) do
    status = if params["status"] in @statuses, do: params["status"], else: "open"

    {:noreply,
     socket
     |> assign(status_filter: status, page: parse_page(params["page"]))
     |> assign(selected_report_ids: MapSet.new())
     |> load_reports()}
  end

  @impl true
  def handle_event("filter", %{"status" => status}, socket) do
    {:noreply, push_patch(socket, to: ~p"/admin/moderation?status=#{status}")}
  end

  @impl true
  def handle_event("resolve", %{"report_id" => id, "note" => note}, socket) do
    case parse_id(id) do
      :error -> {:noreply, socket}
      {:ok, report_id} -> do_resolve(socket, report_id, note)
    end
  end

  @impl true
  def handle_event("dismiss", %{"id" => id}, socket) do
    case parse_id(id) do
      :error -> {:noreply, socket}
      {:ok, report_id} -> do_dismiss(socket, report_id)
    end
  end

  @impl true
  def handle_event("delete_content", %{"type" => "article", "id" => id} = params, socket) do
    case parse_id(id) do
      :error ->
        {:noreply, socket}

      {:ok, article_id} ->
        do_delete_article(
          socket,
          article_id,
          params
        )
    end
  end

  @impl true
  def handle_event("delete_content", %{"type" => "comment", "id" => id} = params, socket) do
    case parse_id(id) do
      :error ->
        {:noreply, socket}

      {:ok, comment_id} ->
        do_delete_comment(
          socket,
          comment_id,
          params
        )
    end
  end

  @impl true
  def handle_event("toggle_select_report", %{"id" => id}, socket) do
    case parse_id(id) do
      :error ->
        {:noreply, socket}

      {:ok, report_id} ->
        selected =
          if MapSet.member?(socket.assigns.selected_report_ids, report_id),
            do: MapSet.delete(socket.assigns.selected_report_ids, report_id),
            else: MapSet.put(socket.assigns.selected_report_ids, report_id)

        {:noreply, assign(socket, :selected_report_ids, selected)}
    end
  end

  @impl true
  def handle_event("toggle_select_all_reports", _params, socket) do
    all_ids = MapSet.new(socket.assigns.reports, & &1.id)

    selected =
      if MapSet.subset?(all_ids, socket.assigns.selected_report_ids),
        do: MapSet.difference(socket.assigns.selected_report_ids, all_ids),
        else: MapSet.union(socket.assigns.selected_report_ids, all_ids)

    {:noreply, assign(socket, :selected_report_ids, selected)}
  end

  @impl true
  def handle_event("show_bulk_resolve_modal", _params, socket) do
    {:noreply, assign(socket, show_bulk_resolve_modal: true, bulk_resolve_note: "")}
  end

  @impl true
  def handle_event("cancel_bulk_resolve", _params, socket) do
    {:noreply, assign(socket, show_bulk_resolve_modal: false, bulk_resolve_note: "")}
  end

  @impl true
  def handle_event("update_bulk_resolve_note", %{"note" => note}, socket) do
    {:noreply, assign(socket, :bulk_resolve_note, note)}
  end

  @impl true
  def handle_event("confirm_bulk_resolve", _params, socket) do
    admin_id = socket.assigns.current_user.id
    note = socket.assigns.bulk_resolve_note

    count =
      Enum.reduce(socket.assigns.selected_report_ids, 0, fn report_id, acc ->
        report = Moderation.get_report!(report_id)

        case Moderation.resolve_report(report, admin_id, note) do
          {:ok, resolved} ->
            Hooks.notify_report_reviewed(resolved)

            Moderation.log_action(admin_id, "resolve_report",
              target_type: "report",
              target_id: report.id,
              details: %{"note" => note, "bulk" => true}
            )

            acc + 1

          {:error, _} ->
            acc
        end
      end)

    {:noreply,
     socket
     |> assign(
       selected_report_ids: MapSet.new(),
       show_bulk_resolve_modal: false,
       bulk_resolve_note: ""
     )
     |> put_flash(
       :info,
       ngettext(
         "%{count} report resolved.",
         "%{count} reports resolved.",
         count,
         count: count
       )
     )
     |> load_reports()
     |> push_event("focus", %{id: "admin-moderation-heading"})}
  end

  @impl true
  def handle_event("bulk_dismiss", _params, socket) do
    admin_id = socket.assigns.current_user.id

    count =
      Enum.reduce(socket.assigns.selected_report_ids, 0, fn report_id, acc ->
        report = Moderation.get_report!(report_id)

        case Moderation.dismiss_report(report, admin_id) do
          {:ok, _} ->
            Moderation.log_action(admin_id, "dismiss_report",
              target_type: "report",
              target_id: report.id,
              details: %{"bulk" => true}
            )

            acc + 1

          {:error, _} ->
            acc
        end
      end)

    {:noreply,
     socket
     |> assign(:selected_report_ids, MapSet.new())
     |> put_flash(
       :info,
       ngettext(
         "%{count} report dismissed.",
         "%{count} reports dismissed.",
         count,
         count: count
       )
     )
     |> load_reports()
     |> push_event("focus", %{id: "admin-moderation-heading"})}
  end

  @impl true
  def handle_event("send_flag", %{"id" => id}, socket) do
    case parse_id(id) do
      :error -> {:noreply, socket}
      {:ok, report_id} -> do_send_flag(socket, report_id)
    end
  end

  defp do_resolve(socket, report_id, note) do
    report = Moderation.get_report!(report_id)

    case Moderation.resolve_report(report, socket.assigns.current_user.id, note) do
      {:ok, resolved} ->
        Hooks.notify_report_reviewed(resolved)

        Moderation.log_action(socket.assigns.current_user.id, "resolve_report",
          target_type: "report",
          target_id: report.id,
          details: %{"note" => note}
        )

        {:noreply,
         socket
         |> put_flash(:info, gettext("Report resolved."))
         |> load_reports()
         |> push_event("focus", %{id: "admin-moderation-heading"})}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to resolve report."))}
    end
  end

  defp do_dismiss(socket, report_id) do
    report = Moderation.get_report!(report_id)

    case Moderation.dismiss_report(report, socket.assigns.current_user.id) do
      {:ok, _} ->
        Moderation.log_action(socket.assigns.current_user.id, "dismiss_report",
          target_type: "report",
          target_id: report.id
        )

        {:noreply,
         socket
         |> put_flash(:info, gettext("Report dismissed."))
         |> load_reports()
         |> push_event("focus", %{id: "admin-moderation-heading"})}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to dismiss report."))}
    end
  end

  # The report this deletion was made from: its category is the reason the
  # author is told. Found among the ones on the page, and only when it is about
  # this very content, so nothing here trusts an id from the client.
  defp report(socket, params, content) do
    with id when is_binary(id) <- params["report"],
         {:ok, report_id} <- parse_id(id) do
      Enum.find(
        socket.assigns.reports,
        &(&1.id == report_id and Moderation.report_about?(&1, content))
      )
    else
      _ -> nil
    end
  end

  # Two things this path lacked: the 100-per-5-minutes bucket that exists so a
  # stolen moderator session cannot script deletions as fast as the database
  # allows, and any permission check at all — it deleted by client-supplied
  # id, so a role later added to `:require_admin_or_moderator` would inherit
  # unrestricted delete. The sibling queue at `BaudrateWeb.ModerationLive`
  # already checks `can_delete_article?/2`.
  defp do_delete_article(socket, article_id, params) do
    user = socket.assigns.current_user

    cond do
      RateLimits.check_moderator_delete(user.id) != :ok ->
        {:noreply, put_flash(socket, :error, gettext("Too many actions. Try again shortly."))}

      not deletable_article?(user, article_id) ->
        {:noreply, put_flash(socket, :error, gettext("You are not allowed to do that."))}

      true ->
        delete_article_now(socket, article_id, params)
    end
  end

  defp deletable_article?(user, article_id) do
    case Content.get_article(article_id) do
      nil -> true
      article -> Content.can_delete_article?(user, article)
    end
  end

  defp delete_article_now(socket, article_id, params) do
    case Content.get_article(article_id) do
      gone when is_nil(gone) or not is_nil(gone.deleted_at) ->
        {:noreply, put_flash(socket, :error, gettext("Article not found."))}

      article ->
        report = report(socket, params, article)
        if report, do: Moderation.capture_evidence(report, article)

        case Content.soft_delete_article(article, deleted_by: socket.assigns.current_user.id) do
          {:ok, _} ->
            Hooks.notify_content_removed(
              article,
              socket.assigns.current_user.id,
              report && report.category
            )

            Moderation.log_action(socket.assigns.current_user.id, "delete_article",
              target_type: "article",
              target_id: article.id,
              details: %{"title" => article.title}
            )

            {:noreply,
             socket
             |> put_flash(:info, gettext("Article deleted."))
             |> load_reports()
             |> focus_report(report)}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, gettext("Failed to delete article."))}
        end
    end
  end

  # The delete button is gone and the report is still open: on to resolving it.
  defp focus_report(socket, %{id: id}),
    do: push_event(socket, "focus", %{id: "admin-moderation-resolve-note-#{id}"})

  defp focus_report(socket, _no_report),
    do: push_event(socket, "focus", %{id: "admin-moderation-heading"})

  defp do_delete_comment(socket, comment_id, params) do
    user = socket.assigns.current_user

    cond do
      RateLimits.check_moderator_delete(user.id) != :ok ->
        {:noreply, put_flash(socket, :error, gettext("Too many actions. Try again shortly."))}

      not deletable_comment?(user, comment_id) ->
        {:noreply, put_flash(socket, :error, gettext("You are not allowed to do that."))}

      true ->
        delete_comment_now(socket, comment_id, params)
    end
  end

  # Deleting a comment needs rights on every board its article is in (P1-D5),
  # which is why the predicate takes the article too.
  defp deletable_comment?(user, comment_id) do
    case Content.get_comment(comment_id) do
      nil ->
        true

      comment ->
        case Content.get_article(comment.article_id) do
          nil -> true
          article -> Content.can_delete_comment?(user, comment, article)
        end
    end
  end

  defp delete_comment_now(socket, comment_id, params) do
    case Content.get_comment(comment_id) do
      gone when is_nil(gone) or not is_nil(gone.deleted_at) ->
        {:noreply, put_flash(socket, :error, gettext("Comment not found."))}

      comment ->
        report = report(socket, params, comment)
        if report, do: Moderation.capture_evidence(report, comment)

        case Content.soft_delete_comment(comment, deleted_by: socket.assigns.current_user.id) do
          {:ok, _} ->
            Hooks.notify_content_removed(
              comment,
              socket.assigns.current_user.id,
              report && report.category
            )

            Moderation.log_action(socket.assigns.current_user.id, "delete_comment",
              target_type: "comment",
              target_id: comment.id
            )

            {:noreply,
             socket
             |> put_flash(:info, gettext("Comment deleted."))
             |> load_reports()
             |> focus_report(report)}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, gettext("Failed to delete comment."))}
        end
    end
  end

  defp do_send_flag(socket, report_id) do
    report = Moderation.get_report!(report_id)

    if report.remote_actor do
      # The reported objects that live on the remote server, so it can find
      # them: a reported message is one it delivered to us.
      content_ap_ids =
        [report.comment, report.article, report.timeline_item, report.message]
        |> Enum.flat_map(fn
          %{ap_id: ap_id} when is_binary(ap_id) -> [ap_id]
          _ -> []
        end)

      flag =
        Baudrate.Federation.Publisher.build_flag(
          report.remote_actor,
          content_ap_ids,
          report.reason
        )

      Baudrate.Federation.deliver_flag(flag, report.remote_actor)

      Moderation.log_action(socket.assigns.current_user.id, "send_flag",
        target_type: "report",
        target_id: report.id,
        details: %{domain: report.remote_actor.domain, actor: report.remote_actor.ap_id}
      )

      {:noreply,
       put_flash(
         socket,
         :info,
         gettext("Flag sent to %{domain}.", domain: report.remote_actor.domain)
       )}
    else
      {:noreply, put_flash(socket, :error, gettext("No remote actor to send flag to."))}
    end
  end

  defp load_reports(socket) do
    %{reports: reports, page: page, total_pages: total_pages, total: total} =
      Moderation.paginate_reports(
        status: socket.assigns.status_filter,
        page: socket.assigns.page,
        viewer: socket.assigns.current_user
      )

    assign(socket,
      reports: reports,
      page: page,
      total_count: total,
      total_pages: total_pages,
      other_reports: Moderation.other_open_report_counts(reports)
    )
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}
end
