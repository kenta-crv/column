# frozen_string_literal: true

require "test_helper"

class ColumnsControllerEvaluateBulkTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    host! "drafity.pro"
    @admin = Admin.create!(email: "admin-eval-#{SecureRandom.hex(4)}@example.com", password: "password123")
    @column = Column.create!(
      title: "フォーム営業の自動送信は違法？",
      article_type: "cluster",
      genre: "app",
      status: "approved",
      code: "evaluate-#{SecureRandom.hex(3)}",
      body: "## 見出し\n\n今の本文です。\n\n{::options auto_ids=\"false\" /}\n"
    )
  end

  def problems_json(problems)
    { "choices" => [{ "message" => { "content" => { problems: problems, feedback: "総評です" }.to_json } }] }
  end

  # AIへの通信だけを差し替える（minitest の stub は別スレッドからも効く）
  def with_ai_response(response)
    singleton = SeoArticlePipeline.singleton_class
    singleton.send(:alias_method, :original_post_json, :post_json)
    calls = Queue.new
    singleton.send(:define_method, :post_json) { |*args, **_| calls << args; response }
    yield calls
  ensure
    singleton.send(:alias_method, :post_json, :original_post_json)
    singleton.send(:remove_method, :original_post_json)
  end

  test "採点だけして点数を保存し、本文と公開状態は変えない" do
    body = @column.body
    updated_at = @column.updated_at
    with_ai_response(problems_json([{ type: "first_hand_missing", quote: "全体", fix: "足す" }])) do |calls|
      evaluation = GptGenerationLocale.with_language(@column) { SeoArticlePipeline.evaluate_existing!(@column) }
      assert_equal 85.0, evaluation[:overall_score]
      assert_equal 2, calls.size
    end
    @column.reload
    assert_equal 85.0, @column.quality_score.to_f
    assert_equal "上位3記事とは比べていません（点数は問題の少なさだけを示します）。総評です / 総評です", @column.evaluation_metrics["feedback"]
    assert_equal body, @column.body
    assert_equal updated_at.to_i, @column.updated_at.to_i
  end

  test "採点の結果を受け取れないときは、前の点数を残す" do
    @column.update_columns(quality_score: 70.0)
    with_ai_response(nil) do
      assert_raises(ColumnBodyGenerator::EmptyOutputError) { SeoArticlePipeline.evaluate_existing!(@column) }
    end
    assert_equal 70.0, @column.reload.quality_score.to_f
  end

  test "一覧に採点ボタンがあり、管理者が押すと選んだ記事だけ採点を始める" do
    sign_in @admin
    get dashboard_columns_path(genre: "app")
    assert_response :success
    assert_includes response.body, 'value="evaluate_bulk"'
    assert_includes response.body, "採点だけする"

    started = nil
    ColumnsController.class_eval do
      alias_method :original_spawn_evaluation!, :spawn_sequential_evaluation!
      define_method(:spawn_sequential_evaluation!) { |ids| started = ids }
    end
    begin
      post bulk_update_drafts_columns_path, params: { action_type: "evaluate_bulk", column_ids: [@column.id] }
    ensure
      ColumnsController.class_eval do
        alias_method :spawn_sequential_evaluation!, :original_spawn_evaluation!
        remove_method :original_spawn_evaluation!
      end
    end
    assert_response :redirect
    assert_equal [@column.id], started
    assert_match(/1件の採点を開始しました/, flash[:notice])
  end
end
