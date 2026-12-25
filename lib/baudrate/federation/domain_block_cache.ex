defmodule Baudrate.Federation.DomainBlockCache do
  @moduledoc """
  ETS-backed cache for federation domain blocking decisions.

  Maintains a single ETS entry with the current federation mode and the
  corresponding domain set (blocklist or allowlist), avoiding repeated
  DB queries on every incoming/outgoing activity.

  In blocklist mode the set comes from the `domain_blocks` table
  (`Federation.DomainBlocks`, ADR 0030); in allowlist mode it still comes from
  the `ap_domain_allowlist` setting, which is configuration rather than a
  record of moderation decisions.

  The cache is refreshed automatically whenever a block is written or lifted
  (`DomainBlocks` calls `refresh/0`) and whenever the federation mode or
  allowlist setting is written (`Setup.set_setting/2` calls it), so every path
  that blocks a domain takes effect immediately.

  A block covers the domain's subdomains: blocking `spam.example` also refuses
  `a.spam.example`, as on other fediverse servers. Exact-host matching let a
  blocked operator walk around the block with wildcard DNS and a wildcard
  certificate. An allowlist entry stays exact: it admits only the host named.
  """

  use GenServer

  @table :domain_block_cache
  @key :domain_config

  # --- Public API ---

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns true if the domain is blocked based on the cached federation mode.

  Reads directly from ETS (no GenServer call), so it's safe to call from
  any process at high frequency. In tests, when settings caching is disabled,
  reads from the caller's database sandbox instead of the shared ETS table so
  concurrent tests cannot leak blocklist state into each other.
  """
  def domain_blocked?(domain) when is_binary(domain) do
    domain = domain |> String.downcase() |> String.trim_trailing(".")

    if cache_enabled?() do
      case :ets.lookup(@table, @key) do
        [{@key, mode, domain_set}] ->
          blocked_in_mode?(mode, domain_set, domain)

        [] ->
          # Not loaded yet: decide from the database rather than failing open.
          {mode, domain_set} = read_from_db()
          blocked_in_mode?(mode, domain_set, domain)
      end
    else
      {mode, domain_set} = read_from_db()
      blocked_in_mode?(mode, domain_set, domain)
    end
  end

  @doc """
  Returns the current `{mode, domain_set}` — `{:blocklist, blocked}` or
  `{:allowlist, allowed}`.

  Query-time hiding needs the whole set, not one answer, so that it can build a
  predicate instead of asking per row. Reads the same way `domain_blocked?/1`
  does: ETS when the cache is on, the database otherwise.
  """
  @spec config() :: {:blocklist | :allowlist, MapSet.t(String.t())}
  def config do
    if cache_enabled?() do
      case :ets.lookup(@table, @key) do
        [{@key, mode, domain_set}] -> {mode, domain_set}
        [] -> read_from_db()
      end
    else
      read_from_db()
    end
  end

  @doc """
  Reloads the domain block configuration from the database.

  The DB read happens in the calling process (important for Ecto sandbox
  in tests), then the result is written to ETS via a GenServer call.
  """
  def refresh do
    Baudrate.CacheRefresh.serialize(__MODULE__, fn ->
      GenServer.call(__MODULE__, {:update, read_from_db()})
    end)
  end

  # --- GenServer callbacks ---

  @impl true
  def init(_opts) do
    table = :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    write_to_ets(read_from_db())
    {:ok, %{table: table}}
  end

  @impl true
  def handle_call({:update, data}, _from, state) do
    write_to_ets(data)
    {:reply, :ok, state}
  end

  defp read_from_db do
    mode = Baudrate.Setup.get_setting("ap_federation_mode") || "blocklist"

    case mode do
      "allowlist" ->
        allowed = parse_domain_list(Baudrate.Setup.get_setting("ap_domain_allowlist") || "")
        {:allowlist, allowed}

      _ ->
        {:blocklist, Baudrate.Federation.DomainBlocks.blocked_domains()}
    end
  end

  defp write_to_ets({mode, domain_set}) do
    :ets.insert(@table, {@key, mode, domain_set})
  end

  defp blocked_in_mode?(:allowlist, allowed, domain) do
    allowed == MapSet.new() or not MapSet.member?(allowed, domain)
  end

  defp blocked_in_mode?(:blocklist, blocked, domain) do
    domain |> covering_domains() |> Enum.any?(&MapSet.member?(blocked, &1))
  end

  @doc """
  The domain and each parent domain a block on which covers it:
  `"a.spam.example"` gives `["a.spam.example", "spam.example", "example"]`.
  """
  @spec covering_domains(String.t()) :: [String.t()]
  def covering_domains(domain) when is_binary(domain) do
    labels = String.split(domain, ".")
    for n <- length(labels)..1//-1, do: labels |> Enum.take(-n) |> Enum.join(".")
  end

  defp cache_enabled? do
    Application.get_env(:baudrate, :settings_cache_enabled, true)
  end

  defp parse_domain_list(str) do
    str
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.map(&String.downcase/1)
    |> MapSet.new()
  end
end
