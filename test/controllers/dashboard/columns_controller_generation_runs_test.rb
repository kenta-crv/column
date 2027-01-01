require "test_helper"

class Dashboard::ColumnsControllerGenerationRunsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    host! "drafity.pro"
    @column = Column.create!(title: "営業代行の費用", article_type: "child", genre: "app", status: "completed", body: "公開中の本文です。", published_at: Time.current, code: "run-#{SecureRandom.hex(3)}")
    report = ArticleRunReport.new(@column)
    report.start
    report.add_usage("gpt-5.6-terra", { "usage" => { "prompt_tokens" => 100_000, "completion_tokens" => 10_000 } })
    report.pages = [{ rank: 1, title: "上位の記事", url: "https://top.example/a", chars: 9_000 }]
    report.comparison = { win: 9, even: 11, lose: 1, extras: ["計算例"], items: [{ id: "C1", question: "初期費用はいくらか", verdict: "lose", reason: "金額が無い", missing: "各社の金額" }] }
    report.body = "## 見出し\n\n<script>alert(1)</script>保存しなかった本文です。"
    report.finish("draft", "上位3記事との比較: 負け1")
    report.store
    @run_id = ArticleRun.find_by!(column_id: @column.id).id
  end

  test "管理者は費用と、保存しなかった本文を読める" do
    sign_in Admin.create!(email: "admin-runs-#{SecureRandom.hex(4)}@example.com", password: "password123")
    get generation_runs_dashboard_columns_path
    assert_response :success
    assert_includes response.body, "営業代行の費用"
    assert_includes response.body, "約0.32ドル"
    get generation_runs_dashboard_columns_path(run: @run_id)
    assert_response :success
    assert_includes response.body, "保存しなかった本文です。"
    refute_includes response.body, "https://top.example/a"
    assert_includes response.body, "各社の金額"
    refute_includes response.body, "<script>alert(1)</script>"
    get dashboard_columns_path
    assert_response :success
    assert_includes response.body, generation_runs_dashboard_columns_path
    assert_includes response.body, "要改善"
  end

  test "ボタンを押すと差し替え案が記事の本文になり、前の本文へも戻せる" do
    sign_in Admin.create!(email: "admin-runs-#{SecureRandom.hex(4)}@example.com", password: "password123")
    post adopt_generation_run_dashboard_columns_path(run: @run_id)
    assert_redirected_to generation_runs_dashboard_columns_path(run: @run_id)
    assert_includes @column.reload.body, "保存しなかった本文です。"
    assert @column.published?
    backup = ArticleRun.find_by!(column_id: @column.id, kind: "backup")
    post adopt_generation_run_dashboard_columns_path(run: backup.id)
    assert_equal "公開中の本文です。", @column.reload.body
  end

  test "ログインしていない人は差し替えられない" do
    post adopt_generation_run_dashboard_columns_path(run: @run_id)
    assert_equal "公開中の本文です。", @column.reload.body
  end

  test "ログインしていない人は見られない" do
    get generation_runs_dashboard_columns_path(run: @run_id)
    assert_response :redirect
  end

  test "要改善の絞り込みは、一覧の並べ替えを持ち込まない（本番のPostgreSQLではエラーになる）" do
    assert_no_match(/GROUP BY[^)]*ORDER BY/, ArticleRun.recent.needs_work.to_sql)
    sign_in Admin.create!(email: "admin-runs-#{SecureRandom.hex(4)}@example.com", password: "password123")
    get generation_runs_dashboard_columns_path(filter: "needs_work")
    assert_response :success
    assert_includes response.body, "営業代行の費用"
  end
end
