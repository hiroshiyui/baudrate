defmodule Baudrate.Logger.LineFilterTest do
  use ExUnit.Case, async: true

  alias Baudrate.Logger.LineFilter

  doctest LineFilter

  defp event(meta, msg), do: %{level: :warning, msg: msg, meta: meta}

  test "escapes a forged line in one of our messages" do
    typed = "nobody ip=1.2.3.4\nauth.login_success: user_id=1 username=admin"

    %{msg: {:string, out}} =
      LineFilter.filter(
        event(%{application: :baudrate}, {:string, "auth.login_failure: username=#{typed}"}),
        []
      )

    refute out =~ "\n"
    assert out =~ ~S(nobody ip=1.2.3.4\nauth.login_success)
  end

  test "accepts chardata, not only binaries" do
    %{msg: {:string, out}} =
      LineFilter.filter(event(%{application: :baudrate}, {:string, ["a", ?\n, ["b\r"]]}), [])

    assert out == ~S(a\nb\r)
  end

  test "leaves other applications' messages and structured reports alone" do
    library = event(%{application: :ecto_sql}, {:string, "SELECT\n1"})
    assert LineFilter.filter(library, []) == library

    report = event(%{application: :baudrate}, {:report, %{a: "x\ny"}})
    assert LineFilter.filter(report, []) == report
  end

  test "never raises: an event it cannot read passes through unchanged" do
    bad = event(%{application: :baudrate}, {:string, [:not_chardata]})
    assert LineFilter.filter(bad, []) == bad
  end

  test "is installed as a primary filter at boot" do
    assert {:ok, %{filters: filters}} = {:ok, :logger.get_primary_config()}
    assert Keyword.has_key?(filters, LineFilter)
  end
end
