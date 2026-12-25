defmodule Baudrate.DataPortability.Import do
  @moduledoc """
  Imports a member's follows, blocks, mutes and bookmarks from another site
  (ADR 0102).

  ## Rules

    * **It only adds.** Nothing a member already has is removed or changed. An
      account they follow is not blocked by an import, because blocking ends the
      follow: the row is skipped and says so.
    * **No file is kept.** The web layer parses the upload in memory
      (`Import.Parser`) and passes entries here. The rows are deleted
      seven days after the import ends, and at once with the account.
    * **It is paced**, because one file can aim this server at two thousand
      others. A member sends at most one request every 30 seconds, one run
      sends at most one to any server and five in all, and a server that does not
      answer is tried three times, ten minutes apart.
    * **The ordinary checks decide every row**: blocks, domain blocks, moved
      accounts, view rights. A sanction stops the import where it is.

  `Baudrate.DataPortability.ImportWorker` calls `run/0`.
  """

  import Ecto.Query

  require Logger

  alias Baudrate.{Auth, Content, Federation, Repo}
  alias Baudrate.Content.Article
  alias Baudrate.DataPortability.Import.{DataImport, Parser, Row}
  alias Baudrate.Federation.{RemoteActor, Validator}
  alias Baudrate.Setup.User

  @weekly_cap 5
  @keep_days 7
  @max_days 14
  @member_seconds 30
  @retry_seconds 600
  @max_attempts 3
  @local_batch 200
  @network_batch 5
  @network_timeout_ms 30_000
  @open ["pending", "waiting"]

  # ---------------------------------------------------------------------------
  # The member's side
  # ---------------------------------------------------------------------------

  @doc """
  Starts an import of what `Import.Parser.parse/3` returned.

  Returns `{:ok, import}`, `{:error, :running}` (one at a time, by unique
  index), `{:error, :weekly_limit}`, or the refusal of
  `Auth.ensure_can_interact/2`.
  """
  @spec start(User.t(), Parser.parsed()) :: {:ok, DataImport.t()} | {:error, atom()}
  def start(%User{id: user_id}, %{source: source, entries: entries})
      when is_list(entries) and entries != [] do
    entries = Enum.take(entries, Parser.max_rows())

    with :ok <- Auth.ensure_can_interact(user_id, moved: :allow),
         :ok <- under_weekly_cap(user_id) do
      Repo.transaction(fn ->
        now = now()

        import =
          %DataImport{user_id: user_id, source: source, started_at: now}
          |> Ecto.Changeset.change()
          |> Ecto.Changeset.unique_constraint(:user_id,
            name: :data_imports_one_running_per_user_index
          )
          |> Repo.insert()
          |> case do
            {:ok, import} -> import
            {:error, _changeset} -> Repo.rollback(:running)
          end

        rows =
          for {kind, target} <- entries,
              do: %{import_id: import.id, kind: kind, target: target, host: host(target)}

        rows
        |> Enum.chunk_every(500)
        |> Enum.each(&Repo.insert_all(Row, &1, on_conflict: :nothing))

        Logger.info("data_import.started: user_id=#{user_id} import_id=#{import.id}")
        import
      end)
    end
  end

  defp under_weekly_cap(user_id) do
    since = DateTime.add(now(), -7 * 86_400)

    count =
      Repo.aggregate(
        from(i in DataImport, where: i.user_id == ^user_id and i.started_at > ^since),
        :count
      )

    if count < @weekly_cap, do: :ok, else: {:error, :weekly_limit}
  end

  @doc "The member's newest import that is still kept, or `nil`."
  @spec latest(User.t()) :: DataImport.t() | nil
  def latest(%User{id: user_id}) do
    Repo.one(
      from(i in DataImport, where: i.user_id == ^user_id, order_by: [desc: i.id], limit: 1)
    )
  end

  @doc "How many rows of `import` have each status."
  @spec counts(DataImport.t()) :: %{String.t() => non_neg_integer()}
  def counts(%DataImport{id: id}) do
    found =
      from(r in Row, where: r.import_id == ^id, group_by: r.status, select: {r.status, count()})
      |> Repo.all()
      |> Map.new()

    Map.merge(Map.new(~w(pending waiting done skipped failed), &{&1, 0}), found)
  end

  @doc "One page of `import`'s rows, those that failed first."
  def list_rows(%DataImport{id: id}, opts \\ []) do
    pagination = Baudrate.Pagination.paginate_opts(opts, 50)
    query = from(r in Row, where: r.import_id == ^id)

    Baudrate.Pagination.paginate_query(query, pagination,
      result_key: :rows,
      order_by: [
        asc:
          dynamic([r], fragment("array_position(ARRAY['failed','skipped'], ?::text)", r.status)),
        asc: :id
      ],
      preloads: []
    )
  end

  @doc "Cancels the member's running import. What it already added stays."
  @spec cancel(User.t()) :: :ok | {:error, :not_found}
  def cancel(%User{id: user_id}) do
    case finish(from(i in DataImport, where: i.user_id == ^user_id), "cancelled") do
      0 -> {:error, :not_found}
      _ -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The worker's side
  # ---------------------------------------------------------------------------

  @doc """
  One run over every running import: rows that need no other server first, then a
  few that do. Returns how many rows it settled or tried.
  """
  @spec run() :: non_neg_integer()
  def run do
    too_old = DateTime.add(now(), -@max_days * 86_400)
    finish(from(i in DataImport, where: i.started_at < ^too_old), "stopped")

    imports =
      from(i in DataImport, where: i.status == "running", order_by: i.id, preload: :user)
      |> Repo.all()
      |> Enum.filter(&may_continue?/1)

    local = run_local(imports)
    network = if Baudrate.Setup.federation_enabled?(), do: run_network(imports), else: 0
    complete()
    local + network
  end

  defp may_continue?(import) do
    case Auth.ensure_can_interact(import.user_id, moved: :allow) do
      :ok ->
        true

      {:error, reason} ->
        Logger.info("data_import.stopped: import_id=#{import.id} reason=#{reason}")
        finish(from(i in DataImport, where: i.id == ^import.id), "stopped")
        false
    end
  end

  defp run_local(imports) do
    users = Map.new(imports, &{&1.id, &1.user})

    from(r in Row,
      where: r.import_id in ^Map.keys(users) and r.status == "pending",
      order_by: r.id,
      limit: @local_batch
    )
    |> Repo.all()
    |> Enum.map(&settle(&1, fn -> local(&1, users[&1.import_id]) end))
    |> length()
  end

  # The first due row of each member who may send one, at most one per server.
  defp run_network(imports) do
    now = now()

    due =
      for import <- imports,
          is_nil(import.next_fetch_at) or DateTime.compare(import.next_fetch_at, now) != :gt,
          row = next_row(import, now),
          do: {import, row}

    due
    |> Enum.uniq_by(fn {_import, row} -> row.host end)
    |> Enum.take(@network_batch)
    |> Enum.map(fn {import, row} ->
      # Before the request, so a crash costs an attempt and never the pace.
      set(row, attempts: row.attempts + 1, next_attempt_at: DateTime.add(now, @retry_seconds))

      Repo.update_all(from(i in DataImport, where: i.id == ^import.id),
        set: [next_fetch_at: DateTime.add(now, @member_seconds)]
      )

      {import, %{row | attempts: row.attempts + 1}}
    end)
    |> then(
      &Task.Supervisor.async_stream_nolink(
        Baudrate.Federation.TaskSupervisor,
        &1,
        fn {import, row} -> settle(row, fn -> network(row, import.user) end) end,
        max_concurrency: @network_batch,
        timeout: @network_timeout_ms,
        on_timeout: :kill_task
      )
    )
    |> Enum.count()
  end

  defp next_row(import, now) do
    # Rows already out of attempts were killed at the time limit.
    from(r in Row,
      where:
        r.import_id == ^import.id and r.status == "waiting" and r.attempts >= @max_attempts and
          r.next_attempt_at <= ^now
    )
    |> Repo.update_all(set: [status: "failed", reason: "unreachable"])

    Repo.one(
      from(r in Row,
        where: r.import_id == ^import.id and r.status == "waiting",
        where: is_nil(r.next_attempt_at) or r.next_attempt_at <= ^now,
        order_by: [asc: r.attempts, asc: r.id],
        limit: 1
      )
    )
  end

  # An unforeseen error costs its own row and no other.
  defp settle(row, fun) do
    outcome =
      try do
        fun.()
      rescue
        error ->
          Logger.error(
            "data_import.row_failed: row_id=#{row.id} error=#{inspect(error.__struct__)}"
          )

          {:failed, "error"}
      end

    case outcome do
      :done ->
        set(row, status: "done", reason: nil)

      {:skipped, reason} ->
        set(row, status: "skipped", reason: reason)

      {:failed, reason} ->
        set(row, status: "failed", reason: reason)

      :network ->
        set(row, status: "waiting")

      :retry when row.attempts >= @max_attempts ->
        set(row, status: "failed", reason: "unreachable")

      :retry ->
        :ok
    end
  end

  # Only while the import is running: one cancelled meanwhile keeps its rows as
  # they are.
  defp set(row, changes) do
    from(r in Row,
      join: i in assoc(r, :import),
      where: r.id == ^row.id and r.status in @open and i.status == "running"
    )
    |> Repo.update_all(set: changes)
  end

  defp complete do
    from(i in DataImport,
      as: :import,
      where:
        not exists(
          from(r in Row, where: r.import_id == parent_as(:import).id and r.status in @open)
        )
    )
    |> finish("completed")
  end

  defp finish(query, status) do
    now = now()

    {count, _} =
      from(i in query, where: i.status == "running")
      |> Repo.update_all(set: [status: status, finished_at: now, updated_at: now])

    count
  end

  @doc "Deletes imports, with their rows, #{@keep_days} days after they ended."
  @spec purge() :: non_neg_integer()
  def purge do
    cutoff = DateTime.add(now(), -@keep_days * 86_400)

    {count, _} =
      Repo.delete_all(
        from(i in DataImport, where: i.status != "running" and i.finished_at < ^cutoff)
      )

    count
  end

  # ---------------------------------------------------------------------------
  # Rows that need no other server
  # ---------------------------------------------------------------------------

  defp local(%{kind: "mute_domain", target: domain}, user) do
    if domain in Auth.muted_domains(user) do
      {:skipped, "already_there"}
    else
      case Auth.mute_domain(user, domain) do
        {:ok, _} -> :done
        {:error, :too_many} -> {:failed, "too_many"}
        {:error, _changeset} -> {:skipped, "yourself"}
      end
    end
  end

  defp local(%{kind: "bookmark", target: uri} = row, user) do
    cond do
      found = known_post(uri, own_host?(row.host)) -> bookmark(user, found)
      own_host?(row.host) -> {:failed, "not_found"}
      Validator.domain_blocked?(row.host) -> {:failed, "domain_blocked"}
      true -> :network
    end
  end

  defp local(%{kind: kind} = row, user) do
    if own_host?(row.host) do
      case local_member(row.target) do
        nil -> {:failed, "not_found"}
        %{id: id} when id == user.id -> {:skipped, "yourself"}
        member -> add(kind, user, member)
      end
    else
      remote(kind, row, user)
    end
  end

  # A follow sends a request to the other server, so it always waits its turn. A
  # block or a mute sends nothing when the account's URI is known.
  defp remote("follow", row, _user) do
    if Validator.domain_blocked?(row.host), do: {:failed, "domain_blocked"}, else: :network
  end

  defp remote(kind, %{target: "https://" <> _ = uri}, user), do: add(kind, user, uri)

  defp remote(kind, row, user) do
    case known_actor(row.target) do
      %RemoteActor{ap_id: uri} ->
        add(kind, user, uri)

      nil ->
        if Validator.domain_blocked?(row.host), do: {:failed, "domain_blocked"}, else: :network
    end
  end

  # ---------------------------------------------------------------------------
  # Rows that do
  # ---------------------------------------------------------------------------

  defp network(%{kind: "bookmark", target: uri}, user) do
    case Federation.lookup_remote_object(uri) do
      {:ok, article} -> bookmark(user, {:article, article.id})
      {:error, reason} -> refused(reason)
    end
  end

  defp network(%{kind: kind, target: target}, user) do
    case Federation.lookup_remote_actor(target) do
      {:ok, actor} when kind == "follow" -> follow(user, actor)
      {:ok, actor} -> add(kind, user, actor.ap_id)
      {:error, reason} -> refused(reason)
    end
  end

  # Anything that may be different in ten minutes is tried again.
  defp refused({wrapper, reason})
       when wrapper in [:fetch_failed, :webfinger_failed, :author_resolve_failed],
       do: refused(reason)

  defp refused(:domain_blocked), do: {:failed, "domain_blocked"}
  defp refused(:content_filtered), do: {:failed, "blocked"}
  defp refused({:http_error, status, _body}) when status in [404, 410], do: gone()
  defp refused({:unsupported_type, _type}), do: gone()
  defp refused(:invalid_query), do: gone()
  defp refused(_reason), do: :retry

  defp gone, do: {:failed, "not_found"}

  # ---------------------------------------------------------------------------
  # Adding
  # ---------------------------------------------------------------------------

  defp follow(user, %RemoteActor{} = actor) do
    if Federation.get_user_follow(user.id, actor.id),
      do: {:skipped, "already_there"},
      else: user |> Federation.follow_remote_actor(actor) |> followed()
  end

  defp followed({:ok, _}), do: :done
  defp followed({:error, :blocked}), do: {:failed, "blocked"}
  defp followed({:error, :not_found}), do: {:failed, "not_found"}
  defp followed({:error, :account_moved}), do: {:failed, "moved"}
  defp followed({:error, %Ecto.Changeset{}}), do: {:skipped, "already_there"}
  defp followed({:error, _}), do: {:failed, "error"}

  defp add("follow", user, %User{} = member) do
    if Federation.local_follows?(user.id, member.id),
      do: {:skipped, "already_there"},
      else: user |> Federation.create_local_follow(member) |> followed()
  end

  defp add("block", user, target) do
    cond do
      Auth.blocked?(user, target) -> {:skipped, "already_there"}
      follows?(user, target) -> {:skipped, "following"}
      is_binary(target) -> user |> Auth.block_remote_actor(target) |> added()
      true -> user |> Auth.block_user(target) |> added()
    end
  end

  defp add("mute", user, target) do
    cond do
      Auth.muted?(user, target) -> {:skipped, "already_there"}
      is_binary(target) -> user |> Auth.mute_remote_actor(target) |> added()
      true -> user |> Auth.mute_user(target) |> added()
    end
  end

  defp added({:ok, _}), do: :done
  defp added({:error, _changeset}), do: {:failed, "error"}

  defp follows?(user, %User{id: id}), do: Federation.local_follows?(user.id, id)

  defp follows?(user, uri) do
    case Federation.get_remote_actor_by_ap_id(uri) do
      nil -> false
      actor -> Federation.get_user_follow(user.id, actor.id) != nil
    end
  end

  defp bookmark(user, found) do
    case Content.add_bookmark(user.id, found) do
      :created -> :done
      :exists -> {:skipped, "already_there"}
      {:error, :not_found} -> {:failed, "not_found"}
    end
  end

  # ---------------------------------------------------------------------------
  # Finding
  # ---------------------------------------------------------------------------

  defp known_post(uri, own?) do
    cond do
      article = Content.get_article_by_ap_id(uri) -> {:article, article.id}
      comment = Content.get_comment_by_ap_id(uri) -> {:comment, comment.id}
      own? -> own_article(uri)
      true -> nil
    end
  end

  defp own_article(uri) do
    with [_, slug] <- Regex.run(~r{\A/(?:ap/)?articles/([^/]+)\z}, URI.parse(uri).path || ""),
         id when is_integer(id) <-
           Repo.one(from(a in Article, where: a.slug == ^slug, select: a.id)) do
      {:article, id}
    else
      _ -> nil
    end
  end

  defp local_member("https://" <> _ = uri) do
    case Regex.run(~r{\A/(?:ap/users/|users/|@)([A-Za-z0-9_]+)\z}, URI.parse(uri).path || "") do
      [_, name] -> member_named(name)
      _ -> nil
    end
  end

  defp local_member(address), do: address |> String.split("@") |> hd() |> member_named()

  defp member_named(name) do
    case Auth.get_user_by_username_ci(name) do
      %User{status: status} = user when status not in ["deleted", "pending"] -> user
      _ -> nil
    end
  end

  # What this instance last saw at that address.
  defp known_actor(address) do
    [name, host] = String.split(address, "@")

    Repo.one(
      from(a in RemoteActor,
        where: a.domain == ^host and fragment("lower(?)", a.username) == ^String.downcase(name),
        order_by: [desc: a.fetched_at, desc: a.id],
        limit: 1
      )
    )
  end

  defp host("https://" <> _ = uri), do: uri |> URI.parse() |> Map.get(:host) |> String.downcase()
  defp host(target), do: target |> String.split("@") |> List.last()

  defp own_host?(host),
    do: host == BaudrateWeb.Endpoint.url() |> URI.parse() |> Map.get(:host) |> String.downcase()

  defp now, do: DateTime.utc_now(:second)
end
