# frozen_string_literal: true

# Search Console の「ページ×検索語句」の実績（直近90日）を取り込み、search_console_metrics を入れ替える。
# 毎日深夜0時に bin/rails search_console:import で実行する（取り込み後に記事ごとの狙うキーワードも決め直す）
class SearchConsoleImporter
  STATUS_KEY = "search_console:last_import"
  DAYS = 90
  DATA_DELAY_DAYS = 3 # Search Console の数値は2〜3日遅れて確定する

  def self.status
    Rails.cache.read(STATUS_KEY) || {}
  end

  def self.import!
    problem = SearchConsoleClient.configuration_problem
    if problem
      record_status(ok: false, error: problem)
      raise SearchConsoleClient::Error, problem
    end

    client = SearchConsoleClient.new
    period_end = Date.current - DATA_DELAY_DAYS
    period_start = period_end - (DAYS - 1)
    rows = client.page_query_rows(period_start, period_end)
    now = Time.current
    records = rows.filter_map do |row|
      page, query = Array(row["keys"])
      next if page.blank? || query.blank?

      {
        site: client.site_url, page: page.to_s.truncate(1000), slug: slug_from(page), query: query.to_s.truncate(250),
        clicks: row["clicks"].to_i, impressions: row["impressions"].to_i,
        ctr: row["ctr"].to_f, position: row["position"].to_f,
        period_start: period_start, period_end: period_end, created_at: now, updated_at: now
      }
    end

    SearchConsoleMetric.transaction do
      SearchConsoleMetric.delete_all
      records.each_slice(1000) { |slice| SearchConsoleMetric.insert_all(slice) }
    end
    record_status(ok: true, rows: records.size, period_start: period_start, period_end: period_end)
    records.size
  rescue SearchConsoleClient::Error => e
    record_status(ok: false, error: e.message)
    raise
  end

  # https://drafity.pro/ai_article/columns/xxx → xxx（記事ページ以外は nil）
  def self.slug_from(page)
    path = URI.parse(page.to_s).path.to_s
    match = path.match(%r{/columns/([^/?#]+)/?\z})
    match && URI.decode_www_form_component(match[1])
  rescue URI::InvalidURIError
    nil
  end

  def self.record_status(**attrs)
    Rails.cache.write(STATUS_KEY, attrs.merge(at: Time.current))
  end
end
