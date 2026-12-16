# frozen_string_literal: true

require "set"

# 記事ごとに「狙う検索語句」を1つ決める。
#   材料: ジャンル設定の「キーワード」欄（そのジャンルで狙う語句）と、Search Console の実績（その記事で実際に表示された語句）
#   1. その記事で一番表示されている検索語句（50位以内で、タイトルと関係する語句か、狙う語句を含む語句）
#   2. 1が無ければ、狙う語句の中からタイトルに合うもの（2語以上の具体的な語句だけ。同じジャンルで他の記事が使っている語句は使わない）
#   3. それも無ければ、キーワード欄の語句、無ければ調査の段階で決める
module ColumnKeywordSelector
  POSITION_LIMIT = 50.0

  module_function

  # 決めた語句を保存して返す（{ keyword:, source: } / 決められなければ nil）
  def assign!(column, taken = nil)
    return nil unless own_site?(column)
    # 手動で決めた語句（新規作成時など）は自動で変えない
    return nil if column.try(:target_keyword_source) == "manual" && column.target_keyword.present?

    choice = choose(column, taken)
    # ルールで決まらない記事は、前回の生成時に調査で決めた語句をそのまま使う
    return nil if choice.nil? && column.try(:target_keyword_source) == "research"

    attrs = { target_keyword: choice&.dig(:keyword), target_keyword_source: choice&.dig(:source) }
    column.update_columns(attrs) if column.persisted? && column.has_attribute?(:target_keyword)
    choice
  end

  # 親記事 → 古い記事の順に決め、ルール2の語句が同じジャンルの記事どうしで重ならないようにする
  def assign_all!(scope = Column.all)
    taken = Hash.new { |h, k| h[k] = Set.new }
    columns = scope.where(client_id: nil).order(Arel.sql("CASE WHEN article_type = 'pillar' THEN 0 ELSE 1 END"), :id).to_a
    columns.count do |column|
      choice = assign!(column, taken)
      taken[column.genre.to_s] << normalize(choice[:keyword]) if choice && choice[:source] == "genre"
      choice.present?
    end
  end

  # Search Console連携とキーワード選定は運営者（管理者）自身のサイトの記事だけに使う。
  # 企業ユーザー（client_id がある記事）の記事・設定には一切触れない
  def own_site?(column)
    column.try(:client_id).nil?
  end

  def choose(column, taken = nil)
    return nil unless own_site?(column)

    targets = target_keywords(column)
    stats = query_stats(column)

    best = stats.select { |s| s[:position] <= POSITION_LIMIT && (title_related?(s[:query], column.title) || targets.any? { |t| contains?(s[:query], t) }) }
                .max_by { |s| [s[:impressions], -s[:position]] }
    return { keyword: best[:query], source: "search_console" } if best

    if targets.any?

      # 「防犯カメラ」のような1語の語句は大まかすぎて多くの記事に当てはまるため使わない
      title = normalize(column.title)
      used = taken ? taken[column.genre.to_s] : Set.new
      fit = targets.select { |t| words(t).size >= 2 && words(t).all? { |w| title.include?(w) } }
                   .reject { |t| used.include?(normalize(t)) }
                   .max_by { |t| words(t).join.length }
      return { keyword: fit, source: "genre" } if fit
    end

    fallback = SeoArticlePipeline.primary_keyword(column.keyword)
    fallback ? { keyword: fallback, source: "keyword_field" } : nil
  end

  # ジャンル設定の「キーワード」欄
  def target_keywords(column)
    record = GenreRegistry.service_genre_record_for(column.genre, client: column.client)
    Array(record&.keywords).map { |k| k.to_s.strip }.reject(&:blank?).uniq
  rescue StandardError
    []
  end

  # この記事のURL（統合して301転送している旧URLを含む）で表示された語句ごとの実績
  def query_stats(column)
    return [] unless defined?(SearchConsoleMetric) && SearchConsoleMetric.table_exists?

    rows = metrics_scope(column).to_a
    rows.group_by { |r| r.query.to_s }.map do |query, list|
      impressions = list.sum(&:impressions)
      position = impressions.positive? ? list.sum { |r| r.position * r.impressions } / impressions : list.sum(&:position) / list.size
      { query: query, impressions: impressions, clicks: list.sum(&:clicks), position: position.round(1) }
    end.sort_by { |s| -s[:impressions] }
  end

  # その記事の実績（ジャンルに登録したサイトのドメインに限る。ドメイン未登録のジャンルはスラッグだけで照合）
  def metrics_scope(column)
    scope = SearchConsoleMetric.where(slug: slugs_for(column))
    hosts = hosts_for(column)
    hosts.any? ? scope.where(host: hosts) : scope
  end

  # ジャンル設定の「表示するドメイン」
  def hosts_for(column)
    record = GenreRegistry.service_genre_record_for(column.genre, client: column.client)
    hosts = Array(record&.try(:hosts))
    hosts = Array(GenreRegistry.genre_entry(column.genre, client: column.client)&.dig(:host)) if hosts.empty?
    hosts.filter_map { |h| SearchConsoleImporter.normalize_host(h.to_s.sub(%r{\Ahttps?://}, "").split("/").first) }.uniq
  rescue StandardError
    []
  end

  def slugs_for(column)
    own = [column.code, column.try(:public_code)].compact.map(&:to_s).reject(&:blank?).uniq
    retired = ColumnRedirects.map.select { |_old, target| own.include?(target) }.keys
    own + retired
  end

  # 一覧に出す数値（狙う語句の順位・表示回数、記事全体の表示回数）
  def summary(column)
    stats = query_stats(column)
    target = column.try(:target_keyword).to_s
    row = stats.find { |s| normalize(s[:query]) == normalize(target) } if target.present?
    { position: row&.dig(:position), impressions: row&.dig(:impressions), total_impressions: stats.sum { |s| s[:impressions] } }
  end

  # 同じ語句を狙っている他の記事（同じジャンル）
  def competing_columns(column, scope = Column.all)
    target = normalize(column.try(:target_keyword))
    return [] if target.blank?

    scope.where(genre: column.genre).where.not(id: column.id).where.not(published_at: nil).where.not(target_keyword: [nil, ""])
         .select { |c| normalize(c.target_keyword) == target }
  end

  # 検索語句の語の半分を超える数がタイトルに含まれる（例:「ai 記事 上位表示 されない」と「AI記事が上位表示されない原因と対策」）
  def title_related?(query, title)
    list = words(query)
    return false if list.empty?

    t = normalize(title)
    list.count { |w| t.include?(w) } * 2 > list.size
  end

  def contains?(query, target)
    q = normalize(query)
    words(target).all? { |w| q.include?(w) }
  end

  def words(text)
    text.to_s.unicode_normalize(:nfkc).downcase.split(/[[:space:]、,，]+/).reject(&:blank?)
  end

  def normalize(text)
    text.to_s.unicode_normalize(:nfkc).downcase.gsub(/[[:space:]]+/, "")
  end
end
