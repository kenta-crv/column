# frozen_string_literal: true

require "test_helper"

# 有料のAIは一切呼ばない。AIの応答はすべて固定の文に置き換える
class SeoArticleFlowTest < ActiveSupport::TestCase
  P = SeoArticlePipeline
  ANSWERS = {
    "Q1" => "費用は頼む範囲で決まるため、まず電話だけを任せるのか商談まで任せるのかを紙に書き出します。",
    "Q2" => "見積もりを受け取ったら、最低の契約期間に月額を掛けて、途中でやめたときの支払いも確かめます。",
    "Q3" => "成果の数え方は会社ごとに違うので、相手の役職と面談の長さを依頼文に入れておくと揉めません。",
    "Q4" => "初期の準備には名簿づくりと台本づくりが含まれるかを聞き、含まれない分は別の行に足します。"
  }.freeze
  EXTRAS = ["社内の会議でそのまま使える依頼文のひな形をここに載せています。", "半年後に続けるか判断するための早見の基準をまとめています。", "担当者が休んだ週の引き継ぎ方を時系列で示しています。"].freeze

  def with_stubs(stubs)
    singleton = P.singleton_class
    originals = stubs.keys.index_with { |name| singleton.instance_method(name) }
    stubs.each { |name, impl| singleton.define_method(name, &impl) }
    yield
  ensure
    originals.each { |name, m| singleton.define_method(name, m) }
  end

  def page(url)
    { url: url, title: "記事 #{url}", chars: 5_000, text: "本文", headings: ["H2 見出し"] }
  end

  def draft(answers: ANSWERS.keys, extra: EXTRAS, bad: "")
    "冒頭の結論です。この順に進めれば迷いません。\n\n" + answers.each_slice(2).with_index(1).map { |ids, i| "## 章#{i}\n\n#{ids.map { |id| ANSWERS[id] }.join("\n\n")}" }.join("\n\n") +
      "\n\n## 章3\n\n#{extra.join("\n\n")}\n\n#{bad}\n\n## まとめ\n\n- 順番に確かめます。"
  end

  # 番号の違いだけで実際に動く通信役。fail に書いた段階の通信だけを失敗させる
  def ai(calls, first_draft:, fixed: nil, fail: {}, problems: [])
    lambda do |_url, payload, **_|
      text = payload[:input] || payload[:messages].last[:content]
      stage =
        if text.include?("表にしてください") then :questions
        elsif text.include?("に使う材料を") then :facts
        elsif text.include?("記事の設計書をJSONで") then :plan
        elsif text.include?("次の章だけを書き直して") then :fix
        elsif text.include?("設計書どおりに記事本文を") then :draft
        elsif text.include?("確認1：作り話") then :claims
        elsif text.include?("編集長として点検し") then :check
        else :other end
      calls[stage] += 1
      if fail[stage].to_i >= calls[stage]
        remember_error!(fail[:message] || "HTTP 503: busy")
        next nil
      end

      usage = { "prompt_tokens" => 1_000, "completion_tokens" => 500 }
      chat = ->(c) { { "choices" => [{ "message" => { "content" => c.is_a?(String) ? c : c.to_json } }], "usage" => usage } }
      case stage
      when :questions
        chat.call("questions" => (1..4).map { |i| { "question" => "疑問#{i}", "best" => "手順を示す", "need" => "公式の料金", "pages" => [1, 2], "core" => i == 1 } } + [{ "question" => "細かい疑問", "best" => "少し触れる", "pages" => [3] }])
      when :facts
        { "usage" => usage, "output" => [
          { "type" => "web_search_call", "action" => { "type" => "search", "sources" => [{ "url" => "https://a.example/price" }] } },
          { "type" => "message", "content" => [{ "type" => "output_text", "text" => { facts: [{ for: ["Q4"], fact: "A社の初期費用は5万円", source_title: "A社", source_url: "https://a.example/price", kind: "general" }] }.to_json }] }
        ] }
      when :plan
        chat.call("keyword" => "営業代行 費用", "answer" => "結論", "description" => "説明", "slug" => "sales-cost-guide-test", "related_keywords" => [],
                  "outline" => [{ "h2" => "章1", "requirements" => %w[Q1 Q2], "facts" => ["F1"], "format" => "table" }, { "h2" => "章2", "requirements" => %w[Q2 Q3 Q4], "facts" => ["F1"], "format" => "table" }, { "h2" => "章3", "requirements" => [], "example" => "依頼文のひな形" }],
                  "unique" => [{ "point" => "依頼文", "h2" => "章3" }], "faq" => [])
      when :draft then chat.call(first_draft)
      when :fix then chat.call("chapters" => fixed || [])
      when :claims then chat.call("unsupported" => [])
      when :check
        body = text[/【記事本文（全文）】\n(.*?)\n【出力/m, 1].to_s
        chat.call("problems" => problems, "feedback" => "総評",
                  "answers" => ANSWERS.map { |id, a| body.include?(a) ? { "id" => id, "verdict" => "win", "quote" => a } : { "id" => id, "verdict" => "lose", "missing" => "#{id}の手順" } },
                  "extras" => EXTRAS.select { |e| body.include?(e) }.map { |e| { "point" => e, "quote" => e } })
      else chat.call("{}")
      end
    end
  end

  def run_article(body: nil, strict: false, resume: nil, column: nil, ranking: nil, pages: nil, **options)
    calls = options[:calls] || Hash.new(0)
    column ||= Column.create!(title: "営業代行の費用", article_type: "child", genre: "app", body: body, status: "completed", keyword: "営業代行 費用")
    test = self
    error = nil
    stubs = {
      post_json: ai(calls, **{ first_draft: draft }.merge(options.except(:calls))),
      search_ranking: ranking || ->(_q) { [(1..5).map { |i| { "title" => "", "url" => "https://top#{i}.example/article" } }, []] },
      fetch_page_outline: pages || ->(url, **_) { test.page(url) }
    }
    # 通信役は使用量の記録も行う（本物の post_json と同じ）
    role = stubs[:post_json]
    stubs[:post_json] = ->(url, payload, **kw) { r = instance_exec(url, payload, **kw, &role); ArticleRunReport.current&.add_usage(payload[:model], r) if r; r }
    with_stubs(stubs) do
      P.generate!(column, strict: strict, resume: resume)
    rescue StandardError => e
      error = e
    end
    [column.reload, error, calls, ArticleRun.where(column_id: column.id).where.not(kind: "backup").order(:id).last]
  end

  test "合格した記事は1回で保存され、全文の読み込みは1回だけ" do
    column, error, calls, run = run_article
    assert_nil error
    assert_equal "saved", run.kind
    assert_includes column.body, ANSWERS["Q4"]
    assert_nil column.published_at
    assert_equal({ questions: 1, facts: 1, plan: 1, draft: 1, check: 2 }, calls.to_h)
    assert_equal 3, run.info[:pages].size
    assert_operator run.info[:cost_usd], :>, 0
  end

  test "不合格でも新しい記事は必ず保存し、直すのは問題のある章だけ1回" do
    fixed = [{ "index" => 2, "text" => "## 章2\n\n直したつもりの文章ですが、まだ疑問への答えが足りない状態のまま終わっています。読者は次に何をすればよいか分かりません。まだ足りません。" }]
    column, error, calls, run = run_article(first_draft: draft(answers: %w[Q1 Q2 Q3]), fixed: fixed)
    assert_nil error
    assert_equal "review", run.kind
    assert_equal 1, calls[:fix]
    assert_includes column.body, ANSWERS["Q1"]
    assert_equal true, column.evaluation_metrics.deep_stringify_keys["needs_check"]
    assert_match(/疑問4/, run.info[:problems].join)
    assert run.improvable?
  end

  test "足りない章だけを直して合格すれば、その本文で保存する" do
    fixed = [{ "index" => 2, "text" => "## 章2\n\n#{ANSWERS["Q3"]}\n\n#{ANSWERS["Q4"]}" }]
    column, error, _calls, run = run_article(first_draft: draft(answers: %w[Q1 Q2 Q3]), fixed: fixed)
    assert_nil error
    assert_equal "saved", run.kind
    assert_includes column.body, ANSWERS["Q4"]
    assert_equal 1, column.body.scan(ANSWERS["Q3"]).size
  end

  test "公開中の本文がある記事の不合格は、今の本文を変えずに差し替え案として保存する" do
    column, error, _calls, run = run_article(body: "元の本文です。", strict: true, first_draft: draft(answers: %w[Q1 Q2]))
    assert_kind_of P::QualityGateError, error
    assert_equal "元の本文です。", column.body
    assert_equal "draft", run.kind
    assert_includes run.body, ANSWERS["Q1"]
  end

  test "どの段階でAIが混雑しても、済んだ分を残して待ち、続きから再開して保存する" do
    %i[questions facts plan draft check].each do |stage|
      calls = Hash.new(0)
      failures = { stage => (%i[draft plan].include?(stage) ? 2 : (stage == :check ? 3 : 1)) }
      column, error, _, run = run_article(calls: calls, fail: failures)
      assert_kind_of SeoArticleFlow::WaitError, error, stage
      assert_equal "waiting", run.kind, stage
      assert_in_delta 5.minutes.from_now.to_f, run.retry_at.to_f, 30
      before = calls.dup
      column, error, _, again = run_article(column: column, calls: calls, resume: run)
      assert_nil error, stage
      assert_equal run.id, again.id
      assert_equal "saved", again.kind, stage
      assert_includes column.body, ANSWERS["Q4"]
      %i[questions facts plan draft].take_while { |s| s != stage }.each { |s| assert_equal before[s], calls[s], "#{stage}で止まった後、#{s}の費用を二度かけない" }
    end
  end

  test "残高がなくなったときは、何をすればよいかを残して待つ" do
    _column, error, _calls, run = run_article(fail: { draft: 2, message: "HTTP 429: You have no credits remaining." })
    assert_kind_of SeoArticleFlow::WaitError, error
    assert_match(/残高を追加すると、自動で/, run.message)
  end

  test "待っている記録を自動で再開する。同じ記録は1回しか取らない" do
    column, _error, calls, run = run_article(fail: { draft: 2 })
    assert_nil ArticleResumer.claim, "時刻になるまでは再開しない"
    run.update!(retry_at: 1.minute.ago)
    taken = ArticleResumer.claim
    assert_equal run.id, taken.id
    assert_nil ArticleResumer.claim
    test = self
    role = ai(calls, first_draft: draft)
    with_stubs(post_json: ->(url, payload, **kw) { instance_exec(url, payload, **kw, &role) }, fetch_page_outline: ->(url, **_) { test.page(url) }) do
      ensure_image = GenerateColumnBodyJob.instance_method(:ensure_column_image!)
      GenerateColumnBodyJob.define_method(:ensure_column_image!) { |_c| nil }
      ArticleResumer.resume(taken)
    ensure
      GenerateColumnBodyJob.define_method(:ensure_column_image!, ensure_image)
    end
    assert_equal "saved", run.reload.kind
    assert_includes column.reload.body, ANSWERS["Q4"]
    assert_equal "completed", column.generation_status
  end

  test "サーバーの再起動で途切れた記録も再開の対象になる" do
    column = Column.create!(title: "t", article_type: "child", genre: "app")
    run = ArticleRun.create!(column_id: column.id, title: "t", kind: "running", progress: {}, report: {})
    assert_nil ArticleResumer.claim
    run.update_columns(updated_at: 30.minutes.ago)
    assert_equal run.id, ArticleResumer.claim.id
  end

  test "読めない記事と短い料金ページは飛ばし、必ず3本そろえる" do
    pages = lambda { |url, **_|
      next nil if url.include?("top1")
      next { url: url, title: "料金", chars: 1_342, text: "短い", headings: [] } if url.include?("top2")

      { url: url, title: url, chars: 5_000, text: "本文", headings: [] }
    }
    ranking = lambda { |q|
      q == "営業代行 費用" ? [(1..4).map { |i| { "title" => "", "url" => "https://top#{i}.example/article" } }, ["営業代行 相場"]] : [[{ "title" => "", "url" => "https://other.example/article" }], []]
    }
    _column, error, _calls, run = run_article(pages: pages, ranking: ranking)
    assert_nil error
    assert_equal %w[https://top3.example/article https://top4.example/article https://other.example/article], run.info[:pages].map { |p| p[:url] }
  end

  test "上位記事がどうしても読めなくても、くり返した後は止まらずに保存する" do
    none = ->(_url, **_) { nil }
    column, error, calls, run = run_article(pages: none)
    assert_kind_of SeoArticleFlow::WaitError, error
    2.times { _c, error, _, run = run_article(column: column, calls: calls, resume: run, pages: none) }
    column, error, _, run = run_article(column: column, calls: calls, resume: run, pages: none)
    assert_nil error
    assert_includes column.body, ANSWERS["Q1"]
  end

  test "費用の上限に近いときは、直しを省いて保存する" do
    ENV["ARTICLE_BUDGET_USD"] = "0.05"
    column, error, calls, run = run_article(first_draft: draft(answers: %w[Q1 Q2]))
    assert_nil error
    assert_equal 0, calls[:fix]
    assert_equal "review", run.kind
    assert_includes column.body, ANSWERS["Q1"]
  ensure
    ENV.delete("ARTICLE_BUDGET_USD")
  end

  test "言い訳・材料に無い金額・くり返し・2つ目の表を自動で直す" do
    research = { facts: [{ id: "F1", fact: "A社の初期費用は5万円、月額は20万円" }], market_notes: "" }
    raw = <<~MD
      ## 相場

      A社の初期費用は50,000円です。[F1] 公開情報だけで市場全体の中心期間を断定することはできません。一般的な月額は35万円です。

      営業代行について、契約から稼働開始までに要する一律の期間を示す根拠は、確認できる公開情報にはありません。

      | 形 | 金額 |
      |---|---|
      | A | 5万円 |

      ### 計算例

      例として、固定費20万円に1件2万円を20件足すと60万円です。

      ## 比べ方

      見積もりは、同じ依頼の範囲と成果の条件にそろえてから、総額を並べて比べます。

      | 形 | 向く会社 |
      |---|---|
      | 固定 | 続けたい会社 |

      ## 選び方

      見積もりは、同じ依頼の範囲と成果の条件にそろえてから、総額を並べて比べましょう。

      ## 空の章
    MD
    text, removed = P.clean_article(raw, research, [], Column.new(title: "費用"))
    assert_includes text, "50,000円"
    assert_includes text, "60万円", "計算例の数字は残す"
    refute_match(/断定|根拠は|35万円|空の章|選び方/, text)
    assert_equal 1, P.markdown_table_count(text)
    assert_includes text, "- 固定：向く会社は続けたい会社"
    assert_operator removed.size, :>=, 4
  end

  test "「。」で終わらない行（箇条書き・計算式）を消さない" do
    raw = <<~MD.strip
      ## 総費用の出し方

      1. 比較する期間を決めます。
      2. 次の式で計算します。
         **総費用＝初期費用＋月額×3＋追加費用**
      3. 受注数で割る

      - [ ] 課金の単位を確認する
      - [ ] 追加費用の条件を確認する
      - [ ] 解約時の精算を確認する
    MD
    text, removed = P.clean_article(raw, { facts: [], market_notes: "" }, [], Column.new(title: "費用"))
    assert_equal raw.lines.map(&:strip), text.lines.map(&:strip)
    assert_empty removed
  end

  test "1つの疑問・1つの材料は1つの章だけに割り当て、漏れは自動で入れる" do
    must = (1..4).map { |i| { "id" => "Q#{i}", "question" => "疑問#{i}" } }
    research = { facts: [{ id: "F1", for: ["Q4"] }, { id: "F2", for: ["Q3"] }] }
    plan = P.tidy_plan({ "outline" => [{ "h2" => "a", "requirements" => %w[Q1 Q2], "facts" => ["F1"], "format" => "table" }, { "h2" => "b", "requirements" => %w[Q2 Q3], "facts" => %w[F1 F9], "format" => "table" }] }, must, research, [])
    assert_equal %w[Q1 Q2 Q3 Q4], plan["outline"].flat_map { |h| h["requirements"] }.sort
    assert_equal %w[F1 F2], plan["outline"].flat_map { |h| h["facts"] }.sort
    assert_equal 1, plan["outline"].count { |h| h["format"] == "table" }
  end

  test "「足りない章だけ直す」は、調べ直さずに直して保存する。元の本文も残る" do
    column, _e, _calls, run = run_article(first_draft: draft(answers: %w[Q1 Q2 Q3]))
    improve = run.start_improve!
    calls = Hash.new(0)
    role = ai(calls, first_draft: "", fixed: [{ "index" => 2, "text" => "## 章2\n\n#{ANSWERS["Q3"]}\n\n#{ANSWERS["Q4"]}" }])
    with_stubs(post_json: ->(url, payload, **kw) { instance_exec(url, payload, **kw, &role) }) { ArticleResumer.resume(improve) }
    assert_equal "saved", improve.reload.kind
    assert_includes column.reload.body, ANSWERS["Q4"]
    assert_equal({ fix: 1, check: 1 }, calls.to_h)
    assert ArticleRun.where(column_id: column.id, kind: "backup").exists?
  end

  test "Serperの検索順位をそのままの順で使い、鍵が無ければAIの検索に切り替える" do
    response = { "organic" => [{ "position" => 2, "title" => "b", "link" => "https://b.example/x" }, { "position" => 1, "title" => "a", "link" => "https://a.example/x" }], "relatedSearches" => [{ "query" => "営業代行 相場" }] }
    ENV["SERPER_API_KEY"] = "k"
    with_stubs(post_json: ->(url, *_a, **_k) { url.include?("serper") ? response : raise("呼ばない") }) do
      results, related = P.search_ranking("営業代行 費用")
      assert_equal %w[https://a.example/x https://b.example/x], results.map { |r| r["url"] }
      assert_equal ["営業代行 相場"], related
    end
    ENV.delete("SERPER_API_KEY")
    with_stubs(ai_ranking: ->(_q) { [{ "url" => "https://c.example/x" }] }) { assert_equal "https://c.example/x", P.search_ranking("x").first.first["url"] }
  ensure
    ENV.delete("SERPER_API_KEY")
  end

  test "本文にも上位記事向けの注文にも、作り方の説明が混ざらない" do
    column = Column.new(title: "営業KPIとは", article_type: "child", prompt: nil)
    research = P.empty_research.merge(requirements: [{ id: "Q1", question: "疑問1", best: "" }], market_notes: nil)
    brief = { "outline" => [{ "h2" => "A", "requirements" => ["Q1"] }], "faq" => [], "related_keywords" => [], "gaps" => [] }
    writing = P.writing_prompt(column, "child", brief, research, :ja)
    assert_includes writing, "必ず答える疑問 Q1: 疑問1"
    assert_no_match(/上位の水準|target_length|全体で約/, writing)
  end
end
