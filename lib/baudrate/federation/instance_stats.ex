defmodule Baudrate.Federation.InstanceStats do
  @moduledoc """
  Computes per-domain statistics from existing federation data.

  Aggregates remote actor counts, follower counts, and content counts
  (articles, comments) by domain, derived from the `remote_actors`,
  `followers`, `articles`, and `comments` tables.
  """

  import Ecto.Query

  alias Baudrate.Pagination
  alias Baudrate.Repo
  alias Baudrate.Content.{Article, Comment}
  alias Baudrate.Federation.{Follower, RemoteActor}

  @per_page 50

  @doc """
  Returns a page of per-domain stats, most known actors first: `%{instances:
  [...], total: n, page: n, per_page: n, total_pages: n}`. Takes `:page`.

  Each instance map contains:
    * `:domain` — the remote instance domain
    * `:actor_count` — number of known remote actors
    * `:last_seen` — most recent `fetched_at` for any actor on that domain
    * `:follower_count` — number of follower relationships from that domain
    * `:article_count` — number of articles from actors on that domain
    * `:comment_count` — number of comments from actors on that domain
  """
  @spec paginate_instances(keyword()) :: map()
  def paginate_instances(opts \\ []) do
    base =
      from(ra in RemoteActor,
        group_by: ra.domain,
        select: %{
          domain: ra.domain,
          actor_count: count(ra.id),
          last_seen: max(ra.fetched_at)
        }
      )

    result =
      Pagination.paginate_query(base, Pagination.paginate_opts(opts, @per_page),
        result_key: :instances,
        order_by: [desc: dynamic([ra], count(ra.id)), asc: :domain],
        preloads: []
      )

    %{result | instances: with_counts(result.instances)}
  end

  defp with_counts([]), do: []

  defp with_counts(domain_stats) do
    domains = Enum.map(domain_stats, & &1.domain)

    # Follower counts per domain: count followers whose remote_actor belongs to domain
    follower_counts =
      from(f in Follower,
        join: ra in RemoteActor,
        on: f.remote_actor_id == ra.id,
        where: ra.domain in ^domains and not is_nil(f.accepted_at),
        group_by: ra.domain,
        select: {ra.domain, count(f.id)}
      )
      |> Repo.all()
      |> Map.new()

    # Article counts per domain
    article_counts =
      from(a in Article,
        join: ra in RemoteActor,
        on: a.remote_actor_id == ra.id,
        where: ra.domain in ^domains and is_nil(a.deleted_at),
        group_by: ra.domain,
        select: {ra.domain, count(a.id)}
      )
      |> Repo.all()
      |> Map.new()

    # Comment counts per domain
    comment_counts =
      from(c in Comment,
        join: ra in RemoteActor,
        on: c.remote_actor_id == ra.id,
        where: ra.domain in ^domains and is_nil(c.deleted_at),
        group_by: ra.domain,
        select: {ra.domain, count(c.id)}
      )
      |> Repo.all()
      |> Map.new()

    Enum.map(domain_stats, fn stat ->
      Map.merge(stat, %{
        follower_count: Map.get(follower_counts, stat.domain, 0),
        article_count: Map.get(article_counts, stat.domain, 0),
        comment_count: Map.get(comment_counts, stat.domain, 0)
      })
    end)
  end
end
