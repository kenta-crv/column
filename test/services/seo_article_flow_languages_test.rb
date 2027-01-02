# frozen_string_literal: true

require "test_helper"

# 韓国語・繁体字（台湾向け）の記事の、言語ごとのルール。有料のAIは呼ばない
class SeoArticleFlowLanguagesTest < ActiveSupport::TestCase
  P = SeoArticlePipeline

  def in_language(lang, &block)
    GptGenerationLocale.with_language(Column.new(language: lang), &block)
  end

  test "記事の言語に韓国語と繁体字を選べ、生成は通常の流れだけになる" do
    assert_includes Column::SELECTABLE_LANGUAGES, "ko"
    assert_includes Column::SELECTABLE_LANGUAGES, "zh-TW"
    assert_equal "default", Column.normalize_generation_mode_for("comparison", language: "ko")
    assert_equal "comparison", Column.normalize_generation_mode_for("comparison", language: "ja")
    in_language("ko") { assert_equal :ko, P.flow_lang }
    in_language("zh-TW") { assert_equal :zh, P.flow_lang }
    in_language("ja") { assert_equal :ja, P.flow_lang }
  end

  test "韓国語の金額・文の区切り・検算" do
    in_language("ko") do
      assert_equal %w[50000.0krw 300000.0krw 9800.0jpy], "월 5만 원, ₩300,000, 9,800円".scan(P.money_re).map { |m| P.flow_number(m) }
      assert_equal 3, P.sentences("설치비는 30만 원입니다 [F1]. 1.5배는 유지됩니다. 마지막").size
      assert_empty P.wrong_calculations("카메라 4대 × 8만 원 = 32만 원입니다.")
      assert_match(/計算が合わない/, P.wrong_calculations("월 5만 원 × 12개월 = 50만 원입니다.").join)
      assert_equal({ gl: "kr", hl: "ko" }, P.flow_search_locale)
    end
  end

  test "繁体字の金額・文の区切り・検算" do
    in_language("zh-TW") do
      assert_equal %w[30000.0twd 30000.0twd 9800.0jpy], "每月3萬元、NT$30,000、9,800円".scan(P.money_re).map { |m| P.flow_number(m) }
      assert_equal 3, P.sentences("安裝費為3萬元［1］。小數點1.5倍保留。最後").size
      assert_empty P.wrong_calculations("攝影機4台 × 2萬元 = 8萬元。")
      assert_match(/計算が合わない/, P.wrong_calculations("每月3萬元 × 12個月 = 30萬元。").join)
      assert_equal({ gl: "tw", hl: "zh-tw" }, P.flow_search_locale)
    end
  end

  test "仕上げで、決まった見出し・出典・注記がその言語になる" do
    facts = [{ id: "F1", fact: "30만 원", source_title: "A", source_url: "https://a.example/x", kind: "vendor", unnamed: true },
             { id: "F2", fact: "법", source_title: "정부", source_url: "https://www.law.go.kr/x", kind: "law" }]
    in_language("ko") do
      body = P.finalize_body("도입부입니다.\n\n## 비용\n\n한 업체는 30만 원입니다 [F1]. 법 [F2].\n\n## まとめ\n\n- 요약", { facts: facts }, "child", :ko, {})
      assert_includes body, "## 요약"
      assert_includes body, "## 참고 자료"
      assert_includes body, "법 [1]"
      refute_includes body, "a.example"
      assert_match(/각 업체의 요금과 조건은/, body)
    end
    in_language("zh-TW") do
      body = P.finalize_body("開頭。\n\n## 費用\n\n法規 [F2]。\n\n## よくある質問\n\n### 問題？\n\n回答。", { facts: facts }, "child", :zh, {})
      assert_includes body, "## 常見問題"
      assert_includes body, "## 參考資料"
    end
  end

  test "各段階の指示がその言語で作られ、日本語の指示が混ざらない" do
    column = Column.new(title: "사무실 CCTV 설치 비용", keyword: "사무실 cctv 설치 비용", article_type: "child")
    q = [{ "id" => "Q1", "question" => "q?", "best" => "b", "need" => "n", "must" => true }]
    research = { facts: [], requirements: [], market_notes: "" }
    brief = { "outline" => [{ "h2" => "H", "requirements" => ["Q1"], "format" => "text" }], "faq" => [] }
    { "ko" => /[가-힣]/, "zh-TW" => /[的與]/ }.each do |lang, script|
      in_language(lang) do
        prompts = [P.lang_prompt(:read_questions_prompt, column, [{ rank: 1, title: "t", text: "x" }], nil), P.lang_prompt(:plan_prompt, column, { category: "c" }, q, research, [], []),
                   P.writing_prompt(column, "child", brief, research, P.flow_lang, [], []), P.strict_evaluation_prompt(column, "body", brief, [], ""), P.questions_prompt(q)]
        prompts.each do |prompt|
          assert_match script, prompt
          refute_match(/【書き方】|【出力（JSONのみ）】/, prompt)
        end
      end
    end
  end

  test "韓国語・繁体字の記事に日本語のかなが残っていれば直す対象にし、自社のサービス名は除く" do
    in_language("ko") do
      evaluation = { overall_score: 90.0, metrics: {} }
      result = P.apply_mechanical_checks(evaluation, "설치 비용은 ぜひ 확인하세요.", [], allowed: [])
      assert_match(/日本語が混じっている/, Array(result[:metrics][:issues]).join)
      clean = P.apply_mechanical_checks(evaluation, "防犯カメラ一括見積에서는 견적을 제공합니다.", [], allowed: ["防犯カメラ一括見積"])
      assert_no_match(/日本語が混じっている/, Array(clean[:metrics][:issues]).join)
    end
  end

  test "韓国語の語句の羅列だけを見つけ、普通の文は問題にしない" do
    in_language("ko") do
      assert_equal ["사무실 CCTV 설치 비용"], P.keyword_lists("사무실 CCTV 설치 비용\n\n설치 비용은 카메라 대수에 따라 달라집니다", %w[사무실 cctv 설치 비용])
    end
  end

  test "韓国語の説明文は日本語向けの語句の直し（「の」でつなぐ）をしない" do
    in_language("ko") { refute P.lang_ja?(Column.new) }
    in_language("ja") { assert P.lang_ja?(Column.new) }
  end
end
