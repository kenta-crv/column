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
end
