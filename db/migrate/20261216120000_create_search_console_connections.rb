class CreateSearchConsoleConnections < ActiveRecord::Migration[6.1]
  def change
    # 「Googleと連携」で許可したGoogleアカウント（全サイトのSearch Consoleを読むために1件だけ持つ）
    create_table :search_console_connections do |t|
      t.string :email
      t.text :refresh_token_ciphertext, null: false
      t.datetime :connected_at
      t.timestamps
    end

    # どのサイトの実績かを区別する（同じスラッグの記事が別サイトにあっても混ざらないように）
    add_column :search_console_metrics, :host, :string
    add_index :search_console_metrics, [:host, :slug]
  end
end
