defmodule BaudrateWeb.DataImportLive do
  @moduledoc """
  Imports follows, blocks, mutes and bookmarks (`/profile/import`, ADR 0102).

  1. The member chooses a file. It is read once, in memory; what it lists stays in
     this page's assigns and the upload is deleted.
  2. The page shows what it found, and nothing happens until the member starts.
  3. `Baudrate.DataPortability.ImportWorker` works through the rows while the
     page shows progress. It can be closed and opened again.

  All rules live in `Baudrate.DataPortability.Import`.
  """

  use BaudrateWeb, :live_view

  alias Baudrate.DataPortability.Import
  alias Baudrate.DataPortability.Import.Parser
  alias BaudrateWeb.RateLimits

  import BaudrateWeb.Helpers, only: [parse_page: 1, refusal_message: 3, upload_error_to_string: 2]

  @refresh_ms 5_000
  @kinds ~w(follow block mute)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, gettext("Import Your Lists"))
     |> assign(:parsed, nil)
     |> assign(:kind, "")
     |> assign(:error, nil)
     |> assign(:page, 1)
     |> assign(:refreshing, false)
     |> assign(:status_message, "")
     |> allow_upload(:list,
       accept: ~w(.csv .json),
       max_entries: 1,
       max_file_size: Parser.max_bytes()
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, socket |> assign(:page, parse_page(params["page"])) |> load()}
  end

  @impl true
  def handle_event("validate", params, socket) do
    {:noreply, socket |> assign(:kind, kind(params)) |> assign(:error, nil)}
  end

  def handle_event("check", params, socket) do
    socket = assign(socket, :kind, kind(params))

    with :ok <- RateLimits.check_data_import(socket.assigns.current_user.id),
         {:ok, parsed} <- read_upload(socket) do
      {:noreply,
       socket
       |> assign(:parsed, parsed)
       |> assign(:error, nil)
       |> push_event("focus", %{id: "data-import-preview-heading"})}
    else
      {:error, reason} ->
        {:noreply, assign(socket, parsed: nil, error: error_message(reason, socket))}
    end
  end

  def handle_event("discard", _params, socket) do
    {:noreply,
     socket |> assign(:parsed, nil) |> push_event("focus", %{id: "data-import-heading"})}
  end

  def handle_event("start", _params, %{assigns: %{parsed: nil}} = socket), do: {:noreply, socket}

  def handle_event("start", _params, socket) do
    case Import.start(socket.assigns.current_user, socket.assigns.parsed) do
      {:ok, _import} ->
        {:noreply,
         socket
         |> assign(parsed: nil, error: nil, kind: "", page: 1, status_message: "")
         |> load()
         |> put_flash(:info, gettext("Import started. You can leave this page."))
         |> push_event("focus", %{id: "data-import-progress-heading"})}

      {:error, reason} ->
        {:noreply, socket |> assign(:error, error_message(reason, socket)) |> load()}
    end
  end

  def handle_event("cancel", _params, socket) do
    Import.cancel(socket.assigns.current_user)

    {:noreply,
     socket
     |> load()
     |> put_flash(:info, gettext("Import cancelled. What it already added stays."))
     |> push_event("focus", %{id: "data-import-heading"})}
  end

  @impl true
  def handle_info(:refresh, socket) do
    was_running = running?(socket.assigns.import)
    socket = socket |> assign(:refreshing, false) |> load()

    # Said once, at the end: a count read out every few seconds is noise.
    if was_running and not running?(socket.assigns.import),
      do: {:noreply, assign(socket, :status_message, gettext("The import has ended."))},
      else: {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp load(socket) do
    import = Import.latest(socket.assigns.current_user)
    rows = import && Import.list_rows(import, page: socket.assigns.page)

    socket
    |> assign(:import, import)
    |> assign(:counts, import && Import.counts(import))
    |> assign(:rows, (rows && rows.rows) || [])
    |> assign(:total_pages, (rows && rows.total_pages) || 1)
    |> schedule_refresh()
  end

  defp schedule_refresh(socket) do
    if connected?(socket) and running?(socket.assigns.import) and not socket.assigns.refreshing do
      Process.send_after(self(), :refresh, @refresh_ms)
      assign(socket, :refreshing, true)
    else
      socket
    end
  end

  defp running?(import), do: match?(%{status: "running"}, import)

  defp kind(%{"import" => %{"kind" => kind}}) when kind in @kinds, do: kind
  defp kind(_params), do: ""

  # LiveView made this path for the upload; the name the browser sent is not in it.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_upload(socket) do
    kind = if socket.assigns.kind != "", do: socket.assigns.kind

    results =
      consume_uploaded_entries(socket, :list, fn %{path: path}, entry ->
        {:ok, path |> File.read!() |> Parser.parse(entry.client_name, kind)}
      end)

    List.first(results, {:error, :no_file})
  end

  defp error_message(:no_file, _socket), do: gettext("Choose a file first.")

  defp error_message(:too_large, _socket),
    do: upload_error_to_string(:too_large, max_size: "1 MB")

  defp error_message(:not_text, _socket),
    do: gettext("This file is not UTF-8 text, so it cannot be read.")

  defp error_message(:unknown_format, _socket),
    do: gettext("This is not a list that can be imported here.")

  defp error_message(:unknown_kind, _socket),
    do:
      gettext(
        "This file lists accounts but does not say what they are. Choose what the file lists, then select it again."
      )

  defp error_message(:lists_not_supported, _socket),
    do: gettext("Named lists of accounts cannot be imported, because this site has none.")

  defp error_message(:empty, _socket), do: gettext("Nothing in this file can be imported.")

  defp error_message({:too_many_rows, count}, _socket),
    do:
      gettext("This file has %{count} entries. One import holds at most %{max}.",
        count: count,
        max: Parser.max_rows()
      )

  defp error_message(:running, _socket), do: gettext("An import is already running.")

  defp error_message(:weekly_limit, _socket),
    do: gettext("You have started five imports in the last seven days. Please try again later.")

  defp error_message(reason, socket),
    do:
      refusal_message(
        reason,
        socket.assigns.current_user,
        gettext("The import could not be started.")
      )

  # In the order of the parser's kinds, those the file has.
  defp summary(entries) do
    counts = Enum.frequencies_by(entries, &elem(&1, 0))
    for kind <- Parser.kinds(), count = counts[kind], do: {kind, count}
  end

  @doc "What one kind of entry is called."
  def kind_label("follow"), do: gettext("Accounts to follow")
  def kind_label("block"), do: gettext("Accounts to block")
  def kind_label("mute"), do: gettext("Accounts to mute")
  def kind_label("mute_domain"), do: gettext("Servers to mute")
  def kind_label("bookmark"), do: gettext("Posts to bookmark")

  @doc "The state of an import."
  def import_status_label("running"), do: gettext("Running")
  def import_status_label("completed"), do: gettext("Finished")
  def import_status_label("cancelled"), do: gettext("Cancelled")
  def import_status_label("stopped"), do: gettext("Stopped before the end")

  @doc "The state of one row."
  def row_status_label("pending"), do: gettext("Waiting")
  def row_status_label("waiting"), do: gettext("Waiting for the other server")
  def row_status_label("done"), do: gettext("Added")
  def row_status_label("skipped"), do: gettext("Skipped")
  def row_status_label("failed"), do: gettext("Not added")

  @doc "Why a row was skipped or not added."
  def reason_label("already_there"), do: gettext("You have it already")
  def reason_label("yourself"), do: gettext("This is you")

  def reason_label("following"),
    do: gettext("You follow this account, and blocking would end that")

  def reason_label("refused"), do: gettext("The account refused your follow request")
  def reason_label("not_found"), do: gettext("It could not be found")
  def reason_label("blocked"), do: gettext("This is not allowed")
  def reason_label("domain_blocked"), do: gettext("This site blocks that server")
  def reason_label("moved"), do: gettext("The account has moved")
  def reason_label("too_many"), do: gettext("You have muted as many servers as one member can")
  def reason_label("unreachable"), do: gettext("The other server did not answer")
  def reason_label("error"), do: gettext("Something went wrong")
end
