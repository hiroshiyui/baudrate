defmodule Baudrate.DataPortability.PortableTest do
  use ExUnit.Case, async: true

  alias Baudrate.DataPortability.Portable

  @base "https://bbs.example"
  @public "https://www.w3.org/ns/activitystreams#Public"

  defp documents(overrides) do
    Map.merge(
      %{
        "profile.json" => %{
          "username" => "alice",
          "display_name" => "Alice",
          "bio" => "**hi**",
          "created_at" => "2026-01-01T00:00:00Z",
          "also_known_as" => [],
          "profile_fields" => [%{"name" => "Site", "value" => "https://a.example"}]
        },
        "articles.json" => [],
        "comments.json" => [],
        "timeline_replies.json" => [],
        "interactions.json" => %{"bookmarks" => []},
        "relationships.json" => %{
          "following" => [],
          "blocks" => [],
          "mutes" => [],
          "muted_domains" => []
        }
      },
      overrides
    )
  end

  defp build(documents) do
    {files, left_out} = Portable.files(documents, @base)
    {Map.new(files, fn {name, data} -> {name, IO.iodata_to_binary(data)} end), left_out}
  end

  defp article(attrs) do
    Map.merge(
      %{
        "id" => 7,
        "uri" => "#{@base}/ap/articles/a",
        "url" => "#{@base}/articles/a",
        "title" => "Title",
        "body" => "Some *text*",
        "boards" => ["general"],
        "visibility" => "public",
        "open_to_guests" => true,
        "created_at" => "2026-01-02T00:00:00Z",
        "images" => []
      },
      attrs
    )
  end

  test "a cell can never start a formula or need quoting" do
    for value <- [
          "=1+1@evil.example",
          "+a@evil.example",
          "-a@evil.example",
          "@a@evil.example",
          "\ta@evil.example",
          "a,b@evil.example",
          "a@evil.example\n=1",
          "a@evil.example,=1",
          "a@=1.example",
          "a",
          nil
        ] do
      refute Portable.cell?(:address, value)
    end

    for value <- ["=a.example", "-a.example", "localhost", "a.example\n", "a b.example"],
        do: refute(Portable.cell?(:domain, value))

    for value <- [
          "http://a.example/1",
          "https://a.example/\"x\"",
          "https://a.example/a,b",
          "https://a.example/a b",
          "https://a.example/\n=1",
          "https://=1"
        ],
        do: refute(Portable.cell?(:https, value))

    assert Portable.cell?(:address, "a_b.c-d@sub.example.social")
    assert Portable.cell?(:domain, "sub.example.social")
    assert Portable.cell?(:https, "https://a.example/users/x/statuses/1?a=b#c")
  end

  test "the lists use Mastodon's and Lemmy's names, and count what they cannot hold" do
    {files, left_out} =
      build(
        documents(%{
          "relationships.json" => %{
            "following" => [
              %{"handle" => "bob", "uri" => "#{@base}/ap/users/bob", "state" => "accepted"},
              %{
                "handle" => "cats@lemmy.example",
                "uri" => "https://lemmy.example/c/cats",
                "type" => "Group",
                "state" => "accepted"
              },
              %{
                "handle" => "=cmd@evil.example",
                "uri" => "https://evil.example/u",
                "state" => "accepted"
              },
              %{
                "handle" => "no@x.example",
                "uri" => "https://x.example/no",
                "state" => "rejected"
              }
            ],
            "blocks" => [%{"uri" => "https://gone.example/u/1"}],
            "mutes" => [%{"handle" => "loud@x.example", "uri" => "https://x.example/loud"}],
            "muted_domains" => ["noise.example"]
          },
          "comments.json" => [
            %{"id" => 1, "uri" => "#{@base}/comments/1", "body" => "c", "images" => []}
          ],
          "interactions.json" => %{
            "bookmarks" => [
              %{"type" => "article", "target" => "#{@base}/ap/articles/a"},
              %{"type" => "comment", "target" => "#{@base}/comments/1"},
              # Another member's, so in no list of this archive's own comments.
              %{"type" => "comment", "target" => "#{@base}/comments/2"}
            ]
          }
        })
      )

    assert files["mastodon/following_accounts.csv"] ==
             "Account address,Show boosts,Notify on new posts,Languages\r\n" <>
               "bob@bbs.example,true,false,\r\ncats@lemmy.example,true,false,\r\n"

    assert files["mastodon/muted_accounts.csv"] ==
             "Account address,Hide notifications\r\nloud@x.example,true\r\n"

    assert files["mastodon/blocked_domains.csv"] == "noise.example\r\n"
    assert files["mastodon/blocked_accounts.csv"] == ""

    # The formula-like name, and the block whose handle nobody knows.
    assert left_out == 2

    lemmy = Jason.decode!(files["lemmy/settings.json"])
    assert lemmy["followed_communities"] == ["https://lemmy.example/c/cats"]
    assert lemmy["blocked_users"] == ["https://gone.example/u/1"]
    assert lemmy["blocked_instances"] == ["noise.example"]
    assert lemmy["saved_posts"] == ["#{@base}/ap/articles/a"]
    assert lemmy["saved_comments"] == ["#{@base}/comments/1", "#{@base}/comments/2"]
  end

  test "only what a guest could read is addressed to the public" do
    {files, 0} =
      build(
        documents(%{
          "articles.json" => [
            article(%{"id" => 1, "uri" => "open"}),
            article(%{"id" => 2, "uri" => "unlisted", "visibility" => "unlisted"}),
            article(%{"id" => 3, "uri" => "members", "open_to_guests" => false}),
            article(%{"id" => 4, "uri" => "deleted", "deleted_at" => "2026-01-03T00:00:00Z"})
          ]
        })
      )

    outbox = Jason.decode!(files["activitystreams/outbox.json"])
    by_id = Map.new(outbox["orderedItems"], &{&1["object"]["id"], &1})

    assert %{"to" => [@public], "cc" => []} = by_id["open"]
    assert %{"to" => [], "cc" => [@public]} = by_id["unlisted"]
    assert %{"to" => [], "cc" => [], "object" => %{"to" => [], "cc" => []}} = by_id["members"]
    refute Map.has_key?(by_id, "deleted")
    refute Map.has_key?(files, "posts/articles/4.md")

    assert %{"type" => "Create", "object" => %{"type" => "Article", "name" => "Title"} = object} =
             by_id["open"]

    assert object["content"] =~ "<em>text</em>"
    assert object["source"]["content"] == "Some *text*"

    actor = Jason.decode!(files["activitystreams/actor.json"])
    assert actor["preferredUsername"] == "alice"
    assert actor["summary"] =~ "<strong>hi</strong>"
    refute Map.has_key?(actor, "publicKey")
  end

  test "a Markdown copy keeps the title in its line and links its images" do
    path = "media/article_images/9.webp"

    {files, _} =
      build(
        documents(%{
          "articles.json" => [
            article(%{
              "title" => "One\n---\nadmin: true",
              "summary" => "spoilers",
              "images" => [path],
              "image_descriptions" => %{path => "a [cat]\n![x](y)"}
            })
          ]
        })
      )

    text = files["posts/articles/7.md"]
    assert text =~ ~s(title: "One\\n---\\nadmin: true"\n)
    assert text =~ ~s(content_warning: "spoilers"\n)
    assert text =~ "\n---\n\nSome *text*\n"
    assert text =~ ~r{!\[a  ?cat[^\]\n]*\]\(\.\./\.\./media/article_images/9\.webp\)}
  end
end
