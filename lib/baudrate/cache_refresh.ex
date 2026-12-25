defmodule Baudrate.CacheRefresh do
  @moduledoc """
  Runs an ETS cache's "read the database, then write the cache" one at a time.

  The read happens in the calling process, so two refreshes could cross: the
  first reads, the second reads newer rows and writes them, then the first
  writes its older ones. A domain block added in between stayed out of the
  cache until the next write. With read and write under one lock, the last
  refresh to write is also the last to have read.
  """

  @doc "Runs `fun` while no other process refreshes `cache`."
  @spec serialize(module(), (-> result)) :: result when result: var
  def serialize(cache, fun) when is_atom(cache) and is_function(fun, 0) do
    # One node (ADR 0033). Retries without limit, so it never returns :aborted.
    :global.trans({{__MODULE__, cache}, self()}, fun, [node()])
  end
end
