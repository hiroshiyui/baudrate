defmodule Baudrate.CacheRefreshTest do
  use ExUnit.Case, async: true

  alias Baudrate.CacheRefresh

  test "a refresh never writes rows older than the ones already in the cache" do
    {:ok, db} = Agent.start_link(fn -> :old end)
    {:ok, cache} = Agent.start_link(fn -> nil end)
    test = self()

    first =
      Task.async(fn ->
        CacheRefresh.serialize(__MODULE__, fn ->
          rows = Agent.get(db, & &1)
          send(test, :read)
          receive do: (:write -> Agent.update(cache, fn _ -> rows end))
        end)
      end)

    assert_receive :read, 5_000
    Agent.update(db, fn _ -> :new end)

    second =
      Task.async(fn ->
        send(test, :started)

        CacheRefresh.serialize(__MODULE__, fn ->
          rows = Agent.get(db, & &1)
          Agent.update(cache, fn _ -> rows end)
        end)
      end)

    assert_receive :started, 5_000
    send(first.pid, :write)
    Task.await_many([first, second], 30_000)

    assert Agent.get(cache, & &1) == :new
  end
end
