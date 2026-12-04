defmodule BaudrateWeb.HelpersTest do
  use ExUnit.Case, async: true

  alias BaudrateWeb.Helpers

  describe "parse_id/1 and the bigint bound" do
    # An id no bigint column holds raised in the query (review, 2026-11-02).
    test "refuses an id past PostgreSQL's bigint" do
      assert {:ok, 9_223_372_036_854_775_807} = Helpers.parse_id("9223372036854775807")
      assert :error = Helpers.parse_id("9223372036854775808")
      assert :error = Helpers.parse_id("99999999999999999999999")
    end
  end

  describe "local_path/2" do
    test "refuses a raw or encoded tab, which a browser strips" do
      for path <- ["/\t/evil.example", "/%09/evil.example", "/x/%09/y", "/a\tb"] do
        assert BaudrateWeb.Helpers.local_path(path, "/") == "/", inspect(path)
      end

      assert BaudrateWeb.Helpers.local_path("/boards/x?q=a", "/") == "/boards/x?q=a"
    end
  end

  describe "local_admin_path/1" do
    test "keeps a path in the admin area" do
      assert Helpers.local_admin_path("/admin") == "/admin"
      assert Helpers.local_admin_path("/admin/users?page=2") == "/admin/users?page=2"
    end

    test "sends anything else to /admin" do
      for bad <- [
            nil,
            "/boards/x",
            "//evil.example/admin/",
            "/admin/../x",
            "/admin//evil",
            "/admin/a@b",
            "/admin/x\0y",
            "/admin/x\ny",
            "/administrator"
          ] do
        assert Helpers.local_admin_path(bad) == "/admin", "accepted #{inspect(bad)}"
      end
    end
  end

  describe "parse_id/1" do
    test "parses valid positive integer strings" do
      assert {:ok, 1} = Helpers.parse_id("1")
      assert {:ok, 42} = Helpers.parse_id("42")
      assert {:ok, 999_999} = Helpers.parse_id("999999")
    end

    test "rejects zero" do
      assert :error = Helpers.parse_id("0")
    end

    test "rejects negative numbers" do
      assert :error = Helpers.parse_id("-1")
      assert :error = Helpers.parse_id("-100")
    end

    test "rejects non-numeric strings" do
      assert :error = Helpers.parse_id("abc")
      assert :error = Helpers.parse_id("")
      assert :error = Helpers.parse_id("12abc")
      assert :error = Helpers.parse_id("1.5")
    end

    test "rejects non-binary input" do
      assert :error = Helpers.parse_id(nil)
      assert :error = Helpers.parse_id(42)
      assert :error = Helpers.parse_id(:atom)
    end
  end

  describe "password_strength/1" do
    test "returns all true when all criteria met" do
      result = Helpers.password_strength("Abcdefgh1234!")
      assert result.length == true
      assert result.lowercase == true
      assert result.uppercase == true
      assert result.digit == true
      assert result.special == true
    end

    test "missing lowercase" do
      result = Helpers.password_strength("ABCDEFGH1234!")
      assert result.lowercase == false
      assert result.uppercase == true
    end

    test "missing uppercase" do
      result = Helpers.password_strength("abcdefgh1234!")
      assert result.uppercase == false
      assert result.lowercase == true
    end

    test "missing digit" do
      result = Helpers.password_strength("Abcdefghijkl!")
      assert result.digit == false
      assert result.lowercase == true
    end

    test "missing special char" do
      result = Helpers.password_strength("Abcdefgh12345")
      assert result.special == false
      assert result.digit == true
    end

    test "too short" do
      result = Helpers.password_strength("Abc1!short")
      assert result.length == false
    end

    test "empty string returns all false" do
      result = Helpers.password_strength("")

      assert result == %{
               length: false,
               lowercase: false,
               uppercase: false,
               digit: false,
               special: false
             }
    end
  end

  describe "parse_page/1" do
    test "nil returns 1" do
      assert Helpers.parse_page(nil) == 1
    end

    test "valid page number" do
      assert Helpers.parse_page("3") == 3
    end

    test "zero returns 1" do
      assert Helpers.parse_page("0") == 1
    end

    test "negative returns 1" do
      assert Helpers.parse_page("-1") == 1
    end

    test "non-numeric returns 1" do
      assert Helpers.parse_page("abc") == 1
    end

    # A page that large overflowed the bigint OFFSET and raised (a 500).
    test "caps a huge page at Pagination.max_page/0" do
      assert Helpers.parse_page("99999999999999999999") == Baudrate.Pagination.max_page()
    end

    test "empty string returns 1" do
      assert Helpers.parse_page("") == 1
    end

    test "float string returns 1" do
      assert Helpers.parse_page("3.14") == 1
    end

    test "large page number is accepted" do
      assert Helpers.parse_page("999999") == 999_999
    end

    test "whitespace-padded string returns 1" do
      assert Helpers.parse_page(" 5") == 1
    end
  end

  describe "upload_error_to_string/2" do
    test ":too_large without max_size" do
      result = Helpers.upload_error_to_string(:too_large)
      assert is_binary(result)
      assert result =~ "too large" or result =~ "File"
    end

    test ":too_large with max_size" do
      result = Helpers.upload_error_to_string(:too_large, max_size: "5 MB")
      assert result =~ "5 MB"
    end

    test ":too_many_files without max_files" do
      result = Helpers.upload_error_to_string(:too_many_files)
      assert is_binary(result)
    end

    test ":too_many_files with max_files" do
      result = Helpers.upload_error_to_string(:too_many_files, max_files: 3)
      assert result =~ "3"
    end

    test ":not_accepted" do
      result = Helpers.upload_error_to_string(:not_accepted)
      assert is_binary(result)
    end

    test "unknown error" do
      result = Helpers.upload_error_to_string(:something_unknown)
      assert is_binary(result)
    end
  end

  describe "format_file_size/1" do
    test "bytes" do
      result = Helpers.format_file_size(500)
      assert result =~ "500"
      assert result =~ "B"
    end

    test "kilobytes" do
      result = Helpers.format_file_size(2048)
      assert result =~ "KB"
    end

    test "megabytes" do
      result = Helpers.format_file_size(5_242_880)
      assert result =~ "MB"
    end
  end

  describe "translate_role/1" do
    test "known roles return localized strings" do
      assert is_binary(Helpers.translate_role("admin"))
      assert is_binary(Helpers.translate_role("moderator"))
      assert is_binary(Helpers.translate_role("user"))
      assert is_binary(Helpers.translate_role("guest"))
    end

    test "unknown role passes through" do
      assert Helpers.translate_role("superadmin") == "superadmin"
    end
  end

  describe "translate_status/1" do
    test "known statuses return localized strings" do
      assert is_binary(Helpers.translate_status("active"))
      assert is_binary(Helpers.translate_status("pending"))
      assert is_binary(Helpers.translate_status("banned"))
    end

    test "unknown status passes through" do
      assert Helpers.translate_status("suspended") == "suspended"
    end
  end

  describe "translate_report_status/1" do
    test "known statuses return localized strings" do
      assert is_binary(Helpers.translate_report_status("open"))
      assert is_binary(Helpers.translate_report_status("resolved"))
      assert is_binary(Helpers.translate_report_status("dismissed"))
    end

    test "unknown status passes through" do
      assert Helpers.translate_report_status("escalated") == "escalated"
    end
  end

  describe "translate_delivery_status/1" do
    test "known statuses return localized strings" do
      assert is_binary(Helpers.translate_delivery_status("pending"))
      assert is_binary(Helpers.translate_delivery_status("delivered"))
      assert is_binary(Helpers.translate_delivery_status("failed"))
    end

    test "unknown status passes through" do
      assert Helpers.translate_delivery_status("retrying") == "retrying"
    end
  end

  describe "invite_url/1" do
    test "builds a full invite link URL" do
      url = Helpers.invite_url("abc12345")
      assert url =~ "/register?invite=abc12345"
      assert String.starts_with?(url, "http")
    end
  end

  describe "display_name/1" do
    test "returns display_name when set for User" do
      user = %Baudrate.Setup.User{username: "alice", display_name: "Alice Wonderland"}
      assert Helpers.display_name(user) == "Alice Wonderland"
    end

    test "falls back to username when display_name is nil for User" do
      user = %Baudrate.Setup.User{username: "alice", display_name: nil}
      assert Helpers.display_name(user) == "alice"
    end

    test "falls back to username when display_name is empty for User" do
      user = %Baudrate.Setup.User{username: "alice", display_name: ""}
      assert Helpers.display_name(user) == "alice"
    end

    test "returns display_name when set for RemoteActor" do
      actor = %Baudrate.Federation.RemoteActor{
        username: "bob",
        domain: "remote.example",
        display_name: "Bob Builder"
      }

      assert Helpers.display_name(actor) == "Bob Builder"
    end

    test "falls back to username when display_name is nil for RemoteActor" do
      actor = %Baudrate.Federation.RemoteActor{
        username: "bob",
        domain: "remote.example",
        display_name: nil
      }

      assert Helpers.display_name(actor) == "bob"
    end
  end

  describe "participant_name/1" do
    test "User struct returns display name" do
      user = %Baudrate.Setup.User{username: "alice", display_name: "Alice W."}
      assert Helpers.participant_name(user) == "Alice W."
    end

    test "User struct falls back to username" do
      user = %Baudrate.Setup.User{username: "alice", display_name: nil}
      assert Helpers.participant_name(user) == "alice"
    end

    test "RemoteActor struct returns display_name@domain" do
      actor = %Baudrate.Federation.RemoteActor{
        username: "bob",
        domain: "remote.example",
        display_name: "Bob Builder"
      }

      assert Helpers.participant_name(actor) == "Bob Builder@remote.example"
    end

    test "RemoteActor struct falls back to username@domain" do
      actor = %Baudrate.Federation.RemoteActor{
        username: "bob",
        domain: "remote.example",
        display_name: nil
      }

      assert Helpers.participant_name(actor) == "bob@remote.example"
    end

    test "unknown struct returns ?" do
      assert Helpers.participant_name(%{}) == "?"
    end
  end

  describe "format_relative_time/1" do
    test "returns 'just now' for very recent times" do
      now = DateTime.utc_now()
      assert Helpers.format_relative_time(now) =~ "just now"
    end

    test "returns minutes ago for times within the hour" do
      past = DateTime.utc_now() |> DateTime.add(-300, :second)
      result = Helpers.format_relative_time(past)
      assert result =~ "5" and result =~ "m ago"
    end

    test "returns hours ago for times within the day" do
      past = DateTime.utc_now() |> DateTime.add(-7200, :second)
      result = Helpers.format_relative_time(past)
      assert result =~ "2" and result =~ "h ago"
    end

    test "returns days ago for times within the week" do
      past = DateTime.utc_now() |> DateTime.add(-172_800, :second)
      result = Helpers.format_relative_time(past)
      assert result =~ "2" and result =~ "d ago"
    end
  end

  describe "remote_actor_profile_url/1" do
    test "returns url when present" do
      actor = %Baudrate.Federation.RemoteActor{
        username: "alice",
        domain: "remote.example",
        ap_id: "https://remote.example/users/alice",
        url: "https://remote.example/@alice"
      }

      assert Helpers.remote_actor_profile_url(actor) == "https://remote.example/@alice"
    end

    test "falls back to ap_id when url is nil" do
      actor = %Baudrate.Federation.RemoteActor{
        username: "alice",
        domain: "remote.example",
        ap_id: "https://remote.example/users/alice",
        url: nil
      }

      assert Helpers.remote_actor_profile_url(actor) == "https://remote.example/users/alice"
    end

    test "falls back to ap_id when url is empty" do
      actor = %Baudrate.Federation.RemoteActor{
        username: "alice",
        domain: "remote.example",
        ap_id: "https://remote.example/users/alice",
        url: ""
      }

      assert Helpers.remote_actor_profile_url(actor) == "https://remote.example/users/alice"
    end
  end

  describe "interaction_toggle?/3 and moved_account?/1" do
    test "guests and authors get no toggle" do
      refute Helpers.interaction_toggle?(nil, 1, false)
      refute Helpers.interaction_toggle?(%{id: 1, moved_to: nil}, 1, true)
    end

    test "active accounts get a toggle on others' content" do
      assert Helpers.interaction_toggle?(%{id: 1, moved_to: nil}, 2, false)
      assert Helpers.interaction_toggle?(%{id: 1, moved_to: nil}, nil, false)
    end

    test "moved accounts get a toggle only to undo" do
      moved = %{id: 1, moved_to: "https://new.example/users/a"}
      refute Helpers.interaction_toggle?(moved, 2, false)
      assert Helpers.interaction_toggle?(moved, 2, true)
      assert Helpers.moved_account?(moved)
      refute Helpers.moved_account?(%{id: 1, moved_to: nil})
      refute Helpers.moved_account?(nil)
    end
  end
end
