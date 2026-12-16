# frozen_string_literal: true

# 連携したGoogleアカウントで見られる全サイトについて、「ページ×検索語句」の実績（直近90日）を取り込む。
# サイトごとに入れ替える（取り込みに失敗したサイトは前回のデータを残す）。
# 毎日深夜0時に bin/rails search_console:import で実行する（取り込み後に記事ごとの狙うキーワードも決め直す）
class SearchConsoleImporter
  STATUS_KEY = "search_console:last_import:v2"
  DAYS = 90
  DATA_DELAY_DAYS = 3 # Search Console の数値は2〜3日遅れて確定する

  # { at:, ok:, error:, sites: [{ site:, ok:, rows:, error: }] }
  def self.status
    Rails.cache.read(STATUS_KEY) || {}
  end

  def self.import!
    connection = SearchConsoleConnection.current
    unless connection
      message = "Googleと連携されていません。管理画面の「Search Console連携」から連携してください"
      record_status(ok: false, error: message, sites: [])
      raise SearchConsoleClient::Error, message
    end

    token = connection.refresh_token
    if token.blank?
      message = "保存した連携情報を読めませんでした（Webと実行環境で SECRET_KEY_BASE が違う可能性があります）。管理画面の「Search Console連携」で「Googleと連携」を押し直してください"
      record_status(ok: false, error: message, sites: [])
      raise SearchConsoleClient::Error, message
    end
    raise SearchConsoleClient::Error, "GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET が読み込まれていません（.env を確認してください）" unless SearchConsoleClient.oauth_ready?

    client = SearchConsoleClient.new(refresh_token: token)
    period_end = Date.current - DATA_DELAY_DAYS
    period_start = period_end - (DAYS - 1)
    results = client.sites.map { |site| import_site(client, site, period_start, period_end) }
    record_status(ok: results.all? { |r| r[:ok] }, sites: results, period_start: period_start, period_end: period_end)
    results.sum { |r| r[:rows].to_i }
  rescue SearchConsoleClient::Error => e
    record_status(ok: false, error: e.message, sites: [])
    raise
  end

  def self.import_site(client, site, period_start, period_end)
    rows = client.page_query_rows(site, period_start, period_end)
    now = Time.current
    records = rows.filter_map do |row|
      page, query = Array(row["keys"])
      next if page.blank? || query.blank?

      {
        site: site, host: host_from(page), page: page.to_s.truncate(1000), slug: slug_from(page), query: query.to_s.truncate(250),
        clicks: row["clicks"].to_i, impressions: row["impressions"].to_i, ctr: row["ctr"].to_f, position: row["position"].to_f,
        period_start: period_start, period_end: period_end, created_at: now, updated_at: now
      }
    end
    SearchConsoleMetric.transaction do
      SearchConsoleMetric.where(site: site).delete_all
      records.each_slice(1000) { |slice| SearchConsoleMetric.insert_all(slice) }
    end
    { site: site, ok: true, rows: records.size }
  rescue SearchConsoleClient::Error => e
    { site: site, ok: false, rows: 0, error: e.message }
  end

  # URLの最後の部分（記事のスラッグ）。トップページなど最後の部分が無いURLは nil
  def self.slug_from(page)
    path = URI.parse(page.to_s).path.to_s.sub(%r{/+\z}, "")
    last = path.split("/").last
    last.present? ? URI.decode_www_form_component(last) : nil
  rescue URI::InvalidURIError, ArgumentError
    nil
  end

  def self.host_from(page)
    normalize_host(URI.parse(page.to_s).host)
  rescue URI::InvalidURIError
    nil
  end

  # 日本語ドメイン（自販機.net など）と英字表記（xn--...）、www の有無をそろえる
  def self.normalize_host(host)
    value = host.to_s.strip.downcase.sub(/\Awww\./, "").sub(/\.\z/, "")
    return nil if value.blank?

    Addressable::IDNA.to_ascii(value)
  rescue StandardError
    value
  end

  def self.record_status(**attrs)
    Rails.cache.write(STATUS_KEY, attrs.merge(at: Time.current))
  end
end
