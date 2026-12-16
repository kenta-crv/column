# frozen_string_literal: true

require "net/http"
require "base64"
require "json"
require "erb"

# Search Console API を、「Googleと連携」で許可したGoogleアカウントの権限で呼び出す。
# 連携には既存のGoogleログイン用の GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET（.env）を使う。
# Google Cloud の OAuth クライアントに、承認済みのリダイレクトURI
#   https://drafity.pro/dashboard/search_console/callback
# を追加しておく必要がある。
class SearchConsoleClient
  class Error < StandardError; end

  AUTH_URL = "https://accounts.google.com/o/oauth2/v2/auth"
  TOKEN_URL = "https://oauth2.googleapis.com/token"
  API_BASE = "https://searchconsole.googleapis.com/webmasters/v3"
  SCOPES = ["openid", "email", "https://www.googleapis.com/auth/webmasters.readonly"].freeze
  ROW_LIMIT = 25_000
  READABLE_PERMISSIONS = %w[siteOwner siteFullUser siteRestrictedUser].freeze

  def self.client_id
    ENV["SEARCH_CONSOLE_CLIENT_ID"].presence || ENV["GOOGLE_CLIENT_ID"].to_s
  end

  def self.client_secret
    ENV["SEARCH_CONSOLE_CLIENT_SECRET"].presence || ENV["GOOGLE_CLIENT_SECRET"].to_s
  end

  def self.oauth_ready?
    client_id.present? && client_secret.present?
  end

  # 連携画面のURL（offline + consent で、毎日の取り込みに使うリフレッシュトークンを必ず受け取る）
  def self.authorize_url(redirect_uri:, state:)
    query = {
      client_id: client_id, redirect_uri: redirect_uri, response_type: "code",
      scope: SCOPES.join(" "), access_type: "offline", prompt: "consent",
      include_granted_scopes: "true", state: state
    }
    "#{AUTH_URL}?#{URI.encode_www_form(query)}"
  end

  # 許可後に戻ってきたコードを、リフレッシュトークンとメールアドレスに換える
  def self.exchange_code(code:, redirect_uri:)
    res = Net::HTTP.post_form(URI(TOKEN_URL), code: code, client_id: client_id, client_secret: client_secret,
                                                redirect_uri: redirect_uri, grant_type: "authorization_code")
    data = JSON.parse(res.body.presence || "{}")
    raise Error, "Googleとの連携に失敗しました: #{data["error_description"] || data["error"] || res.code}" unless res.is_a?(Net::HTTPSuccess)
    raise Error, "Googleから毎日の取り込みに使う許可が返ってきませんでした。もう一度「Googleと連携」を押してください" if data["refresh_token"].blank?

    { refresh_token: data["refresh_token"], email: email_from_id_token(data["id_token"]) }
  end

  # id_token はトークン取得の応答（Googleとの直接通信）で受け取ったものなので、中身のメールアドレスだけ読む
  def self.email_from_id_token(token)
    payload = token.to_s.split(".")[1]
    return nil if payload.blank?

    JSON.parse(Base64.urlsafe_decode64(payload + "=" * ((4 - payload.length % 4) % 4)))["email"]
  rescue StandardError
    nil
  end

  def initialize(refresh_token:)
    raise Error, "Googleと連携されていません。管理画面の「Search Console連携」から連携してください" if refresh_token.blank?

    @refresh_token = refresh_token
  end

  # 連携したアカウントで見られるサイト（Search Consoleのプロパティ）
  def sites
    data = request(:get, "/sites")
    Array(data["siteEntry"]).select { |s| READABLE_PERMISSIONS.include?(s["permissionLevel"]) }.map { |s| s["siteUrl"] }
  end

  # ページ×検索語句の行をすべて返す
  def page_query_rows(site_url, start_date, end_date)
    rows = []
    start_row = 0
    loop do
      body = { startDate: start_date.iso8601, endDate: end_date.iso8601, dimensions: %w[page query],
               rowLimit: ROW_LIMIT, startRow: start_row }
      batch = Array(request(:post, "/sites/#{ERB::Util.url_encode(site_url)}/searchAnalytics/query", body)["rows"])
      rows.concat(batch)
      break if batch.size < ROW_LIMIT

      start_row += ROW_LIMIT
    end
    rows
  end

  private

  def request(method, path, body = nil)
    uri = URI("#{API_BASE}#{path}")
    req = method == :get ? Net::HTTP::Get.new(uri) : Net::HTTP::Post.new(uri)
    req["Authorization"] = "Bearer #{access_token}"
    if body
      req["Content-Type"] = "application/json"
      req.body = body.to_json
    end
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, read_timeout: 120) { |http| http.request(req) }
    data = JSON.parse(res.body.presence || "{}")
    return data if res.is_a?(Net::HTTPSuccess)

    raise Error, "Search Console API #{res.code}: #{data.dig("error", "message")}"
  end

  def access_token
    return @access_token if @access_token && Time.now < @token_expires_at

    res = Net::HTTP.post_form(URI(TOKEN_URL), client_id: self.class.client_id, client_secret: self.class.client_secret,
                                                refresh_token: @refresh_token, grant_type: "refresh_token")
    data = JSON.parse(res.body.presence || "{}")
    unless res.is_a?(Net::HTTPSuccess)
      hint = data["error"] == "invalid_grant" ? "（連携の有効期限が切れたか、解除されています。「Googleと連携」をもう一度押してください）" : ""
      raise Error, "Googleの認証に失敗しました: #{data["error_description"] || data["error"] || res.code}#{hint}"
    end

    @token_expires_at = Time.now + data["expires_in"].to_i - 60
    @access_token = data["access_token"]
  end
end
