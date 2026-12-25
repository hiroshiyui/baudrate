defmodule Baudrate.Logger.CrashReportFilter do
  @moduledoc """
  Keeps a LiveView's crash report from logging the event that crashed it.

  When a LiveView process crashes, OTP's `gen_server` terminate report carries the message it
  was handling — for a LiveView, the client's `%Phoenix.Socket.Message{}`, whose payload is the
  submitted form, URL-encoded: passwords, one-time codes, message text. The stack trace in the
  same report carries the failing call's arguments, which Elixir's translator prints in full
  for a `FunctionClauseError`. `:filter_parameters` covers neither, and the report is logged at
  `:error`, which production keeps.

  This primary logger filter rewrites such a report before it is formatted: the socket
  message keeps its topic, event and — for a LiveView event — the handler's event name (enough
  to debug by) but loses the submitted values, and the stack
  frames keep their arity but lose their arguments. The process state goes too, whatever
  message caused the crash: it is the whole socket, assigns included. Reports of other
  processes pass through untouched.

  It must run **before** Elixir's `logger_translator` primary filter, which turns the report
  into text — so `install/0` puts it at the head of the filter list rather than appending.
  """

  @doc "Installs the filter at the head of the primary filter list (idempotent)."
  def install do
    %{filters: filters} = :logger.get_primary_config()
    filters = List.keydelete(filters, __MODULE__, 0)

    :logger.update_primary_config(%{
      filters: [{__MODULE__, {&__MODULE__.filter/2, []}} | filters]
    })
  end

  @doc false
  def filter(
        %{
          msg:
            {:report,
             %{label: {:gen_server, :terminate}, last_message: %Phoenix.Socket.Message{}} =
               report}
        } = event,
        _opts
      ) do
    %{event | msg: {:report, redact(report)}}
  end

  # A channel or LiveView that crashed on anything else (a timer, PubSub, a
  # lookup's answer): its state still holds the socket.
  def filter(
        %{
          msg: {:report, %{label: {:gen_server, :terminate}, state: %{socket: _socket}} = report}
        } = event,
        _opts
      ) do
    %{event | msg: {:report, redact(report)}}
  end

  def filter(_event, _opts), do: :ignore

  # The state is a LiveView's whole socket: a reset token, recovery codes, an
  # enrolment secret or a half-written message may be among its assigns.
  defp redact(report) do
    report
    |> Map.replace_lazy(:last_message, &redact_message/1)
    |> Map.replace(:state, :redacted)
    |> Map.replace(:log, [])
    |> Map.update(:reason, nil, &scrub_reason/1)
  end

  defp redact_message(%Phoenix.Socket.Message{} = message),
    do: %{message | payload: redact_payload(message.payload)}

  # The name of an internal message is what a debugger needs.
  defp redact_message(message) when is_atom(message), do: message

  defp redact_message(message)
       when is_tuple(message) and tuple_size(message) > 0 and is_atom(elem(message, 0)),
       do: {elem(message, 0), :redacted}

  defp redact_message(_message), do: :redacted

  # A LiveView event's payload names the handler's event and its kind alongside the values; the
  # names are what a debugger needs, and the values are what must not be logged.
  defp redact_payload(%{} = payload),
    do: payload |> Map.take(["type", "event", "cid"]) |> Map.put("value", :redacted)

  defp redact_payload(_payload), do: :redacted

  defp scrub_reason({reason, stacktrace}) when is_list(stacktrace),
    do: {scrub_exception(reason), Enum.map(stacktrace, &scrub_frame/1)}

  defp scrub_reason(reason), do: reason

  # Some exceptions hold the offending value itself (a `MatchError`'s term, a `KeyError`'s map).
  defp scrub_exception(%MatchError{} = e), do: %{e | term: :redacted}
  defp scrub_exception(%CaseClauseError{} = e), do: %{e | term: :redacted}
  defp scrub_exception(%WithClauseError{} = e), do: %{e | term: :redacted}
  defp scrub_exception(%FunctionClauseError{} = e), do: %{e | args: nil}
  defp scrub_exception(%KeyError{} = e), do: %{e | term: nil}
  # The same, as raw Erlang error terms (`true = false` raises `{:badmatch, false}`).
  defp scrub_exception({:badmatch, _}), do: {:badmatch, :redacted}
  defp scrub_exception({:case_clause, _}), do: {:case_clause, :redacted}
  defp scrub_exception({:try_clause, _}), do: {:try_clause, :redacted}
  defp scrub_exception(reason), do: reason

  defp scrub_frame({mod, fun, args, location}) when is_list(args),
    do: {mod, fun, length(args), location}

  defp scrub_frame(frame), do: frame
end
