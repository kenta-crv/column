# frozen_string_literal: true

require "nokogiri"

# 記事本文（HTML）の中で、関連記事（親・子・同じ親の記事）のキーワードが出てくる箇所に
# その記事へのリンクを付ける。保存済みの本文は変えず、表示のたびに公開済みの記事だけへリンクする。
class ColumnInternalLinker
  MAX_LINKS = 5
  MIN_PHRASE_LENGTH = 5

  # targets: [[column, path], ...]（優先順）
  def self.apply(html, targets, language: "ja")
    return html if html.blank? || targets.blank?

    fragment = Nokogiri::HTML::DocumentFragment.parse(html)
    linked = 0
    used_phrases = []

    targets.each do |target, path|
      break if linked >= MAX_LINKS
      next if path.blank? || path == "#"

      phrases = phrases_for(target, language) - used_phrases
      next if phrases.empty?

      node = text_nodes(fragment).find { |tn| phrases.any? { |ph| tn.content.include?(ph) } }
      next unless node

      phrase = phrases.select { |ph| node.content.include?(ph) }.max_by(&:length)
      link_phrase!(node, phrase, path)
      used_phrases << phrase
      linked += 1
    end

    fragment.to_html
  rescue StandardError => e
    Rails.logger.warn("[ColumnInternalLinker] skipped: #{e.class}: #{e.message}")
    html
  end

  # 本文の段落と箇条書きの文字だけが対象（見出し・表・既存リンク・参考資料は除く）
  def self.text_nodes(fragment)
    fragment.xpath(".//p//text() | .//li//text()").reject do |tn|
      tn.ancestors.any? { |a| %w[a h1 h2 h3 h4 table code pre].include?(a.name) } ||
        tn.ancestors("ol").any? { |ol| ol.previous_element&.text.to_s.match?(/\A(参考資料|References)\z/) }
    end
  end

  def self.phrases_for(target, language)
    list = []
    keyword = target.keyword.to_s.strip
    if keyword.present?
      if language.to_s == "en"
        list << keyword
      else
        parts = keyword.split(/[[:space:]、,，]+/).reject(&:empty?)
        # 4語以上はタグの羅列なので、先頭2語だけをリンクの語句にする
        parts = parts.first(2) if parts.size > 3
        list << (parts.size > 1 ? parts.first + "の" + parts.drop(1).join : parts.first.to_s)
        list << parts.join
      end
    end
    head = target.title.to_s.split(/[｜|:：]/).first.to_s.strip
    list << head if head.length.between?(MIN_PHRASE_LENGTH, 24)
    list.map(&:strip).uniq.select { |ph| ph.length >= MIN_PHRASE_LENGTH }
  end

  def self.link_phrase!(node, phrase, path)
    before, after = node.content.split(phrase, 2)
    doc = node.document
    anchor = Nokogiri::XML::Node.new("a", doc)
    anchor["href"] = path
    anchor["class"] = "column-inline-link"
    anchor.content = phrase
    node.add_previous_sibling(Nokogiri::XML::Text.new(before.to_s, doc))
    node.add_previous_sibling(anchor)
    node.content = after.to_s
  end
end
