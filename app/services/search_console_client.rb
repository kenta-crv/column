# frozen_string_literal: true

require "net/http"
require "openssl"
require "base64"
require "json"

# Search Console API をサービスアカウントの鍵ファイルで呼び出す（追加のgemは使わない）
# .env:
#   SEARCH_CONSOLE_CREDENTIALS_PATH=鍵ファイル（JSON）の場所
#   SEARCH_CONSOLE_SITE_URL=sc-domain:drafity.pro または https://drafity.pro/
class SearchConsoleClient
  class Error < StandardError; end

  SCOPE = "https://www.googleapis.com/auth/webmasters.readonly"
  ROW_LIMIT = 25_000

  def self.configured?
    path = ENV["SEARCH_CONSOLE_CREDENTIALS_PATH"].to_s
    path.present? && File.exist?(path) && ENV["SEARCH_CONSOLE_SITE_URL"].present?
  end

  def self.configuration_problem
    path = ENV["SEARCH_CONSOLE_CREDENTIALS_PATH"].to_s
    return ".env に SEARCH_CONSOLE_CREDENTIALS_PATH がありません" if path.blank?
    return "鍵ファイルが見つかりません（#{path}）" unless File.exist?(path)
    return ".env に SEARCH_CONSOLE_SITE_URL がありません" if ENV["SEARCH_CONSOLE_SITE_URL"].blank?

    nil
  end

  def initialize(credentials_path: ENV["SEARCH_CONSOLE_CREDENTIALS_PATH"], site_url: ENV["SEARCH_CONSOLE_SITE_URL"])
    @credentials = JSON.parse(File.read(credentials_path.to_s))
    @site_url = site_url.to_s.strip
  rescue Errno::ENOENT, JSON::ParserError => e
    raise Error, "鍵ファイルを読めません（#{e.class}）"
  end

  attr_reader :site_url

  # ページ×検索語句の行をすべて返す
  def page_query_rows(start_date, end_date)
    rows = []
    start_row = 0
    loop do
      body = {
        startDate: start_date.iso8601,
        endDate: end_date.iso8601,
        dimensions: %w[page query],
        rowLimit: ROW_LIMIT,
        startRow: start_row
      }
      data = post("/webmasters/v3/sites/#{ERB::Util.url_encode(site_url)}/searchAnalytics/query", body)
      batch = Array(data["rows"])
      rows.concat(batch)
      break if batch.size < ROW_LIMIT

      start_row += ROW_LIMIT
    end
    rows
  end

  private

  def post(path, body)
    uri = URI("https://searchconsole.googleapis.com#{path}")
    req = Net::HTTP::Post.new(uri)
    req["Authorization"] = "Bearer #{access_token}"
    req["Content-Type"] = "application/json"
    req.body = body.to_json
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, read_timeout: 120) { |http| http.request(req) }
    data = JSON.parse(res.body.presence || "{}")
    return data if res.is_a?(Net::HTTPSuccess)

    message = data.dig("error", "message").to_s
    hint =
      case res.code.to_i
      when 403 then "Search Consoleの「ユーザーと権限」にサービスアカウントのメールアドレスが追加されているか、SEARCH_CONSOLE_SITE_URL がプロパティ名と一致しているかを確認してください"
      when 404 then "SEARCH_CONSOLE_SITE_URL がSearch Consoleのプロパティ名と一致していません"
      else ""
      end
    raise Error, "Search Console API #{res.code}: #{message} #{hint}".strip
  end

  def access_token
    return @access_token if @access_token && @token_expires_at && Time.now < @token_expires_at

    now = Time.now.to_i
    header = { alg: "RS256", typ: "JWT" }
    claims = { iss: @credentials["client_email"], scope: SCOPE, aud: token_uri, iat: now, exp: now + 3600 }
    unsigned = [header, claims].map { |h| base64url(h.to_json) }.join(".")
    key = OpenSSL::PKey::RSA.new(@credentials["private_key"].to_s)
    jwt = "#{unsigned}.#{base64url(key.sign(OpenSSL::Digest.new("SHA256"), unsigned))}"

    uri = URI(token_uri)
    res = Net::HTTP.post_form(uri, grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: jwt)
    data = JSON.parse(res.body.presence || "{}")
    raise Error, "Googleの認証に失敗しました: #{data["error_description"] || data["error"] || res.code}" unless res.is_a?(Net::HTTPSuccess)

    @token_expires_at = Time.now + data["expires_in"].to_i - 60
    @access_token = data["access_token"]
  rescue OpenSSL::PKey::RSAError
    raise Error, "鍵ファイルの private_key を読めません"
  end

  def token_uri
    @credentials["token_uri"].presence || "https://oauth2.googleapis.com/token"
  end

  def base64url(str)
    Base64.urlsafe_encode64(str, padding: false)
  end
end
