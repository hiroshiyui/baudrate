defmodule BaudrateWeb.EndpointSocketTest do
  @moduledoc """
  The LiveView socket accepts any visitor, so its frame limit is the bound on
  what one message may make the server decode. Bandit's default is 8 MB.
  """
  use ExUnit.Case, async: true

  test "the /live websocket caps frames well below Bandit's 8 MB default" do
    {"/live", Phoenix.LiveView.Socket, opts} =
      Enum.find(BaudrateWeb.Endpoint.__sockets__(), &match?({"/live", _, _}, &1))

    max = get_in(opts, [:websocket, :max_frame_size])
    assert is_integer(max)
    # Room for a full form submit: a 64 KB body of four-byte characters,
    # percent-encoded, is about 800 KB.
    assert max >= 1_000_000 and max <= 2_000_000
  end

  test "the path of an account-reset link is never logged" do
    level = &BaudrateWeb.Endpoint.request_log_level(Plug.Test.conn(:get, &1))

    assert level.("/account-reset/some-live-token") == false
    assert level.("/account-reset/some-live-token?x=1") == false
    assert level.("/articles/hello") == :info
  end
end
