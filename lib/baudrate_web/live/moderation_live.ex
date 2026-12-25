defmodule BaudrateWeb.ModerationLive do
  @moduledoc """
  The report queue for board moderators (`/moderation`), part of Phase 1B.

  Board moderators are ordinary members (role `user`), so this page lives
  outside `/admin` and shows only what they may act on: reports about articles
  in the boards they moderate and comments on those articles. Never reports
  about accounts, direct messages or timeline items, never another board's, and
  never about their own content or a fellow moderator's, which waits for an
  admin (`Baudrate.Moderation.Recusal`).

  The scope is `Content.moderated_board_ids/1` (every board for staff, so an
  admin sees the same page as a lighter view of `/admin/moderation`). Every
  action re-checks that the report is in scope
  (`Moderation.report_in_boards?/2`) and that the member may delete the
  content (`Content.can_delete_article?/2`, `can_delete_comment?/3`), because
  the report id comes from the client.
  """

  use BaudrateWeb, :live_view

  alias Baudrate.{Content, Moderation}
  alias Baudrate.Moderation.Recusal
  alias Baudrate.Notification.Hooks
  alias BaudrateWeb.RateLimits

  import BaudrateWeb.Helpers, only: [parse_id: 1, parse_page: 1, translate_report_status: 1]

  @statuses ~w(open resolved dismissed)

  @impl true
  def mount(_params, _session, socket) do
    case Content.moderated_board_ids(socket.assigns.current_user) do
      [] ->
        {:ok,
         socket
         |> put_flash(:error, gettext("You do not moderate any boards."))
         |> redirect(to: ~p"/")}

      board_ids ->
        {:ok,
         socket
         |> attach_hook(:moderation_scope, :handle_event, &refresh_scope_for_event/3)
         |> assign(
           board_ids: board_ids,
           status_filter: "open",
           page: 1,
           total_pages: 1,
           reports: [],
           other_reports: %{},
           held_count: Baudrate.Moderation.HeldPosts.count_pending(socket.assigns.current_user),
           page_title: gettext("Moderation")
         )}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    status = if params["status"] in @statuses, do: params["status"], else: "open"

    case refresh_scope(socket) do
      {:ok, socket} ->
        {:noreply,
         socket
         |> assign(status_filter: status, page: parse_page(params["page"]))
         |> load_reports()}

      {:lost, socket} ->
        {:noreply, socket}
    end
  end

  # The boards this member moderates, read again for every event and every
  # params change rather than kept from mount. Removing a board moderator
  # revokes no session, so an open tab used to keep reading that board's
  # report queue and resolving its reports.
  defp refresh_scope_for_event(_event, _params, socket) do
    case refresh_scope(socket) do
      {:ok, socket} -> {:cont, socket}
      {:lost, socket} -> {:halt, socket}
    end
  end

  defp refresh_scope(socket) do
    case Content.moderated_board_ids(socket.assigns.current_user) do
      [] ->
        {:lost,
         socket
         |> put_flash(:error, gettext("You do not moderate any boards."))
         |> push_navigate(to: ~p"/")}

      board_ids ->
        {:ok, assign(socket, :board_ids, board_ids)}
    end
  end

  @impl true
  def handle_event("filter", %{"status" => status}, socket) do
    {:noreply, push_patch(socket, to: ~p"/moderation?status=#{status}")}
  end

  @impl true
  def handle_event("resolve", %{"report_id" => id, "note" => note}, socket) do
    with_report(socket, id, fn report ->
      case Moderation.resolve_report(report, socket.assigns.current_user.id, note) do
        {:ok, resolved} ->
          log(socket, "resolve_report", report)
          Hooks.notify_report_reviewed(resolved)

          {:noreply,
           socket
           |> put_flash(:info, gettext("Report resolved."))
           |> load_reports()
           |> focus_heading()}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Failed to resolve report."))}
      end
    end)
  end

  @impl true
  def handle_event("dismiss", %{"id" => id}, socket) do
    with_report(socket, id, fn report ->
      case Moderation.dismiss_report(report, socket.assigns.current_user.id) do
        {:ok, _} ->
          log(socket, "dismiss_report", report)

          {:noreply,
           socket
           |> put_flash(:info, gettext("Report dismissed."))
           |> load_reports()
           |> focus_heading()}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Failed to dismiss report."))}
      end
    end)
  end

  @impl true
  def handle_event("delete_content", %{"type" => "article", "id" => id} = params, socket) do
    user = socket.assigns.current_user

    with :ok <- RateLimits.check_moderator_delete(user.id),
         {:ok, article_id} <- parse_id(id),
         %{deleted_at: nil} = article <- Content.get_article(article_id),
         true <- Content.can_delete_article?(user, article) do
      report = report(socket, params, article)
      if report, do: Moderation.capture_evidence(report, article)

      case Content.soft_delete_article(article, deleted_by: user.id) do
        {:ok, _} ->
          Hooks.notify_content_removed(article, user.id, report && report.category)

          Moderation.log_action(user.id, "delete_article",
            target_type: "article",
            target_id: article.id,
            details: %{"title" => article.title}
          )

          {:noreply,
           socket
           |> put_flash(:info, gettext("Article deleted."))
           |> load_reports()
           |> focus_heading()}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Failed to delete article."))}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Article not found."))}
    end
  end

  @impl true
  def handle_event("delete_content", %{"type" => "comment", "id" => id} = params, socket) do
    user = socket.assigns.current_user

    with :ok <- RateLimits.check_moderator_delete(user.id),
         {:ok, comment_id} <- parse_id(id),
         %{deleted_at: nil} = comment <- Content.get_comment(comment_id),
         %{} = article <- Content.get_article(comment.article_id),
         true <- Content.can_delete_comment?(user, comment, article) do
      report = report(socket, params, comment)
      if report, do: Moderation.capture_evidence(report, comment)

      case Content.soft_delete_comment(comment, deleted_by: user.id) do
        {:ok, _} ->
          Hooks.notify_content_removed(comment, user.id, report && report.category)

          Moderation.log_action(user.id, "delete_comment",
            target_type: "comment",
            target_id: comment.id
          )

          {:noreply,
           socket
           |> put_flash(:info, gettext("Comment deleted."))
           |> load_reports()
           |> focus_heading()}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Failed to delete comment."))}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Comment not found."))}
    end
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  # Acting on a report removes its row, and with it the button that had
  # focus; without this, keyboard focus falls back to <body>.
  defp focus_heading(socket), do: push_event(socket, "focus", %{id: "moderation-heading"})

  # A report id from the client is only acted on when it is about one of the
  # boards this member moderates.
  defp with_report(socket, id, fun) do
    with {:ok, report_id} <- parse_id(id),
         report <- Moderation.get_report(report_id),
         true <- report != nil,
         true <- Moderation.report_in_boards?(report, socket.assigns.board_ids),
         true <- Recusal.may_decide?(report, socket.assigns.current_user) do
      fun.(report)
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Report not found."))}
    end
  end

  # The report this deletion was made from: its category is the reason the
  # author is told. Only a report already on this page and about this very
  # content counts, so the value never comes from the client.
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

  defp log(socket, action, report) do
    Moderation.log_action(socket.assigns.current_user.id, action,
      target_type: "report",
      target_id: report.id
    )
  end

  defp load_reports(socket) do
    %{reports: reports, page: page, total_pages: total_pages} =
      Moderation.paginate_reports(
        status: socket.assigns.status_filter,
        page: socket.assigns.page,
        boards: socket.assigns.board_ids,
        viewer: socket.assigns.current_user
      )

    assign(socket,
      reports: reports,
      page: page,
      total_pages: total_pages,
      other_reports: Moderation.other_open_report_counts(reports)
    )
  end
end
