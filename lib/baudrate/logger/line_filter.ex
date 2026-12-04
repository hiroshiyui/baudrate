defmodule Baudrate.Logger.LineFilter do
  @moduledoc """
  A primary `:logger` filter that keeps each of Baudrate's log messages on one
  line, by escaping CR and LF as `\\r` and `\\n`.

  Log lines interpolate strings nobody vetted: the username a visitor typed, a
  remote activity's `type`, an object URI, a peer's error body. With the text
  format, a newline in any of them started a second line that looked like the
  application's own (`auth.login_success: …`), so a visitor or a peer could
  forge audit entries. Escaping at every call site is a rule some new line
  forgets; this is the one place, applied before any formatter.

  Only events from Baudrate's own modules are touched (`application:
  :baudrate`, which Mix sets at compile time), and only plain string messages:
  a crash report is a structured report and keeps its line breaks, and a
  library's multi-line message is the library's business.

  A filter that raises is removed by `:logger`, which would quietly end the
  escaping; so any failure returns the event unchanged.
  """

  @doc "Installs the filter. Idempotent; returns `:ok`."
  @spec install() :: :ok
  def install do
    _ = :logger.remove_primary_filter(__MODULE__)
    :ok = :logger.add_primary_filter(__MODULE__, {&filter/2, []})
  end

  @doc false
  @spec filter(:logger.log_event(), term()) :: :logger.filter_return()
  def filter(%{meta: %{application: :baudrate}, msg: {:string, chardata}} = event, _opts) do
    %{event | msg: {:string, escape(chardata)}}
  rescue
    _ -> event
  end

  def filter(event, _opts), do: event

  @doc """
  Escapes CR and LF so the text stays on one line.

      iex> Baudrate.Logger.LineFilter.escape("a\\nb\\r\\nc")
      "a\\\\nb\\\\r\\\\nc"
  """
  @spec escape(IO.chardata()) :: String.t()
  def escape(chardata) do
    chardata
    |> IO.chardata_to_string()
    |> String.replace(["\r", "\n"], fn
      "\r" -> "\\r"
      "\n" -> "\\n"
    end)
  end
end
