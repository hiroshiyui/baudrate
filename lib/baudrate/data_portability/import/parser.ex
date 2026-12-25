defmodule Baudrate.DataPortability.Import.Parser do
  @moduledoc """
  Reads the list files an import accepts (ADR 0102): Mastodon's CSV exports,
  Lemmy's settings JSON, and `relationships.json` / `interactions.json` from a
  Baudrate archive.

  Pure: text in, entries out. An entry is `{kind, target}`, where `kind` is
  `"follow"`, `"block"`, `"mute"`, `"mute_domain"` or `"bookmark"`, and `target` is
  an account address (`user@host`), a domain, or an `https://` address. A value
  that matches none of these strictly is counted as invalid and dropped, so what
  reaches the database, and later a request to another server, is never free
  text from the file.
  """

  alias Baudrate.DataPortability.Portable
  alias Baudrate.Federation.RemoteJSON

  @max_bytes 1_000_000
  @max_rows 2_000
  @kinds ~w(follow block mute mute_domain bookmark)

  @type entry :: {String.t(), String.t()}
  @type parsed :: %{source: String.t(), entries: [entry()], invalid: non_neg_integer()}

  @type reason ::
          :too_large
          | :not_text
          | :unknown_format
          | :unknown_kind
          | :lists_not_supported
          | :empty
          | {:too_many_rows, pos_integer()}

  @doc "The largest file read, in bytes."
  def max_bytes, do: @max_bytes

  @doc "The most entries one import holds."
  def max_rows, do: @max_rows

  @doc "Every kind of entry."
  def kinds, do: @kinds

  @doc """
  Parses `text`. `filename` helps to tell a list of blocked accounts from one of
  muted accounts, which look the same; `kind` (`"follow"`, `"block"` or `"mute"`)
  settles it when the member said so, and `nil` leaves it to the file.
  """
  @spec parse(binary(), String.t(), String.t() | nil) :: {:ok, parsed()} | {:error, reason()}
  def parse(text, filename, kind \\ nil) do
    cond do
      byte_size(text) > @max_bytes -> {:error, :too_large}
      not String.valid?(text) or String.contains?(text, "\0") -> {:error, :not_text}
      true -> text |> String.trim_leading("\uFEFF") |> String.trim() |> read(filename, kind)
    end
  end

  defp read("", _filename, _kind), do: {:error, :empty}

  defp read("{" <> _ = text, _filename, _kind) do
    with {:ok, %{} = json} <- RemoteJSON.decode(text),
         {source, raw} <- read_json(json) do
      finish(source, raw)
    else
      _ -> {:error, :unknown_format}
    end
  end

  defp read(text, filename, kind) do
    [first | rest] =
      rows =
      text |> String.split(~r/\r\n|\n|\r/) |> Enum.reject(&(&1 == "")) |> Enum.map(&cells/1)

    case csv_kind(first, filename, kind) do
      {:header, found} -> finish("mastodon", Enum.map(rest, &{found, hd(&1)}))
      {:rows, found} -> finish("mastodon", Enum.map(rows, &{found, hd(&1)}))
      {:error, _} = error -> error
    end
  end

  # ---------------------------------------------------------------------------
  # CSV
  # ---------------------------------------------------------------------------

  # Mastodon writes a header for follows and mutes and none for the others, and
  # reads a header only when its first cell is one of these.
  defp csv_kind(["Account address" | columns], filename, kind) do
    cond do
      kind -> {:header, kind}
      "Hide notifications" in columns -> {:header, "mute"}
      "Show boosts" in columns -> {:header, "follow"}
      found = kind_from_name(filename) -> {:header, found}
      true -> {:error, :unknown_kind}
    end
  end

  defp csv_kind(["#domain" | _], _filename, _kind), do: {:header, "mute_domain"}
  defp csv_kind(["#uri" | _], _filename, _kind), do: {:header, "bookmark"}
  defp csv_kind(["List name" | _], _filename, _kind), do: {:error, :lists_not_supported}

  defp csv_kind([first | rest], filename, kind) do
    value = normalize(first)

    cond do
      # A list of accounts: title first, address second. Asked first, because a
      # title can look like a domain.
      rest != [] and Portable.cell?(:address, normalize(hd(rest))) ->
        {:error, :lists_not_supported}

      Portable.cell?(:https, value) ->
        {:rows, "bookmark"}

      Portable.cell?(:address, value) ->
        case kind || kind_from_name(filename) do
          nil -> {:error, :unknown_kind}
          found -> {:rows, found}
        end

      Portable.cell?(:domain, value) ->
        {:rows, "mute_domain"}

      true ->
        {:error, :unknown_format}
    end
  end

  defp kind_from_name(filename) do
    name = String.downcase(filename)

    cond do
      String.contains?(name, "follow") -> "follow"
      String.contains?(name, "block") -> "block"
      String.contains?(name, "mute") -> "mute"
      true -> nil
    end
  end

  # Only the first cells matter and none of them may hold a comma or a quote, so
  # a quoted cell needs unwrapping and no more.
  defp cells(line) do
    ~r/(?:\A|,)(?:"((?:[^"]|"")*)"|([^",]*))/
    |> Regex.scan(line, capture: :all_but_first)
    |> Enum.map(fn groups -> groups |> List.last("") |> String.trim() end)
    |> case do
      [] -> [""]
      cells -> cells
    end
  end

  # ---------------------------------------------------------------------------
  # JSON
  # ---------------------------------------------------------------------------

  @lemmy [
    {"followed_communities", "follow"},
    {"saved_posts", "bookmark"},
    {"saved_comments", "bookmark"},
    {"blocked_communities", "block"},
    {"blocked_users", "block"},
    {"blocked_instances", "mute_domain"}
  ]

  @baudrate [
    {"following", "follow"},
    {"blocks", "block"},
    {"mutes", "mute"},
    {"muted_domains", "mute_domain"},
    {"bookmarks", "bookmark"}
  ]

  defp read_json(json) do
    cond do
      Enum.any?(@lemmy, fn {key, _} -> is_list(json[key]) end) ->
        {"lemmy", collect(json, @lemmy)}

      Enum.any?(@baudrate, fn {key, _} -> is_list(json[key]) end) ->
        {"baudrate", collect(json, @baudrate)}

      true ->
        :error
    end
  end

  defp collect(json, keys) do
    for {key, kind} <- keys, list = json[key], is_list(list), item <- list, not refused?(item) do
      {kind, json_target(item)}
    end
  end

  # The account turned this follow down; asking again would pester it.
  defp refused?(item), do: match?(%{"state" => "rejected"}, item)

  # An account's address is preferred to its URI only when there is no URI: the
  # URI names one account for good, the address may be given to another.
  defp json_target(value) when is_binary(value), do: value
  defp json_target(%{"uri" => uri}) when is_binary(uri), do: uri
  defp json_target(%{"target" => uri}) when is_binary(uri), do: uri
  defp json_target(%{"handle" => handle}) when is_binary(handle), do: handle
  defp json_target(_), do: ""

  # ---------------------------------------------------------------------------

  defp finish(source, raw) do
    {valid, invalid} =
      raw
      |> Enum.map(fn {kind, target} -> {kind, normalize(target)} end)
      |> Enum.split_with(&valid?/1)

    entries = Enum.uniq(valid)

    cond do
      entries == [] -> {:error, :empty}
      length(entries) > @max_rows -> {:error, {:too_many_rows, length(entries)}}
      true -> {:ok, %{source: source, entries: entries, invalid: length(invalid)}}
    end
  end

  # An address and a domain are the same whatever their case; a path is not.
  defp normalize("https://" <> _ = uri), do: uri

  defp normalize(value) do
    value = value |> String.trim() |> String.trim_leading("@")

    case String.split(value, "@") do
      [name, host] -> name <> "@" <> String.downcase(host)
      _ -> String.downcase(value)
    end
  end

  defp valid?({"mute_domain", target}), do: Portable.cell?(:domain, target)
  defp valid?({"bookmark", target}), do: Portable.cell?(:https, target)

  defp valid?({_account, target}),
    do: Portable.cell?(:address, target) or Portable.cell?(:https, target)
end
