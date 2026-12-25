defmodule Baudrate.DataPortability.Portable do
  @moduledoc """
  The parts of a data export other software can use, and a person can read
  (ADR 0101): Mastodon's CSV lists, Lemmy's settings file, ActivityStreams
  documents and Markdown copies of posts.

  Everything is made from the documents `Baudrate.DataPortability.Collector` has
  already allow-listed. This module reads no database, so it cannot add anything
  to an archive that the collector's rules left out.

  ## CSV

  A cell that starts with `=`, `+`, `-`, `@`, a tab or a line break can run as a
  formula when the file is opened in a spreadsheet, and names here come from
  other people's servers. So a value is written only when it matches a strict
  pattern for an account address, a domain or an `https://` address, none of
  which can start that way or needs quoting. Anything else is left out and
  counted; it is still in the JSON files.
  """

  alias Baudrate.Content.Markdown

  # Labels joined by dots, 253 characters at most: a longer or an empty host is
  # no host, and `data_import_rows.host` could not hold it.
  @host "(?=[^/:?#]{1,253}(?:[/:?#]|\\z))(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\\.)+[a-z0-9-]*[a-z0-9]"
  @address Regex.compile!("\\A[A-Za-z0-9_][A-Za-z0-9_.-]*@#{@host}\\z")
  @domain Regex.compile!("\\A#{@host}\\z")
  @https Regex.compile!("\\Ahttps://(?i:#{@host})(?::[0-9]{1,5})?(?:[/?#][!#-+\\--;=?-~]*)?\\z")
  @public "https://www.w3.org/ns/activitystreams#Public"

  @doc "Whether `value` may be a CSV cell of `kind`."
  @spec cell?(:address | :domain | :https, term()) :: boolean()
  def cell?(:address, value), do: matches?(value, @address, 512)
  def cell?(:domain, value), do: matches?(value, @domain, 253)
  def cell?(:https, value), do: matches?(value, @https, 2048)

  defp matches?(value, regex, max),
    do: is_binary(value) and byte_size(value) <= max and Regex.match?(regex, value)

  @doc """
  Returns `{files, left_out}`: `[{entry_name, iodata}]`, and how many list
  entries had no value those lists can hold.
  """
  @spec files(%{String.t() => term()}, String.t()) ::
          {[{String.t(), iodata()}], non_neg_integer()}
  def files(documents, base_url) do
    {lists, left_out} = lists(documents, base_url)
    {lists ++ activitystreams(documents, base_url) ++ posts(documents), left_out}
  end

  # ---------------------------------------------------------------------------
  # Lists
  # ---------------------------------------------------------------------------

  defp lists(documents, base_url) do
    host = URI.parse(base_url).host
    relationships = documents["relationships.json"]
    interactions = documents["interactions.json"]

    following = Enum.reject(relationships["following"], &(&1["state"] == "rejected"))
    blocks = relationships["blocks"]
    domains = relationships["muted_domains"]
    bookmarks = Enum.map(interactions["bookmarks"], & &1["target"])

    comments =
      for %{"type" => "comment", "target" => uri} <- interactions["bookmarks"],
          into: MapSet.new(),
          do: uri

    {follow_cells, a} = cells(:address, Enum.map(following, &address(&1, host)))
    {block_cells, b} = cells(:address, Enum.map(blocks, &address(&1, host)))
    {mute_cells, c} = cells(:address, Enum.map(relationships["mutes"], &address(&1, host)))
    {domain_cells, d} = cells(:domain, domains)
    {bookmark_cells, e} = cells(:https, bookmarks)

    {communities, _} = Enum.split_with(following, &group?/1)
    {blocked_groups, blocked_people} = Enum.split_with(blocks, &group?/1)
    {saved_comments, saved_posts} = Enum.split_with(bookmark_cells, &MapSet.member?(comments, &1))

    files = [
      {"mastodon/following_accounts.csv",
       csv(
         "Account address,Show boosts,Notify on new posts,Languages",
         Enum.map(follow_cells, &(&1 <> ",true,false,"))
       )},
      {"mastodon/blocked_accounts.csv", csv(nil, block_cells)},
      {"mastodon/muted_accounts.csv",
       csv("Account address,Hide notifications", Enum.map(mute_cells, &(&1 <> ",true")))},
      {"mastodon/blocked_domains.csv", csv(nil, domain_cells)},
      {"mastodon/bookmarks.csv", csv(nil, bookmark_cells)},
      {"lemmy/settings.json",
       Jason.encode_to_iodata!(
         %{
           "followed_communities" => uris(communities),
           "saved_posts" => saved_posts,
           "saved_comments" => saved_comments,
           "blocked_communities" => uris(blocked_groups),
           "blocked_users" => uris(blocked_people),
           "blocked_instances" => domain_cells
         },
         pretty: true
       )}
    ]

    {files, a + b + c + d + e}
  end

  defp cells(kind, values) do
    {kept, left_out} = Enum.split_with(values, &cell?(kind, &1))
    {Enum.uniq(kept), length(left_out)}
  end

  # A local member's handle is a bare name.
  defp address(%{"handle" => handle}, host) do
    if String.contains?(handle, "@"), do: handle, else: "#{handle}@#{host}"
  end

  defp address(_ref, _host), do: nil

  defp group?(ref), do: ref["type"] == "Group"
  defp uris(refs), do: for(%{"uri" => uri} <- refs, cell?(:https, uri), uniq: true, do: uri)

  defp csv(header, lines),
    do: Enum.map(if(header, do: [header | lines], else: lines), &[&1, "\r\n"])

  # ---------------------------------------------------------------------------
  # ActivityStreams
  # ---------------------------------------------------------------------------

  defp activitystreams(documents, base_url) do
    profile = documents["profile.json"]
    actor = "#{base_url}/ap/users/#{profile["username"]}"

    items =
      Enum.map(live_articles(documents), &article_object(&1, actor)) ++
        Enum.map(documents["comments.json"], &note(&1, actor)) ++
        Enum.map(documents["timeline_replies.json"], &note(&1, actor))

    outbox =
      items
      |> Enum.sort_by(&{&1["published"], &1["id"]})
      |> Enum.map(fn object ->
        %{
          "id" => "#{object["id"]}#create",
          "type" => "Create",
          "actor" => actor,
          "published" => object["published"],
          "to" => object["to"],
          "cc" => object["cc"],
          "object" => object
        }
      end)

    [
      {"activitystreams/actor.json", encode(actor_object(profile, actor, base_url))},
      {"activitystreams/outbox.json",
       encode(%{
         "@context" => "https://www.w3.org/ns/activitystreams",
         "id" => "outbox.json",
         "type" => "OrderedCollection",
         "totalItems" => length(outbox),
         "orderedItems" => outbox
       })}
    ]
  end

  defp actor_object(profile, actor, base_url) do
    compact(%{
      "@context" => [
        "https://www.w3.org/ns/activitystreams",
        %{
          "schema" => "http://schema.org#",
          "PropertyValue" => "schema:PropertyValue",
          "value" => "schema:value"
        }
      ],
      "id" => actor,
      "type" => "Person",
      "preferredUsername" => profile["username"],
      "name" => profile["display_name"],
      "summary" => profile["bio"] && Markdown.to_portable_html(profile["bio"]),
      "url" => "#{base_url}/users/#{profile["username"]}",
      "published" => profile["created_at"],
      "alsoKnownAs" => profile["also_known_as"],
      "outbox" => "outbox.json",
      "attachment" =>
        Enum.map(profile["profile_fields"], fn field ->
          %{
            "type" => "PropertyValue",
            "name" => field["name"],
            "value" => Markdown.to_portable_html(field["value"])
          }
        end)
    })
  end

  defp article_object(article, actor) do
    article |> note(actor) |> Map.merge(%{"type" => "Article", "name" => article["title"]})
  end

  defp note(post, actor) do
    {to, cc} = audience(post)

    compact(%{
      "id" => post["uri"],
      "type" => "Note",
      "attributedTo" => actor,
      "url" => post["url"],
      "published" => post["created_at"],
      "updated" => post["updated_at"],
      "inReplyTo" => post["in_reply_to"],
      "summary" => post["summary"],
      "sensitive" => post["sensitive"] == true,
      "content" => Markdown.to_portable_html(post["body"]),
      "source" => %{"content" => post["body"] || "", "mediaType" => "text/markdown"},
      "attachment" =>
        Enum.map(post["images"], fn path ->
          compact(%{
            "type" => "Document",
            "mediaType" => "image/webp",
            "url" => "../#{path}",
            "name" => description(post, path)
          })
        end)
    })
    |> Map.merge(%{"to" => to, "cc" => cc})
  end

  # Says "public" only for what a guest could read: another program may publish
  # an archive on the strength of it. A timeline reply was addressed by the post it
  # answers, which the archive does not hold, so it says nothing.
  defp audience(%{"open_to_guests" => true, "visibility" => "unlisted"}), do: {[], [@public]}
  defp audience(%{"open_to_guests" => true}), do: {[@public], []}
  defp audience(_post), do: {[], []}

  defp compact(map), do: Map.reject(map, fn {_, value} -> value in [nil, "", []] end)
  defp encode(data), do: Jason.encode_to_iodata!(data, pretty: true)

  # ---------------------------------------------------------------------------
  # Markdown
  # ---------------------------------------------------------------------------

  defp posts(documents) do
    articles =
      for article <- live_articles(documents) do
        {"posts/articles/#{article["id"]}.md", markdown(article, ["title", "boards"])}
      end

    comments =
      for comment <- documents["comments.json"] do
        {"posts/comments/#{comment["id"]}.md", markdown(comment, ["in_reply_to"])}
      end

    articles ++ comments
  end

  # Front matter is YAML, and a JSON value is valid YAML, so a title cannot
  # break out of its line.
  defp markdown(post, keys) do
    front =
      for key <- keys ++ ["created_at", "updated_at", "url", "uri", "summary"],
          value = post[key],
          value not in [nil, "", []] do
        name = if key == "summary", do: "content_warning", else: key
        [name, ": ", Jason.encode!(value), "\n"]
      end

    images =
      for path <- post["images"] do
        text = (description(post, path) || "") |> String.replace(~r/[\[\]\\\r\n]+/, " ")
        ["\n![", text, "](../../", path, ")\n"]
      end

    ["---\n", front, "---\n\n", post["body"] || "", "\n", images]
  end

  defp live_articles(documents),
    do: Enum.filter(documents["articles.json"], &is_nil(&1["deleted_at"]))

  defp description(post, path), do: get_in(post, ["image_descriptions", path])
end
