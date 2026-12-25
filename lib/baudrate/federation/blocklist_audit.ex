defmodule Baudrate.Federation.BlocklistAudit do
  @moduledoc """
  Audits the local domain blocklist against an external known-bad-actor list.

  Fetches a remote blocklist (JSON array or CSV/newline-separated) and compares
  it to the local `domain_blocks` rows. Returns a diff showing which domains
  are missing from the local blocklist and which are extra.

  Supports common blocklist formats:
    * JSON array of domain strings
    * Newline-separated domains (one per line)
    * CSV format (Mastodon export: `domain,severity,reason`)
    * Lines starting with `#` are treated as comments
  """

  alias Baudrate.Federation.{DomainBlockCache, HTTPClient}
  alias Baudrate.Setup

  @doc """
  Runs the blocklist audit.

  Fetches the external blocklist configured in `ap_blocklist_audit_url`,
  compares it to the local domain blocks, and returns a diff.

  Returns `{:ok, audit_result}` or `{:error, reason}`.
  """
  def audit do
    with {:ok, url} <- get_audit_url(),
         {:ok, external_domains} <- fetch_external_list(url) do
      local_blocked = get_local_blocklist()

      # A block covers the domain's subdomains (ADR 0088), so one of those is
      # not missing.
      missing =
        external_domains
        |> Enum.reject(fn domain ->
          domain
          |> DomainBlockCache.covering_domains()
          |> Enum.any?(&MapSet.member?(local_blocked, &1))
        end)
        |> Enum.sort()

      extra = MapSet.difference(local_blocked, external_domains)

      {:ok,
       %{
         external_count: MapSet.size(external_domains),
         local_count: MapSet.size(local_blocked),
         missing: missing,
         extra: MapSet.to_list(extra) |> Enum.sort(),
         overlap: MapSet.size(external_domains) - length(missing)
       }}
    end
  end

  defp get_audit_url do
    case Setup.get_setting("ap_blocklist_audit_url") do
      nil -> {:error, :no_audit_url}
      "" -> {:error, :no_audit_url}
      url -> {:ok, url}
    end
  end

  defp fetch_external_list(url) do
    case HTTPClient.get(url) do
      {:ok, %{body: body}} -> parse_list(body)
      {:error, reason} -> {:error, {:fetch_failed, reason}}
    end
  end

  @doc false
  def parse_list(body) do
    case Jason.decode(body) do
      {:ok, list} when is_list(list) ->
        domains =
          list
          |> Enum.filter(&is_binary/1)
          |> Enum.map(&(String.downcase(&1) |> String.trim()))
          |> Enum.reject(&(&1 == ""))
          |> MapSet.new()

        {:ok, domains}

      _ ->
        # CSV/newline format
        domains =
          body
          |> String.split(~r/[\r\n]+/, trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(String.starts_with?(&1, "#") or &1 == ""))
          |> Enum.map(&extract_domain/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.map(&String.downcase/1)
          |> MapSet.new()

        {:ok, domains}
    end
  end

  # Handle CSV rows like "domain,severity,reason" (Mastodon export format)
  defp extract_domain(line) do
    line |> String.split(",", parts: 2) |> List.first() |> String.trim()
  end

  @doc false
  def get_local_blocklist, do: Baudrate.Federation.DomainBlocks.blocked_domains()
end
