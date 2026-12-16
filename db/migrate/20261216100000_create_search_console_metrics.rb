class CreateSearchConsoleMetrics < ActiveRecord::Migration[6.1]
  def change
    # Search Console の実績（ページ×検索語句、直近90日の合計）。毎日取り込み直して入れ替える
    create_table :search_console_metrics do |t|
      t.string :site, null: false
      t.string :page, null: false
      t.string :slug
      t.string :query, null: false
      t.integer :clicks, null: false, default: 0
      t.integer :impressions, null: false, default: 0
      t.float :ctr, null: false, default: 0
      t.float :position, null: false, default: 0
      t.date :period_start, null: false
      t.date :period_end, null: false
      t.timestamps
    end
    add_index :search_console_metrics, :slug
    add_index :search_console_metrics, :query
  end
end
