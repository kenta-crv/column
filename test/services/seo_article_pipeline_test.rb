# frozen_string_literal: true

require "test_helper"

class SeoArticlePipelineTest < ActiveSupport::TestCase
  FACTS = [
    { id: "F1", fact: "制度Aは2024年に始まった", source_title: "官公庁ページ", source_url: "https://www.example.go.jp/a" },
    { id: "F2", fact: "手数料は無料", source_title: "公式FAQ", source_url: "https://example.com/faq" }
  ].freeze

  test "citations become numbered references and unknown ids are removed" do
    body = "制度Aは2024年に始まりました [F1]。手数料はかかりません［F2］。根拠のない数値 [F9]。\n\n## まとめ\n\n要点です。"
    out = SeoArticlePipeline.apply_citations(body, FACTS, :ja)

    assert_includes out, "始まりました［1］。"
    assert_includes out, "かかりません［2］。"
    refute_includes out, "F9"
    assert_includes out, "## 参考資料"
    assert_includes out, "1. [官公庁ページ](https://www.example.go.jp/a)"
    assert_includes out, "2. [公式FAQ](https://example.com/faq)"
  end

  test "no references section without citations" do
    out = SeoArticlePipeline.apply_citations("本文です。", FACTS, :ja)
    refute_includes out, "参考資料"
  end

  test "pillar body gets a toc before the first h2" do
    body = "導入です。\n\n## A\n\n本文\n\n## B\n\n本文\n\n## C\n\n本文"
    out = SeoArticlePipeline.insert_toc(body)
    assert_match(/導入です。\n\n## #{GptGenerationLocale.toc_heading}\n\n- A\n- B\n- C\n\n## A/, out)
  end

  test "model wrapper text is cleaned" do
    text = "```markdown\n# タイトル\n\n導入\n\n## 目次\n- A\n- B\n## A\n本文\n```"
    out = SeoArticlePipeline.clean_model_text(text, "タイトル")
    assert out.start_with?("導入")
    refute_includes out, "目次"
    refute_includes out, "```"
  end

  test "json object is parsed even with surrounding text" do
    data = SeoArticlePipeline.parse_json_object("結果です\n{\"a\": 1}\n以上")
    assert_equal 1, data["a"]
  end

  test "japanese length ignores markdown symbols" do
    assert_equal 7, SeoArticlePipeline.measure("## 見出し\n\n本文です", :ja)
  end

  test "spaced search keywords become natural japanese only for given keywords" do
    out = SeoArticlePipeline.naturalize_query("海外SEO 費用 相場を解説。人件費 vs 外注", ["海外SEO 費用 相場"])
    assert_equal "海外SEOの費用相場を解説。人件費 vs 外注", out
  end

  test "period before a citation moves after it without joining lines" do
    facts = [{ id: "F1", fact: "x", source_title: "t", source_url: "https://a.jp/" }]
    out = SeoArticlePipeline.finalize_body("減ります。[F1]\n### 見出し\n\n本文\n\n## A\n\nx\n\n## B\n\ny\n\n## C\n\nz", { facts: facts }, "child", :ja, {})
    assert_includes out, "減ります［1］。\n\n### 見出し"
  end

  test "keyword spacing variants in headings are naturalized" do
    out = SeoArticlePipeline.naturalize_query("海外SEO 費用相場：英語1言語はいくら？／海外SEO ツール費用", ["海外SEO 費用 相場"])
    assert_equal "海外SEOの費用相場：英語1言語はいくら？／海外SEOのツール費用", out
  end

  test "repeated citation numbers in one paragraph are reduced to the first" do
    out = SeoArticlePipeline.dedupe_citations_per_paragraph("A［2］。B［2］。C［3］。\n\nD［2］。")
    assert_equal "A［2］。B。C［3］。\n\nD［2］。", out
  end
end
