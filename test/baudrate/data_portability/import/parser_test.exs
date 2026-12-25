defmodule Baudrate.DataPortability.Import.ParserTest do
  use ExUnit.Case, async: true

  alias Baudrate.DataPortability.Import.Parser

  defp entries(text, name \\ "list.csv", kind \\ nil) do
    {:ok, %{entries: entries}} = Parser.parse(text, name, kind)
    entries
  end

  describe "Mastodon" do
    test "each file is told apart by its header" do
      assert entries(
               "\uFEFFAccount address,Show boosts,Notify on new posts,Languages\r\nBob@Social.Example,true,false,\"en, ja\"\r\n"
             ) == [{"follow", "Bob@social.example"}]

      assert entries("Account address,Hide notifications\nloud@a.example,true\n") ==
               [{"mute", "loud@a.example"}]

      assert entries("#domain,#severity\nnoise.example,suspend\n") ==
               [{"mute_domain", "noise.example"}]

      assert entries("#uri\nhttps://a.example/p/1\n") == [{"bookmark", "https://a.example/p/1"}]
    end

    test "a file without a header is told apart by its values and its name" do
      assert entries("https://a.example/p/1\nhttps://a.example/p/1\n") ==
               [{"bookmark", "https://a.example/p/1"}]

      assert entries("Noise.Example\n") == [{"mute_domain", "noise.example"}]
      assert entries("@x@a.example\n", "blocked_accounts.csv") == [{"block", "x@a.example"}]
      assert entries("x@a.example\n", "following_accounts.csv") == [{"follow", "x@a.example"}]
      assert entries("x@a.example\n", "MUTED.csv") == [{"mute", "x@a.example"}]
    end

    test "accounts of an unknown kind are asked about, and the answer wins" do
      assert Parser.parse("x@a.example\n", "list.csv") == {:error, :unknown_kind}
      assert entries("x@a.example\n", "list.csv", "block") == [{"block", "x@a.example"}]

      assert entries("Account address\nx@a.example\n", "l.csv", "mute") == [
               {"mute", "x@a.example"}
             ]
    end

    test "named lists are refused by name" do
      assert Parser.parse("List name,Account address\nFriends,x@a.example\n", "lists.csv") ==
               {:error, :lists_not_supported}

      assert Parser.parse("Friends,x@a.example\n", "lists.csv") == {:error, :lists_not_supported}
    end
  end

  test "Lemmy's settings file" do
    json =
      Jason.encode!(%{
        "display_name" => "ignored",
        "settings" => %{"theme" => "browser"},
        "followed_communities" => ["https://lemmy.example/c/cats"],
        "saved_posts" => ["https://lemmy.example/post/1"],
        "saved_comments" => ["https://lemmy.example/comment/2"],
        "blocked_communities" => ["https://lemmy.example/c/noise"],
        "blocked_users" => ["https://lemmy.example/u/x"],
        "blocked_instances" => ["bad.example"]
      })

    assert {:ok, %{source: "lemmy", invalid: 0, entries: entries}} = Parser.parse(json, "s.json")

    assert Enum.sort(entries) ==
             Enum.sort([
               {"follow", "https://lemmy.example/c/cats"},
               {"bookmark", "https://lemmy.example/post/1"},
               {"bookmark", "https://lemmy.example/comment/2"},
               {"block", "https://lemmy.example/c/noise"},
               {"block", "https://lemmy.example/u/x"},
               {"mute_domain", "bad.example"}
             ])
  end

  test "a Baudrate archive's files, without the followers" do
    json =
      Jason.encode!(%{
        "following" => [%{"handle" => "x@a.example", "uri" => "https://a.example/u/x"}],
        "followers" => [%{"handle" => "fan@a.example"}],
        "blocks" => [%{"handle" => "y@a.example", "uri" => nil}],
        "mutes" => [],
        "muted_domains" => ["bad.example"]
      })

    assert {:ok, %{source: "baudrate", entries: entries}} = Parser.parse(json, "r.json")

    assert Enum.sort(entries) == [
             {"block", "y@a.example"},
             {"follow", "https://a.example/u/x"},
             {"mute_domain", "bad.example"}
           ]
  end

  test "values that are not strictly an address are counted and dropped" do
    text = """
    Account address,Hide notifications
    ok@a.example,true
    =HYPERLINK("x")@a.example,true
    http://a.example/u/x,true
    no address,true
    "quoted@a.example",true
    "br""oken@a.example",true
    """

    assert {:ok, %{entries: entries, invalid: 4}} = Parser.parse(text, "m.csv")
    assert entries == [{"mute", "ok@a.example"}, {"mute", "quoted@a.example"}]
  end

  test "what is not a list is refused" do
    assert Parser.parse("", "a.csv") == {:error, :empty}
    assert Parser.parse("\uFEFF \n", "a.csv") == {:error, :empty}
    assert Parser.parse("Account address,Show boosts\n", "a.csv") == {:error, :empty}
    assert Parser.parse("a@b.example\0", "a.csv") == {:error, :not_text}
    assert Parser.parse(<<0xFF, 0xFE, "a">>, "a.csv") == {:error, :not_text}
    assert Parser.parse("hello world\n", "a.csv") == {:error, :unknown_format}
    assert Parser.parse("{", "a.json") == {:error, :unknown_format}
    assert Parser.parse("{}", "a.json") == {:error, :unknown_format}
    assert Parser.parse(~s({"mutes":["a\\u0000b"]}), "a.json") |> elem(0) == :error
    assert Parser.parse(~s({"mutes":[1,null,{}]}), "a.json") == {:error, :empty}
    assert Parser.parse(String.duplicate("a", 1_000_001), "a.csv") == {:error, :too_large}
  end

  test "2,000 entries fit and 2,001 do not" do
    rows = fn n -> Enum.map_join(1..n, "\n", &"d#{&1}.example") end
    assert length(entries(rows.(2_000))) == 2_000
    assert Parser.parse(rows.(2_001), "d.csv") == {:error, {:too_many_rows, 2_001}}
  end
end
