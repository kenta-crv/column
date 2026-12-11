# frozen_string_literal: true

require "test_helper"

class GenerationQuotaTest < ActiveSupport::TestCase
  setup do
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
  end

  teardown do
    Rails.cache = @original_cache
  end

  test "detects daily limit responses but not per-minute ones" do
    assert GenerationQuota.daily_limit_response?(429, "Generate content input tokens per day limit exceeded")
    assert GenerationQuota.daily_limit_response?(429, "Quota exceeded for metric: x, limit: 0, model: gemini")
    refute GenerationQuota.daily_limit_response?(429, "Requests per minute limit exceeded")
    refute GenerationQuota.daily_limit_response?(503, "per day")
  end

  test "notice is shown only while the limit is active" do
    assert_nil GenerationQuota.notice_message
    GenerationQuota.mark_exhausted!
    assert GenerationQuota.exhausted?
    assert_includes GenerationQuota.notice_message, "本日の記事生成の上限に達した"
    GenerationQuota.clear!
    refute GenerationQuota.exhausted?
  end
end
