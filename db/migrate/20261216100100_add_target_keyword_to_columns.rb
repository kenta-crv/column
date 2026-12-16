class AddTargetKeywordToColumns < ActiveRecord::Migration[6.1]
  def change
    # 記事ごとに狙う検索語句（1つ）と、その決め方（search_console / genre / research）
    add_column :columns, :target_keyword, :string
    add_column :columns, :target_keyword_source, :string
  end
end
