defmodule BaudrateWeb.MalformedParamsTest do
  @moduledoc """
  A client chooses the shape of what it sends, not only the value: a list or a
  map where text belongs, a NUL, a date PostgreSQL cannot hold.
  """
  use BaudrateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Baudrate.Content.SearchQuery
  alias Baudrate.Repo
  alias Baudrate.Setup.Setting
  alias BaudrateWeb.Helpers

  setup do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    :ok
  end

  test "public pages answer", %{conn: conn} do
    for path <- [
          "/search?q[]=x",
          "/search?q[a]=x&tab[]=b&page[]=2&sort[]=x",
          "/search?q=a%00b",
          "/search?q=word+after:0000-01-01",
          "/search?q=word+before:-4712-01-01",
          "/search?tab=boards&q=a%00b",
          "/search?tab=users&q=a%00b",
          "/register?invite[a]=b"
        ] do
      assert {path, 200} == {path, get(conn, path).status}
    end
  end

  test "members' and admins' pages answer", %{conn: conn} do
    admin = setup_user("admin")
    conn = log_in_admin(conn, admin)

    for path <- [
          "/messages?q[]=x",
          "/messages?q=a%00b",
          "/admin/moderation-log?action[]=x",
          "/admin/login-attempts?username[a]=b",
          "/admin/users?search[]=x",
          "/admin/users?search=a%00b",
          "/profile/export?page[]=1"
        ] do
      assert {path, 200} == {path, get(conn, path).status}
    end

    # Nobody to write to: back to the list.
    assert redirected_to(get(conn, "/messages/new?to[]=x")) == "/messages"
  end

  test "the search and registration forms take anything", %{conn: conn} do
    {:ok, search, _html} = live(conn, "/search")
    render_hook(search, "search", %{"q" => %{"a" => "b"}, "filter_from" => ["x"], "sort" => []})
    assert render(search) =~ "search-form"

    {:ok, register, _html} = live(conn, "/register")

    render_hook(register, "validate", %{
      "user" => %{"username" => "a", "password" => ["x"], "invite_code" => %{"a" => "b"}}
    })

    assert render(register) =~ "register"
  end

  test "the helpers" do
    assert Helpers.parse_page(["2"]) == 1
    assert Helpers.parse_page(%{}) == 1
    assert Helpers.password_strength(%{"a" => 1}).length == false
    assert Helpers.text_param("a\0b") == "ab"
  end

  test "a query of combining marks is cut by its size, not its letters" do
    {text, _operators} = SearchQuery.parse("a" <> String.duplicate("\u0301", 10_000))
    assert Baudrate.Text.codepoint_length(text) <= 256
  end
end
