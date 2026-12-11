class AddOriginalInsightsToServiceGenres < ActiveRecord::Migration[6.1]
  def change
    # 記事生成で最優先に使う、自社だけが持つ情報（実績の数値・事例・よくある質問・現場の知見）
    add_column :service_genres, :original_insights, :text
  end
end
