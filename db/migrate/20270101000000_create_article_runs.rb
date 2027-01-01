# frozen_string_literal: true

# 記事を1本作るごとの記録。できた本文を必ず残すための保存先
class CreateArticleRuns < ActiveRecord::Migration[6.1]
  def up
    create_table :article_runs do |t|
      t.bigint :column_id, null: false
      t.string :title
      t.string :kind, null: false, default: "stopped"
      t.text :message
      t.text :body
      t.text :report
      t.text :progress
      t.boolean :strict, null: false, default: false
      t.integer :attempts, null: false, default: 0
      t.datetime :retry_at
      t.datetime :adopted_at
      t.timestamps
    end
    add_index :article_runs, :column_id
    add_index :article_runs, :created_at
    add_index :article_runs, [:kind, :retry_at]

    ArticleRun.reset_column_information
    ArticleRun.import_cached_runs!
  end

  def down
    drop_table :article_runs
  end
end
