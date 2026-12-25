defmodule Baudrate.DataPortability.ImportWorker do
  @moduledoc """
  Runs `Baudrate.DataPortability.Import.run/0` every ten seconds (ADR 0102).

  Everything an import needs is in its rows, so a restart loses nothing. A run
  that raises is logged and the next one comes on time; without a heartbeat for
  three of them the health report says so.
  """

  use GenServer

  require Logger

  alias Baudrate.DataPortability.Import

  @default_interval_ms 10_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Milliseconds between runs."
  def interval_ms, do: Application.get_env(:baudrate, :import_interval_ms, @default_interval_ms)

  @impl true
  def init(_opts) do
    schedule()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:run, state) do
    try do
      Import.run()
      Baudrate.Health.Heartbeat.beat(:import_worker)
    rescue
      error -> Logger.error("data_import.run_failed: error=#{inspect(error.__struct__)}")
    catch
      kind, _reason -> Logger.error("data_import.run_failed: error=#{kind}")
    end

    schedule()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp schedule, do: Process.send_after(self(), :run, interval_ms())
end
