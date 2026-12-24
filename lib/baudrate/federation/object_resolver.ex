defmodule Baudrate.Federation.ObjectResolver do
  @moduledoc """
  Resolves remote ActivityPub objects (articles, notes) by URL.

  Two-phase approach:

  1. `fetch/1` — fetches and parses a remote object for preview display
     (no database write). Returns a map with title, body, author, etc.
  2. `resolve/1` — fetches + materializes as a local remote article for
     interaction (like, boost, forward). Deduplicates by `ap_id`.

  **Loop-safe:** `resolve/1` uses `Content.create_remote_article/3` with
  empty board_ids, which does NOT trigger outbound federation publishing.
  """

  require Logger

  alias Baudrate.Content
  alias Baudrate.Content.TitleDeriver
  alias Baudrate.Federation
  alias Baudrate.Moderation.ContentFilters

  alias Baudrate.Federation.{
    ActorResolver,
    AttachmentExtractor,
    HTTPClient,
    KeyStore,
    RemoteJSON,
    Sanitizer,
    Validator,
    Visibility
  }

  @supported_types ["Note", "Article", "Page"]

  @doc """
  Fetches a remote AP object for preview display without storing it.

  Returns `{:ok, preview}` where preview is a map with:
  - `:ap_id` — the object's AP ID
  - `:title` — derived title
  - `:body` — plain text body
  - `:body_html` — sanitized HTML body
  - `:visibility` — derived from to/cc addressing
  - `:url` — source URL for the original post
  - `:published_at` — publication timestamp
  - `:remote_actor` — resolved `%RemoteActor{}` (the author)
  - `:object` — the raw AP object JSON (for later materialization)

  If the object already exists locally as an article, returns
  `{:ok, :existing, article}` instead.
  """
  @spec fetch(String.t()) ::
          {:ok, map()} | {:ok, :existing, %Content.Article{}} | {:error, term()}
  def fetch(url) when is_binary(url) do
    with :ok <- validate_url(url),
         {:dedup, nil} <- {:dedup, Content.get_article_by_ap_id(url)},
         {:ok, object, final_url} <- fetch_object(url),
         {:ok, object} <- validate_object(object, final_url),
         {:ok, remote_actor} <- resolve_author(object),
         {:ok, body, body_html} <- sanitize_content(object) do
      title = TitleDeriver.derive_title(object, body)
      visibility = Visibility.from_addressing(object)
      image_attachments = AttachmentExtractor.extract_image_attachments(object)

      {:ok,
       %{
         ap_id: object["id"],
         title: title,
         body: body,
         body_html: body_html,
         visibility: visibility,
         # The preview carries the warning as a field too, so the import
         # screen can show it standing in front of the body rather than
         # rendering the body with a label glued on (ADR 0052).
         summary: object["summary"],
         sensitive: object["sensitive"] == true,
         url: extract_source_url(object),
         published_at: parse_published(object),
         remote_actor: remote_actor,
         image_attachments: image_attachments,
         object: object
       }}
    else
      {:dedup, %Content.Article{} = article} ->
        {:ok, :existing, Baudrate.Repo.preload(article, [:remote_actor, :user, :boards])}

      {:error, reason} ->
        Logger.warning("federation.object_fetch_failed: url=#{url} reason=#{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Materializes a remote AP object as a local article for interaction.

  If an article with the same `ap_id` already exists, returns it (dedup).
  Otherwise creates a new remote article with empty board_ids (loop-safe).
  """
  @spec resolve(String.t()) :: {:ok, %Content.Article{}} | {:error, term()}
  def resolve(url) when is_binary(url) do
    with :ok <- validate_url(url),
         {:dedup, nil} <- {:dedup, Content.get_article_by_ap_id(url)},
         {:ok, object, final_url} <- fetch_object(url),
         {:ok, object} <- validate_object(object, final_url),
         {:ok, remote_actor} <- resolve_author(object),
         {:ok, article} <- materialize(object, remote_actor) do
      {:ok, Baudrate.Repo.preload(article, [:remote_actor, :user, :boards])}
    else
      {:dedup, %Content.Article{} = article} ->
        {:ok, Baudrate.Repo.preload(article, [:remote_actor, :user, :boards])}

      {:error, reason} ->
        Logger.warning("federation.object_resolve_failed: url=#{url} reason=#{inspect(reason)}")
        {:error, reason}
    end
  end

  defp validate_url(url) do
    cond do
      not Validator.valid_https_url?(url) -> {:error, :invalid_url}
      Validator.local_actor?(url) -> {:error, :local_url}
      # A block stops us reaching out (ADR 0030): importing an object from a
      # blocked instance both sends it traffic and puts its content back on
      # the page, where the hiding filter would then have to take it away.
      domain_blocked?(url) -> {:error, :domain_blocked}
      true -> :ok
    end
  end

  defp domain_blocked?(url) do
    case URI.parse(url).host do
      host when is_binary(host) -> Validator.domain_blocked?(host)
      _ -> false
    end
  end

  defp fetch_object(url) do
    with {:ok, _} <- KeyStore.ensure_site_keypair(),
         {:ok, private_key} <- KeyStore.decrypt_site_private_key() do
      site_uri = Federation.actor_uri(:site, nil)
      key_id = "#{site_uri}#main-key"

      case HTTPClient.signed_get(url, private_key, key_id, refuse_blocked: true) do
        {:ok, %{body: body, url: final_url}} ->
          case RemoteJSON.decode(body) do
            {:ok, object} when is_map(object) -> {:ok, object, final_url}
            _ -> {:error, :invalid_json}
          end

        {:error, reason} ->
          {:error, {:fetch_failed, reason}}
      end
    end
  end

  # Origin binding, mirroring the inbox Announce path: the document's `id`
  # must live on the host it was finally served from (after redirects), and its author on the same host
  # as the `id`. Without this any signed-in user could paste a URL on
  # evil.example whose document claims `id`/`attributedTo` on mastodon.social,
  # materializing attacker content as a public article under the victim's
  # name — and squatting the victim's URI in `ap_id`.
  defp validate_object(object, url) do
    type = object["type"]

    cond do
      type not in @supported_types ->
        {:error, {:unsupported_type, type}}

      not is_binary(object["id"]) ->
        {:error, :missing_id}

      not Validator.same_host?(object["id"], url) ->
        {:error, :object_id_origin_mismatch}

      true ->
        {:ok, object}
    end
  end

  defp resolve_author(object) do
    case extract_attributed_to(object) do
      nil ->
        {:error, :missing_author}

      author_uri ->
        if Validator.same_host?(author_uri, object["id"]) do
          case ActorResolver.resolve(author_uri) do
            {:ok, actor} -> {:ok, actor}
            {:error, reason} -> {:error, {:author_resolve_failed, reason}}
          end
        else
          {:error, :author_origin_mismatch}
        end
    end
  end

  defp extract_attributed_to(%{"attributedTo" => attributed_to}) do
    case attributed_to do
      uri when is_binary(uri) -> uri
      [uri | _] when is_binary(uri) -> uri
      [%{"id" => uri} | _] when is_binary(uri) -> uri
      _ -> nil
    end
  end

  defp extract_attributed_to(_), do: nil

  # Content imported by a member's lookup arrives here without passing
  # through the inbox, so it is screened here: a filter that would have
  # dropped the post had its author's server delivered it refuses the
  # import, and one that would have reported it reports the imported article
  # (ADR 0066).
  defp materialize(object, remote_actor) do
    verdict = ContentFilters.screen_remote(object, remote_actor)

    case verdict.outcome do
      :drop ->
        ContentFilters.record(verdict)
        {:error, :content_filtered}

      outcome ->
        if outcome != :pass, do: ContentFilters.record(verdict)

        with {:ok, article} <- do_materialize(object, remote_actor) do
          ContentFilters.flag(verdict, %{
            article_id: article.id,
            remote_actor_id: remote_actor.id
          })

          {:ok, article}
        end
    end
  end

  defp do_materialize(object, remote_actor) do
    with {:ok, body, _body_html} <- sanitize_content(object) do
      ap_id = object["id"]
      title = TitleDeriver.derive_title(object, body)
      slug = Content.generate_slug(title)
      visibility = Visibility.from_addressing(object)
      source_url = extract_source_url(object)
      image_attachments = AttachmentExtractor.extract_image_attachments(object)

      attrs = %{
        title: title,
        body: body,
        slug: slug,
        ap_id: ap_id,
        remote_actor_id: remote_actor.id,
        visibility: visibility,
        url: source_url,
        forwardable: visibility in ["public", "unlisted"],
        # Stored in its own fields, not glued onto the body (ADR 0052).
        summary: object["summary"],
        sensitive: object["sensitive"] == true
      }

      # Empty board_ids = no board routing = loop-safe
      case Content.create_remote_article(attrs, [], image_attachments: image_attachments) do
        {:ok, %{article: article}} -> {:ok, article}
        # create_remote_article surfaces failures as a raw Ecto.Multi 4-tuple
        # (e.g. ap_id/slug unique_constraint collision); normalize to {:error, reason}.
        {:error, _op, reason, _changes} -> {:error, reason}
        {:error, _} = error -> error
      end
    end
  end

  defp sanitize_content(object) do
    raw_content = extract_body(object)

    case Validator.validate_content_size(raw_content) do
      :ok ->
        body_html = Sanitizer.sanitize(raw_content)
        body = strip_html(raw_content)
        {:ok, body, body_html}

      error ->
        error
    end
  end

  defp extract_body(object) do
    raw =
      case object do
        %{"content" => content} when is_binary(content) and content != "" ->
          content

        %{"source" => %{"content" => source}} when is_binary(source) and source != "" ->
          source

        _ ->
          ""
      end

    raw
  end

  defp strip_html(html) when is_binary(html) do
    html
    |> String.replace(~r/<br\s*\/?>/, "\n")
    |> String.replace(~r/<\/p>\s*<p[^>]*>/, "\n\n")
    |> Baudrate.Sanitizer.Native.strip_tags()
    |> decode_html_entities()
    |> String.trim()
  end

  defp decode_html_entities(text) do
    text
    |> String.replace("&amp;", "&")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&nbsp;", " ")
    |> String.replace("&#160;", " ")
    |> String.replace("&#39;", "'")
    |> String.replace("&#x27;", "'")
    |> String.replace("&apos;", "'")
  end

  # Rendered as a link on the search preview and stored on materialize, so it
  # is https-only like every remote `url` (the inbox's `extract_url/1`):
  # `javascript:` became an `href`, and an `http://` url failed the
  # changeset's https check instead of being dropped. The object `id` was
  # already fetched over https, so it is the fallback.
  defp extract_source_url(object) do
    candidate =
      case object do
        %{"url" => url} when is_binary(url) -> url
        %{"url" => [%{"href" => href} | _]} when is_binary(href) -> href
        _ -> nil
      end

    cond do
      is_binary(candidate) and Validator.valid_https_url?(candidate) -> candidate
      is_binary(object["id"]) and Validator.valid_https_url?(object["id"]) -> object["id"]
      true -> nil
    end
  end

  defp parse_published(%{"published" => published}) when is_binary(published) do
    case DateTime.from_iso8601(published) do
      {:ok, dt, _} -> DateTime.truncate(dt, :second)
      _ -> DateTime.utc_now() |> DateTime.truncate(:second)
    end
  end

  defp parse_published(_), do: DateTime.utc_now() |> DateTime.truncate(:second)
end
