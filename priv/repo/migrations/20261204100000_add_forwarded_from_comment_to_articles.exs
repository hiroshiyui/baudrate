defmodule Baudrate.Repo.Migrations.AddForwardedFromCommentToArticles do
  use Ecto.Migration

  # A local comment forwarded into a board becomes a local article with its
  # own ap_id, so the old dedupe (an article whose ap_id is the comment's)
  # never matched it: every repeat of the forward minted and federated another
  # article in the comment author's name. The link makes one article per
  # comment; forwarding it again adds that article to the next board.
  def change do
    alter table(:articles) do
      add :forwarded_from_comment_id, references(:comments, on_delete: :nilify_all)
    end

    create unique_index(:articles, [:forwarded_from_comment_id],
             where: "forwarded_from_comment_id IS NOT NULL"
           )
  end
end
