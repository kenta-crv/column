require "test_helper"

class Dashboard::ColumnsControllerGenerationRunsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    host! "drafity.pro"
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @column = Column.create!(title: "営業代行の費用", article_type: "child", genre: "app", status: "draft", code: "run-#{SecureRandom.hex(3)}")
    report = ArticleRunReport.new(@column)
    report.add_usage("gpt-5.6-terra", { "usage" => { "prompt_tokens" => 100_000, "completion_tokens" => 10_000 } })
    report.pages = [{ rank: 1, title: "上位の記事", url: "https://top.example/a", chars: 9_000 }]
    report.comparison = { win: 9, even: 11, lose: 1, extras: ["計算例"], items: [{ id: "C1", question: "初期費用はいくらか", verdict: "lose", reason: "金額が無い", missing: "各社の金額" }] }
    report.body = "## 見出し\n\n<script>alert(1)</script>保存しなかった本文です。"
    report.finish("保存していません", "上位3記事との比較: 負け1")
    report.store
    @run_id = ArticleRunReport.entries.first[:id]
  end

  teardown { Rails.cache = @original_cache }

  test "管理者は費用と、保存しなかった本文を読める" do
    sign_in Admin.create!(email: "admin-runs-#{SecureRandom.hex(4)}@example.com", password: "password123")
    get generation_runs_dashboard_columns_path
    assert_response :success
    assert_includes response.body, "営業代行の費用"
    assert_includes response.body, "約0.32ドル"
    get generation_runs_dashboard_columns_path(run: @run_id)
    assert_response :success
    assert_includes response.body, "保存しなかった本文です。"
    assert_includes response.body, "https://top.example/a"
    assert_includes response.body, "各社の金額"
    refute_includes response.body, "<script>alert(1)</script>"
    get dashboard_columns_path
    assert_response :success
    assert_includes response.body, generation_runs_dashboard_columns_path
  end

  test "ログインしていない人は見られない" do
    get generation_runs_dashboard_columns_path(run: @run_id)
    assert_response :redirect
  end
end
