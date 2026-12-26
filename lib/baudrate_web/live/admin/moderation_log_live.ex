defmodule BaudrateWeb.Admin.ModerationLogLive do
  @moduledoc """
  LiveView for the admin moderation log.

  Displays a paginated, filterable list of moderation actions taken by
  admins and moderators. Only accessible to admin users.
  """

  use BaudrateWeb, :live_view

  on_mount {BaudrateWeb.AuthHooks, :require_admin}

  alias Baudrate.Moderation
  alias Baudrate.Moderation.Log
  import BaudrateWeb.Helpers, only: [parse_page: 1]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       wide_layout: true,
       action_filter: nil,
       valid_actions: Log.valid_actions(),
       page_title: gettext("Admin Moderation Log")
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    page = parse_page(params["page"])
    action_filter = BaudrateWeb.Helpers.text_param(params["action"])

    opts =
      [page: page]
      |> then(fn opts ->
        if action_filter != "",
          do: Keyword.put(opts, :action, action_filter),
          else: opts
      end)

    %{logs: logs, page: page, total_pages: total_pages, total: total} =
      Moderation.list_moderation_logs(opts)

    {:noreply,
     assign(socket,
       logs: logs,
       page: page,
       total_count: total,
       total_pages: total_pages,
       action_filter: action_filter
     )}
  end

  @impl true
  def handle_event("filter", %{"action" => action}, socket) do
    params = if action == "", do: %{}, else: %{"action" => action}
    {:noreply, push_patch(socket, to: ~p"/admin/moderation-log?#{params}")}
  end

  @doc """
  One `details` value as text. Actions log lists and maps as well as strings,
  and HEEx raises on a map, which took the whole page with it.
  """
  @spec format_detail(term()) :: String.t()
  def format_detail(value) when is_binary(value), do: value
  def format_detail(nil), do: ""

  def format_detail(value) when is_list(value),
    do: Enum.map_join(value, ", ", &format_detail/1)

  def format_detail(value) when is_map(value) do
    value
    |> Enum.sort()
    |> Enum.map_join("; ", fn {key, item} ->
      "#{translate_detail_key(key)}: #{format_detail(item)}"
    end)
  end

  def format_detail(value), do: to_string(value)

  @doc """
  The label of one `details` key. A key with no clause here shows its
  identifier in every language; `moderation_log_live_test.exs` checks the keys
  the code logs.
  """
  @spec translate_detail_key(term()) :: String.t()
  def translate_detail_key("action"), do: gettext("Action")
  def translate_detail_key("active"), do: gettext("Active")
  def translate_detail_key("actor"), do: gettext("Account")
  def translate_detail_key("ap_enabled"), do: gettext("Federation enabled")
  def translate_detail_key("applies_to"), do: gettext("Applies to")
  def translate_detail_key("article_title"), do: gettext("Article")
  def translate_detail_key("author_id"), do: gettext("Author ID")
  def translate_detail_key("banned"), do: gettext("Banned")
  def translate_detail_key("board"), do: gettext("Board")
  def translate_detail_key("board_id"), do: gettext("Board ID")
  def translate_detail_key("board_name"), do: gettext("Board")
  def translate_detail_key("bulk"), do: gettext("Bulk action")
  def translate_detail_key("chain_root_id"), do: gettext("Invite chain of user ID")
  def translate_detail_key("contact_id"), do: gettext("Contact ID")
  def translate_detail_key("count"), do: gettext("Count")
  def translate_detail_key("direction"), do: gettext("Direction")
  def translate_detail_key("domain"), do: gettext("Domain")
  def translate_detail_key("domains"), do: gettext("Domains")
  def translate_detail_key("enabled"), do: gettext("Enabled")
  def translate_detail_key("expires_at"), do: gettext("Expires at")
  def translate_detail_key("feed_url"), do: gettext("Feed URL")
  def translate_detail_key("from"), do: gettext("From")
  def translate_detail_key("held_post_id"), do: gettext("Held post ID")
  def translate_detail_key("kind"), do: gettext("Kind")
  def translate_detail_key("name"), do: gettext("Name")
  def translate_detail_key("new_role"), do: gettext("New role")
  def translate_detail_key("note"), do: gettext("Note")
  def translate_detail_key("notified"), do: gettext("Members notified")
  def translate_detail_key("old_role"), do: gettext("Old role")
  def translate_detail_key("pattern"), do: gettext("Pattern")
  def translate_detail_key("phrase"), do: gettext("Verification phrase")
  def translate_detail_key("range"), do: gettext("Address range")
  def translate_detail_key("reason"), do: gettext("Reason")
  def translate_detail_key("refused"), do: gettext("Refused")
  def translate_detail_key("report_id"), do: gettext("Report ID")
  def translate_detail_key("revoked_invites"), do: gettext("Revoked invites")
  def translate_detail_key("rule"), do: gettext("Rule")
  def translate_detail_key("sanction_id"), do: gettext("Sanction ID")
  def translate_detail_key("slug"), do: gettext("Slug")
  def translate_detail_key("source"), do: gettext("Source")
  def translate_detail_key("title"), do: gettext("Title")
  def translate_detail_key("to"), do: gettext("To")
  def translate_detail_key("trips"), do: gettext("Failures")
  def translate_detail_key("truncated"), do: gettext("List cut short")
  def translate_detail_key("type"), do: gettext("Type")
  def translate_detail_key("user_id"), do: gettext("User ID")
  def translate_detail_key("username"), do: gettext("Username")
  def translate_detail_key("version"), do: gettext("Version")
  def translate_detail_key("why"), do: gettext("Why refused")
  def translate_detail_key("via"), do: gettext("Made through")
  def translate_detail_key(other), do: to_string(other)

  @doc """
  The label an action is listed under. Every name in
  `Baudrate.Moderation.Log.valid_actions/0` needs a clause here, or the log
  shows its identifier in every language; `moderation_log_live_test.exs`
  checks.
  """
  def translate_action("ban_user"), do: gettext("Ban User")
  def translate_action("unban_user"), do: gettext("Unban User")
  def translate_action("update_role"), do: gettext("Update Role")
  def translate_action("approve_user"), do: gettext("Approve User")
  def translate_action("reject_user"), do: gettext("Refuse Registration")
  def translate_action("warn_user"), do: gettext("Warn User")
  def translate_action("silence_user"), do: gettext("Silence User")
  def translate_action("suspend_user"), do: gettext("Suspend User")
  def translate_action("lift_sanction"), do: gettext("Lift Sanction")
  def translate_action("resolve_report"), do: gettext("Resolve Report")
  def translate_action("dismiss_report"), do: gettext("Dismiss Report")
  def translate_action("delete_article"), do: gettext("Delete Article")
  def translate_action("delete_comment"), do: gettext("Delete Comment")
  def translate_action("create_board"), do: gettext("Create Board")
  def translate_action("update_board"), do: gettext("Update Board")
  def translate_action("delete_board"), do: gettext("Delete Board")
  def translate_action("block_user"), do: gettext("Block User")
  def translate_action("unblock_user"), do: gettext("Unblock User")
  def translate_action("block_domain"), do: gettext("Block Domain")
  def translate_action("unblock_domain"), do: gettext("Unblock Domain")
  def translate_action("rotate_keys"), do: gettext("Rotate Keys")
  def translate_action("add_board_moderator"), do: gettext("Add Board Moderator")
  def translate_action("remove_board_moderator"), do: gettext("Remove Board Moderator")
  def translate_action("send_flag"), do: gettext("Send Flag")
  def translate_action("edit_article"), do: gettext("Edit Article")
  def translate_action("remove_article_from_board"), do: gettext("Remove Article from Board")
  def translate_action("pin_article"), do: gettext("Pin Article")
  def translate_action("unpin_article"), do: gettext("Unpin Article")
  def translate_action("lock_article"), do: gettext("Lock Article")
  def translate_action("unlock_article"), do: gettext("Unlock Article")
  def translate_action("toggle_board_federation"), do: gettext("Toggle Board Federation")
  def translate_action("update_board_accept_policy"), do: gettext("Update Board Accept Policy")
  def translate_action("update_settings"), do: gettext("Update Settings")
  def translate_action("update_eua"), do: gettext("Update End User Agreement")
  def translate_action("create_rule"), do: gettext("Add Site Rule")
  def translate_action("update_rule"), do: gettext("Edit Site Rule")
  def translate_action("retire_rule"), do: gettext("Retire Site Rule")
  def translate_action("restore_rule"), do: gettext("Restore Site Rule")
  def translate_action("reorder_rules"), do: gettext("Reorder Site Rules")
  def translate_action("update_privacy"), do: gettext("Update Privacy Policy")
  def translate_action("publish_terms_version"), do: gettext("Publish New Terms Version")
  def translate_action("generate_vapid_keys"), do: gettext("Generate Push Keys")
  def translate_action("create_bot"), do: gettext("Create Bot")
  def translate_action("update_bot"), do: gettext("Update Bot")
  def translate_action("delete_bot"), do: gettext("Delete Bot")
  def translate_action("toggle_bot"), do: gettext("Toggle Bot")
  def translate_action("reset_bot_errors"), do: gettext("Reset Bot Errors")
  def translate_action("fetch_bot_now"), do: gettext("Fetch Bot Feed Now")
  def translate_action("refresh_bot_favicon"), do: gettext("Refresh Bot Favicon")
  def translate_action("verify_recovery_contact"), do: gettext("Verify Recovery Contact")
  def translate_action("unverify_recovery_contact"), do: gettext("Unverify Recovery Contact")
  def translate_action("issue_recovery_challenge"), do: gettext("Issue Recovery Challenge")
  def translate_action("issue_account_reset"), do: gettext("Issue Account Reset Link")
  def translate_action("revoke_account_reset"), do: gettext("Revoke Account Reset Link")
  def translate_action("clear_second_factors"), do: gettext("Clear Second Factors")
  def translate_action("ban_ip"), do: gettext("Ban IP Address")
  def translate_action("unban_ip"), do: gettext("Lift IP Ban")
  def translate_action("ban_invite_chain"), do: gettext("Ban Invite Chain")
  def translate_action("suspend_remote_actor"), do: gettext("Suspend Remote Account")
  def translate_action("unsuspend_remote_actor"), do: gettext("Lift Remote Account Suspension")
  def translate_action("approve_held_post"), do: gettext("Approve Held Post")
  def translate_action("reject_held_post"), do: gettext("Reject Held Post")
  def translate_action("create_filter"), do: gettext("Create Content Filter")
  def translate_action("update_filter"), do: gettext("Update Content Filter")
  def translate_action("delete_filter"), do: gettext("Delete Content Filter")
  def translate_action("abandon_deliveries"), do: gettext("Abandon Deliveries")
  def translate_action("retry_deliveries"), do: gettext("Retry Deliveries")
  def translate_action("generate_invite"), do: gettext("Generate Invite Code")
  def translate_action("revoke_invite"), do: gettext("Revoke Invite Code")
  def translate_action("close_delivery_circuit"), do: gettext("Close Delivery Circuit")
  def translate_action("create_announcement"), do: gettext("Post Announcement")
  def translate_action("end_announcement"), do: gettext("End Announcement")
  def translate_action("move_article"), do: gettext("Move Article")
  def translate_action("move_board_articles"), do: gettext("Move a Board's Articles")
  def translate_action("reorder_boards"), do: gettext("Reorder Boards")
  def translate_action(other), do: other

  @doc """
  The label a log entry's target kind is shown under — the `target_type`
  strings `Moderation.log_action/3` callers pass.
  """
  def translate_target_type("user"), do: gettext("User")
  def translate_target_type("article"), do: gettext("Article")
  def translate_target_type("comment"), do: gettext("Comment")
  def translate_target_type("board"), do: gettext("Board")
  def translate_target_type("bot"), do: gettext("Bot")
  def translate_target_type("report"), do: gettext("Report")
  def translate_target_type("content_filter"), do: gettext("Content filter")
  def translate_target_type("held_post"), do: gettext("Held post")
  def translate_target_type("ip_ban"), do: gettext("IP ban")
  def translate_target_type("remote"), do: gettext("Remote account")
  def translate_target_type("shared"), do: gettext("Shared inbox")
  def translate_target_type("timeline_reply"), do: gettext("Timeline reply")
  def translate_target_type("announcement"), do: gettext("Announcement")
  def translate_target_type(other), do: other

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}
end
