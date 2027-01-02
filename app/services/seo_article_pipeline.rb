# frozen_string_literal: true

require "net/http"
require "json"
require "nokogiri"

# 通常モード（default）の親記事・子記事を生成する新パイプライン。
#
#   1. Web調査   : 上位記事の傾向と、出典URL付きの事実を集める（Responses API + web_search）
#   2. 上位比較  : 検索上位3記事の本文を読み、答えている項目を一覧にする。3本読めなければ書かずに止める
#      構成設計  : 検索意図・結論・見出し・使う事実を決め、一覧の項目をすべて見出しに割り当てる
#   3. 一括執筆  : 記事全体を1回で書く（セクション別生成による重複・水増しを防ぐ）
#   4. 比較と加筆: 上位3記事と項目ごとに比べ、負けている項目を加筆する（文字数の目標・上限は置かない）
#   5. 採点と修正: 記事全文を厳しく採点し、指摘箇所を直す。比較の合格と採点の基準点の両方を満たした記事だけを保存する
#   6. 参考資料  : 本文中の [F1] を番号に置き換え、出典一覧を末尾に付ける
#
#   ・上位3記事との比較は SeoArticleCompetition にある
#   ・ジャンルに登録した「自社だけが持つ情報」を最優先で使う
#
# ENV（.env）
#   ARTICLE_PIPELINE=legacy          旧生成（GptPillarGenerator / GptArticleGenerator）に戻す
#   ARTICLE_WRITER_MODEL             構成・執筆・書き直しのモデル（既定: gemini-3.8-flash。claude- で始まると Anthropic API、gemini- で始まると Gemini API）
#   ARTICLE_RESEARCH_MODEL           Web調査のモデル（OpenAI。既定: gpt-5.4-mini）
#   ARTICLE_WEB_RESEARCH=false       Web調査を止める
#   ARTICLE_RESEARCH_MAX_SEARCHES    1記事あたりの検索回数上限（既定: 5）
#   ARTICLE_COMPARE_ROUNDS           上位3記事に負けた項目を加筆する回数の上限（既定: 3）
#   ARTICLE_MAX_REWRITES             書き直しの上限回数（既定: 2）
#   ARTICLE_EVAL_MODEL               採点のモデル（OpenAI。既定: gpt-5.4-mini）
#   ARTICLE_STRICT_MIN_SCORE         書き直しを止める点数。既存記事の書き直しでは、これ未満なら元の本文を残す（既定: 80）
#   ARTICLE_REASONING_EFFORT         gpt-5系の推論量 low / medium / high（既定: medium）
class SeoArticlePipeline
  PRICE_NOTE = "各社の公式サイトで確認した内容です。"
  PRICE_NOTE_EN_HEAD = "*Prices and terms were checked on each company's official website in"
  # 日本語以外の記事の、決まった見出しと注記（言語ごと）
  LANG_TEXTS = {
    en: { references: "References", faq: "Frequently Asked Questions", summary: "Summary" },
    ko: { references: "참고 자료", faq: "자주 묻는 질문", summary: "요약" },
    zh: { references: "參考資料", faq: "常見問題", summary: "總結" }
  }.freeze
  PRICE_NOTE_KO_TAIL = "기준 각 업체의 공식 웹사이트에서 확인한 내용입니다."
  PRICE_NOTE_ZH_TAIL = "於各公司官方網站確認的內容。"
  REFERENCE_HEADINGS = %w[参考資料 References 참고\ 자료 參考資料].freeze
  class GenerationCancelledError < StandardError; end
  # 厳格な採点で基準点に届かなかった（元の本文は変えない）
  class QualityGateError < StandardError
    attr_reader :score, :feedback

    def initialize(score, feedback)
      @score = score
      @feedback = feedback
      super("基準に届いていません（採点#{score}点。#{feedback}）")
    end
  end

  CHAT_URL = "https://api.openai.com/v1/chat/completions"
  RESPONSES_URL = "https://api.openai.com/v1/responses"
  ANTHROPIC_URL = "https://api.anthropic.com/v1/messages"
  GEMINI_URL = "https://generativelanguage.googleapis.com/v1beta/models/%<model>s:generateContent"
  DEFAULT_WRITER_MODEL = "gemini-3.8-flash"
  FALLBACK_WRITER_MODEL = "gpt-5.4-nano"
  # 上位記事の見出しのうち、本文ではない欄（関連記事・宣伝・SNSなど）
  NON_CONTENT_HEADING = /関連(する)?(記事|コラム|サービス)|よく読まれ|人気記事|おすすめ記事|SNS|この記事は以下|トレンド|おまかせください|ご相談|お問い合わせ|メルマガ|カテゴリ|タグ|著者|監修者|プロフィール/
  PAGE_USER_AGENT = "Mozilla/5.0 (compatible; DrafityResearchBot/1.0; +https://drafity.pro)"

  BANNED_PHRASES = %w[いかがでしたか この記事では 本記事では 今回は].freeze

  # 採点前の自己点検で直す項目（記事内の該当する文を探して直す）
  SELF_REVIEW_CHECKS = [
    "使ってよい事実に書かれていない「ペナルティ」「除外」「順位低下」「義務」「必須」「禁止」などの断定。事実の範囲の言い方に弱めるか削る",
    "公式が「推奨」「案」「場合により」としていることを、一般の要件のように書いている文。位置付けと対象を正しく書く",
    "記事テーマ（タイトルの疑問）と関係の薄い段落・表の行・よくある質問。削る",
    "「〜が重要です」「〜が求められます」「〜につながります」「〜が不可欠です」で終わる抽象的な文。具体的な手順・判断基準・条件に置き換える",
    "運営者の一次情報と違う数値・言い換え・誇張（「3語以上」を「4語以上」と変えるなど）。一次情報どおりに直す",
    "「完全に」「唯一の」「抜本的」「飛躍的」「極めて」などの言い過ぎ"
  ].freeze

  class << self
    include SeoArticlePipelineEnPrompts
    include SeoArticleFlowEn
    include SeoArticleFlowKo
    include SeoArticleFlowZh
    include SeoArticleCompetition
    include SeoArticleFlow
    def enabled?
      ENV.fetch("ARTICLE_PIPELINE", "v2").to_s.strip.downcase != "legacy"
    end

    def writer_model
      model = ENV["ARTICLE_WRITER_MODEL"].presence || DEFAULT_WRITER_MODEL
      # Claude を指定していても ANTHROPIC_API_KEY が無ければ OpenAI で書く
      return FALLBACK_WRITER_MODEL if anthropic_model?(model) && ENV["ANTHROPIC_API_KEY"].blank?
      return FALLBACK_WRITER_MODEL if gemini_model?(model) && ENV["GEMINI_API_KEY"].blank?

      model
    end

    def research_model
      model = ENV["ARTICLE_RESEARCH_MODEL"].presence || "gpt-5.4-mini"
      anthropic_model?(model) || gemini_model?(model) ? "gpt-5.4-nano" : model # Web調査は OpenAI の web_search を使う
    end

    def anthropic_model?(model)
      model.to_s.start_with?("claude")
    end

    def gemini_model?(model)
      model.to_s.start_with?("gemini")
    end

    # 今ある本文を、書き直さずに採点だけする。基準は既存記事の書き直し（strict）と同じ。本文は変えない
    def evaluate_existing!(column)
      raise ColumnBodyGenerator::EmptyOutputError, "本文がありません" if column.body.blank?

      lang = GptGenerationLocale.english? ? :en : :ja
      genre = resolve_genre(column, lang)
      type = column.article_type.to_s == "pillar" ? "pillar" : "child"
      brief = { "keyword" => target_keyword_for(column), "market_notes" => market_notes(genre, column) }
      tag_words = keyword_tag_words(column, related_articles(column, type))
      evaluation = strict_evaluate(column, column.body, brief, original_insights(genre, column))
      evaluation = apply_mechanical_checks(evaluation, column.body, tag_words, vocab: keyword_vocab(column, brief, genre, tag_words))
      raise ColumnBodyGenerator::EmptyOutputError, "採点の結果を受け取れませんでした" if evaluation.nil?

      # この点数は問題の少なさだけを示す。上位記事を超えたかどうかは分からないので、そのことを必ず添える
      evaluation[:metrics][:feedback] = "#{comparison_summary(nil)}（点数は問題の少なさだけを示します）。#{evaluation[:metrics][:feedback]}"

      column.update_columns(quality_score: evaluation[:overall_score], evaluation_metrics: evaluation[:metrics])
      evaluation
    end

    def strict_min_score
      ENV.fetch("ARTICLE_STRICT_MIN_SCORE", "80").to_f
    end

    def eval_model
      ENV["ARTICLE_EVAL_MODEL"].presence || "gpt-5.4-mini"
    end

    def max_rewrites
      ENV.fetch("ARTICLE_MAX_REWRITES", "2").to_i.clamp(0, 2)
    end

    def web_research?
      ENV.fetch("ARTICLE_WEB_RESEARCH", "true").to_s.strip.downcase != "false"
    end

    def max_searches
      value = ENV.fetch("ARTICLE_RESEARCH_MAX_SEARCHES", "5").to_i
      value.positive? ? [value, 8].min : 3
    end

    def reasoning_effort
      value = ENV["ARTICLE_REASONING_EFFORT"].to_s.strip.downcase
      %w[minimal low medium high].include?(value) ? value : "medium"
    end

    # ==========================================================
    # 入口
    # ==========================================================
    # strict: true は既存記事の書き直し用。厳格な採点で基準点（ARTICLE_STRICT_MIN_SCORE）に届かなければ保存しない
    # resume: 途中で止まった記録（ArticleRun）を渡すと、済んだ段階を飛ばして続きから進める
    # improve: 保存済みの記録を渡すと、足りない章だけを直す
    def generate!(column, strict: false, resume: nil, improve: nil)
      ArticleRunReport.track(column, strict: strict, run: resume || improve) do |report|
        if improve
          improve_flow!(column, report)
        else
          raise "タイトルが空です" if column.title.blank?

          # 日本語も英語も同じ流れで作る（英語は指示と文章の確かめ方だけが英語用になる）
          run_flow!(column, report, strict: strict)
        end
      rescue GenerationCancelledError, GenerateColumnBodyJob::StopRequested, SeoArticleFlow::WaitError, GenerationQuota::ExceededError
        raise
      rescue StandardError => e
        raise if report.kind || report.body.blank? || GptGenerationLocale.failed_output?(report.body)

        keep_unfinished!(column, report, e)
      end
    end

    # 基準に届かなかった記事、書き上げた後にエラーが出た記事も、必ず保存する。
    #   本文がまだ無い記事: 記事に保存し、「要確認」を付ける（公開はされない）
    #   すでに本文がある記事: 今の本文はそのままにし、差し替え案として残す（管理画面で採用できる）
    def keep_unfinished!(column, report, error)
      message = error.message.to_s.truncate(1_000)
      if column.generated_body?
        report.finish("draft", message)
        raise error
      end

      evaluation = report.evaluation&.deep_dup || { overall_score: 0.0, metrics: {} }
      evaluation[:metrics][:needs_check] = true
      evaluation[:metrics][:competition] = report.comparison if report.comparison
      evaluation[:metrics][:feedback] = "要確認: #{message}"
      args = report.save_args
      save!(column, args[:type], args[:genre], args[:brief], report.body, evaluation)
      report.finish("review", message)
      true
    end

    def generate_article!(column, strict: false)
      raise "タイトルが空です" if column.title.blank?

      ensure_not_cancelled!(column)
      # 1日の利用上限に達している間は、調査などの費用をかけずにすぐ止める
      if gemini_model?(writer_model) && GenerationQuota.exhausted?
        raise GenerationQuota::ExceededError, GenerationQuota.notice_message
      end
      lang = GptGenerationLocale.english? ? :en : :ja
      type = column.article_type.to_s == "pillar" ? "pillar" : "child"
      genre = resolve_genre(column, lang)
      context = industry_context(genre)

      insights = original_insights(genre, column)
      related = related_articles(column, type)
      # 狙う検索語句を決める（Search Consoleの実績 → ジャンルの狙う語句 → キーワード欄。決まらなければ調査で決める）
      assign_target_keyword(column)

      ensure_not_cancelled!(column)
      research = web_research? ? research(column, genre, context, lang) : empty_research
      research[:facts] = with_prompt_facts(column, research[:facts])
      research[:competitors] = competitor_pages(pinned_pages(column) + Array(research[:top_results]), column, genre)
      research[:market_notes] = market_notes(genre, column)
      assign_research_keyword(column, research[:main_keyword])
      ArticleRunReport.current&.pages = research[:competitors]
      # 上位3記事の本文を読めないときは、執筆の費用をかける前に止める
      ensure_comparable!(research[:competitors])
      ensure_not_cancelled!(column)
      research[:requirements] = extract_requirements(column, research[:competitors])

      ensure_not_cancelled!(column)
      brief = build_brief(column, type, genre, context, research, lang, insights)
      brief["market_notes"] = research[:market_notes] if brief.is_a?(Hash)
      raise ColumnBodyGenerator::EmptyOutputError, "記事構成の生成に失敗しました（#{last_error} / 執筆モデル: #{writer_model}）" if brief.nil?

      ensure_not_cancelled!(column)
      prompt = writing_prompt(column, type, brief, research, lang, insights, related)
      raw = write_article(column, prompt)
      raise ColumnBodyGenerator::EmptyOutputError, "本文の生成に失敗しました（#{last_error}）" if raw.blank?

      # ここから先で何が起きても、書き上げた本文を残せるようにしておく
      ArticleRunReport.current&.save_args = { type: type, genre: genre, brief: brief }
      note_run(finalize_body(raw, research, type, lang, brief), nil)

      # 上位3記事と比べ、負けている項目を加筆する
      raw, comparison = beat_top_pages(column, raw, research, insights, type, lang, brief, genre: genre)

      # 採点 → 80点未満なら指摘箇所だけを直す（最大 max_rewrites 回）。一番点数の高い版を採用する
      threshold = strict_min_score
      tag_words = keyword_tag_words(column, related)
      vocab = keyword_vocab(column, brief, genre, tag_words)
      best = nil
      rewrites = 0
      raw_before_scoring = raw
      loop do
        body = finalize_body(raw, research, type, lang, brief)
        evaluation = strict_evaluate(column, body, brief, insights, research[:facts])
        evaluation = apply_mechanical_checks(evaluation, body, tag_words, vocab: vocab)
        score = evaluation&.dig(:overall_score).to_f
        Rails.logger.info("[SeoArticlePipeline] score=#{score} rewrite=#{rewrites} strict=#{strict} column_id=#{column.id}")
        best = { body: body, raw: raw, evaluation: evaluation, score: score } if best.nil? || score > best[:score]
        break if evaluation.nil?

        if score >= threshold
          # 80点以上でも、事実の誤り・出典の付け間違いが指摘されたら、その箇所だけを1回直す
          best = { body: body, raw: raw, evaluation: evaluation, score: score }
          fixed = fix_factual_issues(column, raw, evaluation, research, insights, brief, type, lang, tag_words, threshold, vocab)
          best = fixed if fixed
          break
        end
        break if rewrites >= max_rewrites

        # 直して点が下がった場合は、一番点の高かった版から直し直す
        ensure_not_cancelled!(column)
        patched = patch_article(best[:raw], best[:evaluation], research, insights)
        break if patched.nil?

        raw = patched
        rewrites += 1
      end

      body = best[:body]
      if GptGenerationLocale.failed_output?(body) || body.scan(/^## /).size < 3
        raise ColumnBodyGenerator::EmptyOutputError, "本文の生成に失敗しました（見出し構成が不足しています）"
      end
      # 採点の指摘を直した後の本文で、もう一度上位3記事と比べる（直したことで負けに戻っていないかを確かめる）
      if best[:raw] != raw_before_scoring
        ensure_not_cancelled!(column)
        comparison = compare_with_top(column, body, research[:competitors], research[:requirements], previous: comparison)
        note_run(body, comparison)
        # 直したことで負けに戻った場合は、もう一度加筆し、加筆後の本文を採点し直す
        if comparison && !comparison[:passed]
          again, comparison = beat_top_pages(column, best[:raw], research, insights, type, lang, brief, genre: genre, previous: comparison)
          body = finalize_body(again, research, type, lang, brief)
          evaluation = apply_mechanical_checks(strict_evaluate(column, body, brief, insights, research[:facts]), body, tag_words, vocab: vocab)
          best = { body: body, raw: again, evaluation: evaluation, score: evaluation&.dig(:overall_score).to_f }
        end
      end
      ArticleRunReport.current&.evaluation = best[:evaluation]
      note_run(body, comparison)
      # 上位3記事に負けている項目が残る記事、採点が基準点に届かない記事は、合格にしない（本文は keep_unfinished! で必ず残す）
      unless comparison && comparison[:passed]
        raise QualityGateError.new(best[:score], comparison_failure(comparison))
      end
      if best[:evaluation].nil? || best[:score] < threshold
        raise QualityGateError.new(best[:score], Array(best[:evaluation]&.dig(:metrics, :issues)).first(3).join(" / ").presence || best[:evaluation]&.dig(:metrics, :feedback).to_s)
      end
      best[:evaluation][:metrics][:competition] = comparison
      best[:evaluation][:metrics][:feedback] = "#{comparison_summary(comparison)}。#{best[:evaluation][:metrics][:feedback]}"
      Rails.logger.info("[SeoArticlePipeline] previous_body_chars=#{column.body.to_s.length} column_id=#{column.id}") if strict
      BulkRewriteLog.keep_previous_body(column) if strict
      ArticleRun.backup!(column, "新しい本文に差し替える前の本文です") if column.generated_body?

      ensure_not_cancelled!(column)
      save!(column, type, genre, brief, body, best[:evaluation])
      Rails.logger.info(
        "[SeoArticlePipeline] completed column_id=#{column.id} chars=#{measure(body, lang)} score=#{best[:score]} " \
        "rewrites=#{rewrites} facts=#{research[:facts].size} competitors=#{research[:competitors].size} " \
        "insights=#{insights.size} model=#{writer_model} compare=#{comparison.slice(:win, :even, :lose)}"
      )
      true
    end

    # 上位3記事に勝つまで、負けた項目を加筆して比べ直す。一番負けの少なかった版を返す
    # 負けた項目に使える事実が足りないときは、その項目だけを追加で調べてから加筆する
    def beat_top_pages(column, raw, research, insights, type, lang, brief, genre: {}, previous: nil)
      best = nil
      searched = []
      (max_strengthen_rounds + 1).times do |round|
        ensure_not_cancelled!(column)
        body = finalize_body(raw, research, type, lang, brief)
        comparison = compare_with_top(column, body, research[:competitors], research[:requirements], previous: best ? best[1] : previous)
        break if comparison.nil?

        Rails.logger.info("[SeoArticlePipeline] compare round=#{round} win=#{comparison[:win]} even=#{comparison[:even]} lose=#{comparison[:lose]} column_id=#{column.id}")
        better = best.nil? || [comparison[:lose], -comparison[:win]].<=>([best[1][:lose], -best[1][:win]]).negative?
        best = [raw, comparison] if better
        note_run(body, comparison) if better
        # 加筆しても負けが減らないときは、費用だけがかかるのでそこで止める
        break if comparison[:passed] || round == max_strengthen_rounds || (round.positive? && !better)

        ensure_not_cancelled!(column)
        losses = best[1][:items].select { |i| i[:verdict] == "lose" && searched.exclude?(i[:id]) }
        if losses.any? && web_research?
          searched.concat(losses.map { |i| i[:id] })
          add_missing_facts(column, losses, research, genre, lang)
        end
        raw = strengthen_article(column, best[0], best[1], research, insights) || strengthen_article(column, best[0], best[1], research, insights)
        break if raw.nil?
      end
      raise QualityGateError.new(0.0, comparison_failure(best && best[1])) unless best && best[1][:passed]

      best
    end

    # 途中までの本文と比較の結果を記録に残す（保存できなかったときも読めるようにする）
    def note_run(body, comparison)
      report = ArticleRunReport.current
      return if report.nil?

      report.body = body
      report.comparison = comparison if comparison
    end

    def comparison_failure(comparison)
      return "上位3記事と比べた結果を受け取れませんでした" if comparison.nil?

      lost = comparison[:items].select { |i| i[:verdict] == "lose" }.first(5).map { |i| "#{i[:question]}（#{i[:missing].presence || i[:reason]}）" }
      "#{comparison_summary(comparison)}。#{lost.any? ? "負けている項目: #{lost.join(" / ")}" : "上回る内容が足りません"}".truncate(600)
    end

    # 合格点の版に残った事実の誤りだけを直し、直した版も合格点なら直した版を採る（点のぶれより、誤りが無いことを優先する）
    def fix_factual_issues(column, raw, evaluation, research, insights, brief, type, lang, tag_words, threshold, vocab = [])
      facts = Array(evaluation.dig(:metrics, :factual_issues))
      return nil if facts.empty?

      ensure_not_cancelled!(column)
      patched = patch_article(raw, { metrics: { issues: facts, axes: {} } }, research, insights, factual_only: true)
      return nil if patched.nil?

      body = finalize_body(patched, research, type, lang, brief)
      checked = apply_mechanical_checks(strict_evaluate(column, body, brief, insights, research[:facts]), body, tag_words, vocab: vocab)
      score = checked&.dig(:overall_score).to_f
      Rails.logger.info("[SeoArticlePipeline] factual_fix score=#{score} fixed=#{facts.size} column_id=#{column.id}")
      return nil if checked.nil? || score < threshold
      # 直したことで5点以上下がった場合は、内容が崩れたとみなして直す前の版を採る
      return nil if score <= evaluation[:overall_score].to_f - 5

      { body: body, raw: patched, evaluation: checked, score: score }
    end

    def item_count(text)
      text.to_s.lines.count { |l| l.match?(/\A\s*(?:[-*+]\s|\d+\.\s|\|)/) }
    end

    # 本文末尾の参考資料の番号ごとに、その資料から集めた事実を並べる（出典の付け間違いの確認用）
    def citation_sources(body, facts)
      return "" if facts.blank?

      refs = body.to_s[/\n## (?:参考資料|References)\n(.*)\z/m, 1].to_s
      unnamed = facts.select { |f| f[:unnamed] }.map { |f| f[:fact].to_s }
      listed = unnamed.any? ? "番号なし（各社の公式サイトで確認済み。本文では会社名を出さない決まり）: #{unnamed.join(" ／ ")}\n" : ""
      listed + refs.scan(/^(\d+)\. \[[^\]]*\]\(([^)\s]+)\)/).map do |num, url|
        texts = facts.select { |f| citation_key(f[:source_url]) == citation_key(url) }.map { |f| f[:fact].to_s }
        next if texts.empty?

        "［#{num}］#{texts.join(" ／ ")}"
      end.compact.join("\n")
    end

    # キーワードの羅列を見分けるための語（狙う語句・記事構成の語句・ジャンルの語句・キーワード欄の語）
    def keyword_vocab(column, brief, genre, tag_words)
      sources = [target_keyword_for(column), column.keyword, brief["keyword"], *Array(brief["related_keywords"]),
                 *Array(genre.dig(:genre_data, :keywords)), *Array(tag_words)]
      sources.flat_map { |k| k.to_s.split(/[[:space:]、,，]+/) }.map(&:strip).reject(&:blank?).uniq
    rescue StandardError
      Array(tag_words)
    end

    # 修正の過程で同じ段落が2回入ることがあるため、ほかの段落にまるごと含まれている段落を消す（見出し・表・短い行は対象外）
    def dedupe_paragraphs(text)
      blocks = text.split(/\n{2,}/)
      plain = blocks.map(&:strip)
      blocks.each_with_index.reject do |block, i|
        key = plain[i]
        next false if key.length < 40 || key.start_with?("#", "|", "- [", "```")

        plain.each_with_index.any? { |other, j| j != i && other.include?(key) && (other.length > key.length || j < i) }
      end.map(&:first).join("\n\n")
    end

    # 執筆時に本文へ書かれた参考資料の一覧は消す（参考資料は出典IDから作り直す）
    def strip_written_references(text)
      text.sub(/\n(?:\*\*(?:参考資料|References|참고 자료|參考資料)\*\*|\#{2,3} (?:参考資料|References|참고 자료|參考資料))[ \t]*\n.*\z/m, "")
    end

    # 中身が無くなった見出し（修正でよくある質問を全部削った場合など）を消す
    def remove_empty_sections(text)
      text.gsub(/^(\#{2,3}) [^\n]+\n+(?=\#{2,3} |\z)/) do |m|
        level = Regexp.last_match(1)
        nxt = Regexp.last_match.post_match
        # H3 の直前の H2 は、配下に H3 があれば中身がある
        level == "##" && nxt.start_with?("### ") ? m : ""
      end
    end

    def ensure_not_cancelled!(column)
      return unless column.id && GenerateColumnBodyJob.cancelled?(column.id)

      raise GenerationCancelledError, "記事生成がユーザー操作で停止されました"
    end

    # 企業ユーザーの記事は従来どおり（キーワード欄 → 調査）。狙う語句の自動選定は運営者自身のサイトの記事だけ
    def assign_target_keyword(column)
      return unless column.has_attribute?(:target_keyword)
      return unless column.try(:client_id).nil?
      # 毎晩の取り込みで決めた語句（Search Console・ジャンル）がある記事は、それをそのまま使う
      return if column.target_keyword.present? && %w[search_console genre manual].include?(column.try(:target_keyword_source).to_s)

      choice = ColumnKeywordSelector.choose(column)
      attrs = { target_keyword: choice&.dig(:keyword), target_keyword_source: choice&.dig(:source) }
      column.persisted? ? column.update_columns(attrs) : column.assign_attributes(attrs)
    rescue StandardError => e
      Rails.logger.warn("[SeoArticlePipeline] keyword selection failed: #{e.class}: #{e.message}")
    end

    # 狙う語句が決まらなかった記事は、調査で決めた語句を使う
    def assign_research_keyword(column, keyword)
      return unless column.respond_to?(:has_attribute?) && column.has_attribute?(:target_keyword)
      return unless column.try(:client_id).nil?
      return if column.target_keyword.present? || keyword.blank?

      attrs = { target_keyword: keyword.to_s.strip.truncate(60), target_keyword_source: "research" }
      column.persisted? ? column.update_columns(attrs) : column.assign_attributes(attrs)
    rescue StandardError => e
      Rails.logger.warn("[SeoArticlePipeline] research keyword not saved: #{e.class}: #{e.message}")
    end

    # 記事で狙う検索語句（決めた語句 → キーワード欄の先頭語句）
    def target_keyword_for(column)
      own = column.try(:client_id).nil?
      (own ? column.try(:target_keyword).presence : nil) || primary_keyword(column.keyword)
    end

    def last_error
      Thread.current[:seo_article_pipeline_error].presence || "原因不明"
    end

    # ==========================================================
    # ジャンル・業界情報
    # ==========================================================
    def resolve_genre(column, lang)
      client = column.client
      code =
        if GenreRegistry.genre_entry(column.genre, client: client)
          GenreRegistry.resolve_key(column.genre, client: client).presence || column.genre.to_s
        elsif (from_ja = GenreRegistry.from_ja(column.genre))
          from_ja
        else
          GptArticleGenerator.detect_genre_code([column.keyword, column.title].compact.join(" "))
        end

      genre_data = GenreRegistry.genre_entry(code, client: client) || {}
      sub_key = GenreRegistry.resolve_sub_category_key(column, code, client: client)
      sub_data = sub_key.present? ? genre_data.dig(:sub_categories, sub_key.to_sym) : nil
      genre_data, sub_data = GenreRegistry.for_generation(genre_data, sub_data, locale: lang)
      category = genre_data[:ja] || GenreRegistry.to_ja(code, client: client) || "その他"

      { code: code, sub_key: sub_key, genre_data: genre_data || {}, sub_data: sub_data, category: category }
    end

    # 英語記事で運営者を指す名前（ジャンルのサービス名。無ければ "our service"）
    def service_label(column)
      name = GenreRegistry.genre_entry(column.genre, client: column.client)&.dig(:service_name) if column.respond_to?(:genre) && column.genre.present?
      name.presence || ENV["TEST_SERVICE_NAME"].presence || "our service"
    rescue StandardError
      ENV["TEST_SERVICE_NAME"].presence || "our service"
    end

    # ジャンルに登録された「最新の前提」（市場の現状など。古い情報で書かないための前提）
    def market_notes(genre, column)
      record = GenreRegistry.service_genre_record_for(genre[:code], client: column.client)
      return "" unless record&.has_attribute?(:market_notes)

      record.market_notes.to_s.strip.truncate(2_000)
    rescue StandardError
      ""
    end

    # ジャンルに登録された「自社だけが持つ情報」を1行1項目で返す
    def original_insights(genre, column)
      record = GenreRegistry.service_genre_record_for(genre[:code], client: column.client)
      return [] unless record&.has_attribute?(:original_insights)

      record.original_insights.to_s.split(/\r?\n+/)
            .map { |line| line.strip.sub(/\A[-・*●]\s*/, "") }
            .reject(&:blank?)
            .first(30)
            .each_with_index.map { |text, i| { id: "I#{i + 1}", text: text.truncate(300) } }
    rescue StandardError => e
      Rails.logger.warn("[SeoArticlePipeline] insights unavailable: #{e.message}")
      []
    end

    # 本文で自然に触れてよい関連記事（親・同じ親の記事）。リンクは表示時に付ける
    def related_articles(column, type)
      return [] if column.id.blank? && column.try(:parent_id).blank?

      rows = []
      if type == "child" && column.try(:parent_id).present?
        parent = Column.find_by(id: column.parent_id)
        rows << parent if parent
        rows.concat(Column.where(parent_id: column.parent_id).where.not(id: column.id).limit(15).to_a)
      elsif type == "pillar" && column.id.present?
        rows.concat(Column.where(parent_id: column.id).limit(20).to_a)
      end
      rows.filter_map do |c|
        next if c.title.blank?

        { title: c.title, keyword: primary_keyword(c.keyword), raw_keyword: c.keyword.to_s.strip.presence }
      end
    rescue StandardError
      []
    end

    # キーワード欄に「AI記事生成 失敗原因 SEO記事 ピラー記事…」のように複数語がまとめて入っている記事がある。
    # 4語以上は検索語句ではなくタグの羅列とみなし、先頭2語だけを検索語句として使う
    def primary_keyword(raw)
      parts = raw.to_s.strip.split(/[[:space:]、,，]+/).reject(&:blank?)
      return nil if parts.empty?

      (parts.size > 3 ? parts.first(2) : parts).join(" ").truncate(30)
    end

    # タグとして登録された語（キーワード欄が4語以上の記事の各語）。本文で連結されていないかの確認に使う
    def keyword_tag_words(column, related = [])
      fields = [column.keyword, *Array(related).map { |r| r[:raw_keyword] }]
      fields.flat_map do |raw|
        parts = raw.to_s.strip.split(/[[:space:]、,，]+/).reject(&:blank?)
        parts.size > 3 ? parts : []
      end.select { |w| w.length >= 2 }.uniq
    end

    # 語句の連結（例:「AI記事生成の失敗原因SEO記事ピラー記事クラスター記事」）を探す
    # 「自販機の設置費用」「自販機の補充頻度」のような3語までの普通の言い回しは対象にしない
    def keyword_run_ons(body, tag_words)
      return [] if tag_words.blank?

      alternation = tag_words.sort_by { |w| -w.length }.map { |w| Regexp.escape(w) }.join("|")
      plain = body.to_s.gsub(/\[([^\]]*)\]\([^)]*\)/, "\\1")
      plain.scan(/(?:#{alternation})(?:の)?(?:#{alternation}){3,}/).uniq.first(5)
    end

    # 「AI記事生成 失敗 AI記事 上位表示されない」のように、短い語句を空白で4つ以上並べただけの文字列（「」の中や1行まるごと）。
    # 文書名のような文（ひらがなの助詞を含む語が多いもの）は除く
    # vocab（狙う語句・ジャンルの語句などの語）を2つ以上含むものだけを対象にする（文書名などを誤って拾わないため）
    def keyword_lists(body, vocab = [])
      words = Array(vocab).map { |w| w.to_s.unicode_normalize(:nfkc).downcase }.reject { |w| w.length < 2 }.uniq
      return [] if words.empty?

      plain = body.to_s.sub(/\n## (?:参考資料|References|참고 자료|參考資料)\n.*\z/m, "").gsub(/\[([^\]]*)\]\([^)]*\)/, "\\1")
      # 文章らしさの目印：日本語はひらがな、韓国語は助詞・語尾（韓国語は語を空白で区切るため、助詞の無い語が並ぶものだけを語句の羅列とみなす）
      particle = flow_lang == :ko ? /(?:[은는이가을를에의로과와도만]|습니다|니다|세요|하고|해서)\z/ : /\p{Hiragana}/
      token = '[^\\s「」『』"、。！？!?.,，:：|#*\\->/（）()［］\\[\\]]{1,15}'
      plain.scan(/(?:^|「|『|")(#{token}(?:[ 　]#{token}){3,})(?=」|』|"|$)/).flatten
           .reject { |s| s.ascii_only? }
           .select { |s| parts = s.split(/[ 　]/); parts.count { |w| !w.match?(particle) } >= (parts.size * 0.75) }
           .select { |s| s.split(/[ 　]/).count { |w| words.include?(w.unicode_normalize(:nfkc).downcase) } >= 2 }
           .uniq.first(5)
    end

    # 文章として成立しない語句の連結や目次の重複は、採点に関係なく大きく減点し、書き直しで直させる
    # 箇条書きで3項目以上続けて同じ語から始まる箇所の、その語を返す（"Confirm whether..." が並ぶ形を見つけるため）
    def repeated_list_openers(text)
      found = []
      run_word = nil
      run = 0
      text.to_s.each_line do |line|
        item = line.match(/\A\s*(?:[-*]\s+(?:\[[ x]\]\s*)?|\d+\.\s+|☐\s*)(\p{L}+)/)
        word = item && item[1].downcase
        if word && word == run_word
          run += 1
        else
          run_word = word
          run = word ? 1 : 0
        end
        found << item[1] if run == 3
      end
      found.uniq
    end

    # Markdownの表の数（見出し行の下の区切り行を数える）
    def markdown_table_count(body)
      body.to_s.lines.count { |l| l.include?("|") && l.include?("-") && l.strip.match?(/\A\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\z/) }
    end

    def apply_mechanical_checks(evaluation, body, tag_words, vocab: [], allowed: [])
      return evaluation if evaluation.nil?

      issues = []
      lists = keyword_lists(body, vocab)
      issues << "検索語句を並べただけの文字列が本文にある（#{lists.join(" / ")}）。文字列ごと削除し、必要なら文章で説明する" if lists.any?
      run_ons = keyword_run_ons(body, tag_words)
      issues << "キーワードが文章にならない形で連結されている箇所がある（#{run_ons.join(" / ")}）。自然な文に直すか削除する" if run_ons.any?
      if GptGenerationLocale.english?
        main = body.to_s.split(/^## (?:References|参考資料)\s*$/).first.to_s
        mixed = main.lines.map(&:strip).select { |l| l.match?(/[\p{Hiragana}\p{Katakana}\p{Han}]/) }.first(5)
        issues << "英語の記事に日本語が混じっている（#{mixed.map { |l| l[0, 40] }.join(" / ")}）。見出しを含め、該当箇所をすべて自然な英語に直す" if mixed.any?
        banned = SeoArticlePipelineEnPrompts::EN_BANNED_PATTERNS.select { |phrase| main.downcase.include?(phrase.downcase) }
        issues << "英語として不自然な決まり文句・断り書きがある（#{banned.join(" / ")}）。自然な言い方に直すか削除する" if banned.any?
        repeated = repeated_list_openers(main)
        issues << "箇条書きの項目が同じ語で続けて始まっている（#{repeated.join(" / ")}）。項目ごとに書き出しを変える" if repeated.any?
      end
      if %i[ko zh].include?(flow_lang)
        # 韓国語・繁体字の記事に、日本語のかな（自社情報の日本語のページから混ざりやすい）が残っていないか
        main = body.to_s.split(/^## (?:참고 자료|參考資料|参考資料)\s*$/).first.to_s
        # 自社のサービス名は日本語のままのことがあるため、かなの確認から外す
        Array(allowed).compact_blank.each { |name| main = main.gsub(name, "") }
        mixed = main.lines.map(&:strip).select { |l| l.match?(/[\p{Hiragana}\p{Katakana}]/) }.first(5)
        issues << "#{flow_lang == :ko ? "韓国語" : "繁体字"}の記事に日本語が混じっている（#{mixed.map { |l| l[0, 40] }.join(" / ")}）。見出しを含め、該当箇所をすべて#{flow_lang == :ko ? "自然な韓国語" : "自然な繁体字"}に直す" if mixed.any?
      end
      tables = markdown_table_count(body)
      issues << "表が#{tables}個ある。一番役立つ1つだけを残し、ほかは文章か箇条書きに直す" if tables > 1
      toc_count = body.to_s.scan(/^## (目次|Table of Contents|Contents|목차|目錄)\s*$/).size
      issues << "目次が#{toc_count}回出ている。1回にする" if toc_count > 1
      return evaluation if issues.empty?

      result = evaluation.deep_dup
      metrics = (result[:metrics] ||= {})
      metrics[:issues] = issues + Array(metrics[:issues])
      metrics[:feedback] = "#{issues.join("。")}。#{metrics[:feedback]}"
      axes = metrics[:axes]
      seo_key = axes.is_a?(Hash) && (axes.key?("seo") ? "seo" : (axes.key?(:seo) ? :seo : nil))
      axes[seo_key] = { score: [axes[seo_key][:score].to_i, 5].min, note: issues.first } if seo_key
      result[:overall_score] = [result[:overall_score].to_f, 50.0].min
      result
    end

    def industry_context(genre)
      GptArticleGenerator.build_industry_context(genre[:genre_data], genre[:sub_data])
    end

    # ==========================================================
    # 1. Web調査
    # ==========================================================
    def empty_research
      { main_keyword: nil, related_keywords: [], search_intent: nil, reader_questions: [],
        competitor_patterns: [], content_gaps: [], facts: [], top_results: [], competitors: [] }
    end

    def research(column, genre, context, lang)
      prompt = research_prompt(column, genre, context, lang)
      tool = { type: "web_search" }
      tool[:user_location] = { type: "approximate", country: "JP" } if lang == :ja

      payload = {
        model: research_model,
        input: prompt,
        tools: [tool],
        max_tool_calls: max_searches,
        include: ["web_search_call.action.sources"]
      }
      payload[:reasoning] = { effort: "low" } if reasoning_model?(research_model)

      res = post_json(RESPONSES_URL, payload, read_timeout: 300)
      return empty_research unless res

      text, urls = extract_responses_output(res)
      data = parse_json_object(text)
      return empty_research unless data.is_a?(Hash)

      allowed_hosts = urls.map { |u| host_of(u) }.compact.uniq
      facts = sourced_facts(data["facts"], allowed_hosts).first(16)
      facts = drop_outdated_facts(facts, source_min_year(market_notes(genre, column), column.prompt), column).first(12)

      {
        main_keyword: data["main_keyword"].to_s.strip.presence,
        related_keywords: Array(data["related_keywords"]).map(&:to_s).reject(&:blank?).first(8),
        search_intent: data["search_intent"].to_s.strip.presence,
        reader_questions: Array(data["reader_questions"]).map(&:to_s).reject(&:blank?).first(8),
        competitor_patterns: Array(data["competitor_patterns"]).map(&:to_s).reject(&:blank?).first(8),
        content_gaps: Array(data["content_gaps"]).map(&:to_s).reject(&:blank?).first(6),
        facts: facts,
        top_results: Array(data["top_results"]).filter_map do |r|
          url = r.is_a?(Hash) ? r["url"].to_s.strip : r.to_s.strip
          next unless url.match?(%r{\Ahttps?://}i) && allowed_hosts.include?(host_of(url))

          { title: (r.is_a?(Hash) ? r["title"].to_s.strip : ""), url: url }
        end.uniq { |r| r[:url] }.first(8),
        competitors: []
      }
    rescue => e
      remember_error!("research: #{e.class}: #{e.message}")
      Rails.logger.warn("[SeoArticlePipeline] research failed column_id=#{column.id} #{e.message}")
      empty_research
    end

    # 実際に検索で開いたサイトの出典が付いた事実だけを残す（URLの作り話を防ぐ）
    def sourced_facts(list, allowed_hosts, offset: 0)
      Array(list).filter_map do |f|
        next unless f.is_a?(Hash)

        url = f["source_url"].to_s.strip
        next unless url.match?(%r{\Ahttps?://}i)
        next unless allowed_hosts.include?(host_of(url))
        next if f["fact"].to_s.strip.blank?

        { fact: f["fact"].to_s.strip.truncate(300),
          source_title: f["source_title"].to_s.strip.presence || host_of(url),
          source_url: url,
          kind: f["kind"].to_s.strip.downcase,
          claimed_date: f["published_at"].to_s.strip }
      end.each_with_index.map { |f, i| { id: "F#{offset + i + 1}" }.merge(f) }
    end

    # 上位記事に負けた項目だけを調べ、出典付きの事実を使える事実に加える
    def add_missing_facts(column, losses, research, genre, lang)
      tool = { type: "web_search" }
      tool[:user_location] = { type: "approximate", country: "JP" } if lang == :ja
      payload = {
        model: research_model,
        input: missing_facts_prompt(column, losses, research, genre, lang),
        tools: [tool],
        max_tool_calls: [losses.size * 3, 8].min,
        include: ["web_search_call.action.sources"]
      }
      payload[:reasoning] = { effort: "low" } if reasoning_model?(research_model)
      res = post_json(RESPONSES_URL, payload, read_timeout: 300)
      return [] unless res

      text, urls = extract_responses_output(res)
      data = parse_json_object(text)
      return [] unless data.is_a?(Hash)

      last_id = Array(research[:facts]).map { |f| f[:id].to_s[/\d+/].to_i }.max.to_i
      found = sourced_facts(data["facts"], urls.map { |u| host_of(u) }.compact.uniq, offset: last_id)
      found = drop_outdated_facts(found, source_min_year(market_notes(genre, column), column.prompt), column).first(12)
      research[:facts] = Array(research[:facts]) + found
      ArticleRunReport.current&.added_facts&.concat(found.map { |f| f.slice(:fact, :source_title, :source_url) })
      Rails.logger.info("[SeoArticlePipeline] added facts=#{found.size} for=#{losses.map { |i| i[:id] }.join(",")} column_id=#{column.id}")
      found
    rescue GenerationQuota::ExceededError
      raise
    rescue StandardError => e
      Rails.logger.warn("[SeoArticlePipeline] missing facts failed column_id=#{column.id} #{e.class}: #{e.message}")
      []
    end

    def missing_facts_prompt(column, losses, research, genre, lang)
      min_year = source_min_year(market_notes(genre, column), column.prompt)
      <<~PROMPT
        記事「#{column.title}」は、次の項目の情報が検索上位の記事より足りません。web_searchで調べ、足りない情報を埋める事実を出典URL付きで集めてください。最後にJSONだけを返します。

        【足りない項目】
        #{losses.map { |i| "- #{i[:question]}\n  上位記事が示している内容: #{i[:best]}\n  加えるべき内容: #{i[:missing].presence || i[:reason]}" }.join("\n")}

        【すでに集めた事実（同じものは返さない）】
        #{facts_block(research[:facts])}

        【調べ方】
        - 料金・費用・条件・内訳は、その商品やサービスを提供する会社の公式ページ（料金ページ・サービスページ）を開いて確かめる。1つの項目につき、別々の会社の公式ページを3〜5社分
        - 制度・手続きは官公庁や業界団体の公式ページで確かめる
        - 比較サイト・まとめ記事・他社ブログが集計した平均や中央値は使わない
        - 1件の fact に1社（1つの資料）の内容を書く。会社名、金額、税込・税抜、何が含まれるか、条件を省かない
        - ページに書かれていないことを推測で書かない。見つからなければ、その項目は返さない
        #{min_year ? "- #{min_year}年以降に公開または更新された資料を使う" : "- 現在公開されている内容を使い、古い年度の数値を最新のように書かない"}
        - 出典URLは実際に開いたページのURLをそのまま書く
        #{lang == :en ? "- fact と source_title は自然な英語で書く" : ""}

        【出力（JSONのみ）】
        { "facts": [ { "fact": "事実（1〜2文）", "source_title": "ページ名・発行元", "source_url": "https://...", "published_at": "YYYY-MM（分からなければ空）", "kind": "market / law / spec / general" } ] }
      PROMPT
    end

    # ジャンルの「最新の前提」に「2025年以降に公開」のように書かれていれば、その年を出典の下限にする（書かれていないジャンルは従来どおり）
    # 物価の影響が大きい記事は、記事ごとの指示に「2026年以降に公開」と書けば、その記事だけ新しい方の年になる
    def source_min_year(*texts)
      texts.filter_map { |t| t.to_s[/(20\d{2})年以降に公開/, 1]&.to_i }.max
    end

    # 記事の指示に「・事実（[出典名](URL)）」の形で書かれた事実は、調査で見つかったかどうかに関係なく、必ず使える事実に入れる
    def with_prompt_facts(column, facts)
      given = prompt_facts(column.prompt)
      return facts if given.empty?

      (given + Array(facts)).each_with_index.map { |f, i| f.merge(id: "F#{i + 1}") }
    end

    # 調査に渡す指示。確認済みの事実の行を渡すと、同じ数値に別の出典を付けて返すことがあるため除く
    def research_instructions(prompt)
      prompt.to_s.lines.reject { |line| prompt_facts(line).any? }.join.strip
    end

    def prompt_facts(prompt)
      prompt.to_s.lines.filter_map do |line|
        next unless line.strip.start_with?("・")

        title, url = line.match(/\[([^\]]+)\]\((https?:\/\/[^)\s]+)\)/)&.captures
        next if url.blank?

        text = line.strip.delete_prefix("・").gsub(/\[([^\]]+)\]\(https?:\/\/[^)\s]+\)/, "").gsub(/[（(][、,\s]*[）)]/, "").gsub(/（、/, "（").strip
        next if text.blank?

        { fact: text, source_title: title.strip, source_url: url, kind: "given", required: true }
      end
    end

    # 下限の年より古い出典と、時期の分からない出典の市場・金額の事実を外す。法令・規格は最新の版を使う前提で残す
    def drop_outdated_facts(facts, min_year, column = nil)
      return facts if min_year.nil? || facts.empty?

      dated = facts.map { |f| Thread.new { f.merge(source_date: source_date_for(f)) } }.map(&:value)
      kept, dropped = dated.partition { |f| f[:source_date] != "削除済み" && fresh_fact?(f, min_year) }
      dropped.each do |f|
        Rails.logger.info("[SeoArticlePipeline] fact dropped (#{f[:source_date] || "日付不明"}) #{f[:source_url]} column_id=#{column&.id}")
      end
      kept
    end

    # 台数・金額・割合など、時期によって変わる数値
    TIME_SENSITIVE_NUMBER = /[0-9０-９][0-9０-９,，.．]*\s*(?:万|億|兆)?\s*(?:円|台|本|件|%|％|割|社)/
    # 数値がなくても、時期によって変わる話題
    TIME_SENSITIVE_TOPIC = /設置(?:費|条件|基準|にかかる)|契約|撤去|撤退|譲渡|電気代|料金|価格|値上げ|値下げ|相場/
    # 金額
    PRICE_NUMBER = /[0-9０-９][0-9０-９,，.．]*\s*(?:万|億|兆)?\s*円/

    def fresh_fact?(fact, min_year)
      text = fact[:fact].to_s
      return true if fact[:kind] == "law"
      # メーカーの製品仕様（寸法・重さ・収容本数・消費電力量）は、公式ページに日付がないことが多いので日付を問わない。金額を含むものは除く
      return true if fact[:kind] == "spec" && !text.match?(PRICE_NUMBER)

      time_sensitive = fact[:kind] == "market" || text.match?(TIME_SENSITIVE_NUMBER) || text.match?(TIME_SENSITIVE_TOPIC)
      # 新しいページでも、古い年の数値だけの事実は今の状況として使わない
      years = text.scan(/(20\d{2})年/).flatten.map(&:to_i)
      return false if time_sensitive && years.any? && years.max < min_year
      return fact[:source_date][0, 4].to_i >= min_year if fact[:source_date].present?

      !time_sensitive
    end

    # 出典ページの公開日・更新日（"2025-09" の形）。ページを開けなかったときだけ、調査で書かれた日付を使う
    def source_date_for(fact)
      body = fetch_source_body(fact[:source_url])
      return "削除済み" if body == :gone
      return page_date(body, fact[:source_url]) if body

      claimed = fact[:claimed_date].to_s[/\A20\d{2}(?:-\d{2})?/]
      claimed.presence || url_date(fact[:source_url])
    end

    def fetch_source_body(url, redirects: 2)
      uri = URI.parse(url)
      return nil unless uri.is_a?(URI::HTTP)

      res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 8, read_timeout: 12) do |http|
        req = Net::HTTP::Get.new(uri)
        req["User-Agent"] = PAGE_USER_AGENT
        req["Accept-Language"] = "ja,en;q=0.8"
        http.request(req)
      end
      if res.is_a?(Net::HTTPRedirection) && redirects.positive? && res["location"].present?
        return fetch_source_body(URI.join(url, res["location"]).to_s, redirects: redirects - 1)
      end
      return :gone if %w[404 410].include?(res.code.to_s)
      return nil unless res.is_a?(Net::HTTPSuccess)

      raw = res.body.to_s.byteslice(0, 3_000_000).b
      charset = (res["content-type"].to_s.b + raw.byteslice(0, 2000))[/charset=["']?\s*(shift_jis|x-sjis|euc-jp)/i, 1]
      return raw.force_encoding("UTF-8").scrub if charset.nil?

      raw.encode("UTF-8", charset.match?(/euc/i) ? "EUC-JP" : "Windows-31J", invalid: :replace, undef: :replace)
    rescue StandardError => e
      Rails.logger.info("[SeoArticlePipeline] source fetch skipped #{url}: #{e.class}")
      nil
    end

    # 更新日・公開日を、信頼できる順（ページの管理情報 → 「更新日」などの表記 → URL）に探し、見つかった中で一番新しいものを返す
    def page_date(body, url)
      if body.start_with?("%PDF")
        dates = body.scan(%r{/(?:ModDate|CreationDate)\s*\(D:(20\d{2})(\d{2})})
        return format_date(dates) || url_date(url)
      end

      meta = body.scan(/"date(?:Modified|Published)"\s*:\s*"(20\d{2})-(\d{2})/)
      Nokogiri::HTML(body).css("meta").each do |m|
        name = (m["property"] || m["name"] || m["itemprop"]).to_s.downcase
        next unless name.match?(/modified|published|updated|pubdate|\Adate\z|dcterms/)

        found = m["content"].to_s.match(%r{(20\d{2})[-/](\d{1,2})})
        meta << [found[1], found[2]] if found
      end
      return format_date(meta) if meta.any?

      text = Nokogiri::HTML(body).tap { |d| d.css("script, style").remove }.text.gsub(/[[:space:]]+/, " ")
      labeled = text.scan(%r{(?:公開日?|更新日?|掲載日?|発行日?|発表日?|作成日?|最終更新)[^0-9]{0,8}(20\d{2})\s*[年./-]\s*(\d{1,2})})
      labeled += text.scan(/(20\d{2})\s*年\s*(\d{1,2})\s*月(?:\s*\d{1,2}\s*日)?\s*(?:更新|公開|現在|時点|改訂|発行)/)
      format_date(labeled) || url_date(url)
    end

    def url_date(url)
      found = url.to_s.match(%r{(20[12]\d)[/_-]?(0[1-9]|1[0-2])(?:[/_-]|\d{2}(?!\d))})
      found && "#{found[1]}-#{found[2]}"
    end

    def format_date(pairs)
      limit = Time.current.strftime("%Y-%m")
      pairs.map { |y, m| format("%s-%02d", y, m.to_i) }.select { |d| d <= limit && d[5, 2].to_i.between?(1, 12) }.max
    end

    def research_prompt(column, genre, context, lang)
      return research_prompt_en(column, genre, context) if lang == :en

      min_year = source_min_year(market_notes(genre, column), column.prompt)
      language_line = lang == :en ? "English-language search results (global)" : "日本語の検索結果（日本のGoogle）"
      <<~PROMPT
        あなたはSEO編集部のリサーチ担当です。web_searchで#{language_line}を調べ、最後にJSONだけを返してください。

        【記事タイトル】
        #{column.title}

        【指定キーワード】
        #{target_keyword_for(column) || "（未指定。タイトルから決める）"}

        【業界】
        #{genre[:category]}
        #{context}

        【最新の前提（運営者が把握している現在の状況。記事の前提・冒頭・表・見出しをこの状況に合わせる。これと食い違う選択肢を、今も一般的に使えるもののように書かない。公式サイトなどの案内に食い違う内容があっても、使う場合は「現在は限られる」と状況を添える）】
        #{market_notes(genre, column).presence || "（なし）"}

        【この記事への指示（ここで求められている数値・比較・会社名の事実を優先して集める）】
        #{research_instructions(column.prompt).presence || "なし"}

        【手順】
        1. タイトルから、読者が実際に検索する語句（メインキーワード）を1つ決める。指定キーワードがあればそれを使う
        2. その語句で検索し、上位ページが答えている疑問、共通する見出し、上位ページに足りない情報を整理する
        3. 記事に使える事実（定義・制度・法令・公式の数値・料金の公表値・手順など）を出典URL付きで#{min_year ? "8〜14" : "5〜10"}件集める。費用・相場が問われるテーマでは、具体的な金額の目安を必ず含める
           - source_title には発行元（組織名）を必ず含める
#{lang == :en ? "           - source_title は英語で書く。日本語のページは、組織名とページ名を英語に訳して書く（日本語・『』・全角かっこを使わない）\n" : ""}           - 記事テーマそのものについての事実を集める。テーマより広い対象（例: 海外SEOの記事で国内SEO全般の費用）の数値を使う場合は、fact の文中に対象を明記する
           - 官公庁、業界団体、公式ドキュメント、一次調査を優先する
           - 他社ブログやまとめ記事の意見は事実として扱わない
           - 公式の立場は「求めていること」だけでなく「問題にしないこと」「必須ではないこと」も、明記されていれば集める（読者が誤解しやすい点を正すため）
           - 指針・ガイドラインは、対象（行政機関向け・特定の業種向けなど）と位置付け（案・努力義務・推奨など）を fact の文中に書く
           - 公開年・更新年が分かる場合は fact の文中に書く（例:「2023年の公式ブログでは」）。後の発表で統合・廃止された仕組みは、その事実も確認できれば書く
           - ページで確認できない内容、推測、古い年度の数値を最新のように書くことは禁止
#{min_year ? "           - #{min_year}年以降に公開または更新された資料を使う。検索語に「#{Time.current.year}年」「最新」を加えて探す。#{min_year - 1}年以前の資料と、改訂前の版は使わない（同じ資料の新しい版を探す）\n" : ""}#{lang == :en ? "           - タイトルと指定キーワードに、読者が輸入する先の国・地域の名前が無い場合（「from Japan」の日本は輸入先ではない）、特定の輸入国（米国など）の制度・税・手数料・保証金の事実を集めない（定義や一般的な手順の事実は、国の制度に触れない形で集める）。国を問わず使える手順と、タイトルにある国の制度の事実を集める\n" : ""}        4. 出典URLは実際に開いたページのURLをそのまま書く
        5. メインキーワードの検索結果で上位に表示されたページ（広告・動画・SNSを除く記事ページ）を、表示順に最大8件 top_results に入れる

        【出力（JSONのみ）】
        {
          "main_keyword": "検索語句",
          "related_keywords": ["関連語句"],
          "search_intent": "検索する人が知りたいこと・次にしたいこと（1〜2文）",
          "reader_questions": ["読者の具体的な疑問"],
          "competitor_patterns": ["上位ページに共通する内容"],
          "content_gaps": ["上位ページに足りない、または浅い内容"],
          "facts": [
            { "fact": "事実（数値・年・条件を含めて1〜2文）", "source_title": "ページ名・発行元", "source_url": "https://...", "published_at": "ページに書かれた公開日か更新日（YYYY-MM。書かれていなければ空）", "kind": "market（台数・撤去・設置の条件・費用・価格・会社の動き）/ law（法令・規格・公的な手続き）/ spec（メーカーの公式ページにある製品の寸法・重さ・収容本数・消費電力量）/ general（それ以外）" }
          ],
          "top_results": [ { "title": "ページタイトル", "url": "https://..." } ]
        }
      PROMPT
    end

    def extract_responses_output(res)
      texts = []
      urls = []

      Array(res["output"]).each do |item|
        case item["type"]
        when "message"
          Array(item["content"]).each do |part|
            next unless part["type"] == "output_text"

            texts << part["text"].to_s
            Array(part["annotations"]).each do |a|
              urls << a["url"] if a["type"] == "url_citation" && a["url"].present?
            end
          end
        when "web_search_call"
          Array(item.dig("action", "sources")).each do |src|
            urls << src["url"] if src.is_a?(Hash) && src["url"].present?
          end
        end
      end

      texts << res["output_text"].to_s if texts.empty? && res["output_text"].present?
      [texts.join("\n"), urls.uniq]
    end

    # ==========================================================
    # 2. 構成設計
    # ==========================================================
    def build_brief(column, type, genre, context, research, lang, insights = [])
      base_prompt = brief_prompt(column, type, genre, context, research, lang, insights)
      prompt = base_prompt

      3.times do
        res = chat(prompt, json: true, max_tokens: 16_000)
        data = parse_json_object(res)
        # 配列で返ることがあるので、最初のオブジェクトを使う
        data = data.find { |d| d.is_a?(Hash) } if data.is_a?(Array)
        unless data.is_a?(Hash)
          remember_error!("記事構成をJSONとして読めませんでした（#{data.class} / 応答#{res.to_s.length}字: #{res.to_s[0, 80].inspect}）") if res.present?
          next
        end

        outline = Array(data["outline"]).select { |h| h.is_a?(Hash) && h["h2"].to_s.strip.present? }
        if outline.size < 3
          remember_error!("記事構成の見出しが#{outline.size}個しかありません（キー: #{data.keys.first(8).join(",")}）")
          next
        end

        data["outline"] = outline
        # 上位3記事が答えている項目に割り当て漏れがあれば、漏れを示して作り直させる
        missing = missing_requirements(outline, research[:requirements])
        if missing.any?
          remember_error!("上位記事の項目が構成に入っていません（#{missing.map { |m| m[:id] }.join(",")}）")
          prompt = "#{base_prompt}\n\n【前回の設計書に入っていなかった項目（必ずどれかの見出しの requirements に入れる）】\n#{requirements_block(missing)}"
          next
        end
        data["faq"] = Array(data["faq"]).select { |f| f.is_a?(Hash) && f["q"].present? }.first(4)
        return data
      end

      nil
    end

    def today
      Time.current.strftime("%Y年%-m月%-d日")
    end

    def brief_prompt(column, type, genre, context, research, lang, insights = [])
      return brief_prompt_en(column, type, genre, context, research, insights) if lang == :en

      parent = column.respond_to?(:parent) ? column.parent : nil
      children = type == "pillar" ? Column.where(parent_id: column.id, article_type: "child").pluck(:title) : []
      siblings = parent ? Column.where(parent_id: parent.id).where.not(id: column.id).limit(25).pluck(:title) : []

      <<~PROMPT
        あなたはSEOに強い専門メディアの編集長です。下記の調査結果をもとに、検索上位を狙う記事の設計書をJSONで作ってください。

        【記事タイトル（変更しない）】
        #{column.title}

        【記事の種類】
        #{type == "pillar" ? "親記事（テーマ全体を整理するまとめ記事。細部は子記事に任せる）" : "子記事（1つの疑問に深く答える記事）"}
        #{parent ? "親記事: #{parent.title}" : ""}
        #{siblings.present? ? "同じ親の他の記事（内容を重ねない）:\n#{siblings.map { |t| "- #{t}" }.join("\n")}" : ""}
        #{children.present? ? "子記事（詳細はここで扱うため概要に留める）:\n#{children.map { |t| "- #{t}" }.join("\n")}" : ""}

        【指定キーワード】
        #{target_keyword_for(column) || research[:main_keyword] || "（タイトルから決める）"}

        【調査結果】
        検索意図: #{research[:search_intent] || "（調査なし。タイトルから推定）"}
        関連語句: #{research[:related_keywords].join("、")}
        読者の疑問:
        #{bullet(research[:reader_questions])}
        上位ページに共通する内容:
        #{bullet(research[:competitor_patterns])}
        上位ページに足りない内容（独自性の源）:
        #{bullet(research[:content_gaps])}
        使える事実:
        #{facts_block(research[:facts])}

        【上位記事の実際の構成（検索上位のページから取得）】
        #{competitors_block(research[:competitors])}

        【上位3記事が答えている項目（この記事が超えるべき基準。1つも落とさない）】
        #{requirements_block(research[:requirements])}

        【自社だけが持つ情報（事実。他サイトに無い価値なので最優先で使う）】
        #{insights_block(insights)}

        【業界情報】
        #{genre[:category]}
        #{context}

        【最新の前提（運営者が把握している現在の状況。記事の前提・冒頭・表・見出しをこの状況に合わせる。これと食い違う選択肢を、今も一般的に使えるもののように書かない。公式サイトなどの案内に食い違う内容があっても、使う場合は「現在は限られる」と状況を添える）】
        #{research[:market_notes].presence || "（なし）"}

        【記事テーマ・追加指示】
        #{column.prompt.presence || "なし"}

        【設計ルール】
        - 検索した人が最初に知りたい答えを先に置き、見出しは読者が疑問を持つ順に並べる
        - 「上位3記事が答えている項目」を、すべてどれかのH2の requirements にIDで割り当てる。各項目で上位の水準より具体的に答えられる構成にする
        - H2の数は、項目を無理なく扱える数にする。各H2は別々の疑問に答える。同じ主張の言い換えは禁止
        - H2・H3にはメインキーワードか関連語句を不自然にならない範囲で含める。#{lang == :en ? "検索語句の形（例: import car from japan to kenya）のまま入れず、冠詞・大文字を整えた自然な英語にする（例: Importing a Car from Japan to Kenya）" : "検索語句の空白区切りのまま（例:「海外SEO 始め方」）見出しに入れず、自然な日本語にする（例:「海外SEOの始め方」）"}
        - H2・H3は1つ30字程度まで
        - 上位ページに共通する内容は網羅しつつ、足りない内容を最低1つのH2で扱う
        - 上位記事の実際の構成で、複数の記事が扱っている論点は必ず扱う。どの上位記事にも無い論点を最低1つ入れ、gaps に書く
        - 自社だけが持つ情報は、関係するH2に insights としてIDで割り当てる（関係が無ければ使わない）。2件以上あり記事テーマに関係する場合は、少なくとも2つのH2に割り当てる
        - 業界構造や一般論の解説だけのH2は作らない
        - 自社だけが持つ情報が3件以上あり記事テーマに関係する場合は、それを主役にしたH2を1つ設ける（例:「実際に記事を見直して分かったこと」）。見出しに会社名は入れない。このH2は実績の一覧表にせず、H3ごとに別々の情報を1つ以上 insights に割り当て、その数値・事実と、そこから読者が取るべき判断（読者への提案として。運営者が実施したことにはしない）をセットで書く。他のH2に割り当てた情報はここで繰り返さない（どの情報も、どこか1つのH2では必ず使う）
        - 各H2の example に、本文に入れる具体物を1つ決める（記入例・言い換え前後の文例・判断表・確認項目・手順など）。実在の事例として書けないものは「例」として示す
        - 「※必ず使う」が付いた事実は、すべてどれか1つのH2の facts に入れる
        - 今日は#{today}。この日より前に済んだことを、これからの予定のように書かない
        - 各H2に使う事実のIDを facts に入れる（無ければ空配列）。その見出しの答えを直接支える事実だけを入れ、関係の薄い事実を埋め合わせで入れない。同じ事実を複数のH2に割り当てない
        - 各H2のH3は0〜3個。H3が無くても答えられる見出しには付けない
        - format が table のH2では、表の各行をH3で説明し直さない。H3を付けるなら、表に無い判断・手順・注意点に限る
        - 検索意図が費用・相場・期間など数値を求める場合、数値の事実を使う見出しを最初のH2にする
        - #{lang == :en ? "見出し・description・answer・example・faq など読者に見える文字列は、すべて自然な英語で書く。日本語を1文字も混ぜない" : "見出しは日本語で書き、不要な英単語を混ぜない"}
        - format は text / table / checklist / steps のどれか。比較は table、確認項目は checklist、手順は steps
        - table は記事全体で1つまで。一番比べて分かりやすくなる見出しだけに使い、ほかの見出しは文章・手順・チェックリストで説明する
        - 罰則・罰金・違法性を中心にした見出しを作らない。読者が手続きとして守る必要があることは、対応の手順の中で短く触れる
        - 文字数の目標は決めない。項目を上位記事より詳しく扱うのに必要な量を書き、同じ話の言い換えでは増やさない
        - faq は本文で扱わない細かい疑問を2〜3個。outline の answers・h3 と同じ疑問、本文の結論を聞き直すだけの質問は入れない
        - #{lang == :en ? "description は英語で140〜160文字（characters）。メインキーワードを自然な英語（冠詞・大文字を整えた形）にして前半に入れ、記事で分かることを具体的に書く" : "description は全角80〜120字。メインキーワードを自然な日本語にして前半に入れ、記事で分かることを具体的に書く"}
        - slug は英小文字のケバブケースで4語以上
        - JSON以外は出力しない

        【出力】
        {
          "keyword": "メインキーワード",
          "related_keywords": ["関連語句"],
          "search_intent": "検索意図",
          "reader": "想定読者（立場・状況・困っていること）",
          "takeaway": "読み終えた読者が具体的にできるようになること",
          "answer": "タイトルの疑問に対する結論（2文以内）",
          "description": "meta description",
          "slug": "english-kebab-case-slug",
          "outline": [
            { "h2": "見出し", "h3": ["小見出し"], "answers": "この見出しで答える疑問", "requirements": ["C1"], "facts": ["F1"], "insights": ["I1"], "format": "text", "example": "本文に入れる具体物" }
          ],
          "gaps": ["上位記事に無く、この記事で扱う論点"],
          "faq": [ { "q": "質問", "a": "回答の要点" } ]
        }
      PROMPT
    end

    # ==========================================================
    # 3. 一括執筆
    # ==========================================================
    def write_article(column, prompt)
      2.times do
        text = chat(prompt, json: false, max_tokens: 32_000, timeout: 600)
        text = clean_model_text(text, column.title)
        return text if text.present? && text.scan(/^## /).size >= 3
      end

      nil
    end

    def writing_prompt(column, type, brief, research, lang, insights = [], related = [])
      return writing_prompt_en(column, type, brief, research, insights, related) if lang == :en
      return writing_prompt_ko(column, type, brief, research, insights, related) if lang == :ko
      return writing_prompt_zh(column, type, brief, research, insights, related) if lang == :zh

      requirements_by_id = Array(research[:requirements]).index_by { |r| r[:id] }
      language_rule = lang == :en ? "英語（自然なアメリカ英語）で書く。文字数は語数で数える" : "日本語で書く。です・ます調"
      facts_by_id = research[:facts].index_by { |f| f[:id] }
      insights_by_id = insights.index_by { |i| i[:id] }

      outline_text = brief["outline"].map.with_index(1) do |h, i|
        fact_lines = Array(h["facts"]).filter_map { |id| facts_by_id[id.to_s] }.map { |f| "   使う事実 #{f[:id]}: #{f[:fact]}" }
        h3_lines = Array(h["h3"]).map { |t| "   ### #{t.to_s.strip}" }
        [
          "【見出し#{i}】",
          "   ## #{h["h2"]}",
          *h3_lines,
          "   答える疑問: #{h["answers"]}",
          "   形式: #{h["format"].presence || "text"}",
          ("   入れる具体物: #{h["example"]}" if h["example"].present?),
          *Array(h["requirements"]).filter_map { |id| requirements_by_id[id.to_s] }.map { |r| "   必ず答える疑問 #{r[:id]}: #{r[:question]}#{"（ほかの記事の水準: #{r[:level]}。これより具体的に答える）" if r[:level].present?}" },
          *Array(h["wins"]).select { |w| w.is_a?(Hash) && w["text"].present? && SeoArticlePipeline.wrong_calculations(w["text"]).empty? }.map { |w| "   ほかの記事を上回る答え（式・数字・文例を省かず必ず入れる） #{w["id"]}: #{w["text"]}" },
          *fact_lines,
          *Array(h["insights"]).filter_map { |id| insights_by_id[id.to_s] }.map { |ins| "   自社情報 #{ins[:id]}: #{ins[:text]}" }
        ].compact.join("\n")
      end.join("\n")

      faq_text = brief["faq"].map { |f| "- #{f["q"]}（要点: #{f["a"]}）" }.join("\n")

      <<~PROMPT
        設計書どおりに記事本文をMarkdownで執筆してください。

        【タイトル】#{column.title}
        【メインキーワード】#{brief["keyword"]}
        【関連語句】#{Array(brief["related_keywords"]).join("、")}
        【検索意図】#{brief["search_intent"]}
        【想定読者】#{brief["reader"]}
        【読み終えた読者ができること】#{brief["takeaway"]}
        【結論】#{brief["answer"]}

        【構成】
        #{outline_text}

        【よくある質問に入れる項目】
        #{faq_text.presence || "- 本文で扱わない細かい疑問を2つ"}

        【使える事実（出典確認済み。これ以外の数値・割合・金額・年・統計・制度名は書かない）】
        #{facts_block(research[:facts])}

        【自社だけが持つ情報（事実。構成で割り当てた見出しで必ず使う）】
        #{insights_block(insights)}

        【上位記事に無く、この記事で扱う論点（独自性）】
        #{bullet(brief["gaps"])}

        【関連記事（内容を重ねないための参考。記事名やキーワードを本文に無理に入れない。リンク記法は書かない）】
        #{related.present? ? related.first(12).map { |r| "- #{r[:title]}" }.join("\n") : "- なし"}

        【記事テーマ・追加指示】
        #{column.prompt.presence || "なし"}

        【最新の前提（運営者が把握している現在の状況。記事の前提・冒頭・表・見出しをこの状況に合わせる。これと食い違う選択肢を、今も一般的に使えるもののように書かない。公式サイトなどの案内に食い違う内容があっても、使う場合は「現在は限られる」と状況を添える）】
        #{research[:market_notes].presence || "（なし）"}

        【書き方（厳守）】
        - #{language_rule}
        - 文字数の目標・上限は無い。割り当てられた「必ず答える疑問」すべてに、読者がそのまま使える具体さで答えるのに必要な量を書く。短くまとめるために疑問を省かない。同じ内容の言い換え、一般論、前置きで長くしない
        - Q1 などの疑問のIDは本文に書かない。ほかの記事の文章を写さず、自分の言葉で書く
        - 読者に必要な答えだけを書く。調べても分からなかったこと、公開情報の限界、比較できない理由、記事の作り方の説明は書かない
        - 同じ金額・同じ会社の例は、割り当てられた1つの章だけで使う。ほかの章でもう一度書かない
        - 冒頭（見出しなし）は#{lang == :en ? "60〜90 words" : "200〜300字"}。最初の2文で結論を言い、続けてこの記事で分かることを1文で示す
        - タイトルが問い（「〜とは？」「〜すべき？」など）の場合は、冒頭の最初の文でその問いに直接答える（「〜とは」なら定義を書く）
        - 各H2の最初の1〜2文で、その見出しの答えを言い切る。その後に理由・具体例・手順・判断基準を書く
        - 1段落は3文まで。1文は#{lang == :en ? "25 words" : "60字"}程度まで。専門用語は初出で短く説明する
        - 同じ列挙（部位・書類・確認事項など）や同じ依頼文を、複数の章でくり返さない。2回目以降は「前の章で挙げた〜」と短く参照する
        - 見出しは構成の「## 」「### 」を1行に1つずつ、そのまま使う。複数の見出しを1行にまとめない。構成にない見出しを足さない。「# 」（H1）や目次は書かない
        - 見出しの直後には空行を入れる。見出しの中に [F1] などのIDを書かない
        - #{lang == :en ? "メインキーワードは検索語句の形（例: import car from japan to kenya）のまま文中に書かず、冠詞・前置詞・大文字を整えた自然な英語（例: import a car from Japan to Kenya）にして使う" : "メインキーワードは「海外SEO 始め方」のような検索語句の形（語句の間の空白）のまま文中に書かず、「海外SEOの始め方」のように自然な日本語にして使う"}
        - 冒頭の結論文には、使える事実に書かれた内容を使う場合だけIDを付ける
        - 形式が table の見出しにはMarkdown表を1つ（ヘッダー直下に |---| 行、列数をそろえる）、checklist は「- [ ] 」、steps は番号付きリストを入れ、前後に説明文を書く
        - 表は記事全体で1つまで。形式が table でない見出しには表を入れない
        - 罰則・罰金・違法性は大きく扱わない。使える事実にあり、読者がタイトルの目的を果たすために知る必要がある場合だけ、1か所で短く書き、どう対応すればよいかを続ける
        - 今日は#{today}。この日より前に済んだことを、これからの予定（「〜されます」「〜の予定です」）のように書かない
        - 使える事実のうち「※必ず使う」が付いたものは、数値と時期を変えずに必ず本文に入れる（この印と、指示の文そのものは本文に書かない）
        - 使える事実を使った文の末尾には [F1] のようにIDを付ける。同じ段落で同じIDは1回だけ付ける。IDの無い数値は書かない。数値が無い部分は「〜によって変わる」と条件で説明する
        - 「※会社名は書かない」が付いた事実は、会社名・サービス名を出さず「月額〇円（〇時間）の会社」「ある会社では」のように条件と金額を書く。複数あれば並べて幅を示す。IDは付ける
        - 上の印が無いもので、官公庁・公式ドキュメント以外（企業ブログ・調査会社など）の数値は、一般的な事実として断定せず「〇〇（発行元）の解説では〜」のように発行元を示して書く
        - 事実の対象が記事テーマより広い場合（例: SEO全般の相場）は、文中でその対象を明記し、テーマそのものの数値のように書かない
        - 検索意図が費用・相場・期間・件数など数値を求めている場合は、使える事実の数値を省かず、結論と該当の見出しに必ず入れる
        - H3を置いた場合、各H3の本文は3文以上にし、1〜2文だけの薄いH3を作らない
        - 同じ事実・同じ説明・同じ手順を2回以上書かない。前の見出しで説明した内容は「前述の〜」と短く触れるだけにする
        - 表で示した項目を、直後の見出しや段落で1項目ずつ説明し直さない。表を使うなら表で完結させ、見出しでは表に無い判断や手順を書く
        - 構成で割り当てた自社だけが持つ情報は、割り当てた見出しで必ず数値ごと書く。同じ実績（統合した本数、転送した件数など）を別の見出しで2回目に書かない
        - #{lang == :en ? "自社だけが持つ情報は、サービス名を主語にして英語で書く（例: \"On #{service_label(column)}, ...\"）。\"our media\" や \"at our media\" とは書かない" : "自社だけが持つ情報は、サービス名を主語にして書く（例:「#{service_label(column)}では、〜」）。「当メディア」とは書かない"}。内容を誇張・変更しない。IDは付けない
        - 各見出しには構成の「入れる具体物」を必ず入れる。説明だけで終わる見出しを作らない。例文や記入例は「例：」と示し、実在の事例のように書かない
        - 読者が記事を読んだ後に何から始めればよいかが分かるよう、最初の一歩を具体的に書く
        - 体験談、架空の事例、架空の調査、架空の専門家コメントを作らない（自社だけが持つ情報に書かれたものは使ってよい）
        - 自社だけが持つ情報を使う箇所では、数値・手順・結果をそのまま具体的に書き、一般論で薄めない
        - 自社だけが持つ情報の後に続ける判断や対策は「〜するとよい」「〜を確認します」のように読者への提案として書く。「この結果を受けて〜しています」のように、運営者が実施したことにしない（自社だけが持つ情報に書かれていない限り）
        - 自社だけが持つ情報に書かれていない結果・効果・評価（「高評価を得た」「順位が上がった」「80点を超えた」など）を作らない。改善前後の表を作る場合も、書かれていない項目は行にしない
        - 公式の立場（推奨・許可・禁止・要件）を述べる文は、使える事実にあるものだけを書く。使える事実に無ければ、その点には触れない（よくある質問でも同じ）
        - 年の古い公式発表を使うときは「2023年の公式ブログでは」のように時点を示し、現在も同じ仕組みが続いているかのように書かない
        - 「完全に」「唯一の」「必ず〜できる」「抜本的」「飛躍的」のような言い切り・誇張を使わない
        - 「ペナルティを受ける」「検索結果から除外される」「順位が下がる」などの結果は、使える事実に書かれている場合だけ書く
        - 「例：」で示す文例には、実績のように読める具体的な数値（「30日で半減」など）を入れない
        - よくある質問は、メインキーワードで検索した読者が実際に持つ疑問だけにする。使える事実に合わせて話題を広げない
        - 公的機関・検索エンジン・企業の公式文書が「推奨」「目安」「案」「例」としている内容を、「必須」「義務」「確定したルール」のように書かない。文書の対象（行政機関向け、特定の業種向けなど）が限られる場合はそれを明記する
        - 使える事実に書かれていない評価基準・ペナルティ・義務・禁止事項を推測で書かない
        - 見出しごとに段落の数や長さを変え、すべての見出しを同じ型（同じ段落数・同じ文数）にしない
        - 「〜が重要です」「〜が求められます」「〜につながります」のような抽象的な結びは記事全体で3回まで。代わりに具体的な行動・条件・例を書く
        - 関連記事の記事名やキーワードを文に押し込まない。「〇〇の△△」のように語句をつないだ不自然な表現を作らない
        - 検索語句・キーワードを並べた文字列（例のような形も含む）は、「悪い例」「NG例」としても本文に書かない。キーワードの詰め込みについて説明するときは、文字列を示さずに文章で説明する
        - 宣伝の言葉と、問い合わせ・申し込みへの誘導を書かない（宣伝は別の枠で表示される）。自社だけが持つ情報は、割り当てられた章で、できること・料金・合わない場合を事実として書く
        - 「〜が重要です」「〜しましょう」を連発しない。「いかがでしたか」「この記事では」「本記事では」「今回は」は使わない
#{lang == :en ? "        - タイトルに読者が輸入する先の国・地域の名前が無い記事（「from Japan」の日本は輸入先ではない）では、特定の輸入国（米国など）の制度・税・手数料・保証金の名前や数値を書かない（使える事実にあっても使わない）。国ごとに違う点は「輸入国の当局・通関業者に確認する」と書く\n" : ""}        - 構成の後に「## #{lang == :en ? "Frequently Asked Questions" : "よくある質問"}」（各質問は「### 質問文」、回答は2〜3文）を書く。質問は本文で扱っていない疑問だけにし、2〜3問にする。本文の内容を言い換えただけの質問は書かない
        - 最後に「## #{lang == :en ? "Summary" : "まとめ"}」を#{lang == :en ? "80 words" : "200字"}以内で書く。要点を3つまでの箇条書きにしてよい
        - 本文のみを出力する（前置き・説明・コードブロック禁止）
      PROMPT
    end

    # ==========================================================
    # 採点と書き直し
    # ==========================================================
    # 厳格な採点（記事全文を読み、専門メディアの編集長が公開可否を判断する水準）。
    # 旧来の EvaluateColumnQualityJob の評価軸は使わない
    # 採点は1回ごとのぶれが大きい（同じ記事で±10点）ため、2回採点して平均する
    # questions を渡すと、上位記事との比較も同じ採点の中で行い、結果を :checks に入れる
    def strict_evaluate(column, body, brief, insights = [], facts = [], questions: nil, runs: 2)
      sources = citation_sources(body, facts)
      # 記事の言語はスレッドごとの設定のため、採点用のスレッドにも引き継ぐ（引き継がないと英語記事を日本語の基準で採点してしまう）
      language = Thread.current[:gpt_generation_language]
      report = ArticleRunReport.current
      threads = runs.times.map do
        Thread.new do
          Thread.current[:gpt_generation_language] = language
          ArticleRunReport.current = report
          strict_evaluate_once(column, body, brief, insights, sources, questions)
        end
      end
      claims_thread = Thread.new do
        Thread.current[:gpt_generation_language] = language
        ArticleRunReport.current = report
        unsupported_first_hand_claims(body, insights, facts)
      end
      results = threads.map(&:value).compact
      results = [strict_evaluate_once(column, body, brief, insights, sources, questions)].compact if results.empty?
      claims = claims_thread.value || []
      return nil if results.empty?

      merged = results.size == 1 ? results.first : average_evaluations(results)
      merged = merged.merge(checks: results.map { |r| r[:checks] }) if questions
      return merged if claims.empty?

      # 作り話・出典の付け間違いは件数と重さに応じて減点し、直す箇所に加える
      # （作り話 重い: 一次情報-2・正確性-1 / 軽い: 一次情報-1 ／ 出典の付け間違い: 正確性-2）
      axes = merged[:metrics][:axes]
      first_hand = claims.reject { |c| c[:kind] == "citation" }
      citations = claims.count { |c| c[:kind] == "citation" }
      heavy = first_hand.count { |c| c[:severity] == "high" }
      light = first_hand.size - heavy
      orig_cut = [heavy * 2 + light, 10].min
      use_cut = [heavy + citations * 2, 8].min
      axes["originality"] = { score: [axes["originality"][:score].to_i - orig_cut, 0].max, note: first_hand.first[:text] } if axes["originality"] && first_hand.any?
      axes["usefulness"] = { score: [axes["usefulness"][:score].to_i - use_cut, 0].max, note: axes["usefulness"][:note] } if axes["usefulness"] && use_cut.positive?
      merged[:overall_score] = axes.values.sum { |a| a[:score].to_i }.to_f
      merged[:metrics][:issues] = claims.map { |c| c[:text] } + Array(merged[:metrics][:issues])
      merged[:metrics][:factual_issues] = claims.map { |c| c[:text] } + Array(merged[:metrics][:factual_issues])
      merged
    end

    def average_evaluations(results)

      axes = results.first[:metrics][:axes].keys.index_with do |key|
        scores = results.map { |r| r[:metrics][:axes][key][:score].to_i }
        low = results.min_by { |r| r[:metrics][:axes][key][:score].to_i }
        { score: (scores.sum / scores.size.to_f).round, note: low[:metrics][:axes][key][:note] }
      end
      {
        overall_score: axes.values.sum { |a| a[:score] }.to_f,
        metrics: {
          axes: axes,
          feedback: results.map { |r| r[:metrics][:feedback] }.join(" / "),
          issues: results.flat_map { |r| r[:metrics][:issues] }.uniq.first(12),
          factual_issues: results.flat_map { |r| Array(r[:metrics][:factual_issues]) }.uniq.first(8),
          evaluator: eval_model
        }
      }
    end

    # 末尾の注記はプログラムが付けたもの。点検のAIが作り話と取り違えても、問題に数えない
    def about_price_note?(quote)
      quote.to_s.include?(PRICE_NOTE.first(14)) || quote.to_s.start_with?("※各社の料金と条件は") || quote.to_s.include?("were checked on each company's official website") ||
        quote.to_s.include?(PRICE_NOTE_KO_TAIL.first(12)) || quote.to_s.include?(PRICE_NOTE_ZH_TAIL.first(8))
    end

    # 運営者自身の結果として書かれた文が、登録された一次情報に本当にあるかを1文ずつ確かめる（作り話の検出）
    def unsupported_first_hand_claims(body, insights, facts = [])
      sources = citation_sources(body, facts)
      return [] if insights.blank? && sources.empty?

      prompt = <<~PROMPT
        記事について、次の2つを確認してください。

        【確認1：作り話】
        記事の中から、運営者（当メディア・自社・実際の運用）自身の取り組み・結果・数値・評価として書かれた文や表の行をすべて抜き出し、
        それぞれが【一次情報】に書かれている内容と一致するかを判定してください。
        一次情報に無い内容が含まれていれば unsupported に入れ、severity を付けてください。
        - high: 一次情報に無い数値・点数・結果・評価・実施した事実（例：「高評価を得た」「順位が上がった」「フローを変更した」）
        - low: 一次情報の事実はあるが、効果や意味づけを少し膨らませた言い方（例：「情報密度が高まった」）
        対象は「<サービス名>では」「当メディアでは」「自社で」「実際に」「〜しました」「当メディアでは〜しています」「〜を基準にしています」（英語の記事では "On <サービス名>, ..." "we ..." "our ..." "at our media"）のように、運営者が行ったこと・行っている運用・得た結果として書かれた文です。
        「〜します」「〜を確認します」のような一般的な手順の説明や提案、一般論、「例：」と明示された文例は対象外です。

        kind は "first_hand" にしてください。

        【確認2：出典の付け間違い】
        ［1］のような出典番号が付いた文ごとに、その番号の【出典の内容】に、文の主張が書かれているかを確認してください。
        書かれていない（別の資料の内容・資料にない断定・資料と意味が逆）場合は unsupported に入れ、kind を "citation"、severity を "high" にしてください。
        言い換えや要約は、意味が同じなら問題ありません。文の中心となる主張が出典に書かれていれば、前置きや一般的な説明が付いていても問題にしません。

        【一次情報】
        #{insights.present? ? insights_block(insights) : "（なし）"}

        【出典の内容（番号ごと）】
        #{sources.presence || "（なし）"}

        【記事】
        #{body.to_s.sub(/\n## (参考資料|References|참고 자료|參考資料)\n.*\z/m, "").truncate(80_000)}

        【出力（JSONのみ）】
        { "unsupported": [ { "kind": "first_hand または citation", "quote": "記事の該当箇所（短く）", "reason": "一次情報・出典と違う点", "severity": "high または low" } ] }
      PROMPT
      payload = { model: eval_model, messages: [{ role: "user", content: prompt }], response_format: { type: "json_object" } }
      if reasoning_model?(eval_model)
        payload[:reasoning_effort] = "medium"
        payload[:max_completion_tokens] = 24_000 # 長い記事では考える段階で上限に達し、結果が空になるため
      else
        payload[:temperature] = 0
        payload[:max_tokens] = 2_000
      end
      data = parse_json_object(post_json(CHAT_URL, payload, read_timeout: 300)&.dig("choices", 0, "message", "content"))
      Array(data.is_a?(Hash) ? data["unsupported"] : []).reject { |u| u.is_a?(Hash) && about_price_note?(u["quote"]) }.filter_map do |u|
        next unless u.is_a?(Hash) && u["quote"].present?

        if u["kind"].to_s.strip == "citation"
          { kind: "citation", severity: "high",
            text: "出典の付け間違い: 「#{u["quote"].to_s.truncate(80)}」（#{u["reason"]}）。出典に書かれている内容に直すか、正しい出典の事実に付け替えるか、文を削る" }
        else
          { kind: "first_hand", severity: u["severity"].to_s.strip == "high" ? "high" : "low",
            text: "作り話の疑い: 「#{u["quote"].to_s.truncate(80)}」（#{u["reason"]}）。一次情報どおりに直すか削除する" }
        end
      end.first(8)
    rescue StandardError => e
      Rails.logger.warn("[SeoArticlePipeline] claim check failed: #{e.class}: #{e.message}")
      []
    end

    # 採点は、見つかった問題の種類と数から計算する（各軸18点から引く。全体の印象で点を付けるとぶれが大きいため）
    PROBLEM_TYPES = {
      "factual" => { axis: "usefulness", cut: 3, max: 4, label: "事実・出典の問題" },
      "fabrication" => { axis: "originality", cut: 3, max: 3, label: "作り話" },
      "keyword_list" => { axis: "seo", cut: 4, max: 2, label: "キーワードの羅列・不自然な語句" },
      "keyword_missing" => { axis: "seo", cut: 2, max: 2, label: "狙う語句・タイトルの語が使われていない" },
      "intent" => { axis: "structure", cut: 3, max: 2, label: "タイトルの問いに答えていない" },
      "off_topic" => { axis: "structure", cut: 2, max: 3, label: "テーマと関係の薄い内容" },
      "faq_repeat" => { axis: "structure", cut: 1, max: 3, label: "本文の繰り返しのよくある質問" },
      "repetition" => { axis: "readability", cut: 2, max: 3, label: "同じ内容の繰り返し" },
      "garbled" => { axis: "readability", cut: 2, max: 3, label: "見出しと中身が合わない・意味の通らない文" },
      "abstract" => { axis: "usefulness", cut: 1, max: 3, label: "抽象的で何をすればよいか分からない" },
      "first_hand_unlinked" => { axis: "originality", cut: 2, max: 2, label: "一次情報が本文の判断に結び付いていない" },
      "first_hand_missing" => { axis: "originality", cut: 5, max: 1, label: "一次情報がほとんど使われていない" },
      "generic" => { axis: "originality", cut: 3, max: 1, label: "独自の判断基準・視点がない" },
      # 以下は英語記事の採点でだけ使う
      "unnatural" => { axis: "readability", cut: 2, max: 4, label: "英語として不自然（翻訳調・同じ書き出しの繰り返し・断り書き）" },
      "over_hedging" => { axis: "readability", cut: 2, max: 2, label: "予防線が多すぎて何をすればよいか分からない" },
      "promotion" => { axis: "structure", cut: 3, max: 2, label: "サービスの宣伝の繰り返し" },
      "fragmented" => { axis: "structure", cut: 2, max: 2, label: "中身の薄い小見出しが多い" }
    }.freeze
    AXIS_BASE = 18

    def score_from_problems(problems)
      counts = Hash.new(0)
      axes = %w[structure seo readability usefulness originality].index_with { { score: AXIS_BASE, note: "" } }
      problems.each do |pr|
        type = PROBLEM_TYPES[pr["type"].to_s]
        next if counts[pr["type"]] >= type[:max]

        counts[pr["type"]] += 1
        axis = axes[type[:axis]]
        axis[:score] = [axis[:score] - type[:cut], 5].max
        axis[:note] = "#{type[:label]}: 「#{pr["quote"].to_s.truncate(60)}」" if axis[:note].blank?
      end
      axes
    end

    def strict_evaluate_once(column, body, brief, insights = [], sources = "", questions = nil)
      payload = {
        model: eval_model,
        messages: [
          { role: "system", content: (flow_foreign? ? send("evaluation_system_prompt_#{flow_lang}") : "あなたは専門メディアの編集長です。公開してよい品質かを厳しく判定し、指定のJSONだけを返します。") },
          { role: "user", content: strict_evaluation_prompt(column, body, brief, insights, sources) + (questions ? questions_prompt(questions) : "") }
        ],
        response_format: { type: "json_object" }
      }
      if reasoning_model?(eval_model)
        payload[:reasoning_effort] = "medium"
        payload[:max_completion_tokens] = 24_000 # 考える段階で上限に達すると結果が空になり、採点できなくなるため
      else
        payload[:temperature] = 0.2
        payload[:max_tokens] = 3_000
      end

      res = post_json(CHAT_URL, payload, read_timeout: 300)
      data = parse_json_object(res&.dig("choices", 0, "message", "content"))
      unless data.is_a?(Hash)
        Rails.logger.warn("[SeoArticlePipeline] strict evaluation empty finish=#{res&.dig("choices", 0, "finish_reason")}")
        return nil
      end

      problems = Array(data["problems"]).select { |pr| pr.is_a?(Hash) && PROBLEM_TYPES.key?(pr["type"].to_s) && !about_price_note?(pr["quote"]) }
      axes = score_from_problems(problems)
      text_of = ->(pr) { "「#{pr["quote"].to_s.truncate(80)}」#{pr["fix"].present? ? "→ #{pr["fix"]}" : ""}" }

      {
        checks: data.slice("answers", "extras"),
        overall_score: axes.values.sum { |a| a[:score] }.to_f,
        metrics: {
          axes: axes,
          feedback: data["feedback"].to_s.strip,
          issues: problems.map { |pr| "#{PROBLEM_TYPES[pr["type"].to_s][:label]}: #{text_of.call(pr)}" }.first(12),
          factual_issues: problems.select { |pr| %w[factual fabrication].include?(pr["type"].to_s) }
                                  .map { |pr| "#{PROBLEM_TYPES[pr["type"].to_s][:label]}: #{text_of.call(pr)}" }.first(6),
          evaluator: eval_model
        }
      }
    rescue StandardError => e
      Rails.logger.warn("[SeoArticlePipeline] strict evaluation failed: #{e.class}: #{e.message}")
      nil
    end

    def strict_evaluation_prompt(column, body, brief, insights, sources = "")
      return send("strict_evaluation_prompt_#{flow_lang}", column, body, brief, insights, sources) if flow_foreign?

      <<~PROMPT
        次の記事を、専門メディアの編集長として点検し、公開前に直すべき問題をすべて挙げてください。点数は付けなくてよい（問題の種類と数から計算します）。
        言い回しの好みや、書き足すとさらに良くなる点は問題にしない。同じ問題を別の言い方で2回挙げない。

        【問題の種類（type）】
        - factual: 事実と違う記述、出典にない断定、推奨を必須・義務のように書く言い過ぎ、出典番号の付け間違い
        - fabrication: 運営者の一次情報に無い結果・実績・事例
        - keyword_list: 検索語句を並べただけの文字列、語句をつないだ不自然な表現
        - keyword_missing: メインキーワードやタイトルの中心の語が、冒頭・見出し・本文に自然な形で入っていない
        - intent: タイトルの問い（〜とは？など）に冒頭で答えていない、検索意図と記事の内容がずれている
        - off_topic: 記事テーマと関係の薄い段落・見出し
        - faq_repeat: 本文の内容を言い換えただけの「よくある質問」（1問ずつ挙げる）
        - repetition: 同じ内容の繰り返し（表と直後の見出しで同じ項目を説明し直す、同じ実績を2か所で書くなど。1か所ずつ挙げる）
        - garbled: 見出しと中身が合っていない段落、意味の通らない文
        - abstract: 「〜が重要です」のような抽象的な文で、読者が何をすればよいか分からない箇所
        - first_hand_unlinked: 運営者の一次情報が1か所に並べられただけで、本文の判断や手順に結び付いていない
        - first_hand_missing: 運営者の一次情報がほとんど使われていない
        - generic: 記事全体が一般論で、独自の判断基準・視点・具体例がない

        【記事情報】
        タイトル: #{column.title}
        メインキーワード: #{target_keyword_for(column) || brief["keyword"]}

        【最新の前提（運営者が把握している現在の状況。これと矛盾する記述、または現在は限られる選択肢を今も一般的に使えるように書いている箇所は factual として挙げる）】
        #{brief["market_notes"].presence || "（なし）"}

        【出典の内容（本文の［1］などの番号ごと。ここに書かれている内容は確認済みの事実として扱い、「出典にない断定」として減点しない）】
        #{sources.presence || "（なし）"}

        【運営者の一次情報（本文に出てくる場合は事実として扱う。作り話ではない）】
        #{insights_block(insights)}

        【記事本文（全文）】
        #{body.to_s.sub(/\{::options[^}]*\}\s*\z/, "").truncate(80_000)}

        【出力（JSONのみ）】
        {
          "problems": [ { "type": "上の種類のどれか", "quote": "本文の該当箇所（短く引用）", "fix": "どう直すか（1文）" } ],
          "feedback": "2〜3文の総評"
        }
      PROMPT
    end

    # 採点で指摘された箇所だけを直す。本文を段落（空行区切り）に番号を付けて渡し、直す段落の番号と直した段落を受け取る
    # factual_only: true のときは、事実の誤り・出典の付け間違いがある文だけを直す（段落・箇条書きの項目・表の行は消さない）
    def patch_article(raw, evaluation, research, insights, factual_only: false)
      issues = Array(evaluation.dig(:metrics, :issues))
      axes = evaluation.dig(:metrics, :axes) || {}
      blocks = raw.to_s.split(/\n{2,}/)
      numbered = blocks.each_with_index.map { |blk, i| "<<#{i + 1}>>\n#{blk}" }.join("\n\n")
      prompt = <<~PROMPT
        次の記事の、指摘に当てはまる段落だけを直してください。記事全体は書き直しません。
        記事は段落ごとに <<番号>> を付けています。

        【指摘・確認項目】
        #{issues.map { |i| "- #{i}" }.join("\n")}
        #{axes.map { |k, a| "- #{k}: #{a[:note]}" }.join("\n")}

        【使ってよい事実（これ以外の数値・公式の立場・結果は書かない）】
        #{facts_block(research[:facts])}

        【運営者の一次情報（内容を変えずに使う）】
        #{insights_block(insights)}

        【直し方】
        - 直す段落の番号を block に、直した段落全体を after に書く。見出し行（## / ###）は変えない
        - 段落ごと削る場合は after を空文字にする（よくある質問を削るときは、質問の見出しの段落と回答の段落の両方を削る）
        - 出典のない断定（ペナルティ・除外・義務・必須など）は、使ってよい事実の範囲に弱めるか削る
        - 抽象的な文は、具体的な手順・条件・例に置き換える。例の中に実績のような数値は入れない
        - [F1] などの出典IDは消さない。一次情報のID（I1 など）は本文に書かない。表やリストの形は保つ
        - 直す段落は8個まで。直す必要のない段落は出力しない
        - 新しい見出しや、新しいよくある質問を作らない。直す段落の中だけで直す
        - 直した内容を、ほかの段落（特に冒頭）に書き足さない。冒頭の段落は、指摘がある場合だけ直す
        - 「<サービス名>では」「当メディアでは」「この結果を受けて」など、運営者が行ったことを新しく書き足さない（一次情報に書かれていること以外）
        #{factual_only ? "- 今回は事実の誤り・出典の付け間違いの修正だけを行う。指摘された文だけを書き換え、同じ段落のほかの文、箇条書きの項目、表の行はそのまま残す。段落を削らない（after を空にしない）" : ""}

        【出力（JSONのみ）】
        { "edits": [ { "block": 12, "after": "直した段落全体" } ] }

        【記事】
        #{numbered}
      PROMPT
      prompt = patch_prompt_en(issues, axes, research, insights, numbered, factual_only) if GptGenerationLocale.english?

      payload = {
        model: eval_model,
        messages: [{ role: "user", content: prompt }],
        response_format: { type: "json_object" }
      }
      if reasoning_model?(eval_model)
        payload[:reasoning_effort] = "medium"
        payload[:max_completion_tokens] = 14_000
      else
        payload[:temperature] = 0.2
        payload[:max_tokens] = 8_000
      end
      res = post_json(CHAT_URL, payload, read_timeout: 300)
      data = parse_json_object(res&.dig("choices", 0, "message", "content"))
      edits = data.is_a?(Hash) ? Array(data["edits"]) : []
      applied = 0
      edits.first(8).each do |e|
        next unless e.is_a?(Hash)

        idx = e["block"].to_i - 1
        next unless idx.between?(0, blocks.size - 1)
        next if blocks[idx].start_with?("#") && !e["after"].to_s.start_with?("#") && e["after"].to_s.strip.present?
        # 事実の修正では、段落を消したり、箇条書きの項目・表の行を減らしたりした修正は使わない
        next if factual_only && (e["after"].to_s.strip.empty? || item_count(e["after"]) < item_count(blocks[idx]))

        blocks[idx] = e["after"].to_s.strip
        applied += 1
      end
      Rails.logger.info("[SeoArticlePipeline] patch applied=#{applied}/#{edits.size}")
      return nil unless applied.positive?

      blocks.reject(&:blank?).join("\n\n")
    rescue StandardError => e
      Rails.logger.warn("[SeoArticlePipeline] patch failed: #{e.class}: #{e.message}")
      nil
    end

    def rewrite_article(column, writing_prompt_text, raw, evaluation)
      axes = evaluation.dig(:metrics, :axes) || {}
      notes = axes.map { |key, axis| "- #{key}: #{axis[:score]}/20 #{axis[:note]}" }.join("\n")
      issues = Array(evaluation.dig(:metrics, :issues))
      prompt = <<~PROMPT
        次の記事は採点で#{evaluation[:overall_score]}点でした。採点の指摘を直して、記事全体を書き直してください。

        【採点】
        #{notes}
        総評: #{evaluation.dig(:metrics, :feedback)}

        【必ず直す箇所】
        #{issues.any? ? issues.map { |i| "- #{i}" }.join("\n") : "- （個別の指摘なし）"}

        【直し方】
        - 点数の低い項目の指摘に対応する箇所を重点的に直す
        - 見出し構成は大きく変えない。[F1] などの出典IDはそのまま使う
        - 使える事実に無い数値や事例を新しく作らない
        - 元の執筆指示（下記）をすべて守る
        - 書き直した記事本文のみを出力する

        【元の執筆指示】
        #{writing_prompt_text}

        【書き直す記事】
        #{raw}
      PROMPT
      prompt = rewrite_prompt_en(evaluation, notes, issues, writing_prompt_text, raw) if GptGenerationLocale.english?

      text = clean_model_text(chat(prompt, json: false, max_tokens: 20_000, timeout: 420), column.title)
      text.present? && text.scan(/^## /).size >= 3 ? text : nil
    end

    def measure(text, lang)
      plain = text.to_s
                  .gsub(/^\s*\|?[\s:\-|]+\|?\s*$/, "")
                  .gsub(/[#*`>|\[\]()_\-]/, " ")
      if lang == :en
        plain.split(/\s+/).count { |w| w.match?(/[A-Za-z0-9]/) }
      else
        plain.gsub(/\s+/, "").length
      end
    end

    # ==========================================================
    # 5. 仕上げ
    # ==========================================================
    def finalize_body(body, research, type, lang, brief = {})
      text = GptArticleGenerator.sanitize_markdown_table(body.dup)
      text = strip_written_references(text)
      text = apply_citations(text, research[:facts], lang)
      text = text.gsub(/[（(]\s*F\d+(?:\s*[,、]\s*F\d+)*\s*[）)]/, "") # 見出し等に残ったID
      text = text.gsub(/[ \t　]*[\[［]I\d+(?:\s*[,、]\s*I\d+)*[\]］]/, "") # 一次情報のID（[I2] など）は読者に見せない
      text = text.gsub(/^(\#{2,3} [^\n]+)\n(?!\n)/, "\\1\n\n")
      text = text.gsub(/([^\n])\n(\#{2,3} )/, "\\1\n\n\\2")
      if lang == :ja
        text = remove_banned_phrases(text)
        text = text.gsub(/。((?:［\d+］)+)[ \t　]*。?/, "\\1。") # 「。［1］」「。［1］。」→「［1］。」
        text = dedupe_citations_per_paragraph(text)
        keywords = [brief["keyword"], *Array(brief["related_keywords"])]
        text = text.gsub(/^(\#{2,3} )(.+)$/) { "#{Regexp.last_match(1)}#{naturalize_query(Regexp.last_match(2), keywords)}" }
      end
      if (words = LANG_TEXTS[lang])
        # 「[5] [1] [2] [5]」のように並んだ出典番号の重複をまとめる
        text = text.gsub(/(?:[ \t]*\[\d+\])+/) { |group| " " + group.scan(/\[\d+\]/).uniq.join(" ") }
        # 日本語の決まり見出しが残った場合は、その言語に直す
        text = text.gsub(/^(\#{2,3}) *よくある質問 *$/, "\\1 #{words[:faq]}").gsub(/^(\#{2,3}) *まとめ *$/, "\\1 #{words[:summary]}")
      end
      text = dedupe_paragraphs(text)
      text = remove_empty_sections(text)
      text = insert_toc(text) if type == "pillar"
      text = text.gsub(/\s+id=(['"])[^'"]*\1/i, "").gsub(/\n{3,}/, "\n\n").strip
      "#{text}\n\n{::options auto_ids=\"false\" /}"
    end

    # 同じ資料をURLの付け足し（?app=1 など）だけ違う形で2回載せないよう、ホスト名とパスでまとめる
    def citation_key(url)
      uri = URI.parse(url.to_s.strip)
      "#{uri.host.to_s.downcase.sub(/\Awww\./, "")}#{uri.path.to_s.sub(%r{/+\z}, "")}"
    rescue URI::InvalidURIError
      url.to_s
    end

    def apply_citations(text, facts, lang)
      by_id = facts.index_by { |f| f[:id] }
      order = []
      unnamed = false

      replaced = text.gsub(/\s*[\[［](F\d+(?:\s*[,、]\s*F\d+)*)[\]］]/) do
        ids = Regexp.last_match(1).split(/\s*[,、]\s*/)
        numbers = ids.filter_map do |id|
          fact = by_id[id]
          next unless fact
          next (unnamed = true) && nil if fact[:unnamed]

          key = citation_key(fact[:source_url])
          order << key unless order.include?(key)
          order.index(key) + 1
        end
        numbers.empty? ? "" : numbers.uniq.map { |n| lang == :ja ? "［#{n}］" : " [#{n}]" }.join
      end
      replaced = replaced.gsub(/(［\d+］)\1+/, "\\1").gsub(/( \[\d+\])\1+/, "\\1")

      if unnamed
        note = case lang
               when :en then "#{PRICE_NOTE_EN_HEAD} #{Time.current.strftime("%B %Y")}.*"
               when :ko then "*각 업체의 요금과 조건은 #{Time.current.strftime("%Y년 %-m월")} #{PRICE_NOTE_KO_TAIL}*"
               when :zh then "*各公司的價格與條件，為#{Time.current.strftime("%Y年%-m月")}#{PRICE_NOTE_ZH_TAIL}*"
               else "※各社の料金と条件は、#{Time.current.strftime("%Y年%-m月")}に#{PRICE_NOTE}"
               end
        replaced = "#{replaced.rstrip}\n\n#{note}"
      end
      return replaced if order.empty?

      heading = LANG_TEXTS.dig(lang, :references) || "参考資料"
      refs = order.each_with_index.map do |key, i|
        fact = facts.find { |f| citation_key(f[:source_url]) == key }
        url = fact[:source_url]
        title = fact[:source_title].to_s.gsub(/[\[\]]/, "")
        "#{i + 1}. [#{title}](#{url})"
      end
      "#{replaced.rstrip}\n\n## #{heading}\n\n#{refs.join("\n")}"
    end

    # 「海外SEO 始め方」のような検索語句の空白を「海外SEOの始め方」にする（見出し・descriptionのみ）
    # 対象はキーワード（空白を含む検索語句）だけ。「海外SEO 費用 相場」→「海外SEOの費用相場」
    def naturalize_query(text, keywords = [])
      # 4語以上はタグの羅列なので対象外（全部をつなげると文章にならない）
      Array(keywords).map { |k| k.to_s.strip }.select { |k| k.match?(/\s/) && k.split(/\s+/).size <= 3 }.sort_by { |k| -k.length }.reduce(text.to_s) do |acc, kw|
        parts = kw.split(/\s+/)
        natural = parts.first + "の" + parts.drop(1).join
        # 空白の入り方が違う形（「海外SEO 費用相場」など）もまとめて直す
        acc = acc.gsub(Regexp.new(parts.map { |pt| Regexp.escape(pt) }.join("[ 　]*")), natural)
        # 先頭語の直後の空白（「海外SEO ツール費用」）も「の」でつなぐ
        acc.gsub(/#{Regexp.escape(parts.first)}[ 　]+(?=[ぁ-んァ-ヶー一-龠])/, "#{parts.first}の")
      end
    end

    # 同じ段落の中で同じ出典番号が何度も付いたら、最初の1つだけ残す
    def dedupe_citations_per_paragraph(text)
      text.split(/(\n{2,})/).map do |chunk|
        seen = {}
        chunk.gsub(/［(\d+)］/) { seen[Regexp.last_match(1)] ? "" : (seen[Regexp.last_match(1)] = true; Regexp.last_match(0)) }
      end.join
    end

    def remove_banned_phrases(text)
      text.gsub(/(この記事では|本記事では|今回は)、?/, "").gsub(/いかがでしたか[。？?]?/, "")
    end

    def insert_toc(text)
      headings = text.scan(/^## (.+)$/).flatten.map(&:strip)
      headings.reject! { |h| h.match?(/\A(参考資料|References)\z/) }
      return text if headings.size < 3

      toc = "## #{GptGenerationLocale.toc_heading}\n\n#{headings.map { |h| "- #{h}" }.join("\n")}\n\n"
      index = text.index(/^## /)
      index ? text.dup.insert(index, toc) : text
    end

    def clean_model_text(text, title)
      return nil if text.blank?

      cleaned = text.to_s.strip
      cleaned = cleaned.sub(/\A```(?:markdown|md)?\s*\n/i, "").sub(/\n```\s*\z/, "")
      cleaned = cleaned.sub(/\A#\s+[^\n]*\n+/, "") # H1
      cleaned = cleaned.sub(/\A\*\*#{Regexp.escape(title)}\*\*\s*\n+/, "") if title.present?
      cleaned = cleaned.gsub(/^## (目次|Table of Contents)\s*\n(?:\s*[-*] .*\n?)+/i, "")
      cleaned.strip
    end

    # ==========================================================
    # 保存
    # ==========================================================
    def save!(column, type, genre, brief, body, evaluation = nil)
      attrs = {
        body: body,
        status: "completed",
        genre: genre[:code],
        keyword: column.keyword.presence || brief["keyword"].to_s.strip.presence,
        description: (lang_ja?(column) ? naturalize_query(brief["description"].to_s.strip, [brief["keyword"], *Array(brief["related_keywords"])]) : brief["description"].to_s.strip).presence || column.description
      }
      attrs[:sub_genre] = genre[:sub_key] if genre[:sub_key].present? && column.has_attribute?(:sub_genre)
      if type == "pillar"
        attrs[:article_type] = "pillar"
        attrs[:choice] = genre[:category]
      end
      if evaluation
        attrs[:quality_score] = evaluation[:overall_score]
        attrs[:evaluation_metrics] = evaluation[:metrics]
      end
      slug = Column.sanitize_seo_code(brief["slug"])
      attrs.merge!(column.seo_code_assignment(slug)) if slug.present?

      column.update!(attrs)
    end

    # ==========================================================
    # API
    # ==========================================================
    def chat(prompt, json:, max_tokens:, timeout: 240)
      model = writer_model
      system = <<~SYSTEM
        あなたは検索上位の常連である専門メディアの編集者兼ライターです。
        読者の疑問に最短で正確に答え、確認できる事実だけを書きます。水増し、宣伝、作り話はしません。
        #{json ? "出力はJSONオブジェクトのみ。" : "出力は記事本文のMarkdownのみ。"}
      SYSTEM
      system = send("system_prompt_#{flow_lang}", json) if flow_foreign?

      return anthropic_chat(model, system, prompt, max_tokens: max_tokens, timeout: timeout) if anthropic_model?(model)
      return gemini_chat(model, system, prompt, json: json, max_tokens: max_tokens, timeout: timeout) if gemini_model?(model)

      payload = { model: model, messages: [{ role: "system", content: system }, { role: "user", content: prompt }] }
      payload[:response_format] = { type: "json_object" } if json
      if reasoning_model?(model)
        payload[:reasoning_effort] = reasoning_effort
        payload[:max_completion_tokens] = max_tokens + 12_000 # 考える段階のトークンも上限に含まれるため余裕を持たせる
      else
        payload[:temperature] = json ? 0.3 : 0.5
        payload[:max_tokens] = [max_tokens, 16_000].min
      end

      res = post_json(CHAT_URL, payload, read_timeout: timeout)
      text = res&.dig("choices", 0, "message", "content")
      remember_error!("#{model}: 空の応答（#{res.dig("choices", 0, "finish_reason")}）") if res && text.blank?
      text
    end

    # 日本語の記事か（「海外SEO 費用」を「海外SEOの費用」に直す処理などは日本語だけに使う）
    def lang_ja?(_column)
      flow_lang == :ja
    end

    def anthropic_chat(model, system, prompt, max_tokens:, timeout:)
      payload = {
        model: model,
        max_tokens: [max_tokens, 32_000].min,
        system: system,
        messages: [{ role: "user", content: prompt }]
      }
      headers = { "x-api-key" => ENV["ANTHROPIC_API_KEY"].to_s, "anthropic-version" => "2023-06-01" }
      res = post_json(ANTHROPIC_URL, payload, read_timeout: timeout, headers: headers)
      return nil unless res

      Array(res["content"]).select { |c| c["type"] == "text" }.map { |c| c["text"] }.join
    end

    def gemini_chat(model, system, prompt, json:, max_tokens:, timeout:)
      config = { maxOutputTokens: [max_tokens + 8_000, 64_000].min } # 思考トークンも出力枠を使うため余裕を持たせる
      config[:responseMimeType] = "application/json" if json
      level = ENV["ARTICLE_GEMINI_THINKING"].to_s.strip.downcase
      config[:thinkingConfig] = { thinkingLevel: level } if %w[low medium high].include?(level)
      payload = {
        systemInstruction: { parts: [{ text: system }] },
        contents: [{ role: "user", parts: [{ text: prompt }] }],
        generationConfig: config
      }
      headers = { "x-goog-api-key" => ENV["GEMINI_API_KEY"].to_s }
      res = post_json(format(GEMINI_URL, model: model), payload, read_timeout: timeout, headers: headers)
      return nil unless res

      parts = Array(res.dig("candidates", 0, "content", "parts"))
      text = parts.reject { |part| part["thought"] }.map { |part| part["text"].to_s }.join
      remember_error!("Gemini: 空の応答（#{res.dig("candidates", 0, "finishReason")}）") if text.blank?
      text
    end

    def reasoning_model?(model)
      !GptGenerationLocale.sampling_parameters_supported?(model)
    end

    def post_json(url, payload, read_timeout:, headers: nil)
      if headers.nil?
        api_key = ENV["GPT_API_KEY"]
        if api_key.blank?
          remember_error!("GPT_API_KEY が設定されていません")
          return nil
        end
        headers = { "Authorization" => "Bearer #{api_key}" }
      end

      uri = URI(url)
      req = Net::HTTP::Post.new(uri)
      req["Content-Type"] = "application/json"
      headers.each { |k, v| req[k] = v }
      req.body = payload.to_json

      res = nil
      5.times do |attempt|
        res = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 20, read_timeout: read_timeout) do |http|
          http.request(req)
        end
        # 1日の上限は待っても回復しないので再送しない
        break if GenerationQuota.daily_limit_response?(res.code, res.body)
        # 混雑（429/503/529）は少し待って再送する
        break unless %w[429 500 503 529].include?(res.code.to_s) && attempt < 4

        Rails.logger.warn("[SeoArticlePipeline] #{uri.host} #{res.code}, retrying")
        sleep([10, 20, 40, 60][attempt])
      end

      if res.is_a?(Net::HTTPSuccess)
        parsed = JSON.parse(res.body)
        ArticleRunReport.current&.add_usage(payload[:model] || url.to_s[%r{/models/([^:/]+)}, 1], parsed)
        parsed
      else
        message = (JSON.parse(res.body).dig("error", "message") rescue nil) || res.body.to_s
        if GenerationQuota.daily_limit_response?(res.code, res.body)
          GenerationQuota.mark_exhausted!("#{uri.host} #{message.to_s.truncate(200)}")
          raise GenerationQuota::ExceededError, GenerationQuota.notice_message
        end
        remember_error!("HTTP #{res.code}: #{message.to_s.truncate(300)}")
        Rails.logger.error("[SeoArticlePipeline] API error #{uri.host} #{res.code} #{message.to_s.truncate(500)}")
        nil
      end
    rescue GenerationQuota::ExceededError
      raise
    rescue => e
      remember_error!("#{e.class}: #{e.message}")
      Rails.logger.error("[SeoArticlePipeline] API exception #{e.class}: #{e.message}")
      nil
    end

    # ==========================================================
    # 補助
    # ==========================================================
    def parse_json_object(text)
      return nil if text.blank?

      raw = text.to_s.strip.sub(/\A```(?:json)?\s*/i, "").sub(/```\s*\z/, "")
      JSON.parse(raw)
    rescue JSON::ParserError
      first = raw.index("{")
      last = raw.rindex("}")
      return nil unless first && last && last > first

      begin
        JSON.parse(raw[first..last])
      rescue JSON::ParserError => e
        remember_error!("JSON解析失敗: #{e.message.truncate(120)}")
        nil
      end
    end

    # ==========================================================
    # 上位記事の取得（見出しと文字数）
    # ==========================================================
    # 検索上位から順に、本文を読めたページを3本集める（自社サイトと重複は除く）
    def competitor_pages(top_results, column, genre)
      own_hosts = own_hosts_for(column, genre)
      targets = Array(top_results).uniq { |r| r[:url] }.reject { |r| own_hosts.include?(host_of(r[:url])) }
      pages = []
      targets.each do |r|
        page = fetch_page_outline(r[:url])
        next if page.nil? || page[:chars] < SeoArticleCompetition::MIN_PAGE_CHARS

        pages << page.merge(rank: pages.size + 1, title: page[:title].presence || r[:title])
        break if pages.size == SeoArticleCompetition::REQUIRED_PAGES
      end
      Rails.logger.info("[SeoArticlePipeline] competitor pages fetched=#{pages.size}/#{targets.size}")
      pages
    rescue StandardError => e
      Rails.logger.warn("[SeoArticlePipeline] competitor fetch failed: #{e.message}")
      []
    end

    def own_hosts_for(column, genre)
      hosts = Array(genre.dig(:genre_data, :host)).map { |h| host_of("https://#{h.to_s.sub(%r{\Ahttps?://}, "")}") }
      hosts << host_of(column.client.url) if column.client.respond_to?(:url) && column.client&.url.present?
      hosts << "drafity.pro"
      hosts.compact.uniq
    end

    def fetch_page_outline(url, redirects: 2, whole: false)
      uri = URI.parse(url)
      return nil unless uri.is_a?(URI::HTTP)

      res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 8, read_timeout: 12) do |http|
        req = Net::HTTP::Get.new(uri)
        req["User-Agent"] = PAGE_USER_AGENT
        req["Accept-Language"] = "ja,en;q=0.8"
        http.request(req)
      end

      if res.is_a?(Net::HTTPRedirection) && redirects.positive? && res["location"].present?
        return fetch_page_outline(URI.join(url, res["location"]).to_s, redirects: redirects - 1, whole: whole)
      end
      return nil unless res.is_a?(Net::HTTPSuccess) && res["content-type"].to_s.include?("html")

      html = res.body.to_s.byteslice(0, 3_000_000).force_encoding("UTF-8").scrub
      parse_page_outline(html, url, whole: whole)
    rescue StandardError => e
      Rails.logger.info("[SeoArticlePipeline] page fetch skipped #{url}: #{e.class}")
      nil
    end

    # whole: 自社サービスのページ用。料金表などは段落や表で書かれていないことが多いため、見えている文字を全部読む
    def parse_page_outline(html, url, whole: false)
      doc = Nokogiri::HTML(html)
      doc.css("script, style, noscript, nav, header, footer, aside, form").remove
      main = whole ? doc.at_css("body") : main_content(doc)
      return nil unless main

      headings = main.css("h2, h3").filter_map do |h|
        text = h.text.gsub(/\s+/, " ").strip
        next if text.blank? || text.length > 80
        next if text.match?(NON_CONTENT_HEADING)

        "#{h.name == "h2" ? "H2" : "  H3"} #{text}"
      end.first(40)
      return nil if headings.size < 2

      {
        url: url,
        title: doc.at_css("title")&.text.to_s.strip.truncate(80),
        chars: main.text.gsub(/\s+/, "").length,
        text: whole ? visible_text(main) : page_text(main),
        headings: headings
      }
    end

    # 関連記事のカードなども <article> で書かれているため、一番長いものを本文とみなす。短ければ main、body の順に広げる
    def main_content(doc)
      length = ->(node) { node.text.gsub(/\s+/, "").length }
      [doc.css("article").max_by(&length), doc.css("main").max_by(&length)].compact.find { |n| length.call(n) >= SeoArticleFlow::MIN_ARTICLE_CHARS } || doc.at_css("body")
    end

    def visible_text(main)
      main.xpath(".//text()").map { |t| t.text.gsub(/\s+/, " ").strip }.reject(&:empty?).join("\n").truncate(SeoArticleCompetition::MAX_PAGE_CHARS)
    end

    # 本文を、見出し・表の行・箇条書きの区切りが分かる形の文章にする
    def page_text(main)
      lines = main.css("h1, h2, h3, h4, p, li, tr, blockquote, dt, dd").filter_map do |node|
        next if node.name == "p" && node.ancestors("li, td, th, blockquote, dd").any?
        next if node.name == "li" && node.css("li").any?

        text = node.name == "tr" ? node.css("th, td").map { |c| c.text.gsub(/\s+/, " ").strip }.join(" | ") : node.text.gsub(/\s+/, " ").strip
        next if text.blank?

        case node.name
        when "h1", "h2", "h3", "h4" then "\n#{"#" * node.name[1].to_i} #{text}"
        when "li" then "- #{text}"
        else text
        end
      end
      text = lines.join("\n").strip
      text = main.text.gsub(/[ \t]+/, " ").gsub(/\s*\n\s*/, "\n").strip if text.length < main.text.gsub(/\s+/, "").length / 2
      text.truncate(SeoArticleCompetition::MAX_PAGE_CHARS)
    end

    def competitors_block(pages)
      return "（取得できませんでした）" if pages.blank?

      pages.map do |page|
        "#{page[:rank]}位: #{page[:title]}（本文 約#{page[:chars]}字）\n#{page[:headings].map { |h| "  #{h}" }.join("\n")}"
      end.join("\n\n")
    end

    def insights_block(insights)
      return "（登録なし）" if insights.blank?

      insights.map { |i| "#{i[:id]}: #{i[:text]}" }.join("\n")
    end

    def facts_block(facts)
      return "（なし。数値・統計・制度名は書かない）" if facts.blank?

      facts.map { |f| "#{f[:id]}: #{f[:fact]}（出典: #{f[:source_title]}#{"、#{f[:source_date]}公開・更新" if f[:source_date].present?}）#{"※必ず使う" if f[:required]}#{"※会社名は書かない" if f[:unnamed]}" }.join("\n")
    end

    def bullet(items)
      list = Array(items)
      list.empty? ? "- （なし）" : list.map { |i| "- #{i}" }.join("\n")
    end

    def host_of(url)
      URI.parse(url.to_s.strip).host.to_s.downcase.sub(/\Awww\./, "").presence
    rescue URI::InvalidURIError
      nil
    end

    def remember_error!(message)
      Thread.current[:seo_article_pipeline_error] = message.to_s.gsub(/sk-[A-Za-z0-9_\-]+/, "[REDACTED]")
    end
  end
end
