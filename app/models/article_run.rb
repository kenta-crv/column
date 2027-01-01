# frozen_string_literal: true

# 記事を1本作るごとの記録（できた本文・上位記事との比較・費用）。
#   saved    記事に保存した
#   review   新しい記事として保存したが、基準に届いていないので公開前に確認が必要
#   draft    公開中などの本文がある記事の差し替え案（今の本文は変えていない）
#   backup   差し替える前の本文
#   running  作っている途中
#   waiting  AIの混雑や残高切れで待っている（自動で続きから再開する）
#   stopped  本文ができる前に止まった、または途中で停止した
class ArticleRun < ApplicationRecord
  KINDS = {
    "saved" => "保存しました",
    "review" => "要改善として保存しました",
    "running" => "作成中",
    "waiting" => "自動で再開します",
    "draft" => "差し替え案として保存しました",
    "backup" => "差し替え前の本文",
    "stopped" => "途中で止まりました"
  }.freeze

  belongs_to :column, optional: true
  serialize :report, JSON
  serialize :progress, JSON

  scope :recent, -> { order(created_at: :desc, id: :desc) }
  scope :waiting, -> { where(kind: "draft", adopted_at: nil) }
  # 記事ごとの一番新しい記録のうち、不合格のままのもの
  scope :needs_work, lambda {
    latest = unscoped.where.not(kind: %w[backup stopped]).group(:column_id).select("MAX(id)")
    where(id: latest, kind: %w[draft review], adopted_at: nil)
  }

  class << self
    def ready?
      table_exists?
    end

    def waiting_count
      ready? ? needs_work.count : 0
    end

    # 今の本文を「差し替え前の本文」として残す
    def backup!(column, message)
      return if column.body.blank?

      create!(column_id: column.id, title: column.title, kind: "backup", message: message, body: column.body,
              report: { "description" => column.description, "chars" => count_chars(column.body) })
    end

    def count_chars(body)
      body.present? ? SeoArticlePipeline.article_text(body).gsub(/\s+/, "").length : nil
    end

    # 以前の仕組みで、一時的な置き場所に残した記録を取り込む
    def import_cached_runs!
      Array(Rails.cache.read("article_run_report:index:v1")).reverse_each do |summary|
        run = Rails.cache.read("article_run_report:run:#{summary[:id]}")
        next if run.nil? || run[:body].blank?

        create!(column_id: run[:column_id], title: run[:title], kind: run[:result].to_s.start_with?("保存しました") ? "saved" : "draft",
                message: run[:message], body: run[:body], created_at: run[:started_at],
                report: run.slice(:seconds, :cost_usd, :win, :even, :lose, :chars, :usage, :pages, :items, :extras, :added_facts))
      end
    rescue StandardError => e
      Rails.logger.warn("[ArticleRun] import #{e.class}: #{e.message}")
    end
  end

  def info
    (report.is_a?(Hash) ? report : {}).deep_symbolize_keys
  end

  def kind_label
    adopted_at ? "採用しました" : KINDS.fetch(kind, kind)
  end

  # 足りない章だけを直せるか（書いたときの材料が残っている記録だけ）
  def improvable?
    %w[draft review].include?(kind) && adopted_at.nil? && column.present? && progress.to_h["plan"].present? && progress.to_h["checked"].present? &&
      !self.class.where(column_id: column_id).where("id > ?", id).where.not(kind: %w[backup stopped]).exists?
  end

  # 材料を引き継いだ新しい記録を作る（元の記録と本文は残る）
  def start_improve!
    self.class.create!(column_id: column_id, title: title, kind: "running", strict: column.published?, report: {},
                       progress: progress.except("autonomous_run_id").merge("improve" => true))
  end

  def adoptable?
    body.present? && adopted_at.nil? && %w[draft backup stopped].include?(kind) && column.present?
  end

  # この本文を記事の本文にする。今の本文は「差し替え前の本文」として残すので、いつでも戻せる
  def adopt!
    raise ArgumentError, "採用できない記録です" unless adoptable?

    transaction do
      self.class.backup!(column, "「#{kind_label}」の本文に差し替える前の本文です")
      attrs = { body: body, status: "completed", generation_status: "completed" }
      attrs[:description] = info[:description] if info[:description].present?
      column.update!(attrs)
      update!(adopted_at: Time.current)
    end
  end
end
