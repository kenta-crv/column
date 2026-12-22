# frozen_string_literal: true

# 書き直さないことにした4本のタイトルと中分類を、整理前の状態に戻す（2026-12-22）。
#   RAILS_ENV=production bin/rails jwork:revert_titles
namespace :jwork do
  task revert_titles: :environment do
    {
      "foreign-worker-unpaid-wages-consultation-hotlines" => ["未払い賃金に関する外国人専用の相談窓口一覧", "labor_help"],
      "foreign-worker-harassment-actions" => ["ハラスメントを受けた外国人労働者が取るべき行動", "labor_help"],
      "foreign-worker-labor-dispute-consultation-public-agencies" => ["外国人の労働トラブル相談先｜未払い賃金・ハラスメントと公的窓口", "labor_help"],
      "foreign-employment-onboarding" => ["外国人雇用の受け入れ｜入社後に企業が整えること", nil]
    }.each do |slug, (title, sub)|
      c = Column.find_by_param(slug) || (puts("[revert] 見つかりません: #{slug}") && next)
      attrs = { title: title }
      attrs[:sub_genre] = sub if sub
      puts "[revert] #{slug}: #{c.title} → #{title}#{sub ? " / 中分類 #{c.sub_genre} → #{sub}" : ''}"
      c.update_columns(attrs)
    end
  end
end
