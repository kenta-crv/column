# Search Console の実績を取り込み、記事ごとの狙う検索語句を決め直す。
# 本番の crontab に登録して毎日深夜0時に実行する:
#   0 0 * * * cd /opt/webroot/drafity && RAILS_ENV=production bin/rails search_console:import >> log/search_console.log 2>&1
namespace :search_console do
  desc "Search Consoleの実績（ページ×検索語句、直近90日）を取り込み、狙う検索語句を決め直す"
  task import: :environment do
    count = SearchConsoleImporter.import!
    assigned = ColumnKeywordSelector.assign_all!(Column.where.not(status: "draft"))
    puts "[search_console] #{Time.current} rows=#{count} keywords_assigned=#{assigned}"
  rescue SearchConsoleClient::Error => e
    puts "[search_console] #{Time.current} 失敗: #{e.message}"
    exit 1
  end
end
