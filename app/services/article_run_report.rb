# frozen_string_literal: true

# 記事を1本作るごとの記録（かかった費用・比べた上位記事・比較の結果・できた本文）。
# 基準に届かず保存しなかった記事も、本文を捨てずにここへ残す。公開中の本文には影響しない
class ArticleRunReport
  INDEX_KEY = "article_run_report:index:v1"
  LIMIT = 50
  KEEP = 90.days

  # 100万トークンあたりの米ドル（OpenAIの公開料金。2027年1月1日時点）[入力, 保存済みの入力, 出力]
  PRICES = {
    "gpt-5.6-terra" => [2.0, 0.2, 12.0],
    "gpt-5.4-mini" => [0.75, 0.075, 4.5],
    "gpt-5.4-nano" => [0.2, 0.02, 1.25]
  }.freeze
  SEARCH_PRICE = 10.0 / 1000 # Web検索1回

  class << self
    def current
      Thread.current[:article_run_report]
    end

    def current=(report)
      Thread.current[:article_run_report] = report
    end

    def entries
      Array(Rails.cache.read(INDEX_KEY))
    end

    def find(run_id)
      return nil unless run_id.to_s.match?(/\A\d+-\d+\z/)

      Rails.cache.read(cache_key(run_id))
    end

    def cache_key(run_id)
      "article_run_report:run:#{run_id}"
    end

    # 生成の前後を囲む。成功しても失敗しても記録を残し、エラーはそのまま上へ渡す
    def track(column)
      previous = current
      report = new(column)
      self.current = report
      result = yield
      report.finish("保存しました")
      result
    rescue StandardError => e
      report&.finish("保存していません", "#{e.message}".truncate(1_000))
      raise
    ensure
      self.current = previous
      report&.store
    end
  end

  attr_reader :usage
  attr_accessor :pages, :comparison, :body, :added_facts

  def initialize(column)
    @column = column
    @started_at = Time.current
    @usage = Hash.new { |h, k| h[k] = { calls: 0, input: 0, cached: 0, output: 0, searches: 0 } }
    @lock = Mutex.new
    @pages = []
    @added_facts = []
    @result = "途中で止まりました"
  end

  # AIの応答に付いてくる使用量を足す（OpenAIの2つの形式・Gemini・Claudeの形式に対応）
  def add_usage(model, response)
    return unless response.is_a?(Hash)

    u = response["usage"] || response["usageMetadata"] || {}
    cached = u.dig("prompt_tokens_details", "cached_tokens") || u.dig("input_tokens_details", "cached_tokens") || 0
    input = u["prompt_tokens"] || u["input_tokens"] || u["promptTokenCount"] || 0
    output = u["completion_tokens"] || u["output_tokens"] || (u["candidatesTokenCount"].to_i + u["thoughtsTokenCount"].to_i)
    searches = Array(response["output"]).count { |o| o.is_a?(Hash) && o["type"] == "web_search_call" && o.dig("action", "type").to_s.in?(["", "search"]) }
    @lock.synchronize do
      row = @usage[model.to_s]
      row[:calls] += 1
      row[:input] += input.to_i
      row[:cached] += cached.to_i
      row[:output] += output.to_i
      row[:searches] += searches
    end
  rescue StandardError => e
    Rails.logger.warn("[ArticleRunReport] usage #{e.class}: #{e.message}")
  end

  # 料金が分からないモデルが混じる場合は nil（推測の金額を出さない）
  def cost_usd
    return nil if @usage.keys.any? { |m| !PRICES.key?(m) }

    @usage.sum do |model, u|
      input, cached, output = PRICES[model]
      ((u[:input] - u[:cached]) * input + u[:cached] * cached + u[:output] * output) / 1_000_000.0 + u[:searches] * SEARCH_PRICE
    end.round(4)
  end

  def finish(result, message = nil)
    @result = result
    @message = message
  end

  def store
    id = "#{@column.id}-#{(@started_at.to_f * 1000).to_i}"
    summary = {
      id: id, column_id: @column.id, title: @column.title, code: @column.try(:code), result: @result, message: @message,
      started_at: @started_at.iso8601, seconds: (Time.current - @started_at).round, cost_usd: cost_usd,
      win: comparison&.dig(:win), even: comparison&.dig(:even), lose: comparison&.dig(:lose),
      chars: body.present? ? SeoArticlePipeline.article_text(body).gsub(/\s+/, "").length : nil
    }
    detail = summary.merge(
      usage: @usage.map { |model, u| u.merge(model: model) },
      pages: Array(pages).map { |p| p.slice(:rank, :title, :url, :chars) },
      items: Array(comparison&.dig(:items)).map { |i| i.slice(:id, :question, :verdict, :reason, :missing) },
      extras: Array(comparison&.dig(:extras)), added_facts: added_facts, body: body
    )
    Rails.cache.write(self.class.cache_key(id), detail, expires_in: KEEP)
    Rails.cache.write(INDEX_KEY, ([summary] + self.class.entries).first(LIMIT), expires_in: KEEP)
  rescue StandardError => e
    Rails.logger.warn("[ArticleRunReport] #{e.class}: #{e.message}")
  end
end
