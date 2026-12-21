# 記事整理の現状把握用（読み取りのみ。データは変更しない）
# 使い方: RAILS_ENV=production bin/rails "columns:inventory[cargo cleaning app]"
# 出力: tmp/inventory_<genre>.json（記事ごとの基本情報＋Search Consoleの実績）
namespace :columns do
  desc "ジャンルごとの記事一覧とSearch Consoleの実績をJSONに書き出す（読み取りのみ）"
  task :inventory, [:genres] => :environment do |_t, args|
    genres = args[:genres].to_s.split(/[\s,]+/).reject(&:blank?)
    abort "ジャンルを指定してください" if genres.empty?

    genres.each do |genre|
      columns = Column.where(genre: genre, client_id: nil).order(:id)
      slugs = columns.flat_map { |c| [c.code.to_s, c.public_code.to_s] }.uniq
      metrics = SearchConsoleMetric.where(slug: slugs)
      by_slug = metrics.group_by(&:slug)

      rows = columns.map do |c|
        ms = (by_slug[c.public_code.to_s].to_a + by_slug[c.code.to_s].to_a).uniq(&:id)
        queries = ms.group_by(&:query).map do |q, list|
          imp = list.sum(&:impressions)
          pos = imp.positive? ? list.sum { |m| m.position * m.impressions } / imp : list.map(&:position).min
          { q: q, imp: imp, clk: list.sum(&:clicks), pos: pos.to_f.round(1) }
        end.sort_by { |h| -h[:imp] }
        body = c.body.to_s
        {
          id: c.id, slug: c.public_code, code: c.code, title: c.title, status: c.status,
          published: c.published_at.present?, published_at: c.published_at,
          language: c.language, article_type: c.article_type, parent_id: c.parent_id, sub_genre: c.sub_genre,
          target_keyword: c.target_keyword, target_keyword_source: c.target_keyword_source,
          quality_score: c.quality_score, body_chars: body.size, has_image: c.file.present?,
          headings: body.scan(/^\#{2,3}\s+(.+)$/).flatten.first(15),
          hosts: ms.map(&:host).compact.uniq,
          sc_impressions: queries.sum { |h| h[:imp] }, sc_clicks: queries.sum { |h| h[:clk] },
          sc_queries: queries.first(8),
          created_at: c.created_at
        }
      end

      path = Rails.root.join("tmp", "inventory_#{genre}.json")
      File.write(path, JSON.pretty_generate(rows))
      puts "[inventory] #{genre}: 記事#{rows.size}本（公開#{rows.count { |r| r[:published] }}本、表示実績あり#{rows.count { |r| r[:sc_impressions].positive? }}本） → #{path}"
    end
    puts "[inventory] Search Console 期間: #{SearchConsoleMetric.minimum(:period_start)} 〜 #{SearchConsoleMetric.maximum(:period_end)}"
  end
end
