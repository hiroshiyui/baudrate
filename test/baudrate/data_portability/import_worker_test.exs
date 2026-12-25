defmodule Baudrate.DataPortability.ImportWorkerTest do
  @moduledoc "The worker beats after a completed run, and a run that raises does not end it."
  use Baudrate.DataCase, async: false

  import ExUnit.CaptureLog

  alias Baudrate.DataPortability.ImportWorker
  alias Baudrate.Health.Heartbeat

  test "a run beats and leaves the worker ready for the next" do
    before = System.monotonic_time(:millisecond)
    assert {:noreply, %{}} = ImportWorker.handle_info(:run, %{})
    assert Heartbeat.last(:import_worker) >= before
  end

  test "a run that raises is logged, beats nothing and does not end the worker" do
    before = Heartbeat.last(:import_worker)
    Repo.query!("ALTER TABLE data_imports RENAME TO data_imports_away")

    log = capture_log(fn -> assert {:noreply, %{}} = ImportWorker.handle_info(:run, %{}) end)

    assert log =~ "data_import.run_failed"
    assert Heartbeat.last(:import_worker) == before
  end
end
