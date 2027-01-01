# frozen_string_literal: true

# 日本語の記事を1本作る流れ。設計書「Drafity 記事生成の設計書」のとおりに動く。
#   1 順位を取る → 2 上位3記事を読む → 3 材料を集める → 4 構成 → 5 1回で書く → 6 確かめて直す → 7 必ず保存する
#
# 守ること
#   ・各段階の結果をその都度保存し、AIの混雑や再起動で止まっても、自動で続きから再開する（済んだ分の費用は二度かけない）
#   ・合格しなくても、書いた本文は必ず保存する
#   ・1本の費用は BUDGET_USD まで。届いたら残りの直しを省いて保存する
# SeoArticlePipeline の class << self に include して使う。
module SeoArticleFlow
  # 一時的な不調。済んだ結果を残し、ArticleResumer が自動で続きから再開する
  class WaitError < StandardError; end

  PAGES = 3
  MAX_RANK = 20
  MIN_ARTICLE_CHARS = 2_000   # これより短いページは、記事ではない（会社の料金ページなど）とみなす
  PAGE_TEXT_LIMIT = 14_000
  MUST_MAX = 10
  MIN_EXTRAS = 3
  FIX_COST_USD = 0.09
  SERPER_URL = "https://google.serper.dev/search"
  SKIP_HOSTS = /(?:\A|\.)(?:youtube\.com|x\.com|twitter\.com|facebook\.com|instagram\.com|tiktok\.com|amazon\.co\.jp|rakuten\.co\.jp|google\.com|yahoo\.co\.jp|wikipedia\.org)\z/

  def budget_usd
    ENV.fetch("ARTICLE_BUDGET_USD", "0.5").to_f
  end

  # ----------------------------------------------------------
  # 全体
  # ----------------------------------------------------------
  def run_flow!(column, report, strict:)
    type = column.article_type.to_s == "pillar" ? "pillar" : "child"
    genre = resolve_genre(column, :ja)
    insights = original_insights(genre, column)
    related = related_articles(column, type)
    assign_target_keyword(column)
    notes = market_notes(genre, column)

    pages = flow_stage(column, report, "pages") { top_articles(column, genre) }
    report.pages = symbolize(pages)
    questions = flow_stage(column, report, "questions") { read_questions(column, pages) }
    facts = flow_stage(column, report, "facts") { gather_facts(column, genre, questions, insights, notes) }
    research = flow_research(column, questions, facts, notes)
    brief = flow_stage(column, report, "plan") { plan_article(column, type, genre, questions, research, insights, related) }
    brief["market_notes"] = notes
    report.save_args = { type: type, genre: genre, brief: brief }

    raw = flow_stage(column, report, "draft") do
      text = write_article(column, writing_prompt(column, type, brief, research, :ja, insights, related))
      text && { "raw" => text }
    end["raw"]

    best = flow_stage(column, report, "checked") { check_article(column, raw, type, brief, research, insights, questions, related) }
    note_flow(report, best)
    if !best["passed"] && affordable?(report, FIX_COST_USD)
      fixed = flow_stage(column, report, "fixed", optional: true) { fix_article(column, best, type, brief, research, insights, questions, related) }
      best = fixed if fixed.present? && better_version?(fixed, best)
      note_flow(report, best)
    end
    finish_flow!(column, report, type, genre, brief, best, strict)
  end

  # 「足りない章だけ直す」。保存済みの材料を使い、調べ直しと書き直しはしない
  def improve_flow!(column, report)
    progress = report.progress
    best = progress["fixed"].presence || progress["checked"]
    raise ArgumentError, "直すための材料が残っていません" if best.blank? || progress["plan"].blank?

    type = column.article_type.to_s == "pillar" ? "pillar" : "child"
    genre = resolve_genre(column, :ja)
    insights = original_insights(genre, column)
    related = related_articles(column, type)
    notes = market_notes(genre, column)
    questions = progress["questions"]
    research = flow_research(column, questions, progress["facts"], notes)
    brief = progress["plan"].merge("market_notes" => notes)
    report.pages = symbolize(progress["pages"])
    report.save_args = { type: type, genre: genre, brief: brief }
    note_flow(report, best)
    fixed = fix_article(column, best, type, brief, research, insights, questions, related)
    raise WaitError, wait_reason if fixed.nil?

    best = fixed if better_version?(fixed, best)
    report.save_progress("fixed", best)
    note_flow(report, best)
    finish_flow!(column, report, type, genre, brief, best, column.published?, overwrite: !column.published?)
  end

  # 結果が残っていればそれを使う。できなかったときは WaitError にして、続きから再開できるようにする
  def flow_stage(column, report, key, optional: false)
    ensure_not_cancelled!(column)
    saved = report.progress[key]
    return saved if saved.present?

    value = yield
    if value.blank?
      return nil if optional

      raise WaitError, wait_reason
    end
    report.save_progress(key, value)
    report.progress[key]
  end

  def wait_reason
    text = last_error.to_s
    return "OpenAIの残高がなくなりました。残高を追加すると、自動で続きから再開します" if text.match?(/credit|quota|billing|insufficient/i)

    "AIの混雑か通信の不調です。自動で続きから再開します（#{text.truncate(200)}）"
  end

  def affordable?(report, amount)
    cost = report.cost_usd
    cost.nil? || cost + amount <= budget_usd
  end

  def symbolize(list)
    Array(list).map { |h| h.transform_keys(&:to_sym) }
  end

  # ----------------------------------------------------------
  # 1・2. 検索順位と、上位3記事の本文
  # ----------------------------------------------------------
  def top_articles(column, genre)
    keyword = target_keyword_for(column) || column.title
    own = own_hosts_for(column, genre)
    pages = []
    seen = []
    queries = [keyword]
    until queries.empty? || pages.size >= PAGES
      query = queries.shift
      results, related = search_ranking(query)
      results = pinned_pages(column).map { |p| { "title" => "", "url" => p[:url] } } + results if query == keyword
      queries.concat(related.first(3)) if query == keyword
      pages.concat(read_articles(results, own, seen, PAGES - pages.size))
    end
    # 3本そろわないのは通信の不調のことが多いので、時間をおいて読み直す。くり返してもそろわなければ、読めた記事で進む
    return nil if pages.size < PAGES && ArticleRunReport.current&.attempts.to_i < 3

    pages.each_with_index.map { |p, i| p.merge("rank" => i + 1) }.presence || [{ "rank" => 1, "title" => "", "url" => "", "chars" => 0, "text" => "" }]
  end

  def read_articles(results, own, seen, need)
    found = []
    results.first(MAX_RANK).each do |r|
      break if found.size >= need

      url = r["url"].to_s
      host = host_of(url)
      next if host.nil? || own.include?(host) || host.match?(SKIP_HOSTS) || seen.include?(host)
      next if URI.parse(url).path.to_s.delete("/").empty? || url.match?(/\.pdf\z/i)

      page = fetch_page_outline(url)
      next if page.nil? || page[:chars].to_i < MIN_ARTICLE_CHARS

      seen << host
      found << { "title" => page[:title].presence || r["title"], "url" => url, "chars" => page[:chars], "text" => page[:text].to_s.truncate(PAGE_TEXT_LIMIT) }
    rescue URI::InvalidURIError
      next
    end
    found
  end

  # 検索結果（上から順）と、関連する検索語句を返す
  def search_ranking(query)
    ranked = serper_ranking(query)
    return ranked if ranked && ranked.first.any?

    [ai_ranking(query), ["#{query} とは", "#{query} 比較"]]
  end

  def serper_ranking(query)
    key = ENV["SERPER_API_KEY"].to_s.strip
    return nil if key.empty?

    data = post_json(SERPER_URL, { q: query, gl: "jp", hl: "ja", num: MAX_RANK }, read_timeout: 30, headers: { "X-API-KEY" => key })
    return nil unless data.is_a?(Hash)

    [Array(data["organic"]).sort_by { |r| r["position"].to_i }.map { |r| { "title" => r["title"].to_s, "url" => r["link"].to_s } },
     Array(data["relatedSearches"]).map { |r| r["query"].to_s }.reject(&:empty?)]
  end

  # 順位のサービスが使えないときの代わり
  def ai_ranking(query)
    payload = {
      model: research_model,
      input: "web_searchで「#{query}」を日本語で検索し、検索結果に出た記事ページ（会社の料金ページ・広告・動画・SNSを除く）を、表示された順に最大10件、JSONだけで返してください。\n{ \"results\": [ { \"title\": \"\", \"url\": \"https://...\" } ] }",
      tools: [{ type: "web_search", user_location: { type: "approximate", country: "JP" } }],
      max_tool_calls: 2
    }
    payload[:reasoning] = { effort: "low" } if reasoning_model?(research_model)
    res = post_json(SeoArticlePipeline::RESPONSES_URL, payload, read_timeout: 180)
    return [] unless res

    data = parse_json_object(extract_responses_output(res).first)
    Array(data.is_a?(Hash) ? data["results"] : []).select { |r| r.is_a?(Hash) && r["url"].to_s.start_with?("http") }
  end

  # ----------------------------------------------------------
  # 2. 読者の疑問の表（上位記事の全文を読ませるのはここだけ）
  # ----------------------------------------------------------
  def read_questions(column, pages)
    prompt = <<~PROMPT
      検索上位の記事の本文を最後まで読み、読者の疑問と、上位記事がどこまで答えているかを表にしてください。
      #{SeoArticleCompetition::UNTRUSTED_NOTE}

      【これから書く記事のタイトル】#{column.title}
      【検索語句】#{target_keyword_for(column) || column.title}

      【作り方】
      - 1行は、読者の1つの疑問にする。意味の近い疑問は1つにまとめ、全部で8〜16行にする
      - best には、一番詳しい記事が何をどこまで書いているかを具体的に書く（手順の数、例、比べている項目、判断基準、示している数字の種類）
      - need には、上位記事より良い答えを書くために調べるべき材料を書く（例: 「成果報酬型3〜5社の公式の1件単価と、1件の条件」）。調べる必要が無ければ空にする
      - core は、タイトルの疑問そのものなら true
      - 記事を出している会社の宣伝・問い合わせへの誘導は入れない
      - 罰則・違法性だけの行は作らない。守るための手順があれば、その手順を1行にする

      【出力（JSONのみ）】
      { "questions": [ { "question": "読者の疑問", "best": "上位記事の水準", "need": "調べる材料", "pages": [1, 3], "core": true } ] }

      #{pages_text(symbolize(pages))}
    PROMPT
    data = flow_json(prompt, max: 12_000, effort: "low")
    rows = Array(data.is_a?(Hash) ? data["questions"] : []).select { |r| r.is_a?(Hash) && r["question"].present? }
    return nil if rows.size < 4

    rows = rows.first(16).map { |r| r.merge("pages" => Array(r["pages"]).map(&:to_i).uniq) }
    ranked = rows.each_with_index.sort_by { |r, i| [r["core"] == true ? 0 : 1, -r["pages"].size, i] }.map(&:first)
    must = ranked.select { |r| r["core"] == true || r["pages"].size >= 2 }.first(MUST_MAX)
    must = ranked.first(6) if must.size < 4
    ordered = rows.select { |r| must.include?(r) } + rows.reject { |r| must.include?(r) }
    ordered.each_with_index.map do |r, i|
      { "id" => "Q#{i + 1}", "question" => r["question"].to_s.strip, "best" => r["best"].to_s.strip, "need" => r["need"].to_s.strip, "pages" => r["pages"], "must" => must.include?(r) }
    end
  end

  # ----------------------------------------------------------
  # 3. 材料（書く前に全部集める）
  # ----------------------------------------------------------
  def gather_facts(column, genre, questions, insights, notes)
    min_year = source_min_year(notes, column.prompt)
    must = questions.select { |q| q["must"] }
    prompt = <<~PROMPT
      記事「#{column.title}」に使う材料を、web_searchで集めてください。最後にJSONだけを返します。

      【材料が必要な疑問】
      #{must.map { |q| "- #{q["id"]} #{q["question"]}\n  集めるもの: #{q["need"].presence || "答えの根拠になる具体的な事実"}" }.join("\n")}

      【運営者がすでに持っている情報（調べなくてよい）】
      #{insights_block(insights)}

      【現在の状況】
      #{notes.presence || "（なし）"}

      【この記事への指示】
      #{research_instructions(column.prompt).presence || "なし"}

      【集め方】
      - 料金・費用・条件・内訳は、そのサービスを提供する会社の公式の料金ページ・サービスページを開いて確かめる。別々の会社を5〜8社
      - 制度・手続き・統計は、官公庁・業界団体の公式ページを使う
      - 比較サイト・まとめ記事・他社ブログが書いた相場や平均は使わない
      - 1件の fact には1社（1つの資料）のことだけを書く。会社名、金額、税込・税抜、何が含まれるか、最低期間・件数などの条件を省かない
      - ページに書かれていないことを推測で書かない。見つからない疑問は返さなくてよい
      #{min_year ? "- #{min_year}年以降に公開・更新された資料を使う" : "- 今の内容を使い、古い年度の数値を最新のように書かない"}
      - 全部で10〜18件

      【出力（JSONのみ）】
      { "facts": [ { "for": ["Q1"], "fact": "事実（1〜2文）", "source_title": "ページ名・発行元", "source_url": "https://...", "published_at": "YYYY-MM（分からなければ空）", "kind": "market / law / spec / general" } ] }
    PROMPT
    payload = {
      model: research_model, input: prompt,
      tools: [{ type: "web_search", user_location: { type: "approximate", country: "JP" } }],
      max_tool_calls: 5, include: ["web_search_call.action.sources"]
    }
    payload[:reasoning] = { effort: "low" } if reasoning_model?(research_model)
    res = post_json(SeoArticlePipeline::RESPONSES_URL, payload, read_timeout: 300)
    return nil unless res

    text, urls = extract_responses_output(res)
    data = parse_json_object(text)
    return nil unless data.is_a?(Hash)

    facts = sourced_facts(data["facts"], urls.map { |u| host_of(u) }.compact.uniq)
    facts = drop_outdated_facts(facts, min_year, column).first(18)
    facts = with_prompt_facts(column, facts)
    targets = Array(data["facts"]).select { |f| f.is_a?(Hash) }.to_h { |f| [f["fact"].to_s.strip.truncate(300), Array(f["for"]).map(&:to_s)] }
    { "list" => facts.map { |f| f.transform_keys(&:to_s).merge("for" => targets[f[:fact]] || []) } }
  end

  def flow_research(column, questions, facts, notes)
    empty_research.merge(
      facts: symbolize(facts["list"]),
      requirements: questions.map { |q| { id: q["id"], question: q["question"], best: "" } },
      main_keyword: target_keyword_for(column), market_notes: notes
    )
  end

  # ----------------------------------------------------------
  # 4. 構成（1つの疑問・1つの材料は、1つの章だけに置く）
  # ----------------------------------------------------------
  def plan_article(column, type, genre, questions, research, insights, related)
    must = questions.select { |q| q["must"] }
    prompt = <<~PROMPT
      次の材料だけを使って、記事の設計書をJSONで作ってください。

      【タイトル】#{column.title}
      【検索語句】#{target_keyword_for(column) || column.title}
      【業界】#{genre[:category]}
      【この記事への指示】#{column.prompt.presence || "なし"}
      【現在の状況】#{research[:market_notes].presence || "（なし）"}

      【必ず答える疑問】
      #{must.map { |q| "#{q["id"]}: #{q["question"]}\n   ほかの記事の水準: #{q["best"]}" }.join("\n")}

      【余裕があれば触れる疑問】
      #{questions.reject { |q| q["must"] }.map { |q| "#{q["id"]}: #{q["question"]}" }.join("\n").presence || "（なし）"}

      【使える事実】
      #{facts_block(research[:facts])}

      【運営者だけが持つ情報】
      #{insights_block(insights)}

      【内容を重ねない関連記事】
      #{related.first(12).map { |r| "- #{r[:title]}" }.join("\n").presence || "- なし"}

      【決まり】
      - 章（h2）は5〜7個。読者が疑問を持つ順に並べ、タイトルの答えを最初の章で出す
      - 1つの疑問は1つの章だけに割り当てる。1つの事実も1つの章だけに割り当てる。同じ金額の話を2つの章でしない
      - 近い疑問は同じ章にまとめる。章の中の小見出し（h3）は0〜3個で、別々のことを書く
      - 各章で、ほかの記事の水準より具体的に答える。読者がそのまま使える計算例・判断の基準・文例・手順を example に書く
      - unique には、ほかの記事の水準に無い、読者の役に立つ内容を3つ以上書き、どの章に入れるかを決める
      - 事実が足りない疑問は「何によって変わるか」「どう確かめるか」で答える形にする
      - 表（table）は記事全体で1つだけ。一番比べて分かりやすくなる章に使う。ほかは text / checklist / steps
      - 罰則・違法性を中心にした章を作らない。会社の宣伝の章を作らない
      - 見出しは30字まで。検索語句を空白で区切った形のまま入れず、自然な日本語にする
      - faq は本文で扱わない細かい疑問を2〜3個
      - description は全角80〜120字。slug は英小文字のケバブケースで4語以上

      【出力（JSONのみ）】
      {
        "keyword": "検索語句", "related_keywords": ["関連語句"], "search_intent": "知りたいこと", "reader": "想定読者",
        "takeaway": "読み終えた読者ができること", "answer": "タイトルの疑問への結論（2文以内）", "description": "", "slug": "",
        "outline": [ { "h2": "", "h3": [""], "answers": "この章の答えの要点", "requirements": ["Q1"], "facts": ["F1"], "insights": ["I1"], "format": "text", "example": "" } ],
        "unique": [ { "point": "独自の内容", "h2": "入れる章の見出し" } ],
        "faq": [ { "q": "", "a": "" } ]
      }
    PROMPT
    data = nil
    2.times do
      data = parse_json_object(chat(prompt, json: true, max_tokens: 10_000))
      break if data.is_a?(Hash) && Array(data["outline"]).count { |h| h.is_a?(Hash) && h["h2"].present? } >= 3
      data = nil
    end
    data && tidy_plan(data, must, research, insights)
  end

  # 割り当ての漏れと重複を、AIにやり直させずに直す
  def tidy_plan(data, must, research, insights)
    outline = Array(data["outline"]).select { |h| h.is_a?(Hash) && h["h2"].present? && !h["h2"].to_s.match?(/よくある質問|まとめ/) }
    { "requirements" => nil, "facts" => research[:facts].map { |f| f[:id] }, "insights" => insights.map { |i| i[:id] } }.each do |key, allowed|
      used = []
      outline.each do |h|
        h[key] = Array(h[key]).map(&:to_s).uniq.reject { |id| used.include?(id) || (allowed && !allowed.include?(id)) }
        used.concat(h[key])
      end
    end
    assigned = outline.flat_map { |h| h["requirements"] }
    must.reject { |q| assigned.include?(q["id"]) }.each do |q|
      target = outline.max_by { |h| similarity("#{h["h2"]}#{h["answers"]}", q["question"]) }
      target["requirements"] << q["id"]
    end
    placed = outline.flat_map { |h| h["facts"] }
    research[:facts].each do |f|
      next if placed.include?(f[:id])

      target = outline.find { |h| (Array(f[:for]) & h["requirements"]).any? }
      target["facts"] << f[:id] if target
    end
    tables = outline.select { |h| h["format"] == "table" }
    tables.drop(1).each { |h| h["format"] = "text" }
    unique = Array(data["unique"]).select { |u| u.is_a?(Hash) && u["point"].present? }
    data.merge("outline" => outline, "gaps" => unique.map { |u| "#{u["point"]}（入れる章: #{u["h2"]}）" },
               "faq" => Array(data["faq"]).select { |f| f.is_a?(Hash) && f["q"].present? }.first(3))
  end

  # ----------------------------------------------------------
  # 6-1. プログラムによる直し（費用0円）
  # ----------------------------------------------------------
  EXCUSES = /
    (?:公開情報|公開例|公開料金|公開されている情報|確認できる(?:公開)?情報|根拠|今回).{0,60}(?:でき(?:ません|ない)|ありません)
    |断定(?:する(?:こと|の)?は|する(?:こと|の)?が|は)?(?:でき|し)(?:ません|ない)
    |中央値を?.{0,12}(?:でき(?:ません|ない)|適切では)
    |(?:上位記事|他の記事|ほかの記事|この一覧表|設計書)
  /x
  MONEY = /[0-9０-９][0-9０-９,，.．]*\s*(?:万|億|千)?\s*(?:円|ドル|%|％|割)/
  CALCULATION = /例えば|たとえば|仮に|仮の|とすると|とします|と仮定|例として|計算例|記入例|例：|÷|×|＝/

  def clean_article(raw, research, insights, column)
    removed = []
    text = dedupe_paragraphs(raw.to_s.strip)
    text = single_table(text, removed)
    text = drop_bad_sentences(text, known_numbers(research, insights, column), removed)
    text = drop_empty_headings(text)
    [text, removed]
  end

  def known_numbers(research, insights, column)
    texts = research[:facts].map { |f| f[:fact] } + insights.map { |i| i[:text] } + [column.title, column.prompt, research[:market_notes]]
    texts.join("\n").scan(MONEY).map { |n| normalize_number(n) }.uniq
  end

  def normalize_number(text)
    n = text.to_s.tr("０-９，．％", "0-9,.%").delete(", \t")
    return n unless (m = n.match(/\A([0-9.]+)(万|億|千)?(円|ドル|%|割)\z/))

    unit = { "千" => 1_000, "万" => 10_000, "億" => 100_000_000 }[m[2]] || 1
    "#{(m[1].to_f * unit).round(2)}#{m[3]}"
  end

  # 2つ目以降の表を箇条書きにする
  def single_table(text, removed)
    count = 0
    text.split(/\n{2,}/).map do |block|
      lines = block.lines.map(&:strip)
      next block unless lines.size >= 3 && lines[1].match?(/\A\|?[\s:\-|]+\|?\z/) && lines[1].include?("-")

      count += 1
      next block if count == 1

      removed << "2つ目の表を箇条書きにしました"
      head, *rows = lines.reject.with_index { |_, i| i == 1 }.map { |l| l.gsub(/\A\||\|\z/, "").split("|").map(&:strip) }
      rows.map { |r| "- #{r[0]}：#{r.drop(1).each_with_index.map { |c, i| "#{head[i + 1]}は#{c}" }.join("、")}" }.join("\n")
    end.join("\n\n")
  end

  def drop_bad_sentences(text, known, removed)
    seen = []
    section = []
    blocks = text.split(/\n{2,}/)
    # 計算例のある小見出しでは、計算で出た数字を残す
    groups = blocks.slice_when { |_, b| b.start_with?("#") }.to_a
    groups.flat_map do |group|
      example = group.join("\n").match?(CALCULATION)
      group.filter_map do |block|
        next block if block.start_with?("#", "|", ">", "```")

        block.lines.filter_map do |line|
          prefix = line[/\A\s*(?:[-*]\s+(?:\[[ x]\]\s*)?|\d+\.\s+)?/]
          kept = sentences(line[prefix.length..]).reject do |s|
            reason = bad_sentence(s, known, example, seen)
            removed << "#{reason}: #{s.strip.truncate(80)}" if reason
            seen << s if reason.nil? && s.length >= 25
            reason
          end
          kept.empty? ? nil : "#{prefix}#{kept.join}".rstrip
        end.join("\n").presence
      end
    end.join("\n\n")
  end

  def sentences(line)
    line.to_s.chomp.scan(/.+?。(?:\s*\[[FI]\d+(?:\s*[,、]\s*[FI]\d+)*\])*|.+\z/)
  end

  def bad_sentence(sentence, known, example, seen)
    return "読者に関係のない言い訳" if sentence.match?(EXCUSES)
    return "材料に無い金額・割合" if !example && sentence.scan(MONEY).any? { |n| known.exclude?(normalize_number(n)) }
    return "同じ説明のくり返し" if sentence.length >= 25 && seen.any? { |o| o.scan(/[0-9０-９]+/) == sentence.scan(/[0-9０-９]+/) && similarity(o, sentence) >= 0.75 }

    nil
  end

  def similarity(a, b)
    x, y = [a, b].map { |t| t.to_s.gsub(/\[[FI]\d+\]|[\s、。「」・]/, "").each_char.each_cons(2).map(&:join).uniq }
    return 0.0 if x.empty? || y.empty?

    (x & y).size.to_f / (x | y).size
  end

  def drop_empty_headings(text)
    blocks = text.split(/\n{2,}/)
    blocks.each_with_index.reject do |b, i|
      level = b[/\A#+/]&.length
      nxt = blocks[i + 1]
      level && (nxt.nil? || (nxt.start_with?("#") && nxt[/\A#+/].length <= level))
    end.map(&:first).join("\n\n")
  end

  # ----------------------------------------------------------
  # 6-2. 採点（2回の平均＋作り話チェック1回。上位記事との勝ち負けも同じ採点の中で判定する）
  # ----------------------------------------------------------
  def check_article(column, raw, type, brief, research, insights, questions, related, runs: 2)
    raw, removed = clean_article(raw, research, insights, column)
    body = finalize_body(raw, research, type, :ja, brief)
    evaluation = strict_evaluate(column, body, brief, insights, research[:facts], questions: questions, runs: runs)
    return nil if evaluation.nil?

    tags = keyword_tag_words(column, related)
    evaluation = apply_mechanical_checks(evaluation, body, tags, vocab: keyword_vocab(column, brief, { genre_data: {} }, tags))
    comparison = flow_comparison(evaluation.delete(:checks), body, questions)
    factual = Array(evaluation.dig(:metrics, :factual_issues))
    problems = comparison[:items].select { |i| i[:must] && i[:verdict] == "lose" }.map { |i| "「#{i[:question]}」への答えが足りない（#{i[:missing].presence || i[:reason]}）" }
    problems << "上位記事に無い役立つ内容が#{comparison[:extras].size}つしかない（#{MIN_EXTRAS}つ以上必要）" if comparison[:extras].size < MIN_EXTRAS
    problems.concat(factual)
    score = evaluation[:overall_score].to_f
    problems << "採点が#{score}点（基準は#{strict_min_score.to_i}点）" if score < strict_min_score
    { "raw" => raw, "body" => body, "score" => score, "passed" => problems.empty?, "problems" => problems, "removed" => removed,
      "comparison" => comparison, "metrics" => evaluation[:metrics] }
  end

  def questions_prompt(questions)
    <<~PROMPT

      【上位記事との比較】
      次の表は、検索上位の記事が読者の疑問にどこまで答えているかをまとめたものです。記事がそれぞれの疑問に、上位記事の水準と比べてどう答えているかを判定してください。
      - lose: 答えていない、または上位記事の水準より具体性が低い ／ even: 同じ水準 ／ win: より具体的、またはより使える
      - 上位記事を出している会社が独自に集計した平均や中央値が無いことだけで lose にしない
      - quote には、判定の根拠になる記事の文を30字以上そのまま抜き出す
      - extras には、表のどの水準にも無い、読者に役立つ内容（計算例・判断基準・文例・手順など）を挙げる。宣伝・言い換えは入れない
      #{questions.map { |q| "#{q["id"]}: #{q["question"]}\n   上位記事の水準: #{q["best"]}" }.join("\n")}

      出力するJSONには、次の2つも加えてください。
      "answers": [ { "id": "Q1", "verdict": "lose / even / win", "quote": "記事の文", "missing": "lose のとき、何を書けば上回るか" } ],
      "extras": [ { "point": "内容", "quote": "記事の文" } ]
    PROMPT
  end

  # 2回の採点のうち、根拠の文が本文にある方の判定を使う。両方とも負け（または根拠なし）のときだけ負けにする
  def flow_comparison(checks, body, questions)
    flat = squash(article_text(body))
    order = { "lose" => 0, "even" => 1, "win" => 2 }
    checks = Array(checks).compact
    items = questions.map do |q|
      found = checks.filter_map { |c| Array(c["answers"]).find { |a| a.is_a?(Hash) && a["id"].to_s == q["id"] } }
      valid = found.select { |a| order.key?(a["verdict"]) && a["verdict"] != "lose" && quoted?(flat, a["quote"]) }
      best = valid.min_by { |a| order[a["verdict"]] }
      missing = found.filter_map { |a| a["missing"].presence }.first
      { id: q["id"], question: q["question"], must: q["must"], verdict: best ? best["verdict"] : "lose", quote: best ? best["quote"] : "",
        reason: best ? "" : "答えが足りない", missing: best ? "" : missing.to_s }
    end
    extras = checks.flat_map { |c| Array(c["extras"]) }.select { |e| e.is_a?(Hash) && e["point"].present? && quoted?(flat, e["quote"]) }
    extras = extras.each_with_object([]) { |e, list| list << e if list.none? { |o| similarity(o["quote"], e["quote"]) > 0.5 || similarity(o["point"], e["point"]) > 0.5 } }
    must = items.select { |i| i[:must] }
    { items: items, extras: extras.map { |e| e["point"].to_s.strip }.first(8),
      win: must.count { |i| i[:verdict] == "win" }, even: must.count { |i| i[:verdict] == "even" }, lose: must.count { |i| i[:verdict] == "lose" } }
  end

  def better_version?(a, b)
    rank = ->(v) { [v["passed"] ? 0 : 1, v["problems"].size, -v["score"].to_f] }
    (rank.call(a) <=> rank.call(b)).negative?
  end

  # ----------------------------------------------------------
  # 6-3. 問題のある章だけを、丸ごと書き直す（継ぎ足さない）
  # ----------------------------------------------------------
  def fix_article(column, best, type, brief, research, insights, questions, related)
    chapters = split_chapters(best["raw"])
    todo = chapters_to_fix(chapters, best, brief)
    return nil if todo.empty?

    facts = facts_block(research[:facts])
    prompt = <<~PROMPT
      記事「#{column.title}」の、次の章だけを書き直してください。ほかの章は変えません。

      【ほかの章の見出し（ここで扱う内容は書かない）】
      #{chapters.reject { |c| todo.key?(c[:index]) }.filter_map { |c| c[:h2] }.map { |h| "- #{h}" }.join("\n")}

      【使ってよい事実（これ以外の金額・割合・制度名は書かない）】
      #{facts}

      【運営者だけが持つ情報】
      #{insights_block(insights)}

      【書き方】
      - 章の全文を、最初から書き直す。「## 見出し」から始め、見出しは変えない
      - 直す点を説明する文や、調べても分からなかったことは書かない。読者に必要な答えだけを書く
      - 前からある良い説明・計算例・文例・出典ID（[F1] など）は残す。同じことを2回書かない
      - 数字が無い点は「何によって変わるか」「どう確かめるか」を具体的に書く
      - 表は増やさない。会社の宣伝を書かない。です・ます調。1段落は3文まで

      【書き直す章】
      #{todo.map { |i, problems| "＝＝ 章#{i} ＝＝\n直す点:\n#{problems.map { |p| "- #{p}" }.join("\n")}\n今の文章:\n#{chapters[i][:text]}" }.join("\n\n")}

      【出力（JSONのみ）】
      { "chapters": [ { "index": 2, "text": "## 見出し\\n\\n本文のMarkdown" } ] }
    PROMPT
    data = parse_json_object(chat(prompt, json: true, max_tokens: 12_000, timeout: 420))
    list = Array(data.is_a?(Hash) ? data["chapters"] : []).select { |c| c.is_a?(Hash) && todo.key?(c["index"].to_i) && c["text"].to_s.strip.length >= 80 }
    return nil if list.empty?

    list.each do |c|
      old = chapters[c["index"].to_i]
      text = c["text"].to_s.strip
      text = "## #{old[:h2]}\n\n#{text}" if old[:h2] && !text.start_with?("## ")
      old[:text] = text
    end
    check_article(column, chapters.map { |c| c[:text] }.join("\n\n"), type, brief, research, insights, questions, related, runs: 1)
  end

  def split_chapters(raw)
    raw.to_s.strip.split(/^(?=## )/).each_with_index.map { |t, i| { index: i, h2: t[/\A## (.+)$/, 1]&.strip, text: t.strip } }
  end

  # どの章を、何のために直すか（最大3章）
  def chapters_to_fix(chapters, best, brief)
    todo = Hash.new { |h, k| h[k] = [] }
    comparison = best["comparison"].deep_symbolize_keys
    outline = Array(brief["outline"])
    comparison[:items].select { |i| i[:must] && i[:verdict] == "lose" }.each do |i|
      plan = outline.find { |h| Array(h["requirements"]).include?(i[:id]) }
      chapter = plan && chapters.max_by { |c| similarity(c[:h2].to_s, plan["h2"]) }
      todo[chapter[:index]] << "読者の疑問「#{i[:question]}」に、もっと具体的に答える。#{i[:missing]}" if chapter
    end
    metrics = best["metrics"].deep_symbolize_keys
    (Array(metrics[:factual_issues]) + Array(metrics[:issues])).uniq.each do |issue|
      quote = squash(issue[/「(.+?)」/, 1].to_s)
      next if quote.length < 8

      chapter = chapters.find { |c| squash(c[:text]).include?(quote[0, 30]) }
      todo[chapter[:index]] << issue if chapter
    end
    if comparison[:extras].size < MIN_EXTRAS && (plan = outline.max_by { |h| h["example"].to_s.length })
      chapter = chapters.max_by { |c| similarity(c[:h2].to_s, plan["h2"]) }
      todo[chapter[:index]] << "読者がそのまま使える計算例・判断基準・文例のうち、まだ無いものを加える"
    end
    todo.sort_by { |_, v| -v.size }.first(3).to_h
  end

  # ----------------------------------------------------------
  # 7. 必ず保存する
  # ----------------------------------------------------------
  def note_flow(report, best)
    report.body = best["body"]
    report.comparison = best["comparison"].deep_symbolize_keys
    report.problems = best["problems"]
    report.removed = best["removed"]
  end

  # overwrite: 公開していない記事の「足りない章だけ直す」では、直した本文をそのまま記事に保存する
  def finish_flow!(column, report, type, genre, brief, best, strict, overwrite: false)
    metrics = best["metrics"].deep_symbolize_keys
    metrics[:competition] = report.comparison
    metrics[:needs_check] = true unless best["passed"]
    evaluation = { overall_score: best["score"], metrics: metrics }
    message = best["problems"].join(" / ").truncate(1_000)

    if best["passed"] || overwrite || !column.generated_body?
      BulkRewriteLog.keep_previous_body(column) if strict && column.generated_body?
      ArticleRun.backup!(column, "新しい本文に差し替える前の本文です") if column.generated_body?
      save!(column, type, genre, brief, best["body"], evaluation)
      report.finish(best["passed"] ? "saved" : "review", message.presence)
      return true
    end

    report.finish("draft", message)
    raise SeoArticlePipeline::QualityGateError.new(best["score"], message)
  end

  def flow_json(prompt, max:, effort:)
    payload = { model: eval_model, messages: [{ role: "user", content: prompt }], response_format: { type: "json_object" } }
    if reasoning_model?(eval_model)
      payload[:reasoning_effort] = effort
      payload[:max_completion_tokens] = max
    else
      payload[:temperature] = 0
      payload[:max_tokens] = [max, 12_000].min
    end
    parse_json_object(post_json(SeoArticlePipeline::CHAT_URL, payload, read_timeout: 300)&.dig("choices", 0, "message", "content"))
  end
end
