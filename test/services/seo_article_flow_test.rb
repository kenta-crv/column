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
    { url: url, title: "記事 #{url}", chars: 5_000, text: url.include?("okurite.pro") ? "月額49,800円" : "本文", headings: ["H2 見出し"] }
  end

  def draft(answers: ANSWERS.keys, extra: EXTRAS, bad: "")
    "冒頭の結論です。この順に進めれば迷いません。\n\n" + answers.each_slice(2).with_index(1).map { |ids, i| "## 章#{i}\n\n#{ids.map { |id| ANSWERS[id] }.join("\n\n")}" }.join("\n\n") +
      "\n\n## 章3\n\n#{extra.join("\n\n")}\n\n#{bad}\n\n## まとめ\n\n- 順番に確かめます。"
  end

  # 番号の違いだけで実際に動く通信役。fail に書いた段階の通信だけを失敗させる
  def ai(calls, first_draft:, fixed: nil, fail: {}, problems: [], verdicts: {})
    lambda do |_url, payload, **_|
      text = payload[:input] || payload[:messages].last[:content]
      stage =
        if text.include?("表にしてください") then :questions
        elsif text.include?("に使う材料を") then :facts
        elsif text.include?("記事の設計書をJSONで") then :plan
        elsif text.include?("次の章だけを書き直して") then :fix
        elsif text.include?("設計書どおりに記事本文を") then :draft
        elsif text.include?("確認1：作り話") then :claims
        elsif text.include?("自社サービスのページです") then :own
        elsif text.include?("次の記事を最後まで読み、判定して") then :compare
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
        chat.call("questions" => (1..4).map { |i| { "question" => "疑問#{i}#{"：費用はいくらか" if i == 1}", "best" => "手順を示す", "need" => "公式の料金", "pages" => [1, 2], "core" => i == 1 } } + [{ "question" => "細かい疑問", "best" => "少し触れる", "pages" => [3] }])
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
      when :own then chat.call("facts" => ["Okuriteのスタンダードプランは月額49,800円", "Okuriteは月99,999件まで"])
      when :check, :compare
        body = text[/【記事(?:本文（全文）)?】\n(.*?)\n【(?:出力|上位記事との比較)/m, 1].to_s
        chat.call("problems" => problems, "feedback" => "総評",
                  "answers" => ANSWERS.map { |id, a| body.include?(a) ? { "id" => id, "verdict" => verdicts.fetch(id, "win"), "quote" => a } : { "id" => id, "verdict" => "lose", "missing" => "#{id}の手順" } },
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
    assert_equal({ questions: 1, own: 1, facts: 2, plan: 1, draft: 1, check: 1, claims: 1 }, calls.to_h, "材料の無い疑問があるので、調べるのは2回")
    assert_equal 3, run.info[:pages].size
    assert_operator run.info[:cost_usd], :>, 0
  end

  test "不合格でも新しい記事は必ず保存し、直すのは問題のある章だけ1回" do
    fixed = [{ "index" => 2, "text" => "## 章2\n\n直したつもりの文章ですが、まだ疑問への答えが足りない状態のまま終わっています。読者は次に何をすればよいか分かりません。まだ足りません。どの順番で進めるかも書かれていません。" }]
    column, error, calls, run = run_article(first_draft: draft(answers: %w[Q1 Q2 Q3]), fixed: fixed)
    assert_nil error
    assert_equal "review", run.kind
    assert_equal 1, calls[:fix]
    assert_equal 2, calls[:check], "書いた後と直した後に1回ずつ"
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

  test "必ず答える疑問に負けが無ければ、勝ちの数が少なくても合格にし、直さない" do
    verdicts = { "Q1" => "even", "Q2" => "even", "Q3" => "even" }
    _column, error, calls, run = run_article(verdicts: verdicts)
    assert_nil error
    assert_equal "saved", run.kind
    assert_equal 0, calls[:fix].to_i
    assert_no_match(/上位記事に勝っている疑問が/, run.info[:problems].to_a.join)
  end

  test "同じ列挙が3つ以上の段落でくり返されていれば問題にし、2回目以降の章を直す" do
    list = "見積書、発注書、納品書、請求書、領収書の5つを必ず同じ順番でそろえておく"
    raw = "## A\n\nまず#{list}。\n\n## B\n\n次に#{list}ことが大切です。\n\n## C\n\n最後も#{list}。"
    problems = P.repeated_points(raw)
    assert_match(/同じ内容のくり返し/, problems.join)
    best = { "comparison" => { "items" => [], "extras" => [], "win" => 0 }, "problems" => problems, "metrics" => {} }
    assert_equal [1, 2], P.chapters_to_fix(P.split_chapters(raw), best, { "outline" => [] }).keys.sort
    assert_empty P.repeated_points("## A\n\n普通の文章です。\n\n## B\n\n別の文章です。")
  end

  test "公開中の記事より内容が大きく減る差し替えは合格にしない" do
    column, error, _calls, run = run_article(body: "今の記事の文章です。" * 400, strict: true)
    assert_kind_of P::QualityGateError, error
    assert_equal "draft", run.kind
    assert_match(/内容が大きく減っている/, run.info[:problems].join)
    assert_includes column.body, "今の記事の文章です。"
  end

  test "自社の情報はサービスページから取り、ページに無い数字は使わない" do
    _column, _e, _calls, run = run_article
    assert_equal ["Okuriteのスタンダードプランは月額49,800円"], run.progress["own"]["list"]
  end

  test "同業他社の会社名とリンクは参考資料に出さず、官公庁の資料は出す" do
    facts = P.flow_research(Column.new(title: "費用"), [], { "list" => [
      { "id" => "F1", "fact" => "A社は月20万円", "source_title" => "A社 料金", "source_url" => "https://a.example/price", "kind" => "vendor" },
      { "id" => "F2", "fact" => "届出が要る", "source_title" => "厚生労働省", "source_url" => "https://www.mhlw.go.jp/x", "kind" => "law" }] }, "")[:facts]
    body = P.apply_citations("月20万円の会社があります。[F1]\n\n届出をします。[F2]", facts, :ja)
    refute_includes body, "a.example"
    assert_match(/公式サイトで確認した内容/, body)
    assert_includes body, "1. [厚生労働省](https://www.mhlw.go.jp/x)"
    assert_includes P.citation_sources(body, facts), "A社は月20万円"
  end

  test "書き直しの番号が間違っていても、別の章に上書きしない" do
    fixed = [{ "index" => 1, "text" => "## 章2\n\n#{ANSWERS["Q3"]}\n\n#{ANSWERS["Q4"]}" }]
    column, error, _calls, run = run_article(first_draft: draft(answers: %w[Q1 Q2 Q3]), fixed: fixed)
    assert_nil error
    assert_equal "saved", run.kind
    assert_equal 1, column.body.scan("## 章1").size
    assert_equal 1, column.body.scan("## 章2").size
    assert_includes column.body, ANSWERS["Q1"]
  end

  test "直していない箇所の評価は、直した後の1回の判定だけでは上がらない" do
    item = ->(id, v, q) { { id: id, question: id, must: true, verdict: v, quote: q, best: "", reason: "", missing: "" } }
    best = { "body" => "#{ANSWERS["Q1"]}\n\n#{ANSWERS["Q2"]}", "comparison" => { items: [item.("Q1", "even", ANSWERS["Q1"]), item.("Q2", "even", ANSWERS["Q2"])], win: 0, even: 2, lose: 0 } }
    fixed = { "problems" => [], "passed" => true, "comparison" => { items: [item.("Q1", "win", ANSWERS["Q1"]), item.("Q2", "win", ANSWERS["Q3"])], win: 2, even: 0, lose: 0 } }
    result = P.keep_strict_verdicts(fixed, best)
    assert_equal %w[even win], result["comparison"][:items].map { |i| i[:verdict] }
    assert_equal 1, result["comparison"][:win]
    assert result["passed"]
  end

  test "くり返しを消して答えが途中で切れる質問は、質問ごと消す" do
    raw = "## 章\n\n受注が伸びないときは、先に失注の中身を見ます。価格、商材の適合、決裁者不在、提案内容が原因なら、商談の設計や提案の内容を見直します。\n\n## よくある質問\n\n### 受注率が低い場合も任せますか？\n\n理由を分類します。価格、商材の適合、決裁者不在、提案内容が原因なら、商談の設計や提案の内容を見直します。\n\n### 短期でも頼めますか？\n\n会社によって違うため、先に聞きます。"
    text, = P.clean_article(raw, { facts: [], market_notes: "" }, [], Column.new(title: "費用"))
    refute_includes text, "受注率が低い場合も"
    assert_includes text, "短期でも頼めますか？"
  end

  test "箇条書きをまとめた引用は根拠と認め、本文に無い引用は認めない" do
    body = "### 任せられる業務は8つに分けられる\n\n- 探す：対象にする会社の条件決め\n- 連絡する：最初の電話\n- 聞く：困りごとの確認\n- 育てる：定期的な連絡\n- 渡す：日程調整\n- 記録する：表への入力\n- 直す：話す内容の書き直し\n- 残す：手順書の作成\n\n" + "費用は時間と人数で決まります。契約の前に総額を出して比べてください。" * 30
    flat = P.squash(body)
    assert P.quoted?(flat, "任せられる業務は8つに分けられる。探す、連絡する、聞く、育てる、渡す、記録する、直す、残す。")
    refute P.quoted?(flat, "稼働開始までの期間は会社ごとに異なり、最短で2週間から1か月ほどかかります。")
    refute P.quoted?(flat, "成果報酬型はアポイント1件の単価が高く、件数が増えると固定報酬型より高くなります。")
  end

  test "続きが抜けた文を見つける" do
    assert_equal 1, P.unfinished_parts("## a\n\n1. 期間を決めます。\n2. 次の式で総費用を計算します。\n3. 件数で割ります。").size
    assert_empty P.unfinished_parts("## a\n\n1. 期間を決めます。\n2. 次の式で総費用を計算します。\n   **総費用＝初期費用＋月額**\n3. 件数で割ります。")
    assert_equal 1, P.unfinished_parts("確かめる項目は次の項目です。\n\n## b\n\n本文").size
  end

  test "関連記事の短い枠ではなく、本文を読む" do
    html = "<html><title>t</title><body><article>短い枠</article><main><h2>見出し1</h2><p>#{"本文です。" * 600}</p><h2>見出し2</h2></main><article>もう1つの枠</article></body></html>"
    page = P.parse_page_outline(html, "https://x.example/a")
    assert_operator page[:chars], :>, 2_900
  end

  test "公開中の本文がある記事の不合格は、今の本文を変えずに差し替え案として保存する" do
    column, error, _calls, run = run_article(body: "元の本文です。", strict: true, first_draft: draft(answers: %w[Q1 Q2]))
    assert_kind_of P::QualityGateError, error
    assert_equal "元の本文です。", column.body
    assert_equal "draft", run.kind
    assert_includes run.body, ANSWERS["Q1"]
  end

  test "どの段階でAIが混雑しても、済んだ分を残して待ち、続きから再開して保存する" do
    %i[questions own facts plan draft check].each do |stage|
      calls = Hash.new(0)
      failures = { stage => (%i[draft plan].include?(stage) ? 2 : (stage == :check ? 2 : 1)) }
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
      (%i[questions own facts plan draft].take_while { |s| s != stage } - [:facts]).each { |s| assert_equal before[s], calls[s], "#{stage}で止まった後、#{s}の費用を二度かけない" }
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

  test "費用がかさんでも、足りない章の直しを省かない" do
    ENV["ARTICLE_BUDGET_USD"] = "0.001"
    fixed = [{ "index" => 2, "text" => "## 章2\n\n#{ANSWERS["Q3"]}\n\n#{ANSWERS["Q4"]}" }]
    _column, error, calls, run = run_article(first_draft: draft(answers: %w[Q1 Q2 Q3]), fixed: fixed)
    assert_nil error
    assert_equal 1, calls[:fix]
    assert_equal "saved", run.kind
  ensure
    ENV.delete("ARTICLE_BUDGET_USD")
  end

  test "プログラムが付けた末尾の注記を、作り話に数えない" do
    assert P.about_price_note?("※各社の料金と条件は、2027年1月に各社の公式サイトで確認した内容です。")
    refute P.about_price_note?("Okuriteでは、3か月で商談が2倍になりました。")
    notes = [{ "type" => "fabrication", "quote" => "※各社の料金と条件は、2027年1月に各社の公式サイトで確認した内容です。", "fix" => "削除する" }]
    _column, error, _calls, run = run_article(problems: notes)
    assert_nil error
    assert_equal "saved", run.kind
  end

  test "題名で約束した疑問を必ず必須にし、無ければ足す" do
    rows = [{ "question" => "手法の種類は？", "pages" => [1, 2, 3] }, { "question" => "手法ごとの費用感はどのくらい違うか？", "pages" => [1], "core" => false, "need" => "" }]
    marked = P.mark_title_questions(rows, "BtoBの新規開拓営業の方法｜手法別の費用と選び方")
    cost = marked.find { |r| r["question"].include?("費用感") }
    assert_equal true, cost["core"]
    assert_match(/料金/, cost["need"])
    assert_includes marked.last["question"], "手法別の費用と選び方"
    assert_equal true, marked.last["core"]
    assert_equal rows.size, P.mark_title_questions(rows, "営業代行とは").size
  end

  test "自社のプランだけを並べた表を問題にし、「\\n」の文字を改行に直す" do
    own = ["Okuriteは月額49,800円。", "Ri-Plusは初期費用50,000円、月額198,000円。"]
    bad = "| 選択肢 | 料金 |\n|---|---|\n| フォーム中心 | 月額49,800円 |\n| 架電込み | 初期費用50,000円、月額198,000円 |"
    assert_equal 1, P.own_only_table(bad, own).size
    assert_empty P.own_only_table(bad.sub("49,800円", "30,000円"), own)
    text, = P.clean_article("## 章\n\n次のように確認します。\\n例：「いつですか」", { facts: [] }, [], Column.new(title: "費用"))
    refute_includes text, "\\n"
    assert_includes text, "例：「いつですか」"
  end

  test "直した章が空で返ってきたら、もう1回書き直させる" do
    _column, error, calls, run = run_article(first_draft: draft(answers: %w[Q1 Q2 Q3]), fixed: [])
    assert_nil error
    assert_equal 2, calls[:fix]
    assert_equal "review", run.kind
  end

  test "式を検算し、合わない計算は直す対象にする" do
    ok = ["30,000円÷43円＝約698件", "（269,500円－55,000円）÷22,000円＝9.75件", "200円×1,000本×6か月＋10万円＝130万円", "1万通×0.1%＝10件", "30万円÷80時間＝1時間あたり3,750円", "100〜300円×1,000件＝10万〜30万円", "総費用＝初期費用＋月額"]
    ok.each { |t| assert_empty P.wrong_calculations(t), t }
    assert_match(/計算が合わない.*200000/, P.wrong_calculations("**2万円×10件＝30万円**").first)
  end

  test "上回る答えの数字を本文で使え、書き忘れを見つける" do
    brief = { "outline" => [{ "h2" => "費用", "requirements" => ["Q1"], "wins" => [{ "id" => "Q1", "text" => "仮に1件43円なら、30,000円÷43円＝約698件。700件未満は同じ金額です。" }, { "id" => "Q2", "text" => "2万円×10件＝30万円" }] }] }
    assert_equal 1, P.win_texts(brief).size, "計算の合わない答えは使わない"
    text, = P.clean_article("## 費用\n\n境目の単価は43円です。", { facts: [], win_texts: P.win_texts(brief) }, [], Column.new(title: "費用"))
    assert_includes text, "43円です"
    assert_equal ["Q1"], P.missing_wins("## 費用\n\n総額で比べます。", brief).map { |w| w[:id] }
    assert_empty P.missing_wins("## 費用\n\n30,000円÷43円＝約698件です。", brief)
    comparison = { items: [{ id: "Q1", question: "費用はいくらか", must: true, verdict: "lose", quote: "", best: "相場", missing: "" }], extras: %w[a b c], win: 0, even: 0, lose: 1 }
    todo = P.chapters_to_fix(P.split_chapters("## 費用\n\n総額で比べます。"), { "comparison" => comparison, "metrics" => {}, "problems" => [], "missing_wins" => [] }, brief)
    assert_includes todo.values.flatten.join, "約698件", "負けている疑問には、上回る答えを渡して直す"
    even = comparison.merge(items: [comparison[:items].first.merge(verdict: "even")], even: 1, lose: 0)
    missing = [{ "id" => "Q1", "h2" => "費用", "text" => "30,000円÷43円＝約698件" }]
    assert_empty P.chapters_to_fix(P.split_chapters("## 費用\n\n総額で比べます。"), { "comparison" => even, "metrics" => {}, "problems" => [], "missing_wins" => missing }, brief), "同等の疑問は直さない"
  end

  test "材料の無い疑問だけをもう1回調べ、番号を付け直して足す" do
    questions = [{ "id" => "Q1", "question" => "費用", "need" => "料金", "best" => "", "must" => true }, { "id" => "Q2", "question" => "納期", "need" => "日数", "best" => "", "must" => true }]
    asked = nil
    report = Struct.new(:progress) { def save_progress(k, v) = progress[k] = v }.new({})
    with_stubs(gather_facts: ->(_c, _g, qs, *_a, **k) { asked = [qs.map { |q| q["id"] }, k]; { "list" => [{ "id" => "F1", "fact" => "1,000件で5営業日", "for" => ["Q2"] }] } }) do
      facts = P.fill_missing_facts(Column.new(title: "t"), report, {}, questions, [], "", { "list" => [{ "id" => "F1", "fact" => "1件43円", "for" => ["Q1"] }] })
      assert_equal [["Q2"], { again: true }], asked
      assert_equal %w[F1 F2], facts["list"].map { |f| f["id"] }
    end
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
    assert_equal({ fix: 1, check: 1, claims: 1 }, calls.to_h)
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

  test "自社サービスのページは、段落ではない料金表も読む" do
    plan = ->(name, price) { "<div class=card><h3>#{name}</h3><p>説明です。</p><div><span>初期費用</span><span>50,000円</span></div><div><span>月額費用</span><span><s>#{price}</s></span></div></div>" }
    html = "<html><head><title>自社</title></head><body><nav>メニュー</nav><h2>料金のご案内</h2>#{"<p>サービスの説明文です。</p>" * 30}#{plan.call("スタンダードプラン", "198,000円")}<article>#{"声" * 90}</article></body></html>"
    refute_includes P.parse_page_outline(html, "https://x.example/")[:text], "198,000円"
    text = P.parse_page_outline(html, "https://x.example/", whole: true)[:text]
    assert_includes text, "スタンダードプラン"
    assert_match(/初期費用\n50,000円\n月額費用\n198,000円/, text)
    refute_includes text, "メニュー"
  end

  test "管理画面に登録したジャンルでも、料金のあるページを全部読みに行く" do
    ServiceGenre.where(client_id: nil, key: "app").delete_all
    ServiceGenre.create!(key: "app", ja: "営業代行", service_name: "Okurite", hosts: ["okurite.pro"], column_cta: { "enabled" => "true", "path" => "/okurite" })
    GenreRegistry.reload! if GenreRegistry.respond_to?(:reload!)
    column = Column.create!(title: "テレアポ代行の費用", article_type: "child", genre: "app", status: "draft", code: "own-#{SecureRandom.hex(3)}")
    urls = []
    with_stubs(fetch_page_outline: ->(url, **opt) { urls << [url, opt[:whole]]; nil }) do
      P.own_service_pages(column, P.send(:resolve_genre, column, :ja))
    end
    assert_equal [["https://okurite.pro/okurite", true], ["https://okurite.pro/sales", true]], urls
  end

  test "「ページに書かれていない」は自社の事実として使わない" do
    column = Column.new(title: "テレアポ代行の費用", genre: "app")
    reply = { "facts" => ["Ri-Plusの料金はページ内に明記されていません。", "Okuriteの送信上限はページ内に明記されていない。", "Ri-Plusのスタンダードプランは、初期費用50,000円、月額198,000円。", "Okuriteは契約期間の縛りがない。"] }
    with_stubs(fetch_page_outline: ->(url, **_) { { url: url, title: "自社", text: "初期費用 50,000円 月額 198,000円", headings: [] } },
               flow_json: ->(*_, **_k) { reply }, original_insights: ->(*_) { [] }) do
      assert_equal reply["facts"].last(2), P.own_information(column, { genre_data: { host: ["okurite.pro"] } })["list"]
    end
  end

  test "料金が1つも取れなかったときだけ、自社の料金をもう1回取り出す" do
    column = Column.new(title: "営業リストの費用", genre: "app")
    replies = [{ "facts" => ["Okuriteのスタンダードプランは、リスト制作から送信まで使える。"] }, { "facts" => ["Okuriteのスタンダードプランは、初期費用0円、月額49,800円。"] }]
    calls = 0
    with_stubs(fetch_page_outline: ->(url, **_) { { url: url, title: "自社", text: "初期費用\n0円\n月額費用\n49,800円", headings: [] } },
               flow_json: ->(*_, **_k) { (calls += 1) && (replies.shift || { "facts" => ["Okuriteは月額49,800円。"] }) }, original_insights: ->(*_) { [] }) do
      assert_equal ["Okuriteのスタンダードプランは、初期費用0円、月額49,800円。"], P.own_information(column, { genre_data: { host: ["okurite.pro"] } })["list"]
      assert_equal 2, calls
      P.own_information(column, { genre_data: { host: ["okurite.pro"] } })
      assert_equal 3, calls
    end
  end

  test "「ページに記載されていません」という文は本文から消し、助言は残す" do
    bad = ["料金と初期費用は、このページには記載されていません。", "1日の送信上限は明記されておらず、一定の時間間隔を空けて送信するとされています。", "料金はページ内に明記されていないため、見積書で確認します。"]
    good = ["料金が公開されていない場合は、必要件数と工程を伝えて見積もりを依頼します。", "受注を成果に含めるかは、契約内容に明記されている場合だけ判断できます。"]
    text, = P.clean_article("## 章\n\n#{(bad + good).join("\n\n")}", { facts: [] }, [], Column.new(title: "費用"))
    bad.each { |t| refute_includes text, t }
    good.each { |t| assert_includes text, t }
  end
end
