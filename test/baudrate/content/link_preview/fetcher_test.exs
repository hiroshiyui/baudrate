defmodule Baudrate.Content.LinkPreview.FetcherTest do
  use Baudrate.DataCase

  alias Baudrate.Content.LinkPreview
  alias Baudrate.Content.LinkPreview.Fetcher

  @og_html """
  <!DOCTYPE html>
  <html>
  <head>
    <meta property="og:title" content="Test Page" />
    <meta property="og:description" content="A test description" />
    <meta property="og:site_name" content="TestSite" />
    <meta property="og:image" content="https://example.com/image.jpg" />
    <title>Fallback Title</title>
  </head>
  <body><p>Hello</p></body>
  </html>
  """

  @twitter_html """
  <!DOCTYPE html>
  <html>
  <head>
    <meta name="twitter:title" content="Twitter Title" />
    <meta name="twitter:description" content="Twitter desc" />
    <title>Fallback Title</title>
  </head>
  <body></body>
  </html>
  """

  @minimal_html """
  <!DOCTYPE html>
  <html>
  <head>
    <title>Just a Title</title>
    <meta name="description" content="Meta description" />
  </head>
  <body></body>
  </html>
  """

  setup do
    # Stub rate limiter to allow all
    BaudrateWeb.RateLimiter.Sandbox.set_global_response({:allow, 1})

    # Stub HTTPClient via Req.Test
    Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
      Req.Test.html(conn, @og_html)
    end)

    :ok
  end

  describe "our own rate limit" do
    setup do
      BaudrateWeb.RateLimiter.Sandbox.set_response({:deny, 1000})
    end

    test "is not remembered as the page's failure" do
      url = "https://example.com/limited"
      assert {:error, :rate_limited} = Fetcher.fetch_or_get(url)
      # The row is there for embeds that need only the address.
      assert Repo.get_by(LinkPreview, url: url)

      BaudrateWeb.RateLimiter.Sandbox.set_response({:allow, 1})
      assert {:ok, %{status: "fetched", title: "Test Page"}} = Fetcher.fetch_or_get(url)
    end

    test "leaves a preview somebody already has" do
      url = "https://example.com/stale"
      BaudrateWeb.RateLimiter.Sandbox.set_response({:allow, 1})
      {:ok, preview} = Fetcher.fetch_or_get(url)
      old = DateTime.add(DateTime.utc_now(:second), -30, :day)
      preview |> Ecto.Changeset.change(fetched_at: old) |> Repo.update!()

      BaudrateWeb.RateLimiter.Sandbox.set_response({:deny, 1000})
      assert {:error, :rate_limited} = Fetcher.fetch_or_get(url)
      assert %{status: "fetched", title: "Test Page"} = Repo.reload!(preview)
    end
  end

  describe "fetch_or_get/2" do
    test "fetches and stores OG metadata" do
      assert {:ok, %LinkPreview{} = preview} =
               Fetcher.fetch_or_get("https://example.com/test-page")

      assert preview.title == "Test Page"
      assert preview.description == "A test description"
      assert preview.site_name == "TestSite"
      assert preview.domain == "example.com"
      assert preview.status == "fetched"
      assert preview.fetched_at
    end

    test "returns cached preview on second call" do
      {:ok, first} = Fetcher.fetch_or_get("https://example.com/cached")
      {:ok, second} = Fetcher.fetch_or_get("https://example.com/cached")
      assert first.id == second.id
    end

    test "sanitizes HTML in metadata" do
      html = """
      <html><head>
        <meta property="og:title" content="Title &lt;script&gt;alert(1)&lt;/script&gt;" />
      </head><body></body></html>
      """

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Req.Test.html(conn, html)
      end)

      {:ok, preview} = Fetcher.fetch_or_get("https://example.com/xss-test")
      refute String.contains?(preview.title || "", "<script>")
    end

    test "truncates long titles" do
      long_title = String.duplicate("a", 500)

      html = """
      <html><head>
        <meta property="og:title" content="#{long_title}" />
      </head><body></body></html>
      """

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Req.Test.html(conn, html)
      end)

      {:ok, preview} = Fetcher.fetch_or_get("https://example.com/long-title")
      assert String.length(preview.title) <= 300
    end

    test "falls back to twitter card metadata" do
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Req.Test.html(conn, @twitter_html)
      end)

      {:ok, preview} = Fetcher.fetch_or_get("https://example.com/twitter-test")
      assert preview.title == "Twitter Title"
      assert preview.description == "Twitter desc"
    end

    test "falls back to title tag and meta description" do
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Req.Test.html(conn, @minimal_html)
      end)

      {:ok, preview} = Fetcher.fetch_or_get("https://example.com/minimal-test")
      assert preview.title == "Just a Title"
      assert preview.description == "Meta description"
    end
  end

  describe "refetch/1" do
    test "records a transport failure instead of raising" do
      {:ok, preview} = Fetcher.fetch_or_get("https://example.com/goes-away")

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Req.Test.transport_error(conn, :timeout)
      end)

      assert {:ok, %LinkPreview{status: "failed", error: error}} = Fetcher.refetch(preview)
      assert error =~ "timeout"
      assert String.length(error) <= 255
    end

    test "does not contact a domain blocked since the first fetch" do
      {:ok, preview} = Fetcher.fetch_or_get("https://example.com/later-blocked")
      {:ok, _} = Baudrate.Federation.DomainBlocks.block_domain("example.com")

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn _conn -> flunk("must not fetch") end)

      assert {:ok, %LinkPreview{status: "failed", error: ":domain_blocked"}} =
               Fetcher.refetch(preview)
    end

    test "a page that is not UTF-8 is read as far as it can be" do
      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        Req.Test.html(conn, "<title>caf" <> <<0xE9>> <> " A</title>")
      end)

      assert {:ok, %LinkPreview{status: "fetched", title: title}} =
               Fetcher.fetch_or_get("https://example.com/latin1")

      assert title =~ "caf"
      assert String.valid?(title)
    end

    test "one page that raises does not keep the others from refreshing" do
      old = DateTime.utc_now() |> DateTime.add(-8, :day) |> DateTime.truncate(:second)

      ids =
        for name <- ["a", "b"] do
          {:ok, preview} = Fetcher.fetch_or_get("https://example.com/#{name}")
          preview.id
        end

      Repo.update_all(LinkPreview, set: [fetched_at: old])

      Req.Test.stub(Baudrate.Federation.HTTPClient, fn conn ->
        if conn.request_path == "/a", do: raise("boom"), else: Req.Test.html(conn, @og_html)
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert Baudrate.Content.refresh_stale_link_previews() == 2
      end)

      [a, b] = Enum.map(ids, &Repo.get!(LinkPreview, &1))
      assert %{status: "failed", error: "RuntimeError"} = a
      assert b.status == "fetched"
      for row <- [a, b], do: assert(DateTime.after?(row.fetched_at, old))
    end
  end
end
