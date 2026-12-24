defmodule Baudrate.Federation.RemoteJSONTest do
  use ExUnit.Case, async: true

  alias Baudrate.Federation.RemoteJSON

  test "removes U+0000 from strings and keys at every depth" do
    body = ~S({"na\u0000me":"a\u0000b","list":["\u0000",1,null,{"x":"y\u0000"}],"n":1.5})

    assert RemoteJSON.decode(body) ==
             {:ok, %{"name" => "ab", "list" => ["", 1, nil, %{"x" => "y"}], "n" => 1.5}}
  end

  test "leaves an escaped backslash before u0000 as the text it is" do
    assert RemoteJSON.decode(~S({"a":"\\u0000"})) == {:ok, %{"a" => ~S(\u0000)}}
  end

  test "reports invalid JSON as Jason does" do
    assert {:error, %Jason.DecodeError{}} = RemoteJSON.decode("{")
    assert {:error, %Jason.DecodeError{}} = RemoteJSON.decode(<<?", 0, ?">>)
  end

  # Every one of these decodes a document another server wrote.
  test "no federation module decodes a remote body with Jason directly" do
    ours = ~w(remote_json.ex blocklist_audit.ex delivery_job.ex)

    offenders =
      for file <- Path.wildcard("lib/baudrate/federation/**/*.ex"),
          Path.basename(file) not in ours,
          File.read!(file) =~ ~r/Jason\.decode/,
          do: file

    assert offenders == []
  end
end
