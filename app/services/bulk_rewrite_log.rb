# frozen_string_literal: true

# 「選択項目の本文を書き直す」の結果（採点と差し替えの有無）を直近50件だけ残す
module BulkRewriteLog
  CACHE_KEY = "bulk_rewrite_log:v1"
  LIMIT = 50

  module_function

  def record(column, passed:, score:, feedback: nil)
    entry = {
      column_id: column.id,
      title: column.title,
      passed: passed,
      score: score&.to_f,
      feedback: feedback.to_s.truncate(500),
      at: Time.current.iso8601
    }
    Rails.cache.write(CACHE_KEY, ([entry] + entries).first(LIMIT), expires_in: 30.days)
  rescue StandardError => e
    Rails.logger.warn("[BulkRewriteLog] #{e.class}: #{e.message}")
  end

  def entries
    Array(Rails.cache.read(CACHE_KEY))
  end

  # 書き直す前の本文を残す（元に戻すとき用）
  def keep_previous_body(column)
    Rails.cache.write("bulk_rewrite_previous_body:#{column.id}", column.body.to_s, expires_in: 90.days)
  rescue StandardError => e
    Rails.logger.warn("[BulkRewriteLog] #{e.class}: #{e.message}")
  end

  def previous_body(column_id)
    Rails.cache.read("bulk_rewrite_previous_body:#{column_id}")
  end
end
