# frozen_string_literal: true

# 記事を書くAI（Gemini など）の「1日の利用上限」に達したことを記録し、
# 管理画面に通知を出すための仕組み。上限は米国太平洋時間の0時にリセットされる。
module GenerationQuota
  CACHE_KEY = "generation_quota/exhausted_until"
  RESET_ZONE = "Pacific Time (US & Canada)"

  class ExceededError < StandardError; end

  module_function

  # 1日の上限に達したことを記録する（次のリセット時刻まで）
  def mark_exhausted!(detail = nil)
    until_time = next_reset_at
    Rails.cache.write(CACHE_KEY, until_time.to_i, expires_in: [until_time - Time.current, 60].max)
    Rails.logger.warn("[GenerationQuota] daily limit reached until #{until_time} #{detail}")
    until_time
  end

  def exhausted?
    reset_at.present?
  end

  def reset_at
    value = Rails.cache.read(CACHE_KEY)
    return nil if value.blank?

    time = Time.zone.at(value.to_i)
    time.future? ? time : nil
  end

  def clear!
    Rails.cache.delete(CACHE_KEY)
  end

  def next_reset_at
    Time.current.in_time_zone(RESET_ZONE).tomorrow.beginning_of_day
  end

  # 管理画面に出す文言（上限に達していなければ nil）
  def notice_message
    time = reset_at
    return nil unless time

    jst = time.in_time_zone("Tokyo")
    "本日の記事生成の上限に達したため、記事の生成を一時停止しています。" \
      "#{jst.strftime('%-m月%-d日 %-H時')}（日本時間）以降に再開できます。自動生成中のものは一時停止になっています。"
  end

  # Gemini などの応答が「1日の上限」によるものか
  def daily_limit_response?(code, message)
    return false unless code.to_s == "429"

    text = message.to_s
    text.match?(/per\s*day|PerDay|_per_day|daily/i) || text.match?(/limit:\s*0\b/)
  end
end
