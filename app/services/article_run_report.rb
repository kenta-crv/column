# frozen_string_literal: true

# 記事を1本作るごとの記録（かかった費用・比べた上位記事・比較の結果・できた本文）。
# 基準に届かず保存しなかった記事も、本文を捨てずにここへ残す。公開中の本文には影響しない
class ArticleRunReport
  # 記録の保存先が無いときは、費用をかける前に止める
  class NotReadyError < StandardError; end

  # 100万トークンあたりの米ドル（OpenAIの公開料金。2027年1月1日時点）[入力, 保存済みの入力, 出力]
  PRICES = {
    "gpt-5.6-terra" => [2.0, 0.2, 12.0],
    "gpt-5.4-mini" => [0.75, 0.075, 4.5],
    "gpt-5.4-nano" => [0.2, 0.02, 1.25]
  }.freeze
  SEARCH_PRICE = 10.0 / 1000 # Web検索1回
  # 今動いている仕組みの版（起動したときの git の番号）。どの版で作った記事かを記録に残す
  VERSION = begin
    `git -c safe.directory=* -C #{Rails.root} log -1 --format=%h 2>/dev/null`.strip.presence || "不明"
  rescue StandardError
    "不明"
  end

  class << self
    def current
      Thread.current[:article_run_report]
    end

    def current=(report)
      Thread.current[:article_run_report] = report
    end

    # 生成の前後を囲む。どう終わっても記録を残し、エラーはそのまま上へ渡す。run を渡すと、その記録の続きになる
    def track(column, strict: false, run: nil)
      raise NotReadyError, "記録の保存先がまだ作られていません（本番で bin/rails db:migrate が必要です）" unless ArticleRun.ready?

      previous = current
      report = new(column, strict: strict, run: run)
      self.current = report
      report.start
      result = yield report
      report.finish("saved") if report.kind.nil?
      result
    rescue SeoArticleFlow::WaitError, GenerationQuota::ExceededError => e
      report&.wait(e.message)
      raise
    rescue StandardError => e
      report&.finish("stopped", e.message.to_s.truncate(1_000)) if report&.kind.nil?
      raise
    ensure
      self.current = previous
      report&.store
    end
  end

  # 続きから再開するまでの時間。5分後、30分後、その後は1時間ごと
  RETRY_AFTER = [5.minutes, 30.minutes].freeze

  attr_reader :usage, :kind, :progress, :attempts, :run
  attr_accessor :pages, :comparison, :body, :added_facts, :evaluation, :save_args, :problems, :removed

  def initialize(column, strict: false, run: nil)
    @column = column
    @strict = strict
    @run = run
    @started_at = Time.current
    @usage = Hash.new { |h, k| h[k] = { calls: 0, input: 0, cached: 0, output: 0, searches: 0 } }
    @lock = Mutex.new
    @pages = []
    @added_facts = []
    @progress = run&.progress || {}
    @attempts = run&.attempts.to_i
    Array(run&.info&.dig(:usage)).each { |u| @usage[u[:model]] = u.except(:model) }
  end

  # 始めた時点で記録を作る。サーバーが落ちても、ここから続きを始められる
  def start
    if @run
      @run.update!(kind: "running", retry_at: nil)
    else
      @run = ArticleRun.create!(column_id: @column.id, title: @column.title, kind: "running", strict: @strict, progress: {}, report: {})
    end
  end

  def save_progress(key, value)
    @progress = @progress.merge(key => JSON.parse(JSON.generate(value)))
    @run.update!(progress: @progress, report: @run.report.to_h.merge("usage" => usage_rows, "cost_usd" => cost_usd))
  end

  def wait(message)
    @kind = "waiting"
    @message = message
    @attempts += 1
    @retry_at = Time.current + (RETRY_AFTER[@attempts - 1] || 1.hour)
  end

  def usage_rows
    @usage.map { |model, u| u.merge(model: model) }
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
    return nil if @usage.keys.reject(&:empty?).any? { |m| !PRICES.key?(m) }

    @usage.reject { |model, _| model.empty? }.sum do |model, u|
      input, cached, output = PRICES[model]
      ((u[:input] - u[:cached]) * input + u[:cached] * cached + u[:output] * output) / 1_000_000.0 + u[:searches] * SEARCH_PRICE
    end.round(4)
  end

  def finish(kind, message = nil)
    @kind = kind
    @message = message
  end

  def store
    return if @run.nil?

    @run.update!(
      title: @column.title, kind: @kind || "stopped", message: @message, body: body, attempts: @attempts, retry_at: @retry_at,
      report: {
        seconds: @run.info[:seconds].to_i + (Time.current - @started_at).round, cost_usd: cost_usd,
        win: comparison&.dig(:win), even: comparison&.dig(:even), lose: comparison&.dig(:lose),
        chars: ArticleRun.count_chars(body), version: VERSION,
        description: save_args&.dig(:brief, "description").to_s.strip.presence,
        usage: usage_rows,
        pages: Array(pages).map { |p| p.slice(:rank, :title, :url, :chars) },
        items: Array(comparison&.dig(:items)).map { |i| i.slice(:id, :question, :must, :verdict, :reason, :missing) },
        extras: Array(comparison&.dig(:extras)), added_facts: added_facts, problems: Array(problems), removed: Array(removed)
      }
    )
  rescue StandardError => e
    Rails.logger.error("[ArticleRunReport] #{e.class}: #{e.message}")
  end
end
