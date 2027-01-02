class Column < ApplicationRecord
  DEFAULT_STOCK_IMAGE = "hero-bg.webp"

  mount_uploader :file, ImagesUploader
  belongs_to :client, optional: true
  belongs_to :parent, class_name: "Column", optional: true
  has_many :children, class_name: "Column", foreign_key: :parent_id
  before_validation :normalize_language_value
  before_validation :normalize_generation_mode_for_language
  before_validation :normalize_blank_code
  
  scope :pillars, -> { where(article_type: "pillar") }
  scope :clusters, -> { where(article_type: "cluster") }
  scope :without_image_file, -> { where("file IS NULL OR file = ''") }
  # Flux 保存名（column_<id>_<16hex>.ext）以外は未生成扱い。ストック画像も含める。
  scope :without_generated_image, -> { where(without_generated_image_sql) }
  scope :with_article_type_filter, ->(article_type) {
    case article_type.to_s
    when "pillar"
      where(article_type: "pillar")
    when "child"
      where(article_type: %w[child cluster])
    when ""
      all
    else
      where(article_type: article_type)
    end
  }

  def self.reconcile_broken_image_file_refs!(scope)
    scope.where.not(file: [nil, ""]).find_each do |column|
      next if column.image_file_stored?
      next if column.repair_image_filename_from_disk!

      Rails.logger.warn "[Column #{column.id}] clearing broken image file reference"
      column.update_column(:file, nil)
    end
  end

  def image_file_stored?
    return false if self[:file].blank?

    path = file.path
    path.present? && File.exist?(path)
  rescue StandardError
    false
  end

  # uploads 上の実ファイルと DB の file 名がズレている場合に修復する（webp↔jpg 等）
  def repair_image_filename_from_disk!
    dir = Rails.root.join("public", "uploads", "column", "file", id.to_s)
    return false unless dir.directory?

    files = dir.children.select { |p| p.file? && p.extname.to_s.match?(/\A\.(webp|jpe?g|png|gif)\z/i) }
    return false if files.empty?

    current = self[:file].to_s
    return true if current.present? && dir.join(current).file?

    preferred_base = current.present? ? File.basename(current, ".*") : nil
    chosen =
      files.find { |f| preferred_base.present? && f.basename(".*").to_s == preferred_base && f.extname.downcase == ".webp" } ||
      files.find { |f| preferred_base.present? && f.basename(".*").to_s == preferred_base } ||
      files.find { |f| f.extname.downcase == ".webp" } ||
      files.max_by(&:mtime)

    return false if chosen.blank?

    update_column(:file, chosen.basename.to_s)
    true
  rescue StandardError => e
    Rails.logger.warn "[Column #{id}] repair_image_filename_from_disk! failed: #{e.message}"
    false
  end
  # 一覧・COUNT では body を LIKE しない（全文スキャンになる）。
  # 生成失敗は status / generation_status で判定する（ジョブが両方を更新する）。
  GENERATION_FAILURE_STATUS_SQL = "(status = 'error' OR generation_status = 'failed')".freeze
  GENERATION_FAILURE_BODY_SQL = GENERATION_FAILURE_STATUS_SQL

  def self.blank_or_failed_body_sql
    <<~SQL.squish
      body IS NULL
      OR octet_length(body) = 0
      OR CASE WHEN octet_length(body) < 32 THEN length(trim(body)) = 0 ELSE FALSE END
      OR #{GENERATION_FAILURE_STATUS_SQL}
    SQL
  end

  def self.has_article_body_sql
    <<~SQL.squish
      body IS NOT NULL
      AND octet_length(body) > 0
      AND CASE WHEN octet_length(body) >= 32 THEN TRUE ELSE length(trim(body)) > 0 END
    SQL
  end

  def self.without_generated_image_sql
    # LIKE の _ は1文字ワイルドカード。ESCAPE '\' は PostgreSQL で壊れうるため使わない。
    <<~SQL.squish
      file IS NULL OR file = '' OR substr(file, 1, 7) <> 'column_'
    SQL
  end

  def self.usable_body_sql
    <<~SQL.squish
      #{has_article_body_sql}
      AND NOT (#{GENERATION_FAILURE_STATUS_SQL})
    SQL
  end

  scope :without_generated_body, -> { where(blank_or_failed_body_sql) }
  scope :with_generated_body, -> { where(usable_body_sql) }
  # ダッシュボード「下書き」: 使える本文がない記事（公開フラグは見ない。本文削除直後を拾う）
  scope :drafts, -> { without_generated_body }
  scope :published, -> { where.not(published_at: nil) }
  scope :publicly_listed, -> {
    published.merge(with_generated_body).where.not(status: "error")
  }
  scope :pending_review, -> { with_generated_body.where(published_at: nil) }
  # 画像一括生成・サイドバーバッジ用。本文がある記事のうち、Flux画像がないもの。
  # 公開済み・失敗ステータス・ストック画像・壊れた参照も含める。本文なし下書きは含めない。
  scope :pending_review_missing_image, -> {
    where(has_article_body_sql).merge(without_generated_image)
  }

  # 一覧用: body 全文を転送せず、有無フラグだけ付与する
  LIST_SELECT_COLUMNS = %w[
    id title description file code genre sub_genre article_type parent_id
    published_at created_at updated_at content_updated_at quality_score evaluation_metrics
    generation_mode generation_status status client_id keyword language
  ].freeze

  scope :with_list_attributes, -> {
    quoted = LIST_SELECT_COLUMNS.map { |column| "#{table_name}.#{column}" }
    select(
      *(quoted + [
        Arel.sql(
          "CASE WHEN #{blank_or_failed_body_sql} THEN FALSE ELSE TRUE END AS body_present"
        )
      ])
    )
  }

  ALREADY_GENERATED_NOTICE = "すでに記事が作成されています。再実行する場合、記事本文を削除してください".freeze

  # 公開UIで選べる生成スタイル（note/qiita/zenn は社内転用向け・コンソール等で設定）
  PUBLIC_GENERATION_MODES = %w[default comparison recommendation].freeze
  ALL_GENERATION_MODES = %w[default comparison recommendation note qiita zenn].freeze
  INTERNAL_GENERATION_MODES = %w[note qiita zenn].freeze
  LANGUAGES = %w[ja en hiragana ko zh-TW].freeze
  SELECTABLE_LANGUAGES = %w[ja en ko zh-TW].freeze
  DEFAULT_LANGUAGE = "ja"

  scope :for_language, ->(lang) { where(language: normalize_language(lang)) }
  scope :for_ui_locale, ->(locale = I18n.locale) { for_language(locale) }

  def self.normalize_generation_mode(mode)
    value = mode.to_s
    ALL_GENERATION_MODES.include?(value) ? value : "default"
  end

  def self.normalize_generation_mode_for(mode, language: nil)
    normalized = normalize_generation_mode(mode)
    return "default" if english_language?(language) && INTERNAL_GENERATION_MODES.include?(normalized)
    # 韓国語・繁体字は通常の生成（SeoArticlePipeline）だけに対応している（比較・自社宣伝などの生成は日本語と英語の指示しか無い）
    return "default" if %w[ko zh-TW].include?(normalize_language(language))

    normalized
  end

  def self.normalize_language(value)
    language = value.to_s
    LANGUAGES.include?(language) ? language : DEFAULT_LANGUAGE
  end

  def self.normalize_selectable_language(value)
    language = value.to_s
    SELECTABLE_LANGUAGES.include?(language) ? language : DEFAULT_LANGUAGE
  end

  def self.language_for_save(value, record)
    language = normalize_language(value)
    return language unless language == "hiragana"
    return "hiragana" if record&.persisted? && record.attribute_in_database(:language).to_s == "hiragana"

    DEFAULT_LANGUAGE
  end

  def self.english_language?(value)
    normalize_language(value) == "en"
  end

  def self.hiragana_language?(value)
    normalize_language(value) == "hiragana"
  end

  def english_article?
    self.class.english_language?(language_value)
  end

  def hiragana_article?
    self.class.hiragana_language?(language_value)
  end

  def assign_stock_image_if_missing!
    assign_random_file
  end

  def self.attributes_for_child_generation(parent)
    parent_language = parent&.has_attribute?(:language) ? parent[:language] : nil
    {
      generation_mode: normalize_generation_mode_for(parent&.generation_mode, language: parent_language),
      prompt: parent&.prompt,
      language: normalize_language(parent_language)
    }
  end

  def generated_body?
    if has_attribute?(:body_present)
      ActiveModel::Type::Boolean.new.cast(self[:body_present])
    elsif has_attribute?(:body)
      body.to_s.strip.present? && !GptGenerationLocale.failed_output?(body)
    else
      self.class.where(id: id).merge(self.class.with_generated_body).exists?
    end
  end

  # 本文生成が完了したら公開可能。publish! で一般公開される。
  def published?
    published_at.present?
  end

  def publicly_visible?
    generated_body? && published?
  end

  def publish!
    return false unless generated_body?
    return true if published?

    update!(published_at: Time.current)
  end

  def unpublish!
    update!(published_at: nil)
  end

  def pillar?
    article_type == "pillar"
  end

  def cluster?
    article_type == "cluster"
  end

  def child?
    %w[child cluster].include?(article_type)
  end

  def cluster_full?
    return false unless pillar?
    return false if cluster_limit.blank?
    children.count >= cluster_limit
  end

  extend FriendlyId
  friendly_id :code, use: :slugged, slug_column: :code

  validate :within_client_plan_limits, on: :create
  validate :within_client_plan_limits_on_update, on: :update
  after_create :record_client_article_creation!

  WEBHOOK_RELEVANT_ATTRIBUTES = %w[title body description genre sub_genre code keyword status article_type].freeze
  # 見出しは本文（Markdown）の中にある。品質採点や生成状態の保存では動かさない。
  CONTENT_TIMESTAMP_ATTRIBUTES = %w[title body].freeze
  before_save :stamp_content_updated_at

  after_commit :notify_webhook_on_create, on: :create
  after_commit :notify_webhook_on_update, on: :update
  after_commit :notify_webhook_on_destroy, on: :destroy

  UUID_LIKE_CODE = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
  TRAILING_UUID_CODE = /-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
  FALLBACK_ARTICLE_CODE = /\Aarticle-\d+\z/i
  # 連番スラッグは内容が伝わらないため、公開URLだけ内容が分かる語に差し替える。
  # 保存済みの code は旧URLのまま残し、旧URLは canonical へ 301 する。
  DESCRIPTIVE_PUBLIC_CODES = {
    "ai-interview-operations-2" => "ai-interview-rollout-schedule",
    "ai-interview-operations-3" => "ai-interview-selection-criteria-rules"
  }.freeze
  JA_SEO_TERMS = {
    "自動販売機" => "vending-machine",
    "自販機" => "vending-machine",
    "軽貨物" => "light-cargo",
    "配送" => "delivery",
    "物流" => "logistics",
    "害虫駆除" => "pest-control",
    "害虫" => "pest",
    "駆除" => "extermination",
    "シロアリ" => "termite",
    "面接" => "interview",
    "採用" => "hiring",
    "求職" => "candidate",
    "営業代行" => "sales-outsourcing",
    "テレアポ" => "telemarketing",
    "問い合わせフォーム" => "inquiry-form",
    "清掃" => "cleaning",
    "オフィス" => "office",
    "設置" => "installation",
    "費用" => "cost",
    "電気代" => "electricity-cost",
    "メーカー" => "manufacturer",
    "契約" => "contract",
    "運用" => "operations",
    "故障" => "failure",
    "メンテナンス" => "maintenance",
    "ロケーション" => "location",
    "サイズ" => "size",
    "比較" => "comparison",
    "ガイド" => "guide",
    "完全解説" => "complete-guide",
    "失敗" => "failure-cases",
    "成功" => "success",
    "中小企業" => "sme",
    "コスト削減" => "cost-reduction",
    "効率化" => "efficiency",
    "BtoB" => "btob",
    "空き家" => "vacant-house",
    "外国人" => "foreign",
    "ドライバー" => "driver",
    "飲食店" => "restaurant",
    "ホテル" => "hotel",
    "観光地" => "sightseeing",
    "法人" => "corporate",
    "日常清掃" => "daily-cleaning",
    "営業アウトソーシング" => "sales-outsourcing",
    "サブスクリプション" => "subscription",
    "商談" => "sales-meeting",
    "成約" => "closing",
    "電源" => "power-supply",
    "搬入" => "delivery-access",
    "屋外" => "outdoor",
    "屋内" => "indoor",
    "工場" => "factory",
    "病院" => "hospital",
    "倉庫" => "warehouse",
    "フルオペ" => "full-operation"
  }.freeze

  def self.placeholder_code?(value)
    raw = value.to_s.strip
    return true if raw.blank?
    return true if raw.match?(UUID_LIKE_CODE)
    return true if raw.match?(FALLBACK_ARTICLE_CODE)
    return true if raw.parameterize.blank?
    return true if weak_seo_code?(raw)

    false
  end

  def self.weak_seo_code?(value)
    token = sanitize_seo_code(value)
    return true if token.blank?
    return true if token.count("-") < 2

    base = token.sub(/-\d+\z/, "")
    base.count("-") < 2
  end

  def self.sanitize_seo_code(raw)
    raw.to_s.downcase
       .gsub(/[^a-z0-9\s\-]/, "")
       .strip
       .gsub(/[\s_]+/, "-")
       .gsub(/-+/, "-")
       .gsub(/\A-|-\z/, "")
  end

  def self.code_taken?(value, excluding_id: nil)
    token = value.to_s
    return false if token.blank?
    return true if DESCRIPTIVE_PUBLIC_CODES.value?(token)

    scope = where(code: token)
    scope = scope.where.not(id: excluding_id) if excluding_id.present?
    return true if scope.exists?

    historic = FriendlyId::Slug.where(sluggable_type: base_class.name, slug: token)
    historic = historic.where.not(sluggable_id: excluding_id) if excluding_id.present?
    historic.exists?
  end

  def self.unique_seo_code(base, excluding_id: nil)
    candidate = sanitize_seo_code(base)
    return if placeholder_code?(candidate)

    candidate = candidate[0, 80]
    return candidate unless code_taken?(candidate, excluding_id: excluding_id)

    2.upto(80) do |n|
      suffixed = "#{candidate}-#{n}"
      return suffixed unless code_taken?(suffixed, excluding_id: excluding_id)
    end

    "#{candidate}-#{SecureRandom.hex(3)}"
  end

  def self.trailing_uuid_code?(value)
    value.to_s.match?(TRAILING_UUID_CODE)
  end

  def self.strip_trailing_uuid(value)
    value.to_s.sub(TRAILING_UUID_CODE, "")
  end

  def public_code
    mapped = self.class::DESCRIPTIVE_PUBLIC_CODES[code.to_s]
    return mapped if mapped.present?

    stripped = self.class.strip_trailing_uuid(code)
    stripped.presence || code
  end

  def self.find_by_param(id)
    token = id.to_s
    return if token.blank?

    found = find_by(code: token)
    return found if found

    source_code = DESCRIPTIVE_PUBLIC_CODES.key(token)
    found = find_by(code: source_code) if source_code.present?
    return found if found

    (token.match?(/\A\d+\z/) ? find_by(id: token) : nil) ||
      find_by_historic_code(token) ||
      find_by_code_with_trailing_uuid(token)
  end

  def self.find_by_code_with_trailing_uuid(token)
    return if token.blank? || trailing_uuid_code?(token)

    where("code LIKE ?", "#{sanitize_sql_like(token)}-%").find_each do |column|
      return column if strip_trailing_uuid(column.code) == token
    end
    nil
  end

  def self.find_by_historic_code(token)
    slug = FriendlyId::Slug.order(id: :desc).find_by(sluggable_type: base_class.name, slug: token.to_s)
    find_by(id: slug.sluggable_id) if slug
  end

  def self.fallback_seo_code(column)
    tokens = []
    title = column.title.to_s
    tokens.concat(title.scan(/[A-Za-z][A-Za-z0-9+\-]{1,}/).map { |word| sanitize_seo_code(word) })

    remainder = title.dup
    JA_SEO_TERMS.sort_by { |ja, _en| -ja.length }.each do |ja, en|
      next unless remainder.include?(ja)

      tokens << en
      remainder = remainder.gsub(ja, "")
    end

    genre_token = sanitize_seo_code(column.genre.to_s.tr("_", "-"))
    tokens << genre_token if genre_token.present? && genre_token.length >= 3

    tokens = tokens.flat_map { |token| token.to_s.split("-") }
                   .map(&:downcase)
                   .reject { |token| token.blank? || token.length < 2 || token.match?(/\A\d+\z/) }
                   .uniq
    tokens = tokens.first(6)
    tokens << "complete" if tokens.size < 3
    tokens << "guide" if tokens.size < 3
    tokens.join("-")
  end

  def placeholder_code?
    self.class.placeholder_code?(code)
  end

  def seo_code_assignment(clean_code)
    return {} unless placeholder_code?

    unique = self.class.unique_seo_code(clean_code, excluding_id: id)
    return {} if unique.blank?

    { code: unique }
  end

  def propose_seo_code(use_gpt: true)
    if use_gpt
      unique = self.class.unique_seo_code(GptArticleGenerator.suggest_seo_code(self), excluding_id: id)
      return unique if unique.present? && !self.class.weak_seo_code?(unique)
    end

    unique = self.class.unique_seo_code(self.class.fallback_seo_code(self), excluding_id: id)
    return unique if unique.present? && !self.class.weak_seo_code?(unique)

    [title, keyword, description].each do |source|
      unique = self.class.unique_seo_code(source, excluding_id: id)
      return unique if unique.present? && !self.class.weak_seo_code?(unique)
    end

    nil
  end

  def persist_seo_code!(new_code)
    unique = self.class.unique_seo_code(new_code, excluding_id: id)
    return code if unique.blank? || unique == code

    old_code = code
    transaction do
      remember_previous_code!(old_code)
      update!(code: unique)
    end
    reload.code
  end

  def remember_previous_code!(old_code)
    token = old_code.to_s
    return if token.blank?
    return if FriendlyId::Slug.exists?(sluggable_type: self.class.base_class.name, sluggable_id: id, slug: token)

    FriendlyId::Slug.create!(
      slug: token,
      sluggable_id: id,
      sluggable_type: self.class.base_class.name
    )
  end

  def should_generate_new_friendly_id?
    return false if self.class.placeholder_code?(code)

    code_changed? || super
  end

  def normalize_blank_code
    self.code = nil if code.blank?
  end
  private :normalize_blank_code

  def to_meta_tags
    {
      title: title,
      keyword: keyword,
      description: description.presence || title
    }
  end

  # 同一ジャンル内で、別ピラー配下（＝別クラスター）の公開記事を返す。
  # 似たタイトルは除外し、同じサブジャンル・キーワード重なりを優先する。
  def self.cross_cluster_related_to(column, limit: 5)
    return [] if column.blank? || limit.to_i <= 0

    resolved = GenreRegistry.resolve_key(column.genre, client: column.client) || column.genre
    genre_values = GenreRegistry.equivalent_keys(resolved)
    ja = GenreRegistry.to_ja(resolved, client: column.client)
    genre_values = (genre_values + [column.genre.to_s, ja]).compact.map(&:to_s).uniq.reject(&:blank?)

    scope = published.with_generated_body
                     .where.not(id: column.id)
                     .where.not(code: [nil, ""])
                     .where(genre: genre_values)
                     .for_language(column.language)

    scope =
      if column.client_id.present?
        scope.where(client_id: column.client_id)
      else
        scope.where(client_id: nil)
      end

    exclude_ids = [column.id]
    if column.pillar?
      exclude_ids.concat(column.children.limit(200).pluck(:id))
    elsif column.parent_id.present?
      exclude_ids << column.parent_id
      exclude_ids.concat(where(parent_id: column.parent_id).limit(200).pluck(:id))
    end
    scope = scope.where.not(id: exclude_ids.uniq)

    candidates = scope.with_list_attributes.order(published_at: :desc).limit(60).to_a
    return [] if candidates.empty?

    own_sub = column.sub_genre.to_s
    own_keywords = related_keyword_tokens(column)
    scored = candidates.map do |c|
      score = 0
      score += 50 if own_sub.present? && c.sub_genre.to_s == own_sub
      score += 20 if c.pillar?
      score += 15 if c.description.to_s.strip.present? && c.description.to_s.strip != c.title.to_s.strip
      score += 10 * (related_keyword_tokens(c) & own_keywords).size
      # 新しすぎる一括公開だけに偏らないよう、少しだけ新しいものを優遇
      age_days = ((Time.current - (c.published_at || c.updated_at)).to_i / 86_400)
      score += 8 if age_days <= 30
      score += 4 if age_days <= 90
      score -= 30 if titles_too_similar?(column.title, c.title)
      [score, c]
    end

    scored.sort_by! { |score, c| [-score, -(c.published_at || c.updated_at).to_i] }

    picked = []
    scored.each do |_score, c|
      next if picked.any? { |p| titles_too_similar?(p.title, c.title) }

      picked << c
      break if picked.size >= limit
    end
    picked
  rescue StandardError => e
    Rails.logger.warn("[Column.cross_cluster_related_to] #{e.class}: #{e.message}")
    []
  end

  def self.related_siblings_for(column, limit: 5)
    return [] if column.blank? || column.parent_id.blank? || limit.to_i <= 0

    candidates = published.with_generated_body
                          .with_list_attributes
                          .where(parent_id: column.parent_id)
                          .where.not(id: column.id)
                          .where.not(code: [nil, ""])
                          .for_language(column.language)
                          .order(published_at: :desc)
                          .limit(40)
                          .to_a

    picked = []
    candidates.each do |c|
      next if picked.any? { |p| titles_too_similar?(p.title, c.title) }

      picked << c
      break if picked.size >= limit
    end
    picked
  end

  def self.related_keyword_tokens(column)
    raw = [column.keyword, column.title, column.sub_genre].compact.join(" ")
    raw.downcase.scan(/[a-z0-9一-龥ぁ-んァ-ヶー]{2,}/).uniq.first(12)
  end

  def self.titles_too_similar?(a, b)
    na = normalize_related_title(a)
    nb = normalize_related_title(b)
    return false if na.blank? || nb.blank?
    return true if na == nb
    return true if na.include?(nb) || nb.include?(na)

    prefix = na.chars.zip(nb.chars).take_while { |x, y| x == y }.size
    prefix >= 14
  end

  def self.normalize_related_title(title)
    title.to_s.downcase.gsub(/[\s　\[\]【】「」『』（）()：:・\-_|]/, "")
  end
  private_class_method :related_keyword_tokens, :titles_too_similar?, :normalize_related_title

  def approved?
    status == "approved"
  end

  before_validation :normalize_genre_key

  def genre_key
    GenreRegistry.resolve_key(genre, client: client).presence || GenreRegistry.from_ja(genre)
  end

  def genre_label(locale: I18n.locale)
    GenreRegistry.label_for(genre, client: client, locale: locale)
  end

  def service_profile
    locale = english_article? ? :en : :ja
    GenreRegistry.service_profile(genre, sub_genre, client: client, locale: locale)
  end

  def category_images
    GenreRegistry.images(genre_key)
  end

  def webhook_payload
    {
      id: id,
      title: title,
      body: body,
      description: description,
      genre: genre,
      sub_genre: sub_genre,
      code: code,
      keyword: keyword,
      language: language,
      status: status,
      article_type: article_type,
      published_at: published_at,
      updated_at: updated_at
    }
  end

  def update_columns(attributes)
    attrs = attributes.stringify_keys
    if content_timestamp_attributes_changed?(attrs)
      attrs["content_updated_at"] = Time.current
    end
    super(attrs)
  end

  private

  def stamp_content_updated_at
    return unless CONTENT_TIMESTAMP_ATTRIBUTES.any? { |name| will_save_change_to_attribute?(name) }

    self.content_updated_at = Time.current
  end

  def content_timestamp_attributes_changed?(attrs)
    CONTENT_TIMESTAMP_ATTRIBUTES.any? do |name|
      next false unless attrs.key?(name)

      attrs[name].to_s != self[name].to_s
    end
  end

  def notify_webhook_on_create
    return if client_id.blank?
    return unless published?

    DeliverArticleWebhookJob.perform_later(client_id, "created", webhook_payload)
  end

  def notify_webhook_on_update
    return if client_id.blank?

    became_published = saved_change_to_published_at? && published_at.present? && published_at_before_last_save.blank?
    became_unpublished = saved_change_to_published_at? && published_at.blank? && published_at_before_last_save.present?

    if became_published
      DeliverArticleWebhookJob.perform_later(client_id, "created", webhook_payload)
    elsif became_unpublished
      DeliverArticleWebhookJob.perform_later(client_id, "deleted", webhook_payload)
    elsif published? && WEBHOOK_RELEVANT_ATTRIBUTES.any? { |attr| saved_change_to_attribute?(attr) }
      DeliverArticleWebhookJob.perform_later(client_id, "updated", webhook_payload)
    end
  end

  def notify_webhook_on_destroy
    return if client_id.blank?
    return unless published?

    DeliverArticleWebhookJob.perform_later(client_id, "deleted", webhook_payload)
  end

  def language_value
    has_attribute?(:language) ? self[:language] : DEFAULT_LANGUAGE
  end

  def normalize_language_value
    return unless has_attribute?(:language)

    self.language = self.class.normalize_language(self[:language])
  end

  def normalize_generation_mode_for_language
    self.generation_mode = self.class.normalize_generation_mode_for(generation_mode, language: language_value)
  end

  def within_client_plan_limits
    return if Thread.current[:column_skip_client_plan_limits]
    return if client_id.blank?

    owner = client
    return unless owner

    if counts_as_pillar_slot?
      errors.add(:base, owner.plan_limit_message(:pillar)) unless owner.can_create_pillar?(excluding: self)
    elsif counts_as_child_slot?
      errors.add(:base, owner.plan_limit_message(:child)) unless owner.can_create_child?(excluding: self)
    end
  end

  def within_client_plan_limits_on_update
    return if Thread.current[:column_skip_client_plan_limits]
    return if client_id.blank?

    owner = client
    return unless owner
    return unless will_save_change_to_article_type? || will_save_change_to_parent_id?

    was_pillar_slot = pillar_slot?(article_type_in_database, parent_id_in_database)
    will_be_pillar_slot = counts_as_pillar_slot?

    if !was_pillar_slot && will_be_pillar_slot
      errors.add(:base, owner.plan_limit_message(:pillar)) unless owner.can_create_pillar?(excluding: self)
    end

    was_child_slot = child_slot?(article_type_in_database, parent_id_in_database)
    will_be_child_slot = counts_as_child_slot?

    if !was_child_slot && will_be_child_slot
      errors.add(:base, owner.plan_limit_message(:child)) unless owner.can_create_child?(excluding: self)
    end
  end

  def counts_as_pillar_slot?
    return false if parent_id.present?
    return false if child?

    true
  end

  def counts_as_child_slot?
    child? || parent_id.present?
  end

  def pillar_slot?(type, parent_id)
    return false if parent_id.present?
    return false if Client::CHILD_ARTICLE_TYPES.include?(type)

    true
  end

  def child_slot?(type, parent_id)
    Client::CHILD_ARTICLE_TYPES.include?(type) || parent_id.present?
  end

  def record_client_article_creation!
    return if client_id.blank?

    if counts_as_pillar_slot?
      client.record_pillar_creation!
    elsif counts_as_child_slot?
      client.record_child_creation!
    end
  end

  def normalize_genre_key
    return if genre.blank?

    resolved = GenreRegistry.resolve_key(genre, client: client)
    self.genre = resolved if resolved.present?
  end

  def assign_random_file
    return if read_attribute(:file).present?

    file_path = first_existing_stock_image_path
    return if file_path.blank?

    File.open(file_path) do |io|
      self.file = io
      save! if persisted?
    end
  end

  def first_existing_stock_image_path
    stock_image_candidate_names.each do |name|
      path = Rails.root.join("app/assets/images", name)
      return path if File.exist?(path)
    end
    nil
  end

  def stock_image_candidate_names
    key = genre_key
    names = []
    names.concat(Array(GenreRegistry.images(key))) if key.present?
    names.concat(Array(GenreRegistry::FALLBACK_GENRES.dig(key&.to_sym, :images))) if key.present?
    names << DEFAULT_STOCK_IMAGE
    names.flatten.compact.map(&:to_s).reject(&:blank?).uniq
  end
end