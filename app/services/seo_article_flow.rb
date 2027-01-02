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
  OWN_ABSENCE = /(?:明記|記載|掲載|公開|記述)(?:が|は)?(?:されて)?(?:い)?(?:ない|ありません|いません|ません|おらず)|未掲載|未記載|非公開/.freeze # 「書かれていない」は自社の事実にしない
  # 本文に残してはいけない「ページに書かれていない」という文。「料金が公開されていない場合は」のような助言は残す
  ABSENCE_SENTENCE = /(?:明記|記載|掲載|公開)されて(?:いません|おりません|おらず|いないため|いないので)/.freeze
  MIN_ARTICLE_CHARS = 2_000   # これより短いページは、記事ではない（会社の料金ページなど）とみなす
  PAGE_TEXT_LIMIT = 40_000   # 上位記事は途中で切らず、最後まで渡す
  MUST_MAX = 10
  MIN_EXTRAS = 3
  MAX_FIX_CHAPTERS = 5
  KEEP_LENGTH = 0.7           # 今の記事よりこれ以上短くなる差し替えは合格にしない
  SERPER_URL = "https://google.serper.dev/search"
  SKIP_PATHS = %r{/(?:service|services|product|products|price|pricing|plan|plans|lp|contact|company)(?:/|\z)}i # 記事ではなく、会社のサービス・料金の案内ページ
  PUBLIC_HOSTS = /\.(?:go|lg|or|ac)\.jp\z|\.gov\z|\.edu\z/
  # 政府・国際機関の公式サイト（国ごとの政府ドメインと、主な国際機関）
  GOVERNMENT_HOSTS = /(?:\A|\.)(?:gov|go|gob|gouv|govt|gv|gc|government|mil)\.[a-z]{2}\z|\.(?:gov|int|mil)\z|(?:\A|\.)(?:europa\.eu|imo\.org|wcoomd\.org|wto\.org|unece\.org|canada\.ca)\z/
  SKIP_HOSTS = /(?:\A|\.)(?:youtube\.com|x\.com|twitter\.com|facebook\.com|instagram\.com|tiktok\.com|amazon\.co\.jp|rakuten\.co\.jp|google\.com|yahoo\.co\.jp|wikipedia\.org)\z/

  # ----------------------------------------------------------
  # 言語（英語の記事は、指示と文章の確かめ方だけを SeoArticleFlowEn の英語用に替える。流れは同じ）
  # ----------------------------------------------------------
  # 記事の言語。日本語（:ja）・英語（:en）・韓国語（:ko）・繁体字中国語（台湾向け :zh）
  FLOW_LANGS = { "en" => :en, "ko" => :ko, "zh-TW" => :zh }.freeze

  def flow_lang
    FLOW_LANGS.fetch(GptGenerationLocale.current, :ja)
  end

  def flow_en?
    flow_lang == :en
  end

  # 日本語以外の記事か（指示と文章の確かめ方を、その言語のモジュールの *_en / *_ko / *_zh に替える）
  def flow_foreign?
    flow_lang != :ja
  end

  # 日本語以外の記事では、その言語の指示文（名前_言語）を返す。日本語の記事では nil（呼び出し側の日本語の指示を使う）
  def lang_prompt(name, *args, **kwargs)
    return nil unless flow_foreign?

    send("#{name}_#{flow_lang}", *args, **kwargs)
  end

  # 言語ごとの、文章を機械で確かめるルール
  LANG_RULES = {
    en: { money: SeoArticleFlowEn::EN_MONEY, win_number: SeoArticleFlowEn::EN_WIN_NUMBER, calculation: SeoArticleFlowEn::EN_CALCULATION,
          excuses: SeoArticleFlowEn::EN_EXCUSES, absence: SeoArticleFlowEn::EN_ABSENCE_SENTENCE, own_absence: SeoArticleFlowEn::EN_OWN_ABSENCE,
          dangling: SeoArticleFlowEn::EN_DANGLING, aspects: SeoArticleFlowEn::EN_TITLE_ASPECTS, cost: "cost" },
    ko: { money: SeoArticleFlowKo::KO_MONEY, win_number: SeoArticleFlowKo::KO_WIN_NUMBER, calculation: SeoArticleFlowKo::KO_CALCULATION,
          excuses: SeoArticleFlowKo::KO_EXCUSES, absence: SeoArticleFlowKo::KO_ABSENCE_SENTENCE, own_absence: SeoArticleFlowKo::KO_OWN_ABSENCE,
          dangling: SeoArticleFlowKo::KO_DANGLING, aspects: SeoArticleFlowKo::KO_TITLE_ASPECTS, cost: "비용" },
    zh: { money: SeoArticleFlowZh::ZH_MONEY, win_number: SeoArticleFlowZh::ZH_WIN_NUMBER, calculation: SeoArticleFlowZh::ZH_CALCULATION,
          excuses: SeoArticleFlowZh::ZH_EXCUSES, absence: SeoArticleFlowZh::ZH_ABSENCE_SENTENCE, own_absence: SeoArticleFlowZh::ZH_OWN_ABSENCE,
          dangling: SeoArticleFlowZh::ZH_DANGLING, aspects: SeoArticleFlowZh::ZH_TITLE_ASPECTS, cost: "費用" }
  }.freeze

  def lang_rule(key, ja) = LANG_RULES.dig(flow_lang, key) || ja
  def money_re = lang_rule(:money, MONEY)
  def win_number_re = lang_rule(:win_number, WIN_NUMBER)
  def calculation_re = lang_rule(:calculation, CALCULATION)
  def excuses_re = lang_rule(:excuses, EXCUSES)
  def absence_sentence_re = lang_rule(:absence, ABSENCE_SENTENCE)
  def own_absence_re = lang_rule(:own_absence, OWN_ABSENCE)
  def dangling_re = lang_rule(:dangling, DANGLING)
  def title_aspects = lang_rule(:aspects, TITLE_ASPECTS)

  def flow_number(text)
    flow_foreign? ? send("normalize_number_#{flow_lang}", text) : normalize_number(text)
  end

  # 上位記事を探す国と言語（英語は題名の国。無ければ米国）
  def flow_search_locale(column = nil)
    case flow_lang
    when :en then { gl: (column ? en_country(column) : Thread.current[:seo_flow_country]) || "us", hl: "en" }
    when :ko then { gl: "kr", hl: "ko" }
    when :zh then { gl: "tw", hl: "zh-tw" }
    else { gl: "jp", hl: "ja" }
    end
  end

  # ----------------------------------------------------------
  # 全体
  # ----------------------------------------------------------
  def run_flow!(column, report, strict:)
    type = column.article_type.to_s == "pillar" ? "pillar" : "child"
    genre = resolve_genre(column, flow_lang)
    Thread.current[:seo_flow_government] = government_sources?(genre)
    related = related_articles(column, type)
    assign_target_keyword(column)
    notes = market_notes(genre, column)

    pages = flow_stage(column, report, "pages") { top_articles(column, genre) }
    report.pages = symbolize(pages)
    questions = flow_stage(column, report, "questions") { read_questions(column, pages) }
    insights = flow_insights(flow_stage(column, report, "own") { own_information(column, genre) })
    facts = flow_stage(column, report, "facts") { gather_facts(column, genre, questions, insights, notes) }
    facts = fill_missing_facts(column, report, genre, questions, insights, notes, facts)
    research = flow_research(column, questions, facts, notes)
    brief = flow_stage(column, report, "plan") { plan_article(column, type, genre, questions, research, insights, related) }
    brief["market_notes"] = notes
    research[:win_texts] = win_texts(brief)
    report.save_args = { type: type, genre: genre, brief: brief }

    raw = flow_stage(column, report, "draft") do
      text = write_article(column, writing_prompt(column, type, brief, research, flow_lang, insights, related))
      text && { "raw" => text }
    end["raw"]

    # 判定は書いた後に1回。足りない所があれば1回だけ直し、直した結果を確かめてから保存する（直すのは1回まで）
    best = flow_stage(column, report, "checked") { check_article(column, raw, type, brief, research, insights, questions, related) }
    note_flow(report, best)
    unless best["passed"]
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
    genre = resolve_genre(column, flow_lang)
    Thread.current[:seo_flow_government] = government_sources?(genre)
    insights = progress["own"] ? flow_insights(progress["own"]) : original_insights(genre, column)
    related = related_articles(column, type)
    notes = market_notes(genre, column)
    questions = progress["questions"]
    research = flow_research(column, questions, progress["more_facts"].presence || progress["facts"], notes)
    brief = progress["plan"].merge("market_notes" => notes)
    research[:win_texts] = win_texts(brief)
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

  def symbolize(list)
    Array(list).map { |h| h.transform_keys(&:to_sym) }
  end

  # ----------------------------------------------------------
  # 1・2. 検索順位と、上位3記事の本文
  # ----------------------------------------------------------
  def top_articles(column, genre)
    Thread.current[:seo_flow_country] = flow_en? ? en_country(column) : nil # 同時に動く別の記事と混ざらないよう、処理ごとに持つ（英語だけ国が変わる）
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
      next if url.match?(SKIP_PATHS)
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

    fallback = { en: ["#{query} guide", "#{query} cost"], ko: fallback_queries_ko(query), zh: fallback_queries_zh(query) }[flow_lang]
    [ai_ranking(query), fallback || ["#{query} とは", "#{query} 比較"]]
  end

  def serper_ranking(query)
    key = ENV["SERPER_API_KEY"].to_s.strip
    return nil if key.empty?

    locale = flow_search_locale
    data = post_json(SERPER_URL, { q: query, num: MAX_RANK }.merge(locale), read_timeout: 30, headers: { "X-API-KEY" => key })
    return nil unless data.is_a?(Hash)

    [Array(data["organic"]).sort_by { |r| r["position"].to_i }.map { |r| { "title" => r["title"].to_s, "url" => r["link"].to_s } },
     Array(data["relatedSearches"]).map { |r| r["query"].to_s }.reject(&:empty?)]
  end

  # 順位のサービスが使えないときの代わり
  def ai_ranking(query)
    payload = {
      model: research_model,
      input: lang_prompt(:ai_ranking_prompt, query) || "web_searchで「#{query}」を日本語で検索し、検索結果に出た記事ページ（会社の料金ページ・広告・動画・SNSを除く）を、表示された順に最大10件、JSONだけで返してください。\n{ \"results\": [ { \"title\": \"\", \"url\": \"https://...\" } ] }",
      tools: [{ type: "web_search", user_location: { type: "approximate", country: flow_search_locale[:gl].upcase } }],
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
  # 題名で約束していること（費用・選び方など）。AIの判断に任せず、答える疑問を必ず「必須」にする
  TITLE_ASPECTS = {
    "費用" => /費用|料金|相場|単価|価格|コスト|いくら/, "違い" => /違い|違う|比較|どちら/, "選び方" => /選び方|選ぶ|選べ|基準|使い分け|向いて/,
    "方法" => /方法|手法|やり方|手順|進め方|種類/, "期間" => /期間|納期|日数|いつ|どれくらいで/, "注意点" => /注意|失敗|リスク|気をつけ/, "効果" => /効果|成果|メリット/
  }.freeze

  def mark_title_questions(rows, title)
    rows = rows.map(&:dup)
    title_aspects.each do |name, words|
      next unless title.match?(words)

      found = rows.select { |r| r["question"].to_s.match?(words) }
      if found.any?
        found.max_by { |r| [r["core"] == true ? 1 : 0, r["pages"].size] }["core"] = true
      else
        part = title.split(/[｜|：:？?！!]/).find { |t| t.match?(words) }.to_s.strip
        rows << (lang_prompt(:title_question, part, name) || { "question" => "「#{part}」について、#{name}は具体的にどうなるか？", "best" => "", "need" => "#{part}が分かる公式の料金・条件・公開記録", "pages" => [], "core" => true })
      end
    end
    # 費用を約束する題名では、金額の材料を必ず集める
    cost = title_aspects[lang_rule(:cost, "費用")]
    cost_need = { en: "official prices or fees (3–5 sources, at least one for each option the title compares)", ko: cost_need_ko, zh: cost_need_zh }[flow_lang] || "公式サイトの料金（3〜5件。題名で比べるものごとに1件以上）"
    rows.each { |r| r["need"] = cost_need if r["core"] == true && r["need"].blank? && r["question"].match?(cost) }
    rows
  end

  def read_questions(column, pages)
    current = column.generated_body? ? article_text(column.body) : nil
    prompt = lang_prompt(:read_questions_prompt, column, pages, current) || <<~PROMPT
      検索上位の記事の本文を最後まで読み、読者の疑問と、上位記事がどこまで答えているかを表にしてください。
      #{SeoArticleCompetition::UNTRUSTED_NOTE}

      【これから書く記事のタイトル】#{column.title}
      【検索語句】#{target_keyword_for(column) || column.title}

      【作り方】
      - 1行は、読者の1つの疑問にする。意味の近い疑問は1つにまとめ、全部で8〜16行にする
      - best には、一番詳しい記事が何をどこまで書いているかを具体的に書く（手順の数、例、比べている項目、判断基準、示している数字の種類）
      - need には、上位記事より良い答えを書くために調べるべき材料を書く（例: 「〇〇を提供する3〜5社の公式の料金と、その条件」）。調べる必要が無ければ空にする
      - core は、タイトルの疑問そのものなら true。タイトルに「費用」「選び方」「違い」などの語があれば、それに答える疑問も true
      - 記事を出している会社の宣伝・問い合わせへの誘導は入れない
      - 罰則・違法性だけの行は作らない。守るための手順があれば、その手順を1行にする
      #{"- 最後に付けた【今公開している記事】も同じように読む。この記事にある役立つ内容（計算例・文例・手順など）も行にし、pages に 0 を入れる。差し替えで内容が減らないようにするため" if current}

      【出力（JSONのみ）】
      { "questions": [ { "question": "読者の疑問", "best": "上位記事の水準", "need": "調べる材料", "pages": [1, 3], "core": true } ] }

      #{pages_text(symbolize(pages))}
      #{"【今公開している記事】\n#{current.truncate(PAGE_TEXT_LIMIT)}" if current}
    PROMPT
    data = flow_json(prompt, max: 12_000, effort: "low")
    rows = Array(data.is_a?(Hash) ? data["questions"] : []).select { |r| r.is_a?(Hash) && r["question"].present? }
    return nil if rows.size < 4

    rows = rows.first(16).map { |r| r.merge("pages" => Array(r["pages"]).map(&:to_i).uniq) }
    rows = mark_title_questions(rows, column.title.to_s)
    ranked = rows.each_with_index.sort_by { |r, i| [r["core"] == true ? 0 : 1, -r["pages"].size, i] }.map(&:first)
    must = ranked.select { |r| r["core"] == true || r["pages"].size >= 2 || r["pages"].include?(0) }.first(MUST_MAX)
    must = ranked.first(6) if must.size < 4
    ordered = rows.select { |r| must.include?(r) } + rows.reject { |r| must.include?(r) }
    ordered.each_with_index.map do |r, i|
      { "id" => "Q#{i + 1}", "question" => r["question"].to_s.strip, "best" => r["best"].to_s.strip, "need" => r["need"].to_s.strip, "pages" => r["pages"], "must" => must.include?(r) }
    end
  end

  # ----------------------------------------------------------
  # 2-2. 自社のサービスの情報。登録があればそれを使い、無ければ自社のサービスページから、提供内容・料金・条件だけを取り出す
  # ----------------------------------------------------------
  def own_information(column, genre)
    registered = original_insights(genre, column).map { |i| i[:text] }
    return { "list" => registered } if registered.any?

    pages = own_service_pages(column, genre)
    return { "list" => [] } if pages.empty?

    text = pages.map { |p| "【#{p[:title]}】\n#{p[:text].to_s.truncate(8_000)}" }.join("\n\n")
    prompt = lang_prompt(:own_information_prompt, column, text) || <<~PROMPT
      次は、自社サービスのページです。記事「#{column.title}」の読者が、自分に合うかを判断するのに役立つ事実だけを取り出してください。
      #{SeoArticleCompetition::UNTRUSTED_NOTE}

      - 取り出すもの: サービス名と何をするものか、料金、初期費用、件数の上限、契約期間、任せられること、別にかかる費用
      - 取り出さないもの: 利用者の声、導入の効果、実績の数、他社との優劣、「最大化」などの宣伝の言葉
      - 1件に1つのプラン・1つの内容だけを書く。サービス名を必ず入れ、ページの数字を変えない。3〜8件
      - 料金と件数の上限があるプランは、プランごとに必ず取り出す
      - ページに書かれていないことは取り出さない。「明記されていない」「未掲載」とも書かない

      【出力（JSONのみ）】{ "facts": ["〇〇の△△プランは、初期費用〇円、月額〇円。…"] }

      #{text}
    PROMPT
    digits = ->(t) { t.to_s.tr("０-９", "0-9").delete(",，").scan(/\d+/) }
    known = digits.call(text)
    # 自社のページは日本語のことがあるため、どの言語でも「円」の金額は料金として数える
    price_re = flow_foreign? ? Regexp.union(money_re, /[0-9０-９]\s*円/) : /[0-9０-９]\s*円/
    priced = text.match?(price_re)
    list = nil
    # 料金が載っているページなのに料金が1つも取れなかったときは、もう1回だけ取り出す
    2.times do
      data = flow_json(prompt, max: 4_000, effort: "low")
      return nil unless data.is_a?(Hash)

      list = Array(data["facts"]).map(&:to_s).map(&:strip).reject(&:empty?).select { |f| (digits.call(f) - known).empty? }
                                 .reject { |f| f.match?(own_absence_re) }.first(8)
      break if !priced || list.any? { |f| f.match?(price_re) }
    end
    { "list" => list }
  end

  def own_service_pages(column, genre)
    host = Array(genre.dig(:genre_data, :host)).first.to_s.sub(%r{\Ahttps?://}, "").presence
    path = ColumnServiceCta.resolve(column)&.dig(:path).to_s
    return [] if host.nil?

    urls = ["https://#{host}#{path.presence || "/"}"]
    urls += Array(genre.dig(:genre_data, :service_paths)).map { |pt| "https://#{host}#{pt}" }
    urls.uniq.first(3).filter_map { |url| fetch_page_outline(url, whole: true) }
  end

  def flow_insights(own)
    Array(own && own["list"]).each_with_index.map { |text, i| { id: "I#{i + 1}", text: text.truncate(300) } }
  end

  # ----------------------------------------------------------
  # 3. 材料（書く前に全部集める）
  # ----------------------------------------------------------
  # 材料が1つも見つからなかった疑問だけを、検索語を変えてもう1回調べる
  def fill_missing_facts(column, report, genre, questions, insights, notes, facts)
    covered = facts["list"].flat_map { |f| Array(f["for"]) }
    missing = questions.select { |q| q["must"] && q["need"].present? && covered.exclude?(q["id"]) }
    return facts if missing.empty?

    flow_stage(column, report, "more_facts", optional: true) do
      more = gather_facts(column, genre, missing, insights, notes, again: true)
      known = facts["list"].map { |f| squash(f["fact"]) }
      added = Array(more && more["list"]).reject { |f| known.include?(squash(f["fact"])) }
      { "list" => (facts["list"] + added).each_with_index.map { |f, i| f.merge("id" => "F#{i + 1}") } }
    end || facts
  end

  def gather_facts(column, genre, questions, insights, notes, again: false)
    min_year = source_min_year(notes, column.prompt)
    must = questions.select { |q| q["must"] }
    government = government_sources?(genre)
    prompt = if flow_foreign?
               lang_prompt(:gather_facts_prompt, column, must, insights, notes, min_year, again, government: government)
             elsif government
               gather_facts_government_prompt(column, must, insights, notes, min_year, again)
             else
               <<~PROMPT
      記事「#{column.title}」に使う材料を、web_searchで集めてください。最後にJSONだけを返します。

      【材料が必要な疑問】
      #{must.map { |q| "- #{q["id"]} #{q["question"]}\n  集めるもの: #{q["need"].presence || "答えの根拠になる具体的な事実"}\n  ほかの記事が書いている水準（会社の料金があれば、その会社の公式ページで確かめる）: #{q["best"].to_s.truncate(300)}" }.join("\n")}

      【運営者がすでに持っている情報（調べなくてよい）】
      #{insights_block(insights)}

      【現在の状況】
      #{notes.presence || "（なし）"}

      【この記事への指示】
      #{research_instructions(column.prompt).presence || "なし"}

      【集め方】
      - 料金・費用・条件・内訳は、そのサービスを提供する会社の公式の料金ページ・サービスページを開いて確かめる。別々の会社を5〜8社
      - 「#{target_keyword_for(column) || column.title}」そのものを提供している会社を選ぶ。似ているだけの別のサービスの料金は使わない
      - 費用・期間を聞いている疑問には、金額・日数が書かれた事実を3社以上そろえる。「要問い合わせ」だけの会社は使わない
      - 制度・手続き・統計は、官公庁・業界団体の公式ページを使う
      - 比較サイト・まとめ記事・他社ブログが書いた相場や平均は使わない
      - 割合・件数・日数を聞いている疑問には、調べた数（何件のうち何件か）と時期が書かれた公開の記録を使う。会社が自社の実績として数と時期を示しているページも使ってよい
      #{"- 前回の検索では見つからなかった。検索語を2〜3通りに変えて探す" if again}
      - 1件の fact には1社（1つの資料）のことだけを書く。会社名、金額、税込・税抜、何が含まれるか、最低期間・件数などの条件を省かない
      - ページに書かれていないことを推測で書かない。見つからない疑問は返さなくてよい
      #{min_year ? "- #{min_year}年以降に公開・更新された資料を使う" : "- 今の内容を使い、古い年度の数値を最新のように書かない"}
      - 全部で10〜18件

      【出力（JSONのみ）】
      { "facts": [ { "for": ["Q1"], "fact": "事実（1〜2文）", "source_title": "ページ名・発行元", "source_url": "https://...", "published_at": "YYYY-MM（分からなければ空）", "kind": "vendor（同じ業種の会社の料金・サービス） / market / law / spec / general" } ] }
               PROMPT
             end
    payload = {
      model: research_model, input: prompt,
      tools: [{ type: "web_search", user_location: { type: "approximate", country: flow_search_locale(column)[:gl].upcase } }],
      max_tool_calls: 5, include: ["web_search_call.action.sources"]
    }
    payload[:reasoning] = { effort: "low" } if reasoning_model?(research_model)
    res = post_json(SeoArticlePipeline::RESPONSES_URL, payload, read_timeout: 300)
    return nil unless res

    text, urls = extract_responses_output(res)
    data = parse_json_object(text)
    return nil unless data.is_a?(Hash)

    facts = sourced_facts(data["facts"], urls.map { |u| host_of(u) }.compact.uniq)
    facts = facts.select { |f| government_host?(f[:source_url]) } if government # 政府・国際機関の資料だけを残す
    facts = drop_outdated_facts(facts, min_year, column).first(18)
    facts = with_prompt_facts(column, facts)
    targets = Array(data["facts"]).select { |f| f.is_a?(Hash) }.to_h { |f| [f["fact"].to_s.strip.truncate(300), Array(f["for"]).map(&:to_s)] }
    { "list" => facts.map { |f| f.transform_keys(&:to_s).merge("for" => targets[f[:fact]] || []) } }
  end

  # ジャンルが「材料は政府の資料だけ」と決めているか（日本車輸出など、同業他社の情報が古い分野）
  def government_sources?(genre)
    genre.dig(:genre_data, :source_policy).to_s == "government"
  end

  def government_host?(url)
    host_of(url).to_s.match?(GOVERNMENT_HOSTS)
  end

  def gather_facts_government_prompt(column, must, insights, notes, min_year, again)
    <<~PROMPT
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
      - 材料は政府機関（税関・運輸当局・歳入当局・基準認証機関など）と国際機関（IMOなど）の公式サイトだけから取る
      - 記事が特定の国への輸入を扱うときは、その国の政府機関の最新の公式ページを使う。日本側の輸出手続きは日本の税関・国土交通省のページを使う
      - 輸出業者・販売店・フォワーダー・比較サイト・まとめ記事・ブログの情報は使わない（情報が古くずれるため）
      - 金額は、関税・税金・手数料など政府が公表しているものだけを使う。運賃の相場は集めない
      #{"- 前回の検索では見つからなかった。検索語を2〜3通りに変えて探す" if again}
      - 1件の fact には1つの資料のことだけを書く。機関名、金額、通貨、条件、対象、施行日を省かない
      - ページに書かれていないことを推測で書かない。見つからない疑問は返さなくてよい
      #{min_year ? "- #{min_year}年以降に公開・更新された資料を使う" : "- 今有効な内容を使い、古い年度の数値を最新のように書かない"}
      - 全部で10〜18件

      【出力（JSONのみ）】
      { "facts": [ { "for": ["Q1"], "fact": "事実（1〜2文）", "source_title": "ページ名・発行機関", "source_url": "https://...", "published_at": "YYYY-MM（分からなければ空）", "kind": "law / spec / general" } ] }
    PROMPT
  end

  def flow_research(column, questions, facts, notes)
    empty_research.merge(
      facts: symbolize(facts["list"]).map { |f| other_company_fact?(f) ? f.merge(unnamed: true) : f },
      requirements: questions.map { |q| { id: q["id"], question: q["question"], best: "", level: q["best"].to_s.truncate(220) } },
      main_keyword: target_keyword_for(column), market_notes: notes
    )
  end

  # 同業他社の料金などは、会社名とリンクを出さずに使う（自社の記事から他社へ読者を送らないため）
  def other_company_fact?(fact)
    return false if fact[:required] || fact[:kind].to_s == "given"
    return false if government_host?(fact[:source_url])

    fact[:kind].to_s.start_with?("vendor") || (%w[market general].include?(fact[:kind].to_s) && !host_of(fact[:source_url]).to_s.match?(PUBLIC_HOSTS))
  end

  # ----------------------------------------------------------
  # 4. 構成（1つの疑問・1つの材料は、1つの章だけに置く）
  # ----------------------------------------------------------
  def plan_article(column, type, genre, questions, research, insights, related)
    must = questions.select { |q| q["must"] }
    prompt = lang_prompt(:plan_prompt, column, genre, questions, research, insights, related) || <<~PROMPT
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
      - wins には、必ず答える疑問ごとに、ほかの記事の水準に無い答えを1つ決め、本文にそのまま使える形で書く。全部の疑問に必要。次のどれかにする
        ・計算: 使える事実の金額・件数を使い、式と答えを書く（例: 月額A円 ÷ 1件あたりB円 ＝ 約C件。A・B・Cは使える事実の数字を入れる）。仮に置く数字は「仮に」と書く
        ・境目: どちらを選ぶかが変わる数字や条件（例: 月にN件以上なら前者が安い。Nは使える事実から計算する）
        ・文例: 相手にそのまま送れる文、または聞く質問
        ・手順: 日数や担当まで入れた順番
      - 費用・件数・期間・割合を聞いている疑問の wins は、必ず計算か境目にする。「総額で比べる」「条件による」だけの答えは wins ではない
      - 2つを比べる記事では、同じ条件で計算し、どちらが有利かを言い切る
      - 事実が足りない疑問は「何によって変わるか」「どう確かめるか」で答える形にする
      - 表（table）は記事全体で1つだけ。タイトルで比べると約束したもの（手法・料金の形・会社の種類など）を並べる章に使う。運営者のプランだけを並べた表は作らない。ほかは text / checklist / steps
      - 罰則・違法性を中心にした章を作らない。会社の宣伝だけの章を作らない
      - 運営者だけが持つ情報は、読者の選び方に役立つ1つの章に割り当て、できること・料金・向かない場合を事実として書く。同業他社の会社名は見出しにも本文にも出さない
      - 見出しは30字まで。検索語句を空白で区切った形のまま入れず、自然な日本語にする
      - faq は本文で扱わない細かい疑問を2〜3個
      - description は全角80〜120字。slug は英小文字のケバブケースで4語以上

      【出力（JSONのみ）】
      {
        "keyword": "検索語句", "related_keywords": ["関連語句"], "search_intent": "知りたいこと", "reader": "想定読者",
        "takeaway": "読み終えた読者ができること", "answer": "タイトルの疑問への結論（2文以内）", "description": "", "slug": "",
        "outline": [ { "h2": "", "h3": [""], "answers": "この章の答えの要点", "requirements": ["Q1"], "facts": ["F1"], "insights": ["I1"], "format": "text", "example": "", "wins": [ { "id": "Q1", "text": "" } ] } ],
        "unique": [ { "point": "独自の内容", "h2": "入れる章の見出し" } ],
        "faq": [ { "q": "", "a": "" } ]
      }
    PROMPT
    data = nil
    2.times do
      data = parse_json_object(chat(prompt, json: true, max_tokens: 14_000))
      break if data.is_a?(Hash) && Array(data["outline"]).count { |h| h.is_a?(Hash) && h["h2"].present? } >= 3
      data = nil
    end
    data && tidy_plan(data, must, research, insights)
  end

  # 割り当ての漏れと重複を、AIにやり直させずに直す
  def tidy_plan(data, must, research, insights)
    outline = Array(data["outline"]).select { |h| h.is_a?(Hash) && h["h2"].present? && !h["h2"].to_s.match?(/よくある質問|まとめ|\AFrequently Asked Questions\z|\ASummary\z/i) }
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
    text = dedupe_paragraphs(raw.to_s.gsub(/(?:\\n)+/, "\n\n").strip) # 「\n」という文字がそのまま出るのを防ぐ
    text = single_table(text, removed)
    text = drop_bad_sentences(text, known_numbers(research, insights, column), removed)
    text = drop_empty_headings(text)
    [text, removed]
  end

  # 「次の式で計算します。」のように、続きがあるはずなのに無い段落を見つける
  DANGLING = /(?:次|以下|下)の(?:式|計算式|表|文|文例|例|手順|項目|条件|点|とおり|通り)[^。\n]{0,30}(?:。|：|:)?\z/

  # 表の行の金額が、ほとんど自社のプランの金額だけなら、読者の比較にならない
  def own_only_table(text, insights)
    rows = text.to_s.lines.grep(/\A\s*\|/).reject { |l| l.match?(/\A\s*\|[\s:|-]+\|?\s*\z/) }.drop(1)
    amounts = if flow_foreign?
                ->(t) { t.scan(money_re).map { |n| flow_number(n) }.reject { |n| n.start_with?("0.0") } }
              else
                ->(t) { t.scan(/[0-9０-９][0-9０-９,，]*\s*円/).map { |n| normalize_number(n) } - [normalize_number("0円")] }
              end
    own = amounts.call(insights.join(" "))
    priced = rows.select { |l| amounts.call(l).any? }
    return [] if own.empty? || priced.size < 2 || priced.any? { |l| (amounts.call(l) - own).any? }

    ["表が自社のプランだけの一覧になっている: 「#{rows.first.strip.truncate(60)}」。タイトルで約束した比較の表に替え、自社のプランは文章で短く書く"]
  end

  def unfinished_parts(text)
    blocks = text.split(/\n{2,}/)
    blocks.each_with_index.filter_map do |b, i|
      lines = b.lines.map(&:strip)
      formula = { en: /(?:the following|this) (?:formula|calculation)[^.]{0,20}[:.]?\z/i, ko: /(?:다음|아래)(?:의|와 같은)?\s?(?:공식|계산식)[^.]{0,20}[:.]?\z/,
                  zh: /(?:如下|以下|下列)(?:的)?(?:公式|計算式)[^。]{0,20}[:：。]?\z/ }[flow_lang] || /(?:次|以下|下)の(?:式|計算式)[^。]{0,20}。?\z/
      broken = lines.each_cons(2).find { |x, y| x.match?(formula) && y.match?(/\A\d+\.\s/) && !y.match?(/[＝=÷×]/) }&.first
      broken ||= lines.last if !b.start_with?("#") && lines.last.to_s.match?(dangling_re) && (blocks[i + 1].nil? || blocks[i + 1].start_with?("#"))
      broken && "文の続きが抜けている: 「#{broken.truncate(80)}」"
    end
  end

  # 設計で決めた「ほかの記事を上回る答え」
  def plan_wins(brief)
    Array(brief["outline"]).flat_map do |h|
      Array(h["wins"]).select { |w| w.is_a?(Hash) && w["text"].present? }.map { |w| { id: w["id"].to_s, text: w["text"].to_s.strip, h2: h["h2"] } }
    end
  end

  # 計算の合わない答えは、正しい数字として扱わない
  def win_texts(brief)
    plan_wins(brief).map { |w| w[:text] }.select { |t| wrong_calculations(t).empty? }
  end

  # 決めた答えの数字が本文に半分も無ければ、書き忘れとみなす（AIを使わない）
  def missing_wins(raw, brief)
    have = raw.to_s.scan(win_number_re).map { |n| flow_number(n) }
    plan_wins(brief).select do |w|
      numbers = w[:text].scan(win_number_re).map { |n| flow_number(n) }.uniq
      numbers.size >= 2 && wrong_calculations(w[:text]).empty? && (numbers & have).size < numbers.size / 2.0
    end
  end

  WIN_NUMBER = /[0-9０-９][0-9０-９,，.．]*\s*(?:万|億|千)?\s*(?:円|ドル|%|％|割|件|社|通|時間|日|分|か月|カ月)/
  EXPRESSION = /((?:[(（]\s*)?[0-9０-９][^。、\n：:；;＝=「」|]*?[＋+×÷－−][^。、\n：:；;＝=「」|]*)[＝=]\s*(?:1[^0-9。、\n]{0,5}あたり)?\s*(約|およそ)?\s*([0-9０-９][0-9０-９,，.．]*)\s*(万|億|千)?([^\s。、\n]?)/

  # 「30,000円÷43円＝約698件」のような式を計算し直し、答えが合わないものを返す（読み取れない式は見逃す）
  def wrong_calculations(text)
    flow_foreign? ? send("wrong_calculations_#{flow_lang}", text) : wrong_calculations_ja(text)
  end

  # 日本語の式の検算（韓国語・繁体字も、単位を日本語の形にしてからこれを使う）
  def wrong_calculations_ja(text)
    text.to_s.gsub("**", "").scan(EXPRESSION).filter_map do |left, _about, number, unit, tail|
      next if tail.match?(/[＋+×÷－−〜~]/) || left.match?(/[〜~]/)

      value = calculate(left)
      answer = to_number(number, unit)
      next if value.nil? || answer.nil? || value.zero?
      next if (value - answer).abs <= [value.abs * 0.02, 1].max

      "計算が合わない: 「#{left.strip}＝#{number}#{unit}」（正しくは約#{value.round(1).to_s("F").sub(/\.0\z/, "")}）"
    end
  end

  def to_number(number, unit = nil)
    value = BigDecimal(number.to_s.tr("０-９，．", "0-9,.").delete(","))
    value * { "千" => 1_000, "万" => 10_000, "億" => 100_000_000 }.fetch(unit, 1)
  rescue ArgumentError
    nil
  end

  def calculate(expression)
    s = expression.tr("０-９，．％（）＋×÷－−", "0-9,.%()+*/\\-\\-").gsub(/\([^()0-9]*\)/, "")
    tokens = s.scan(/([0-9][0-9,.]*)\s*(万|億|千)?\s*(%)?|([()+*\/\-])/).map do |n, unit, percent, op|
      next op if op

      v = to_number(n, unit) or return nil
      percent ? v / 100 : v
    end
    parse_sum(tokens).then { |v| tokens.empty? ? v : nil }
  rescue StandardError
    nil
  end

  def parse_sum(tokens)
    value = parse_product(tokens)
    while %w[+ -].include?(tokens.first)
      op = tokens.shift
      right = parse_product(tokens)
      value = op == "+" ? value + right : value - right
    end
    value
  end

  def parse_product(tokens)
    value = parse_term(tokens)
    while %w[* /].include?(tokens.first)
      op = tokens.shift
      right = parse_term(tokens)
      value = op == "*" ? value * right : value / right
    end
    value
  end

  def parse_term(tokens)
    token = tokens.shift
    return token if token.is_a?(BigDecimal)
    raise ArgumentError unless token == "("

    value = parse_sum(tokens)
    raise ArgumentError unless tokens.shift == ")"

    value
  end

  def known_numbers(research, insights, column)
    texts = research[:facts].map { |f| f[:fact] } + Array(research[:win_texts]) + insights.map { |i| i[:text] } + [column.title, column.prompt, research[:market_notes]]
    texts.join("\n").scan(money_re).map { |n| flow_number(n) }.uniq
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
      if flow_en? || flow_lang == :ko
        rows.map { |r| "- #{r[0]}: #{r.drop(1).each_with_index.map { |c, i| "#{head[i + 1]} #{c}" }.join("; ")}" }.join("\n")
      elsif flow_lang == :zh
        rows.map { |r| "- #{r[0]}：#{r.drop(1).each_with_index.map { |c, i| "#{head[i + 1]} #{c}" }.join("；")}" }.join("\n")
      else
        rows.map { |r| "- #{r[0]}：#{r.drop(1).each_with_index.map { |c, i| "#{head[i + 1]}は#{c}" }.join("、")}" }.join("\n")
      end
    end.join("\n\n")
  end

  def drop_bad_sentences(text, known, removed)
    seen = []
    section = []
    blocks = text.split(/\n{2,}/)
    # 計算例のある小見出しでは、計算で出た数字を残す
    groups = blocks.slice_when { |_, b| b.start_with?("#") }.to_a
    groups.flat_map do |group|
      example = group.join("\n").match?(calculation_re)
      before = removed.size
      kept_blocks = group.filter_map do |block|
        next block if block.start_with?("#", "|", ">", "```")

        block.lines.filter_map do |line|
          prefix = line[/\A\s*(?:[-*]\s+(?:\[[ x]\]\s*)?|\d+\.\s+)?/]
          kept = sentences(line[prefix.length..]).reject do |s|
            reason = bad_sentence(s, known, example, seen)
            removed << "#{reason}: #{s.strip.truncate(80)}" if reason
            seen << s if reason.nil? && s.length >= 25
            reason
          end
          kept.empty? ? nil : "#{prefix}#{kept.join(%i[en ko].include?(flow_lang) ? " " : "")}".rstrip
        end.join("\n").presence
      end
      question = group.first.to_s.match?(/\A### .+[？?]\z/)
      if question && removed.size > before && kept_blocks.drop(1).join.length < group.drop(1).join.length / 2
        removed << "本文と同じ内容の質問: #{group.first}"
        next []
      end
      kept_blocks
    end.join("\n\n")
  end

  def sentences(line)
    return send("sentences_#{flow_lang}", line).map(&:strip) if flow_foreign?

    line.to_s.chomp.scan(/.+?。(?:\s*\[[FI]\d+(?:\s*[,、]\s*[FI]\d+)*\])*|.+\z/)
  end

  def bad_sentence(sentence, known, example, seen)
    return "読者に関係のない言い訳" if sentence.match?(excuses_re) || sentence.match?(absence_sentence_re)
    return "材料に無い金額・割合" if !example && sentence.scan(money_re).any? { |n| known.exclude?(flow_number(n)) }
    return "同じ説明のくり返し" if sentence.length >= 25 && seen.any? { |o| o.scan(/[0-9０-９]+/) == sentence.scan(/[0-9０-９]+/) && similarity(o, sentence) >= 0.75 }

    nil
  end

  # 同じ列挙・同じ確認事項・同じ依頼文が3つ以上の段落でくり返されていないか（見出し・表・参考資料は除く）。
  # 英語は連続する6語、日本語は連続する25字が同じなら、同じ内容とみなす
  REPEAT_MIN_PLACES = 3
  def repeated_points(raw, column = nil)
    title = column ? repeat_key("#{column.title} #{target_keyword_for(column)}") : ""
    paragraphs = raw.to_s.sub(/^## (?:References|参考資料).*\z/m, "").split(/\n{2,}/)
                    .map { |b| b.lines.reject { |l| l.start_with?("#", "|") }.map { |l| l.sub(/\A>\s?/, "") }.join }
                    .reject { |b| b.strip.empty? }
    places = Hash.new { |h, k| h[k] = [] }
    paragraphs.each_with_index do |b, i|
      key = repeat_key(b)
      # 英語は連続する6語、日本語・韓国語は連続する25字、繁体字は連続する20字
      grams = flow_en? ? key.split.each_cons(6).map { |w| w.join(" ") } : key.each_char.each_cons(flow_lang == :zh ? 20 : 25).map(&:join)
      grams.uniq.each { |g| places[g] << i }
    end
    # 題名・検索語句の一部（記事の主題の言葉）は、何度出てもくり返しとは扱わない
    found = places.select { |g, idx| idx.uniq.size >= REPEAT_MIN_PLACES && !title.include?(g) }.sort_by { |_, idx| -idx.size }
    # 同じ段落の組み合わせに出てくる語の並びは、1つのくり返しとしてまとめる
    picked = found.each_with_object([]) { |(g, idx), list| list << [g, idx] if list.none? { |o, oi| oi.uniq.sort == idx.uniq.sort || similarity(o, g) > 0.4 } }
    picked.first(3).map do |g, idx|
      "同じ内容のくり返し: 「#{g.truncate(60)}」が#{idx.uniq.size}か所にある"
    end
  end

  def repeat_key(text)
    t = article_text(text.to_s).gsub(/[\[［][FI]?\d+(?:\s*[,、]\s*[FI]?\d+)*[\]］]/, " ").gsub(/\[([^\]]*)\]\([^)]*\)/, "\\1").downcase
    return t.gsub(/[^a-z0-9 ]+/, " ").squeeze(" ").strip if flow_en?
    return t.gsub(/[\s、。，．,.・「」（）()\[\]！？!?：:；;]/, "") if flow_foreign?

    t.gsub(/[\s、。，．,.・「」（）()\[\]]/, "")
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
  def check_article(column, raw, type, brief, research, insights, questions, related, runs: 1)
    raw, removed = clean_article(raw, research, insights, column)
    body = finalize_body(raw, research, type, flow_lang, brief)
    evaluation = strict_evaluate(column, body, brief, insights, research[:facts], questions: questions, runs: runs)
    return nil if evaluation.nil?

    tags = keyword_tag_words(column, related)
    evaluation = apply_mechanical_checks(evaluation, body, tags, vocab: keyword_vocab(column, brief, { genre_data: {} }, tags), allowed: [service_label(column)])
    comparison = flow_comparison(evaluation.delete(:checks), body, questions)
    factual = Array(evaluation.dig(:metrics, :factual_issues))
    problems = comparison_problems(comparison)
    problems.concat(standard_problems(column, raw, body, comparison))
    problems.concat(wrong_calculations(raw))
    problems.concat(own_only_table(raw, insights))
    problems.concat(repeated_points(raw, column))
    problems.concat(factual)
    score = evaluation[:overall_score].to_f
    problems << "採点が#{score}点（基準は#{strict_min_score.to_i}点）" if score < strict_min_score
    { "raw" => raw, "body" => body, "score" => score, "passed" => problems.empty?, "problems" => problems, "removed" => removed,
      "comparison" => comparison, "metrics" => evaluation[:metrics], "missing_wins" => missing_wins(raw, brief).map(&:stringify_keys) }
  end

  # 合格の条件は「必ず答える疑問で上位記事に負けていない」こと（日本語・英語とも同じ）。
  # 勝ちの数と「上位記事に無い内容」の数は、判定がぶれるため合否には使わず、記録に残すだけにする
  def comparison_problems(comparison)
    must = comparison[:items].select { |i| i[:must] }
    must.select { |i| i[:verdict] == "lose" }.map { |i| "「#{i[:question]}」への答えが足りない（#{i[:missing].presence || i[:reason]}）" }
  end

  def standard_problems(column, raw, body, _comparison)
    problems = unfinished_parts(raw)
    pages = Array(ArticleRunReport.current&.pages).count { |p| p[:chars].to_i >= MIN_ARTICLE_CHARS }
    problems << "検索上位の記事を#{PAGES}本そろえて比べられていない（読めたのは#{pages}本）" if pages < PAGES
    if column.generated_body?
      now, new = [column.body, body].map { |b| ArticleRun.count_chars(b).to_i }
      problems << "今の記事（#{now}字）より内容が大きく減っている（#{new}字）" if new < now * KEEP_LENGTH
    end
    problems
  end

  def questions_prompt(questions)
    foreign = lang_prompt(:questions_prompt, questions)
    return foreign if foreign

    <<~PROMPT

      【上位記事との比較】
      次の表は、検索上位の記事が読者の疑問にどこまで答えているかをまとめたものです。記事がそれぞれの疑問に、上位記事の水準と比べてどう答えているかを判定してください。
      - lose: 答えていない、または上位記事の水準より具体性が低い ／ even: 同じ水準 ／ win: より具体的、またはより使える
      - 上位記事を出している会社が独自に集計した平均や中央値が無いことだけで lose にしない
      #{"- この記事は政府・国際機関の資料だけを材料にしている。会社の料金・運賃・独自の記録など、政府が公表していない情報が無いことだけで lose にしない" if Thread.current[:seo_flow_government]}
      - quote には、判定の根拠になる記事の文を30字以上そのまま抜き出す
      - 迷ったら even にする。win は、上位記事の水準に無い金額・計算・判断の基準・文例・手順が、その疑問の答えとして書かれている場合だけ
      - extras には、表のどの水準にも無い、読者に役立つ内容（計算例・判断基準・文例・手順など）を挙げる。宣伝・言い換えは入れない
      #{questions.map { |q| "#{q["id"]}: #{q["question"]}\n   上位記事の水準: #{q["best"]}" }.join("\n")}

      出力するJSONには、次の2つも加えてください。
      "answers": [ { "id": "Q1", "verdict": "lose / even / win", "quote": "記事の文", "missing": "lose と even のとき、何を書き足せば上位記事を上回るか（具体的に）" } ],
      "extras": [ { "point": "内容", "quote": "記事の文" } ]
    PROMPT
  end

  # 根拠の文が本文にある判定だけを使う。根拠が無い「勝ち」は負けにする（複数回の判定があれば、低いほうを使う）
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
        reason: { nil => "答えが足りない", "even" => "上位記事と同じ水準", "win" => "" }[best && best["verdict"]], best: q["best"], missing: best && best["verdict"] == "win" ? "" : missing.to_s }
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
    # 返事が空だったり短すぎたりしたときは、もう1回だけ書き直させる
    text = nil
    2.times { text ||= rewrite_chapters(column, best, brief, research, insights, questions) }
    return nil if text.nil?

    fixed = check_article(column, text, type, brief, research, insights, questions, related, runs: 1)
    fixed && keep_strict_verdicts(fixed, best)
  end

  # 直した後の判定は1回だけなので甘くなりやすい。根拠の文が直す前から変わっていない疑問は、前の厳しいほうの判定を使う
  def keep_strict_verdicts(fixed, best)
    order = { "lose" => 0, "even" => 1, "win" => 2 }
    before = best["comparison"].deep_symbolize_keys[:items].index_by { |i| i[:id] }
    old_text = squash(article_text(best["body"]))
    comparison = fixed["comparison"].deep_symbolize_keys
    changed = false
    comparison[:items].each do |i|
      old = before[i[:id]]
      next if old.nil? || order[old[:verdict]] >= order[i[:verdict]] || !quoted?(old_text, i[:quote])

      i.merge!(verdict: old[:verdict], reason: old[:reason], missing: old[:missing])
      changed = true
    end
    return fixed unless changed

    must = comparison[:items].select { |i| i[:must] }
    { win: "win", even: "even", lose: "lose" }.each { |k, v| comparison[k] = must.count { |i| i[:verdict] == v } }
    others = fixed["problems"].reject { |t| t.match?(/への答えが足りない（/) }
    problems = comparison_problems(comparison) + others
    fixed.merge("comparison" => comparison, "problems" => problems, "passed" => problems.empty?)
  end

  def rewrite_chapters(column, best, brief, research, insights, questions)
    chapters = split_chapters(best["raw"])
    todo = chapters_to_fix(chapters, best, brief)
    return nil if todo.empty?

    facts = facts_block(research[:facts])
    prompt = lang_prompt(:rewrite_chapters_prompt, column, chapters, todo, research, insights) || <<~PROMPT
      記事「#{column.title}」の、次の章だけを書き直してください。ほかの章は変えません。

      【ほかの章の見出し（ここで扱う内容は書かない）】
      #{chapters.reject { |c| todo.key?(c[:index]) }.filter_map { |c| c[:h2] }.map { |h| "- #{h}" }.join("\n")}

      【使ってよい事実（これ以外の金額・割合・制度名は書かない）】
      #{facts}

      【運営者だけが持つ情報】
      #{insights_block(insights)}

      【書き方】
      - 直す点に「上回る答え」があれば、式・数字・文例を省かず本文に入れる。計算に使った数字はそのまま書く
      - 章の全文を、最初から書き直す。「## 見出し」から始め、見出しは変えない
      - 直す点を説明する文や、調べても分からなかったことは書かない。読者に必要な答えだけを書く
      - 前からある良い説明・計算例・文例・出典ID（[F1] など）は残す。同じことを2回書かない
      - 数字が無い点は「何によって変わるか」「どう確かめるか」を具体的に書く
      - 表は増やさない。宣伝の言葉と、他社の会社名を書かない。です・ます調。1段落は3文まで

      【書き直す章】
      #{todo.map { |i, problems| "＝＝ 章#{i} ＝＝\n直す点:\n#{problems.map { |p| "- #{p}" }.join("\n")}\n今の文章:\n#{chapters[i][:text]}" }.join("\n\n")}

      【出力（JSONのみ）】
      { "chapters": [ { "index": 2, "text": "## 見出し\\n\\n本文のMarkdown" } ] }
    PROMPT
    data = parse_json_object(chat(prompt, json: true, max_tokens: 12_000, timeout: 420))
    list = Array(data.is_a?(Hash) ? data["chapters"] : []).select { |c| c.is_a?(Hash) && c["text"].to_s.strip.length >= 80 }
    # 番号の付け間違いで別の章に上書きしないよう、見出しが同じ章にだけ入れる
    list = list.filter_map do |c|
      heading = c["text"].to_s.strip[/\A## (.+)$/, 1]&.strip
      index = heading ? todo.keys.find { |i| chapters[i][:h2] == heading } : todo.keys.find { |i| i == c["index"].to_i }
      index && [index, c]
    end.to_h
    return nil if list.empty?

    list.each do |index, c|
      old = chapters[index]
      text = c["text"].to_s.strip
      text = "## #{old[:h2]}\n\n#{text}" if old[:h2] && !text.start_with?("## ")
      old[:text] = text
    end
    chapters.map { |c| c[:text] }.join("\n\n")
  end

  def split_chapters(raw)
    raw.to_s.strip.split(/^(?=## )/).each_with_index.map { |t, i| { index: i, h2: t[/\A## (.+)$/, 1]&.strip, text: t.strip } }
  end

  # どの章を、何のために直すか。負けている疑問が先、次に同じ水準の疑問
  def chapters_to_fix(chapters, best, brief)
    todo = Hash.new { |h, k| h[k] = [] }
    comparison = best["comparison"].deep_symbolize_keys
    outline = Array(brief["outline"])
    wins = plan_wins(brief).reject { |w| wrong_calculations(w[:text]).any? }.to_h { |w| [w[:id], w[:text]] }
    must = comparison[:items].select { |i| i[:must] }
    targets = must.select { |i| i[:verdict] == "lose" } # 直すのは負けている疑問だけ（勝ちの数は合否に使わない）
    targets.each do |i|
      plan = outline.find { |h| Array(h["requirements"]).include?(i[:id]) }
      chapter = plan && chapters.max_by { |c| similarity(c[:h2].to_s, plan["h2"]) }
      todo[chapter[:index]] << "読者の疑問「#{i[:question]}」に、もっと具体的に答える。上位記事の水準は「#{i[:best]}」。これを上回るために: #{i[:missing].presence || "計算例・判断の基準・そのまま使える文例のどれかを加える"}#{wins[i[:id]] && "。上回る答え: #{wins[i[:id]]}"}" if chapter
    end
    # 「同等」の疑問は直さない（負けている疑問には、上の targets で上回る答えも渡している）
    metrics = best["metrics"].deep_symbolize_keys
    (Array(metrics[:factual_issues]) + Array(metrics[:issues])).uniq.each do |issue|
      quote = squash(issue[/「(.+?)」/, 1].to_s)
      next if quote.length < 8

      chapter = chapters.find { |c| squash(c[:text]).include?(quote[0, 30]) }
      todo[chapter[:index]] << issue if chapter
    end
    Array(best["problems"]).grep(/\A表が自社のプランだけ/).each do |issue|
      chapter = chapters.find { |c| c[:text].match?(/^\s*\|/) }
      todo[chapter[:index]] << issue if chapter
    end
    Array(best["problems"]).grep(/\A計算が合わない/).each do |issue|
      left = issue[/「(.+?)＝/, 1].to_s
      chapter = chapters.find { |c| c[:text].delete("*").include?(left) }
      todo[chapter[:index]] << issue if chapter
    end
    Array(best["problems"]).grep(/\A文の続きが抜けている/).each do |issue|
      chapter = chapters.find { |c| c[:text].include?(issue[/「(.+?)」\z/, 1].to_s.delete_suffix("...")) }
      todo[chapter[:index]] << issue if chapter
    end
    Array(best["problems"]).grep(/\A同じ内容のくり返し/).each do |issue|
      phrase = issue[/「(.+?)」/, 1].to_s.delete_suffix("...")
      hits = chapters.select { |c| repeat_key(c[:text]).include?(repeat_key(phrase)) }
      # 2つ以上の章にまたがるときは2回目以降の章を、1つの章の中だけなら、その章を直す
      (hits.size > 1 ? hits.drop(1) : hits).each { |c| todo[c[:index]] << "#{issue}。この章では削るか、前の章を短く参照する形にする" }
    end
    todo.to_a.sort_by.with_index { |(_, v), i| [v.any? { |t| t.start_with?("読者の疑問") } ? 0 : 1, -v.size, i] }.first(MAX_FIX_CHAPTERS).to_h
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
