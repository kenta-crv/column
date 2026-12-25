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
  test "a keyword field with four or more words uses only the first two as the search phrase" do
    assert_equal "AI記事生成 失敗原因", SeoArticlePipeline.primary_keyword("AI記事生成 失敗原因 SEO記事 ピラー記事 クラスター記事")
    assert_equal "海外SEO 費用 相場", SeoArticlePipeline.primary_keyword("海外SEO 費用 相場")
    assert_nil SeoArticlePipeline.primary_keyword(" ")
  end

  test "tag lists are not joined into one phrase" do
    out = SeoArticlePipeline.naturalize_query("AI記事生成 失敗原因 SEO記事 ピラー記事", ["AI記事生成 失敗原因 SEO記事 ピラー記事"])
    assert_equal "AI記事生成 失敗原因 SEO記事 ピラー記事", out
  end

  test "joined keyword tags are detected and cap the score" do
    column = Struct.new(:keyword).new("AI記事生成 失敗原因 SEO記事 ピラー記事 クラスター記事 コンテンツSEO")
    tags = SeoArticlePipeline.keyword_tag_words(column, [])
    body = "独自性が大切です。AI記事生成の失敗原因SEO記事ピラー記事クラスター記事コンテンツSEOの観点から。ピラー記事とクラスター記事を分けます。"
    assert_equal ["AI記事生成の失敗原因SEO記事ピラー記事クラスター記事コンテンツSEO"], SeoArticlePipeline.keyword_run_ons(body, tags)

    evaluation = { overall_score: 82.0, metrics: { axes: { "seo" => { score: 18, note: "" } }, feedback: "良い" } }
    checked = SeoArticlePipeline.apply_mechanical_checks(evaluation, body, tags)
    assert_equal 50.0, checked[:overall_score]
    assert_equal 5, checked[:metrics][:axes]["seo"][:score]
    assert_equal 82.0, evaluation[:overall_score]
  end

  test "natural sentences with tag words are not flagged" do
    column = Struct.new(:keyword).new("AI記事生成 失敗原因 SEO記事 ピラー記事 クラスター記事")
    tags = SeoArticlePipeline.keyword_tag_words(column, [])
    assert_empty SeoArticlePipeline.keyword_run_ons("ピラー記事とクラスター記事の役割を分け、SEO記事を整理します。", tags)
  end

  test "ordinary three word phrases are not treated as keyword stuffing" do
    tags = %w[自販機 設置 費用 補充 頻度]
    assert_empty SeoArticlePipeline.keyword_run_ons("自販機の設置費用と、自販機の補充頻度を説明します。", tags)
  end

  test "source year limit comes from the genre notes and the article prompt" do
    assert_nil SeoArticlePipeline.source_min_year("普通の前提", nil)
    assert_equal 2025, SeoArticlePipeline.source_min_year("2025年以降に公開または更新された資料だけ", nil)
    assert_equal 2026, SeoArticlePipeline.source_min_year("2025年以降に公開", "価格は2026年以降に公開された資料だけ")
  end

  test "old or undated market facts are dropped but current laws stay" do
    fresh = ->(h) { SeoArticlePipeline.fresh_fact?({ fact: "説明", kind: "general", source_date: nil }.merge(h), 2025) }
    assert fresh.call(kind: "market", fact: "約195万台", source_date: "2026-11")
    refute fresh.call(kind: "market", fact: "約247万台", source_date: "2024-04")
    refute fresh.call(kind: "market", fact: "設置費用の目安")
    refute fresh.call(fact: "電気代は月2,000円")
    refute fresh.call(fact: "2020年の台数は200万台", source_date: "2026-01")
    assert fresh.call(kind: "law", fact: "1996年の規格", source_date: "1996-01")
    assert fresh.call(fact: "補充の手順の説明")
    refute fresh.call(fact: "設置費用は一切かからない")
    assert fresh.call(kind: "spec", fact: "幅1161mm、収容本数は500本")
    refute fresh.call(kind: "spec", fact: "本体価格は80万円")
  end

  test "page date is read from metadata, labels, pdf and url" do
    assert_equal "2025-09", SeoArticlePipeline.page_date('<script type="application/ld+json">{"datePublished":"2023-01-05","dateModified":"2025-09-17"}</script>', "https://a.jp/")
    assert_equal "2026-03", SeoArticlePipeline.page_date("<p>最終更新日：2026年3月2日</p>", "https://a.jp/")
    assert_equal "2024-04", SeoArticlePipeline.page_date("<p>本文</p>", "https://a.jp/2024/04/x")
    assert_equal "2025-11", SeoArticlePipeline.page_date("%PDF-1.4 /CreationDate (D:20251104)", "https://a.jp/x.pdf")
    assert_nil SeoArticlePipeline.page_date("<p>本文</p>", "https://a.jp/")
  end

  test "facts given in the article prompt are always kept and numbered first" do
    prompt = "読者は設置先。\n・台数は2025年末に約195万台（[現代ビジネス](https://gendai.media/articles/-/172652)、飲料総研の調べ）\n・出典なしの話\nこの動きを書く。"
    column = Struct.new(:prompt).new(prompt)
    facts = SeoArticlePipeline.with_prompt_facts(column, [{ id: "F1", fact: "別の事実", source_title: "A", source_url: "https://a.jp/" }])
    assert_equal %w[F1 F2], facts.map { |f| f[:id] }
    assert_equal "台数は2025年末に約195万台（飲料総研の調べ）", facts.first[:fact]
    assert_equal "https://gendai.media/articles/-/172652", facts.first[:source_url]
    assert_includes SeoArticlePipeline.facts_block(facts).lines.first, "※必ず使う"
    refute_includes SeoArticlePipeline.facts_block(facts).lines.last, "※必ず使う"
    assert_equal "読者は設置先。\n・出典なしの話\nこの動きを書く。", SeoArticlePipeline.research_instructions(prompt)
    assert_empty SeoArticlePipeline.with_prompt_facts(Struct.new(:prompt).new(nil), [])
  end
end
