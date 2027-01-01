# frozen_string_literal: true

require "test_helper"

# 有料のAIは一切呼ばない。AIの応答はすべて試験用の固定の文に置き換える
class SeoArticleCompetitionTest < ActiveSupport::TestCase
  P = SeoArticlePipeline
  REQS = (1..5).map { |i| { id: "C#{i}", question: "疑問#{i}", best: "手順を#{i}つ示す", pages: [1] } }.freeze
  PAGES = (1..3).map { |i| { rank: i, title: "上位#{i}", url: "https://top#{i}.example/a", chars: 9_000, text: "上位記事#{i}の本文", headings: ["H2 見出し"] } }.freeze

  def sentence(i)
    "疑問#{i}への答えとして、最初に確認する順番と判断の基準を具体的に説明している文です。"
  end

  def article(answered, extra: true)
    parts = answered.map { |i| "## 見出し#{i}\n\n#{sentence(i)}" }
    parts << "## 独自の見出し\n\n上位の記事には書かれていない、担当者がすぐ使える確認の順番をここで示しています。" if extra
    "冒頭の結論です。\n\n#{parts.join("\n\n")}"
  end

  # 本文に答えの文があれば勝ち・同等、無ければ負けと答える判定役
  def judge(prompt)
    body = prompt[/＝＝ 新しい記事 ＝＝\n(.*)\n＝＝ 新しい記事 ここまで/m, 1].to_s
    items = REQS.map do |r|
      i = r[:id][1..].to_i
      body.include?(sentence(i)) ? { "id" => r[:id], "verdict" => (i == 1 ? "win" : "even"), "quote" => sentence(i) } : { "id" => r[:id], "verdict" => "lose", "quote" => "", "missing" => "#{r[:question]}の手順" }
    end
    extra = "上位の記事には書かれていない、担当者がすぐ使える確認の順番をここで示しています。"
    { "items" => items, "extras" => body.include?(extra) ? [{ "point" => "確認の順番", "quote" => extra }] : [] }
  end

  def with_stubs(stubs)
    singleton = P.singleton_class
    originals = stubs.keys.index_with { |name| singleton.instance_method(name) }
    stubs.each { |name, impl| singleton.define_method(name, &impl) }
    yield
  ensure
    originals.each { |name, m| singleton.define_method(name, m) }
  end

  test "上位記事が3本そろわなければ比べられないとして止める" do
    assert_raises(SeoArticleCompetition::NotComparableError) { P.ensure_comparable!(PAGES.first(2)) }
    assert_nil P.ensure_comparable!(PAGES)
  end

  test "本文の文章・表・箇条書きを読み、見出しだけの取得にしない" do
    html = "<html><body><nav>メニュー</nav><article><h2>費用</h2><p>#{"月の費用は人数で変わります。" * 60}</p><table><tr><th>形</th><th>費用</th></tr><tr><td>固定</td><td>人数で決まる</td></tr></table><h2>選び方</h2><ul><li>契約の条件を見る</li></ul></article></body></html>"
    page = P.parse_page_outline(html, "https://a.example/")
    assert_includes page[:text], "月の費用は人数で変わります。"
    assert_includes page[:text], "固定 | 人数で決まる"
    assert_includes page[:text], "- 契約の条件を見る"
    refute_includes page[:text], "メニュー"
  end

  test "構成に割り当てられていない項目を見つける" do
    outline = [{ "requirements" => %w[C1 C2] }, { "requirements" => ["C4"] }]
    assert_equal %w[C3 C5], P.missing_requirements(outline, REQS).map { |r| r[:id] }
  end

  test "根拠の文が本文に無い勝ちと、答えの返らない項目は負けにする" do
    body = article([1, 2])
    data = { "items" => [
      { "id" => "C1", "verdict" => "win", "quote" => sentence(1) },
      { "id" => "C2", "verdict" => "win", "quote" => "本文には書かれていない、判定役が作った根拠の文です。" },
      { "id" => "C3", "verdict" => "even", "quote" => "" }
    ], "extras" => [{ "point" => "作り話", "quote" => "これも本文には存在しない文なので数えない。" }] }
    result = P.build_comparison(data, P.article_text(body), PAGES, REQS)
    assert_equal %w[win lose lose lose lose], result[:items].map { |i| i[:verdict] }
    assert_equal 1, result[:win]
    refute result[:passed]
  end

  test "負けが0でも、勝ちが足りなければ合格にしない" do
    body = article([1, 2, 3, 4, 5], extra: false)
    items = REQS.map { |r| { "id" => r[:id], "verdict" => "even", "quote" => sentence(r[:id][1..].to_i) } }
    refute P.build_comparison({ "items" => items }, P.article_text(body), PAGES, REQS)[:passed]
  end

  test "加筆は指定の段落の後に入り、元の段落は1つも消えない" do
    blocks = %w[A B C]
    out = P.apply_inserts(blocks, [{ "after_block" => 2, "text" => "B1" }, { "after_block" => 2, "text" => "B2" }])
    assert_equal "A\n\nB\n\nB1\n\nB2\n\nC", out
  end

  test "指示文に文字数の目標・上限が残っていない" do
    column = Column.new(title: "営業KPIとは", article_type: "child", prompt: nil)
    research = P.empty_research.merge(requirements: REQS, competitors: PAGES, market_notes: nil)
    brief = { "outline" => [{ "h2" => "A", "requirements" => ["C1"] }], "faq" => [], "related_keywords" => [], "gaps" => [] }
    brief_text = P.brief_prompt(column, "child", { category: "営業" }, "", research, :ja)
    writing = P.writing_prompt(column, "child", brief, research, :ja)
    en = P.writing_prompt_en(column, "child", brief, research) + P.brief_prompt_en(column, "child", { category: "営業" }, "", research)
    assert_no_match(/target_length|最小限の長さ|全体で約/, brief_text + writing)
    assert_no_match(/target_length|Total length about|shortest length/, en)
    assert_includes writing, "上位記事を超える項目 C1"
    assert_includes brief_text, "C5: 疑問5"
  end

  # 生成の最初から保存までを、固定の応答で通す
  def run_generate(first_article:, inserts:, pages: PAGES, strict: true, score_problems: [], body: "元の本文です。", broken_compare: false)
    judge_role = method(:judge)
    calls = Hash.new(0)
    stubs = {
      research: ->(*) { empty_research.merge(main_keyword: "営業KPI", top_results: []) },
      competitor_pages: ->(*) { pages },
      judge_json: lambda { |prompt|
        if prompt.include?("項目の一覧にしてください")
          calls[:extract] += 1
          { "requirements" => REQS.map { |r| { "question" => r[:question], "best" => r[:best], "pages" => [1] } } }
        else
          calls[:compare] += 1
          raise "AIのエラー" if broken_compare

          judge_role.call(prompt)
        end
      },
      chat: lambda { |prompt, json:, **|
        if prompt.include?("足りない内容を書き足してください")
          calls[:strengthen] += 1
          { "inserts" => inserts }.to_json
        elsif json
          calls[:brief] += 1
          outline = calls[:brief] == 1 ? [%w[C1], %w[C2], %w[C3]] : [%w[C1 C2], %w[C3], %w[C4 C5]]
          { "keyword" => "営業KPI", "outline" => outline.map.with_index(1) { |c, i| { "h2" => "見出し#{i}", "requirements" => c } }, "slug" => "sales-kpi-tracking-guide", "description" => "説明" }.to_json
        else
          calls[:write] += 1
          first_article
        end
      },
      strict_evaluate: ->(*) { calls[:score] += 1; { overall_score: score_problems.empty? ? 88.0 : 40.0, metrics: { axes: {}, feedback: "総評", issues: score_problems, factual_issues: [] } } },
      apply_mechanical_checks: ->(evaluation, *_args, **_kw) { evaluation },
      patch_article: ->(*_args, **_kw) { nil },
      post_json: ->(*_args, **_kw) { raise "有料のAIを呼ぼうとした" }
    }
    column = Column.create!(title: "営業KPIのトラッキング", article_type: "child", genre: "app", body: body, status: "completed")
    error = nil
    with_stubs(stubs) do
      P.generate!(column, strict: strict)
    rescue StandardError => e
      error = e
    end
    [column.reload, error, calls]
  end

  test "負けている項目を加筆して勝った記事だけが保存され、比較の結果が残る" do
    column, error, calls = run_generate(
      first_article: article([1, 2, 3]),
      inserts: [{ "after_block" => 7, "text" => "## 見出し4\n\n#{sentence(4)}\n\n#{sentence(5)}" }]
    )
    assert_nil error
    assert_equal 2, calls[:brief], "割り当て漏れのある構成は作り直させる"
    assert_equal 1, calls[:strengthen]
    assert_includes column.body, sentence(1)
    assert_includes column.body, sentence(5)
    competition = column.evaluation_metrics.deep_stringify_keys["competition"]
    assert_equal 0, competition["lose"]
    assert_equal true, competition["passed"]
    assert_match(/負け0/, column.evaluation_metrics.deep_stringify_keys["feedback"])
  end

  test "加筆しても負けが残る記事は、採点が高くても保存しない" do
    [true, false].each do |strict|
      column, error, calls = run_generate(first_article: article([1, 2, 3]), inserts: [{ "after_block" => 7, "text" => "関係のない段落をここに一つ加えただけの文です。" }], strict: strict)
      assert_kind_of P::QualityGateError, error
      assert_match(/負けている項目: 疑問4/, error.message)
      assert_equal "元の本文です。", column.body
      assert_equal 0, calls[:score], "負けている記事には採点の費用をかけない"
      column.destroy
    end
  end

  test "負けた項目だけを追加で調べ、見つかった事実を使って加筆し、保存する" do
    asked = []
    facts_seen = []
    adder = lambda { |_column, losses, research, _genre, _lang|
      asked << losses.map { |i| i[:id] }
      research[:facts] = [{ id: "F1", fact: "A社の初期費用は5万円", source_title: "A社", source_url: "https://a.example/" }]
    }
    strengthen = P.method(:strengthen_article)
    column = error = nil
    begin
      with_stubs(add_missing_facts: adder, strengthen_article: ->(c, raw, cmp, research, ins) { facts_seen << research[:facts].size; strengthen.call(c, raw, cmp, research, ins) }) do
        column, error, = run_generate(first_article: article([1, 2, 3]), inserts: [{ "after_block" => 7, "text" => "## 見出し4\n\n#{sentence(4)}\n\n#{sentence(5)}" }])
      end
      run = column.reload && ArticleRun.where(column_id: column.id, kind: "saved").first
      assert_equal 3, run.info[:pages].size
      assert_equal 0, run.info[:lose]
      assert_equal "元の本文です。", ArticleRun.find_by(column_id: column.id, kind: "backup").body
    end
    assert_nil error
    assert_equal [%w[C4 C5]], asked
    assert_equal [1], facts_seen
    assert_includes column.body, sentence(5)
  end

  test "本文がある記事が基準に届かないときは、今の本文を変えず、差し替え案として必ず保存する" do
    column, error, = with_stubs(add_missing_facts: ->(*) { [] }) { run_generate(first_article: article([1, 2, 3]), inserts: []) }
    assert_kind_of P::QualityGateError, error
    assert_equal "元の本文です。", column.body
    run = ArticleRun.find_by!(column_id: column.id)
    assert_equal "draft", run.kind
    assert_includes run.body, sentence(1)
    assert_match(/疑問4/, run.message)
    assert_equal %w[https://top1.example/a https://top2.example/a https://top3.example/a], run.info[:pages].map { |p| p[:url] }

    run.adopt!
    assert_includes column.reload.body, sentence(1)
    backup = ArticleRun.find_by!(column_id: column.id, kind: "backup")
    assert_equal "元の本文です。", backup.body
    refute run.adoptable?
    backup.adopt!
    assert_equal "元の本文です。", column.reload.body
  end

  test "新しい記事が基準に届かないときは、公開せずに要確認として記事に保存する" do
    column, error, = with_stubs(add_missing_facts: ->(*) { [] }) { run_generate(first_article: article([1, 2, 3]), inserts: [], strict: false, body: nil) }
    assert_nil error
    assert_includes column.body, sentence(1)
    assert_nil column.published_at
    metrics = column.evaluation_metrics.deep_stringify_keys
    assert_equal true, metrics["needs_check"]
    assert_match(/要確認.*疑問4/, metrics["feedback"])
    assert_equal "review", ArticleRun.find_by!(column_id: column.id).kind
    assert Class.new { include ColumnsHelper }.new.column_needs_check?(column)
  end

  test "書き上げた後にAIのエラーが出ても、本文は残る" do
    column, error, = with_stubs(add_missing_facts: ->(*) { [] }) do
      run_generate(first_article: article([1, 2, 3, 4, 5]), inserts: [], strict: false, body: nil, broken_compare: true)
    end
    assert_nil error
    assert_includes column.body, sentence(5)
    assert_equal "review", ArticleRun.find_by!(column_id: column.id).kind
  end

  test "加筆しても負けが減らなければ、そこで止めて費用をかけない" do
    _column, _error, calls = with_stubs(add_missing_facts: ->(*) { [] }) do
      run_generate(first_article: article([1, 2, 3]), inserts: [{ "after_block" => 7, "text" => "関係のない段落をここに一つ加えただけの文です。" }])
    end
    assert_equal 1, calls[:strengthen]
  end

  test "記録の保存先が無いときは、AIを呼ぶ前に止める" do
    original = ArticleRun.method(:ready?)
    ArticleRun.define_singleton_method(:ready?) { false }
    _column, error, calls = run_generate(first_article: article([1]), inserts: [])
    assert_kind_of ArticleRunReport::NotReadyError, error
    assert_empty calls
  ensure
    ArticleRun.define_singleton_method(:ready?, original)
  end

  test "直していない項目の判定は引き継ぎ、負けた項目だけを比べ直す" do
    prompts = []
    judge_role = method(:judge)
    flip = lambda { |prompt|
      prompts << prompt
      judge_role.call(prompt)
    }
    with_stubs(judge_json: flip) do
      first = P.compare_with_top(Column.new(title: "t"), article([1, 2, 3]), PAGES, REQS)
      assert_equal 2, first[:lose]
      second = P.compare_with_top(Column.new(title: "t"), article([1, 2, 3, 4, 5]), PAGES, REQS, previous: first)
      assert second[:passed]
      assert_equal %w[C1 C2 C3 C4 C5], second[:items].map { |i| i[:id] }
      refute_includes prompts.last, "C1: 疑問1"
      assert_includes prompts.last, "C4: 疑問4"
      # 根拠の文が消えた項目は、引き継がずに比べ直して負けになる
      third = P.compare_with_top(Column.new(title: "t"), article([2, 3, 4, 5]), PAGES, REQS, previous: second)
      assert_equal %w[C1], third[:items].select { |i| i[:verdict] == "lose" }.map { |i| i[:id] }
      count = prompts.size
      assert P.compare_with_top(Column.new(title: "t"), article([1, 2, 3, 4, 5]), PAGES, REQS, previous: second)[:passed]
      assert_equal count, prompts.size, "変わっていなければAIを呼ばない"
    end
  end

  test "追加の調査は、開いたサイトの出典が付いた事実だけを、続きの番号で加える" do
    sent = nil
    response = { "output" => [
      { "type" => "web_search_call", "action" => { "type" => "search", "sources" => [{ "url" => "https://a.example/price" }] } },
      { "type" => "message", "content" => [{ "type" => "output_text", "text" => { facts: [
        { fact: "A社の初期費用は5万円", source_title: "A社", source_url: "https://a.example/price", kind: "general" },
        { fact: "B社の初期費用は10万円", source_title: "B社", source_url: "https://b.example/price", kind: "general" }
      ] }.to_json }] }
    ] }
    research = { facts: [{ id: "F3", fact: "既存", source_title: "x", source_url: "https://x.example" }] }
    with_stubs(post_json: ->(_url, payload, **_kw) { sent = payload; response }) do
      P.add_missing_facts(Column.new(title: "営業代行の費用"), [{ id: "C1", question: "初期費用はいくらか", best: "0円〜100万円", missing: "金額" }], research, { code: "app", genre_data: {} }, :ja)
    end
    assert_equal %w[F3 F4], research[:facts].map { |f| f[:id] }
    assert_includes sent[:input], "初期費用はいくらか"
  end

  test "費用は使った量から計算し、料金の分からないモデルがあれば金額を出さない" do
    report = ArticleRunReport.new(Column.new(title: "t"))
    report.add_usage("gpt-5.6-terra", { "usage" => { "prompt_tokens" => 1_000_000, "completion_tokens" => 100_000, "prompt_tokens_details" => { "cached_tokens" => 500_000 } } })
    report.add_usage("gpt-5.4-mini", { "usage" => { "input_tokens" => 1_000_000, "output_tokens" => 0 }, "output" => [{ "type" => "web_search_call", "action" => { "type" => "search" } }] })
    assert_in_delta 1.0 + 0.1 + 1.2 + 0.75 + 0.01, report.cost_usd, 0.0001
    report.add_usage("unknown", { "usage" => {} })
    assert_nil report.cost_usd
  end

  test "比較で勝っても、採点が基準に届かない記事は保存しない" do
    column, error, = run_generate(first_article: article([1, 2, 3, 4, 5]), inserts: [], strict: false, score_problems: ["事実の問題"])
    assert_kind_of P::QualityGateError, error
    assert_equal "元の本文です。", column.body
  end

  test "上位記事が2本しか読めないときは、構成も執筆もせずに止める" do
    column, error, calls = run_generate(first_article: article([1]), inserts: [], pages: PAGES.first(2))
    assert_kind_of SeoArticleCompetition::NotComparableError, error
    assert_empty calls
    assert_equal "元の本文です。", column.body
  end

  test "指示欄に書いた上位記事のURLを読み取る" do
    column = Column.new(prompt: "読者は経営者\n上位記事: https://a.example/x\n上位記事：https://b.example/y")
    assert_equal %w[https://a.example/x https://b.example/y], P.pinned_pages(column).map { |r| r[:url] }
  end

  test "上位3記事に届かない記事は、生成の処理が自動でやり直されない" do
    column = Column.create!(title: "やり直しの確認", article_type: "child", genre: "app", status: "creating")
    count = 0
    original = ColumnBodyGenerator.method(:generate!)
    ColumnBodyGenerator.define_singleton_method(:generate!) { |*_| count += 1; raise SeoArticlePipeline::QualityGateError.new(0.0, "負けている項目: 疑問1") }
    GenerateColumnBodyJob.perform_now(column.id)
    assert_equal 1, count
    assert_equal "failed", column.reload.generation_status
    assert column.body.blank? || !column.generated_body?
  ensure
    ColumnBodyGenerator.define_singleton_method(:generate!, original)
  end

  test "表が2つ以上ある記事は、1つにするよう指摘する" do
    one = "## 見出し\n\n| a | b |\n|---|:--:|\n| 1 | 2 |\n\n---\n"
    assert_equal 1, P.markdown_table_count(one)
    assert_equal 2, P.markdown_table_count(one + one)
    base = { overall_score: 90.0, metrics: { issues: [], feedback: "" } }
    assert_empty P.apply_mechanical_checks(base, one, [])[:metrics][:issues]
    assert_match(/表が2個ある/, P.apply_mechanical_checks(base, one + one, [])[:metrics][:issues].join)
  end
end
