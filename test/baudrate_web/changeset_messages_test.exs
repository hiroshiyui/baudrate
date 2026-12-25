defmodule BaudrateWeb.ChangesetMessagesTest do
  @moduledoc """
  A changeset message is a plain string that `translate_error/1` looks up at run
  time, so `mix gettext.extract` never sees it and one without an entry in
  `errors.pot` reaches the page in English.
  """
  use ExUnit.Case, async: true

  @messages [
    ~r/add_error\([^"]*?"((?:[^"\\]|\\.)*)"/,
    ~r/message:\s*"((?:[^"\\]|\\.)*)"/,
    ~r/\[\w+: \{?"((?:[^"\\]|\\.)*)"/
  ]

  # Never shown on a form: values the interface chooses itself, or remote data.
  @not_shown [
    "",
    "cannot block yourself",
    "cannot mute yourself",
    "cannot bookmark both article and comment",
    "cannot watch both a board and an article",
    "either article or comment must be set",
    "either board or article must be set",
    "exactly one of remote_actor_id or followed_user_id must be set",
    "has an empty entry",
    "has an entry that is too long",
    "has an unknown kind",
    "must be a valid HTTPS URL",
    "must be an HTTP(S) URL",
    "must be an https URI",
    "must be an https URL",
    "must resolve to a public HTTPS endpoint",
    "must start with a letter and contain only letters, numbers, or underscores",
    "must target at least one of: article, comment, remote actor, user, timeline item, or message",
    "this account has been deleted"
  ]

  # `set: [status: "…"]` looks the same as an error list.
  @statuses ~w(active cancelled completed executing expired failed ready sent)

  test "every message a form can show has an entry in errors.pot" do
    pot = File.read!("priv/gettext/errors.pot")

    missing =
      for file <- Path.wildcard("lib/baudrate/**/*.ex"),
          source = File.read!(file),
          source =~ "Changeset",
          pattern <- @messages,
          [_, message] <- Regex.scan(pattern, source),
          message not in @not_shown and message not in @statuses,
          # Two lists of unknown values, which no form can send.
          not String.starts_with?(message, "contains unknown "),
          not String.contains?(pot, ~s(msgid "#{message}"\n)),
          do: "#{Path.relative_to_cwd(file)}: #{message}"

    assert Enum.uniq(missing) == []
  end
end
