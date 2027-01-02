# frozen_string_literal: true

# 英語記事専用の指示文。
# 日本語の指示文に「英語で書く」を付け足す方式をやめ、調査・構成・執筆・採点・修正の
# すべてを最初から英語で指示する（日本語の記事の型や言い回しを英語記事に持ち込まないため）。
# SeoArticlePipeline の class << self に include して使う。日本語記事の処理は変えない。
module SeoArticlePipelineEnPrompts
  # 英語記事で使わない言い回し（翻訳調・AI調・保身の断り書き）
  EN_BANNED_PATTERNS = [
    "In this article", "This article will", "This guide will", "In conclusion", "In summary,",
    "It is important to note", "It is worth noting", "delve", "navigate the", "landscape",
    "the cited", "as cited", "not presented here", "described here as"
  ].freeze

  def today_en
    Time.current.strftime("%B %-d, %Y")
  end

  def facts_block_en(facts)
    return "(none — do not write any statistics, figures, rates, fees or named regulations)" if facts.blank?

    facts.map do |f|
      date = f[:source_date].present? ? ", published/updated #{f[:source_date]}" : ""
      must = f[:required] ? " [MUST USE]" : ""
      unnamed = f[:unnamed] ? " [DO NOT NAME THE COMPANY]" : ""
      "#{f[:id]}: #{f[:fact]} (Source: #{f[:source_title]}#{date})#{must}#{unnamed}"
    end.join("\n")
  end

  def insights_block_en(insights)
    return "(none)" if insights.blank?

    insights.map { |i| "#{i[:id]}: #{i[:text]}" }.join("\n")
  end

  def bullet_en(items)
    list = Array(items)
    list.empty? ? "- (none)" : list.map { |i| "- #{i}" }.join("\n")
  end

  def competitors_block_en(pages)
    return "(not available)" if pages.blank?

    pages.map do |page|
      "##{page[:rank]}: #{page[:title]} (about #{page[:chars]} characters)\n#{page[:headings].map { |h| "  #{h}" }.join("\n")}"
    end.join("\n\n")
  end

  def no_destination_rule_en
    "If the title and keyword do not name the country the reader imports into (\"from Japan\" names the origin, not the destination), " \
      "do not name any specific importing country's taxes, fees, bonds or programs (for example US rules). " \
      "Where rules differ by country, tell the reader to check with their own customs authority or broker."
  end

  def system_prompt_en(json)
    <<~SYSTEM
      You are a senior editor at a respected trade publication. You write for business readers who will act on what they read.
      You write the way an experienced, plain-spoken industry editor writes in English: direct, specific and readable. Never like a translated manual.
      You only state facts you are given. No padding, no sales copy, no invented stories.
      #{json ? "Return a single JSON object only." : "Return the article body in Markdown only."}
    SYSTEM
  end

  def evaluation_system_prompt_en
    "You are the editor-in-chief of a trade publication. You decide whether an English article is good enough to publish, judge it strictly, and return only the requested JSON."
  end

  # ----------------------------------------------------------
  # 1. 調査
  # ----------------------------------------------------------
  def research_prompt_en(column, genre, context)
    min_year = source_min_year(market_notes(genre, column), column.prompt)
    <<~PROMPT
      LANGUAGE: English. Write every value in English.

      You are the research editor for an English-language trade publication. Use web_search on English-language results (global), then return JSON only.

      Article title: #{column.title}
      Target keyword: #{target_keyword_for(column) || "(not set — choose it from the title)"}

      Industry:
      #{genre[:category]}
      #{context}

      Current situation known to the publisher (the article must reflect this; do not present options that conflict with it as normal or widely available):
      #{market_notes(genre, column).presence || "(none)"}

      Instructions for this article (prioritise the figures, comparisons and company facts requested here):
      #{research_instructions(column.prompt).presence || "(none)"}

      Steps:
      1. Choose the single search phrase readers actually use for this topic (the main keyword). Use the target keyword if one is given.
      2. Search it. Note the questions the top pages answer, the headings they share, and what they leave out or treat thinly.
      3. Collect #{min_year ? "8–14" : "5–10"} usable facts with source URLs (definitions, regulations, official figures, published fees, official procedures). For cost topics, always include concrete amounts.
         - Write each fact as one or two plain English sentences that include the number, the date and the conditions.
         - Name the issuing organisation in source_title, in English. Translate non-English page titles into English.
         - Prefer government bodies, official agencies, industry associations and primary data. Do not treat other companies' blog opinions as facts.
         - Say who a guideline applies to and whether it is law, a proposal or a recommendation, inside the fact itself.
         - Include the publication or update year when the page shows it. If a later change replaced the rule, record that too.
         - Never write anything you could not confirm on the page, and never present an old figure as current.
      #{min_year ? "   - Use sources published or updated in #{min_year} or later. Add \"#{Time.current.year}\" or \"latest\" to searches. Do not use earlier versions.\n" : ""}   - #{no_destination_rule_en}
      4. Use the exact URL of the page you opened.
      5. List up to 8 organic article pages (no ads, videos or social posts) ranking for the main keyword, in ranking order, in top_results.

      Output (JSON only):
      {
        "main_keyword": "search phrase",
        "related_keywords": ["related phrase"],
        "search_intent": "what the searcher wants to know and do next (1–2 sentences)",
        "reader_questions": ["specific reader question"],
        "competitor_patterns": ["content the top pages share"],
        "content_gaps": ["what the top pages miss or cover thinly"],
        "facts": [
          { "fact": "fact with numbers, year and conditions", "source_title": "page title — issuing organisation", "source_url": "https://...", "published_at": "YYYY-MM if shown, otherwise empty", "kind": "market / law / spec / general" }
        ],
        "top_results": [ { "title": "page title", "url": "https://..." } ]
      }
    PROMPT
  end

  # ----------------------------------------------------------
  # 2. 構成
  # ----------------------------------------------------------
  def brief_prompt_en(column, type, genre, context, research, insights = [])
    parent = column.respond_to?(:parent) ? column.parent : nil
    children = type == "pillar" ? Column.where(parent_id: column.id, article_type: "child").pluck(:title) : []
    siblings = parent ? Column.where(parent_id: parent.id).where.not(id: column.id).limit(25).pluck(:title) : []

    <<~PROMPT
      LANGUAGE: English. Every reader-facing string must be natural English with no Japanese characters.

      You are the editor planning an article that should rank for its search phrase and be genuinely useful to the reader. Using the research below, produce the article plan as JSON.

      Title (do not change): #{column.title}

      Article type: #{type == "pillar" ? "Pillar article — gives the reader the full picture of the topic and leaves the details to the child articles." : "Child article — answers one specific question in depth."}
      #{parent ? "Parent article: #{parent.title}" : ""}
      #{siblings.present? ? "Other articles under the same parent (do not overlap with them):\n#{siblings.map { |t| "- #{t}" }.join("\n")}" : ""}
      #{children.present? ? "Child articles (cover these only briefly; the detail lives there):\n#{children.map { |t| "- #{t}" }.join("\n")}" : ""}

      Target keyword: #{target_keyword_for(column) || research[:main_keyword] || "(choose from the title)"}

      Research:
      Search intent: #{research[:search_intent] || "(no research — infer from the title)"}
      Related phrases: #{Array(research[:related_keywords]).join(", ")}
      Reader questions:
      #{bullet_en(research[:reader_questions])}
      What the top pages share:
      #{bullet_en(research[:competitor_patterns])}
      What the top pages miss:
      #{bullet_en(research[:content_gaps])}
      Usable facts:
      #{facts_block_en(research[:facts])}

      Actual structure of the top-ranking pages:
      #{competitors_block_en(research[:competitors])}

      What the top three pages answer (the bar this article must beat — do not drop any item):
      #{requirements_block(research[:requirements])}

      Information only the publisher has (facts about the publisher's own service):
      #{insights_block_en(insights)}

      Industry:
      #{genre[:category]}
      #{context}

      Current situation known to the publisher (the plan must reflect this):
      #{research[:market_notes].presence || "(none)"}

      Extra instructions for this article:
      #{column.prompt.presence || "(none)"}

      Planning rules:
      - Put the answer the searcher wants first. Order the sections in the order a reader's questions actually come up.
      - Assign every item under "What the top three pages answer" to a section by ID in requirements, and plan each section so it answers its items more concretely than the top pages do.
      - Use as many H2 sections as the items need. Each answers a different question. Never plan two sections that make the same point in different words.
      - Use H3s only when a section has genuinely separate parts. Most sections need none, and none needs more than three. A section that can be answered in two or three paragraphs gets no H3s.
      - Write headings the way an English editor would: short, natural, title case, no keyword strings (write "Importing a Car from Japan to Kenya", never "import car from japan to kenya"). Include the keyword or a related phrase only where it reads naturally.
      - Cover what several top pages cover, and add at least one point none of them covers (list it in gaps).
      - Use the publisher's own information only where it genuinely helps the reader decide something. Assign it to at most one section. It must read as a short, factual mention, never as a sales pitch. Leave out prices unless the article is about the cost of sourcing or buying.
      - Do not plan any section that is only industry background or generic advice.
      - For each section, set example to one concrete thing the section will contain (a worked example, a comparison table, a short checklist, a decision rule, a sample message). Label anything that is not a real case as an example.
      - Every fact marked [MUST USE] must be assigned to a section.
      - Assign facts to the section they directly support. Do not spread one fact across several sections or pad sections with loosely related facts.
      - Do not plan sections around penalties, fines or legal threats unless the reader must act on them to complete the task in the title.
      - Today is #{today_en}. Do not describe anything that happened before today as a future event.
      - If the searcher wants a cost, rate, timeline or quantity, the first section must answer it with a number from the facts.
      - format is one of text / table / checklist / steps. Use table for comparisons, checklist for things to check, steps for procedures. Use at most one table and one checklist in the whole article.
      - Do not set a length. The article is as long as it takes to beat the top pages on every item, without padding or restating.
      - faq: 2–3 genuinely separate questions not answered in the body. Do not restate a section as a question.
      - description: 140–160 characters of natural English, with the main keyword near the start, saying concretely what the reader will learn.
      - slug: lowercase kebab-case, at least four words.
      - Output JSON only.

      Output:
      {
        "keyword": "main keyword",
        "related_keywords": ["related phrase"],
        "search_intent": "search intent",
        "reader": "who the reader is, their situation and their problem",
        "takeaway": "what the reader can do after reading",
        "answer": "the answer to the title's question (two sentences max)",
        "description": "meta description",
        "slug": "english-kebab-case-slug",
        "outline": [
          { "h2": "Heading", "h3": [], "answers": "the question this section answers", "requirements": ["C1"], "facts": ["F1"], "insights": [], "format": "text", "example": "concrete item to include" }
        ],
        "gaps": ["point the top pages miss that this article covers"],
        "faq": [ { "q": "question", "a": "key point of the answer" } ]
      }
    PROMPT
  end

  # ----------------------------------------------------------
  # 3. 執筆
  # ----------------------------------------------------------
  def writing_prompt_en(column, type, brief, research, insights = [], related = [])
    requirements_by_id = Array(research[:requirements]).index_by { |r| r[:id] }
    facts_by_id = research[:facts].index_by { |f| f[:id] }
    insights_by_id = insights.index_by { |i| i[:id] }

    outline_text = brief["outline"].map.with_index(1) do |h, i|
      fact_lines = Array(h["facts"]).filter_map { |id| facts_by_id[id.to_s] }.map { |f| "   Fact #{f[:id]}: #{f[:fact]}" }
      h3_lines = Array(h["h3"]).map { |t| "   ### #{t.to_s.strip}" }
      [
        "Section #{i}",
        "   ## #{h["h2"]}",
        *h3_lines,
        "   Answers: #{h["answers"]}",
        "   Format: #{h["format"].presence || "text"}",
        ("   Include: #{h["example"]}" if h["example"].present?),
        *Array(h["requirements"]).filter_map { |id| requirements_by_id[id.to_s] }.map { |r| "   Must answer #{r[:id]}: #{r[:question]}#{" (level the top pages reach: #{r[:level].presence || r[:best]}. Answer more concretely than this.)" if (r[:level].presence || r[:best]).present?}" },
        *Array(h["wins"]).select { |w| w.is_a?(Hash) && w["text"].present? && SeoArticlePipeline.wrong_calculations_en(w["text"]).empty? }.map { |w| "   Answer that beats the top pages (include its formula, figures and wording in full) #{w["id"]}: #{w["text"]}" },
        *fact_lines,
        *Array(h["insights"]).filter_map { |id| insights_by_id[id.to_s] }.map { |ins| "   Publisher information #{ins[:id]}: #{ins[:text]}" }
      ].compact.join("\n")
    end.join("\n")

    faq_text = Array(brief["faq"]).map { |f| "- #{f["q"]} (key point: #{f["a"]})" }.join("\n")

    <<~PROMPT
      LANGUAGE: English. Write the whole article in natural English. No Japanese characters anywhere.

      Write the article body in Markdown, following the plan.

      Title: #{column.title}
      Main keyword: #{brief["keyword"]}
      Related phrases: #{Array(brief["related_keywords"]).join(", ")}
      Search intent: #{brief["search_intent"]}
      Reader: #{brief["reader"]}
      After reading, the reader can: #{brief["takeaway"]}
      Answer: #{brief["answer"]}

      Plan:
      #{outline_text}

      FAQ questions:
      #{faq_text.presence || "- two questions the body does not answer"}

      Usable facts (verified; do not write any other figure, rate, amount, year, statistic or regulation name):
      #{facts_block_en(research[:facts])}

      Publisher information (facts; use only where the plan assigns it):
      #{insights_block_en(insights)}

      Points the top pages miss that this article covers:
      #{bullet_en(brief["gaps"])}

      Related articles (for avoiding overlap only; do not squeeze their titles into sentences or write links):
      #{related.present? ? related.first(12).map { |r| "- #{r[:title]}" }.join("\n") : "- none"}

      Extra instructions for this article:
      #{column.prompt.presence || "(none)"}

      Current situation known to the publisher (the article must reflect this; where an official page says otherwise, say the option is now limited):
      #{research[:market_notes].presence || "(none)"}

      How to write (follow strictly):

      Voice and readability
      - Write like an experienced editor talking to a business reader: plain, confident, specific. Address the reader as "you".
      - Use clear international English with consistent American spelling.
      - Vary sentence length and sentence openings. Do not start two consecutive sentences, or more than two items in a list, with the same word.
      - Write checklist items as short, concrete things to check, not as a row of commands that all begin with the same verb (never a list of "Confirm whether...").
      - Paragraphs are one to four sentences and vary in length. Sections vary in length too; do not give every section the same shape.
      - Explain a technical term briefly the first time it appears.
      - Do not use: "In this article", "This guide will", "It is important to note", "In conclusion", "delve", "navigate", "landscape", "crucial", "Furthermore", "Moreover". Do not end paragraphs with vague lines such as "This is essential for success."

      Structure
      - There is no length target or limit. Answer every "Must answer" question in the plan as concretely as a reader needs to act on it, and never drop a question to save space. Do not pad with restatements, background or generic advice.
      - Never write question IDs such as Q1. Do not copy wording from the top pages; write in your own words.
      - Write only what the reader needs. Never write what could not be found, the limits of public information, why something cannot be compared, or how the article was made.
      - Use each amount and each company example in the one section it is assigned to. Do not repeat it in another section.
      - In calculations, use × and ÷ and write the result after "=" (for example: [amount from a fact] × [number of units] = [result]). Label assumed figures with "assume".
      - Opening (no heading): 60–90 words. Answer the title in the first two sentences, then say in one sentence what the reader will be able to do.
      - If the title is a question, the first sentence answers it directly.
      - Use the plan's "## " and "### " headings exactly, one per line, followed by a blank line. Do not add headings, an H1 or a table of contents.
      - Open each section with its answer, then give the reasons, example, steps or decision rule.
      - Never repeat the opening sentence of a section at the start of its first H3, and never restate a point another section has already made. Refer back briefly instead.
      - Write each list (parts, documents, checks) and each request template once. If a later section needs it, refer back ("the areas listed above") instead of listing it again.
      - Each H3 needs at least one full paragraph of real content. Do not create an H3 for one or two sentences.
      - Table sections get one Markdown table (with a |---| row under the header) plus a sentence before and after it. Do not explain each table row again in the text. Checklist sections use "- [ ] ". Steps sections use a numbered list.
      - Use at most one table in the whole article, and only in the section whose format is table.
      - Each section must contain the concrete item listed under "Include". Mark samples and illustrations as examples; never present them as real cases.
      - End the body by telling the reader the first concrete step to take.

      Facts and sources
      - Put the fact ID at the end of any sentence that uses that fact, like [F1]. Use each ID only once per paragraph. Never write a number that has no fact ID.
      - Attribute naturally inside the sentence, the way a journalist would: "Tanzania's Excise Act sets an extra 15% duty on cars more than eight years old [F2]." Never write "the cited Act", "the cited proposal", "as cited", "not presented here as" or similar disclaimers.
      - Where a fact is a proposal rather than law, say so once, in plain words ("a proposal in the 2026 Finance Bill would raise this to 20%"). Do not repeat the caveat.
      - For facts marked [DO NOT NAME THE COMPANY], never write the company or service name. Describe the offer by its terms and price instead ("one provider charges [amount from the fact] for [service], including ..."). When there are several, set them side by side to show the range. Keep the fact ID.
      - Other figures from companies, blogs or research firms are attributed to their publisher, not stated as general fact.
      - If a fact covers something broader than the article topic, say what it covers.
      - Use one qualifier per claim at most. Where a fact is missing, say what the outcome depends on and what the reader should do to find out, once, instead of hedging every sentence.
      - Use every fact marked [MUST USE] with its exact figures and dates (do not write the marker itself).
      - Today is #{today_en}. Do not describe past events as upcoming.
      - Do not invent anecdotes, case studies, surveys, quotes or expert comments.
      - State an official position (required, recommended, allowed, banned) only if a fact says so. Do not turn a recommendation into a requirement.
      - Mention penalties, fines or legal consequences only if a fact states them and the reader must act on them to complete the task in the title, and then only once, briefly.
      - Do not use absolute claims such as "always", "guaranteed", "the only way".
      - #{no_destination_rule_en}

      Publisher information
      - Use publisher information only in the section the plan assigns it to, with the service name as the subject (for example "On #{service_label(column)}, ..."). State what it does, what it costs and when it does not fit, once, as facts. Do not mention the service anywhere else.
      - No marketing language and no calls to contact or sign up; the site shows its own.
      - Do not exaggerate or change publisher information, and do not invent results or claims about the publisher.

      FAQ and summary
      - After the planned sections, write "## Frequently Asked Questions" with 2–3 questions, each as "### Question", answered in two or three sentences. Only questions the body does not already answer.
      - Finish with "## Summary" in 80 words or fewer. Up to three bullet points are fine.

      Output the article body only (no preamble, no explanation, no code fences).
    PROMPT
  end

  # ----------------------------------------------------------
  # 4. 採点
  # ----------------------------------------------------------
  def strict_evaluation_prompt_en(column, body, brief, insights, sources = "")
    <<~PROMPT
      Review the English article below as the editor-in-chief and list every problem that must be fixed before publication. Do not give a score; it is calculated from the problems.
      Do not report matters of taste or "could be even better" suggestions. Do not report the same problem twice in different words.

      Problem types (type):
      - factual: a statement that contradicts the sources, a claim not supported by them, a recommendation written as a requirement, or a wrong source number
      - fabrication: results, achievements or cases about the publisher that are not in the publisher information
      - keyword_list: strings of search phrases, or phrases glued together unnaturally
      - keyword_missing: the main keyword or the core words of the title do not appear naturally in the opening, headings or body
      - intent: the opening does not answer the title, or the content does not match the search intent
      - off_topic: paragraphs or sections only loosely related to the topic
      - faq_repeat: an FAQ that just restates the body (list each one)
      - repetition: the same content written twice, including a section's opening sentence repeated at the start of its H3, or a table explained again row by row (list each one)
      - garbled: a paragraph that does not match its heading, or a sentence that makes no sense
      - abstract: vague lines ("this is essential") that leave the reader not knowing what to do
      - first_hand_unlinked: publisher information dumped in one place without connecting it to the reader's decision
      - first_hand_missing: publisher information that the plan relied on is barely used
      - generic: the whole article is generic, with no decision rules, specific examples or distinct point of view
      - unnatural: English that a native-speaking editor would not write — translated-sounding phrasing, stiff or bureaucratic wording, the same sentence opening or list verb repeated (for example a list where every item starts with "Confirm"), or disclaimers such as "the cited Act" or "not presented here as" (quote each instance)
      - over_hedging: so many qualifiers and caveats that the reader cannot tell what to do
      - promotion: the publisher's service mentioned in more than one place, its price or plan repeated, or sales-style wording in the body
      - fragmented: H3 subsections with only one or two sentences, or headings created for trivial points

      Article
      Title: #{column.title}
      Main keyword: #{target_keyword_for(column) || brief["keyword"]}

      Current situation known to the publisher (report contradictions, or options presented as normal when they are now limited, as factual):
      #{brief["market_notes"].presence || "(none)"}

      Source contents by citation number (treat these as verified; do not report them as unsupported):
      #{sources.presence || "(none)"}

      Publisher information (treat as fact; not fabrication):
      #{insights_block_en(insights)}

      Full article:
      #{body.to_s.sub(/\{::options[^}]*\}\s*\z/, "").truncate(120_000)}

      Output (JSON only). Write "fix" and "feedback" in Japanese so the publisher can read them; keep "quote" exactly as it appears in the article:
      {
        "problems": [ { "type": "one of the types above", "quote": "short quote from the article", "fix": "how to fix it (one sentence, in Japanese)" } ],
        "feedback": "2–3 sentence overall assessment in Japanese"
      }
    PROMPT
  end

  # ----------------------------------------------------------
  # 5. 指摘箇所の修正・書き直し
  # ----------------------------------------------------------
  def patch_prompt_en(issues, axes, research, insights, numbered, factual_only)
    <<~PROMPT
      LANGUAGE: English. The article and every edit must be natural English.

      Fix only the paragraphs affected by the review comments below. Do not rewrite the whole article.
      Each paragraph is marked <<number>>.

      Review comments:
      #{issues.map { |i| "- #{i}" }.join("\n")}
      #{axes.map { |k, a| "- #{k}: #{a[:note]}" }.join("\n")}

      Facts you may use (no other figures, official positions or results):
      #{facts_block_en(research[:facts])}

      Publisher information (use as is):
      #{insights_block_en(insights)}

      How to fix:
      - Put the paragraph number in block and the full corrected paragraph in after. Do not change heading lines (## / ###).
      - To delete a paragraph, set after to an empty string (when deleting an FAQ, delete both the question heading paragraph and the answer paragraph).
      - Unsupported claims (penalties, requirements, bans) are softened to what the facts support, or removed.
      - Replace vague lines with concrete steps, conditions or examples. Do not put result-like numbers in examples.
      - Rewrite unnatural English the way a native-speaking editor would: vary sentence openings and list wording, remove disclaimers such as "the cited", cut stacked qualifiers.
      - Keep fact IDs such as [F1]. Never write publisher IDs (I1 etc.). Keep tables and lists in their format.
      - Edit at most 8 paragraphs. Do not output paragraphs that need no change.
      - Do not add headings or FAQ questions. Do not move content into other paragraphs (especially the opening, which you change only if a comment targets it).
      - Do not add new statements about what the publisher did, beyond the publisher information.
      #{factual_only ? "- This pass fixes only factual errors and wrong source numbers. Rewrite only the flagged sentence; keep every other sentence, list item and table row. Do not delete paragraphs (after must not be empty)." : ""}

      Output (JSON only):
      { "edits": [ { "block": 12, "after": "full corrected paragraph" } ] }

      Article:
      #{numbered}
    PROMPT
  end

  def rewrite_prompt_en(evaluation, notes, issues, writing_prompt_text, raw)
    <<~PROMPT
      LANGUAGE: English.

      The article below scored #{evaluation[:overall_score]} in review. Rewrite the whole article to fix the review comments.

      Review:
      #{notes}
      Overall: #{evaluation.dig(:metrics, :feedback)}

      Must fix:
      #{issues.any? ? issues.map { |i| "- #{i}" }.join("\n") : "- (no specific comments)"}

      How to rewrite:
      - Focus on the lowest-scoring areas.
      - Keep the heading structure broadly the same. Keep fact IDs such as [F1].
      - Do not add figures or cases that are not in the facts.
      - Follow every rule in the original writing instructions below.
      - Output the rewritten article body only.

      Original writing instructions:
      #{writing_prompt_text}

      Article to rewrite:
      #{raw}
    PROMPT
  end
end
