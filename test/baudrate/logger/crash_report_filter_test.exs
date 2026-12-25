defmodule Baudrate.Logger.CrashReportFilterTest do
  # Not async: it reads what the global logger printed.
  use BaudrateWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Baudrate.Logger.CrashReportFilter

  setup %{conn: conn} do
    Baudrate.Repo.insert!(%Baudrate.Setup.Setting{key: "setup_completed", value: "true"})
    {:ok, conn: log_in_user(conn, setup_user("user"))}
  end

  @secret "s3cret-never-in-a-log"

  defp crash(lv, event, payload) do
    Process.flag(:trap_exit, true)

    capture_log(fn ->
      catch_exit(render_hook(lv, event, payload))
      # The report is logged by the crashed process; wait for it to be gone.
      ref = Process.monitor(lv.pid)
      assert_receive {:DOWN, ^ref, _, _, _}
      Logger.flush()
    end)
  end

  test "a LiveView crashed by an event does not log the event's payload", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/notifications")

    # No clause matches: Elixir would otherwise print the arguments, payload included.
    log = crash(lv, "no-such-event", %{"user" => %{"password" => @secret}})

    assert log =~ "terminating"
    assert log =~ ~s("event" => "no-such-event")
    refute log =~ @secret
  end

  test "nor the offending value of a failed match on that payload" do
    report = %{
      label: {:gen_server, :terminate},
      last_message: %Phoenix.Socket.Message{event: "event", payload: %{"value" => @secret}},
      reason:
        {{:badmatch, @secret},
         [{Some.LiveView, :handle_event, ["save", %{"value" => @secret}, :socket], []}]}
    }

    assert %{msg: {:report, redacted}} =
             CrashReportFilter.filter(%{msg: {:report, report}, level: :error, meta: %{}}, [])

    refute inspect(redacted) =~ @secret
    assert {{:badmatch, :redacted}, [{Some.LiveView, :handle_event, 3, []}]} = redacted.reason
  end

  test "nor the state of a page that crashed on a message of its own" do
    report = %{
      label: {:gen_server, :terminate},
      last_message: {:reset_done, @secret},
      state: %{socket: %{assigns: %{issued_reset_token: @secret}}},
      log: [{:in, @secret}],
      reason: {:badarg, [{Some.LiveView, :handle_info, [@secret, :socket], []}]}
    }

    assert %{msg: {:report, redacted}} =
             CrashReportFilter.filter(%{msg: {:report, report}, level: :error, meta: %{}}, [])

    refute inspect(redacted) =~ @secret
    assert redacted.last_message == {:reset_done, :redacted}
  end

  test "leaves every other report alone" do
    event = %{
      msg: {:report, %{label: {:gen_server, :terminate}, last_message: {:tick, 1}}},
      level: :error,
      meta: %{}
    }

    assert CrashReportFilter.filter(event, []) == :ignore
  end

  test "sits ahead of Elixir's translator, which would otherwise have turned it into text" do
    ids = Enum.map(:logger.get_primary_config().filters, &elem(&1, 0))
    ours = Enum.find_index(ids, &(&1 == CrashReportFilter))
    assert is_integer(ours)
    assert ours < Enum.find_index(ids, &(&1 == :logger_translator))
  end
end
