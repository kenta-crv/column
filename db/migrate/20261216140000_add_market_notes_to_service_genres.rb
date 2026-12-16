class AddMarketNotesToServiceGenres < ActiveRecord::Migration[6.1]
  def change
    # 運営者が把握している市場の現状（例: メーカー設置はほぼ撤退）。AIが古い情報で記事を書かないための前提
    add_column :service_genres, :market_notes, :text
  end
end
