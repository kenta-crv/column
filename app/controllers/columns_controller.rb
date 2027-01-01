class ColumnsController < ApplicationController
  layout :resolve_columns_layout

  before_action :authenticate_admin_or_client!, except: [:index, :show]
  before_action :authenticate_admin_or_client!, only: [:bulk_update_drafts]
  before_action :redirect_legacy_columns_index!, only: [:index]
  before_action :redirect_retired_column!, only: [:show]
  before_action :set_column, only: [:show, :edit, :update, :destroy, :approve, :generate_title, :remove_image, :create_child_title, :publish, :unpublish]
  before_action :require_readable_column!, only: [:show]
  before_action :redirect_canonical_public_column!, only: [:show]
  before_action :require_column_access!, only: [:edit, :update, :destroy, :approve, :generate_title, :remove_image, :create_child_title, :publish, :unpublish]
  before_action :set_breadcrumbs
  before_action :assign_column_form_genre_options, only: [:new, :create, :edit, :update]
  
  @@bulk_image_generating = false

  def index
    columns = columns_list_scope.with_list_attributes

    if params[:q].present?
      columns = columns.where(
        "title LIKE ? OR keyword LIKE ? OR description LIKE ?",
        "%#{params[:q]}%", "%#{params[:q]}%", "%#{params[:q]}%"
      )
    end

    columns = columns.where(genre: GenreRegistry.equivalent_keys(params[:selected_genre])) if params[:selected_genre].present?
    columns = columns.order(updated_at: :desc)

    @paginated_columns = columns.page(params[:page]).per(30)
    @columns = @paginated_columns.to_a

    stats_scope = columns_manage_view? ? dashboard_columns_base_scope : columns_list_scope
    # 管理画面は明示 genre のみ。公開一覧だけ default_public_genre_key を使う。
    genre_key = current_public_genre_key.presence
    genre_key ||= default_public_genre_key unless columns_manage_view?
    if genre_key.present?
      genre_values = public_genre_filter_values(genre_key, client: client_signed_in? ? current_client : nil)
      stats_scope = stats_scope.where(genre: genre_values) if genre_values.present?
    end

    if params[:article_type] == "pillar"
      @grouped_columns = @columns.group_by { |c| GenreRegistry.canonical_key(c.genre).presence || c.genre.to_s }
      @all_genres = stats_scope.where(article_type: "pillar").distinct.pluck(:genre).compact
                               .map { |g| GenreRegistry.canonical_key(g) || g }.uniq
    end

    if @columns.present?
      column_ids = @columns.map(&:id)
      @child_counts = stats_scope.where(parent_id: column_ids).group(:parent_id).count
    else
      @child_counts = {}
    end

    base_count_query = stats_scope
    if params[:q].present?
      base_count_query = base_count_query.where(
        "title LIKE ? OR keyword LIKE ? OR description LIKE ?",
        "%#{params[:q]}%", "%#{params[:q]}%", "%#{params[:q]}%"
      )
    end
    base_count_query = base_count_query.where(genre: GenreRegistry.equivalent_keys(params[:selected_genre])) if params[:selected_genre].present?

    genre_counts_cache_key = [
      "columns_index_genre_counts_v1",
      columns_manage_view? ? "manage" : "public:#{I18n.locale}",
      (acting_as_admin? ? "admin:#{current_admin.id}" : nil),
      (client_signed_in? ? "client:#{current_client.id}" : "anon"),
      genre_key,
      params[:selected_genre],
      params[:q],
      params[:article_type]
    ].compact.join(":")

    genre_counts = Rails.cache.fetch(genre_counts_cache_key, expires_in: 90.seconds) do
      {
        pillar: merge_canonical_genre_counts(
          base_count_query.where(article_type: "pillar").group(:genre).count
        ),
        child: merge_canonical_genre_counts(
          base_count_query.where(article_type: %w[child cluster]).group(:genre).count
        )
      }
    end

    @genre_pillar_counts = genre_counts[:pillar]
    @genre_child_counts = genre_counts[:child]

    @current_genre_key = genre_key
    @columns_manage_view = columns_manage_view?
  end

  def show
    current_genre_key = GenreRegistry.resolve_key(@column.genre, client: @column.client).presence
    current_genre_key ||= GenreRegistry.from_ja(@column.genre) if defined?(GenreRegistry)
    current_genre_key ||= @column.genre.to_s.strip.downcase

    if @column.article_type == "pillar"
      if can_manage_column?(@column)
        @children = @column.children.with_list_attributes.order(updated_at: :desc)
        @child_article_quota = child_article_quota_for(@column)
      else
        @children = @column.children.merge(Column.published).merge(Column.for_language(@column.language)).with_list_attributes.order(updated_at: :desc)
        if @column.language.to_s == "ja"
          hiragana_children = @column.children.merge(Column.published).merge(Column.for_language("hiragana")).with_list_attributes
          @children = Column.where(id: (@children.map(&:id) + hiragana_children.map(&:id))).with_list_attributes.order(updated_at: :desc)
        end
      end
    else
      @children = []
    end

    unless columns_manage_view?
      @cross_cluster_columns = Column.cross_cluster_related_to(@column, limit: 5)
      @sibling_columns = Column.related_siblings_for(@column, limit: 5)
    else
      @cross_cluster_columns = []
      @sibling_columns = []
    end

    markdown_body = @column.body.presence || "## 記事はまだ生成されていません。"
    markdown_body = GptGenerationLocale.rewrite_structure_headings(markdown_body, language: @column.language)
    markdown_body = markdown_body.gsub(/[ \t　]*[\[［]I\d+(?:\s*[,、]\s*I\d+)*[\]］]/, "") # 一次情報のID（[I2] など）は表示しない
    raw_html_body = MarkdownTaskList.apply(Kramdown::Document.new(markdown_body).to_html)
    sanitized_html_body = raw_html_body.gsub(/<span[^>]*>|<\/span>/, '').gsub(/ style=\"[^\"]*\"/, '')

    @headings = []
    @column_body_with_ids = sanitized_html_body.gsub(/<(h[2-4])([^>]*)>(.*?)<\/\1>/m) do
      tag, text = Regexp.last_match(1), Regexp.last_match(3)
      clean_text = text.gsub('#', '')
      if GptGenerationLocale.toc_heading?(clean_text)
        "<#{tag} id='heading-toc'>#{clean_text}</#{tag}>"
      else
        idx = @headings.size
        @headings << { tag: tag, text: clean_text, id: "heading-#{idx}", level: tag[1].to_i }
        "<#{tag} id='heading-#{idx}'>#{clean_text}</#{tag}>"
      end
    end

    @column_body_with_ids = link_related_columns_in_body(@column_body_with_ids) unless columns_manage_view?
  end
  
  def bulk_update_drafts
    column_ids = params[:column_ids]
    if column_ids.blank?
      return redirect_to delete_bulk_fallback_path, alert: "未選択"
    end

    scope = dashboard_columns_base_scope.where(id: column_ids)
    action_type = Array(params[:action_type]).last.to_s

    case action_type
    when "approve_bulk"
      draft_scope = scope.merge(Column.without_generated_body)
      if draft_scope.none?
        return redirect_to(
          delete_bulk_fallback_path,
          alert: "本文未生成の記事が選択されていません"
        )
      end

      target_ids = draft_scope.pluck(:id)
      pending_ids = prepare_columns_for_generation!(target_ids)
      if pending_ids.blank?
        return redirect_to(delete_bulk_fallback_path, alert: "対象の記事が見つかりませんでした")
      end

      spawn_sequential_body_generation!(pending_ids)
      Rails.logger.info("[BulkGenerate] started #{pending_ids.size} columns (ids=#{pending_ids.join(',')})")
      return redirect_to(delete_bulk_fallback_path, notice: "#{pending_ids.size}件の本文生成を開始しました")

    when "publish_bulk"
      publish_scope = scope.merge(Column.pending_review)
      if publish_scope.none?
        return redirect_to(
          delete_bulk_fallback_path,
          alert: "公開可能な記事（本文あり・未公開）が選択されていません"
        )
      end

      published_count = 0
      publish_scope.find_each do |column|
        next unless column.publish!

        published_count += 1
      end

      Rails.logger.info("[BulkPublish] published #{published_count} columns")
      return redirect_to(delete_bulk_fallback_path, notice: "#{published_count}件の記事を公開しました")

    when "unpublish_bulk"
      unpublished_count = 0
      scope.where.not(published_at: nil).find_each do |column|
        column.unpublish!
        unpublished_count += 1
      end
      Rails.logger.info("[BulkUnpublish] unpublished #{unpublished_count} columns")
      return redirect_to(delete_bulk_fallback_path, notice: "#{unpublished_count}件の記事を非公開にしました")

    when "rewrite_bulk"
      return redirect_to(delete_bulk_fallback_path, alert: "本文の書き直しは管理者のみ実行できます") unless acting_as_admin?

      rewrite_ids = scope.merge(Column.with_generated_body).pluck(:id)
      return redirect_to(delete_bulk_fallback_path, alert: "本文のある記事が選択されていません") if rewrite_ids.blank?

      spawn_sequential_rewrite!(rewrite_ids)
      Rails.logger.info("[BulkRewrite] started #{rewrite_ids.size} columns (ids=#{rewrite_ids.join(',')})")
      return redirect_to(
        delete_bulk_fallback_path,
        notice: "#{rewrite_ids.size}件の本文の書き直しを開始しました（今の本文は、新しい本文ができるまで公開されたままです）"
      )

    when "evaluate_bulk"
      return redirect_to(delete_bulk_fallback_path, alert: "採点は管理者のみ実行できます") unless acting_as_admin?

      evaluate_ids = scope.merge(Column.with_generated_body).pluck(:id)
      return redirect_to(delete_bulk_fallback_path, alert: "本文のある記事が選択されていません") if evaluate_ids.blank?

      spawn_sequential_evaluation!(evaluate_ids)
      Rails.logger.info("[BulkEvaluate] started #{evaluate_ids.size} columns (ids=#{evaluate_ids.join(',')})")
      return redirect_to(
        delete_bulk_fallback_path,
        notice: "#{evaluate_ids.size}件の採点を開始しました（本文は変わりません。点数は終わった記事からAIスコア欄に出ます）"
      )

    when "delete_bulk"
      deleted_count = scope.delete_all
      return redirect_to(delete_bulk_fallback_path, notice: "#{deleted_count}件を削除しました")

    when "reset_content_bulk"
      reset_count = 0
      scope.find_each do |column|
        if %w[generating queued].include?(column.generation_status)
          GenerateColumnBodyJob.request_stop!(column.id)
        end

        column.update!(
          body: nil,
          description: nil,
          published_at: nil,
          status: "draft",
          generation_status: "idle",
          quality_score: 0.0,
          evaluation_metrics: {}
        )
        reset_count += 1
      end

      Rails.logger.info("[BulkResetContent] reset #{reset_count} columns")
      return redirect_to(
        delete_bulk_fallback_path,
        notice: "#{reset_count}件の本文・説明文を削除し、下書きに戻しました"
      )
    else
      return redirect_to(delete_bulk_fallback_path, alert: "操作種別が不正です")
    end
  end

  # ======================
  # CRUD
  # ======================
  def new
    @column = Column.new(language: I18n.locale.to_s == "en" ? "en" : Column::DEFAULT_LANGUAGE)
  end

  def create
    @column = Column.new(column_params)
    assign_column_client!(@column)
    inherit_parent_article_language!(@column)

    if client_signed_in? && @column.parent_id.blank? && @column.article_type.blank?
      @column.article_type = "pillar"
    end

    unless admin_or_allowed_genre?(@column.genre)
      @column.errors.add(:genre, "は利用できません")
      render :new, status: :unprocessable_entity
      return
    end

    if @column.save
      redirect_to after_column_action_path, notice: "作成しました"
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
    add_breadcrumb "記事編集", edit_column_path(@column)
  end

  def update
    unless admin_or_allowed_genre?(column_params[:genre])
      @column.errors.add(:genre, "は利用できません")
      render :edit, status: :unprocessable_entity
      return
    end

    attrs = column_params
    @column.assign_attributes(attrs)
    inherit_parent_article_language!(@column)

    if @column.save
      redirect_to after_column_action_path, notice: "更新しました"
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @column.destroy
    redirect_after_column_action notice: "削除しました"
  end

  # ======================
  # IMAGE ACTIONS (NON-SIDEKIQ THREAD BASE)
  # ======================
  
  def remove_image
    @column.update_column(:file, nil)
    redirect_back fallback_location: column_path(@column), notice: t("drafity.columns.manage.remove_image_notice")
  end

  def check_bulk_image_count
    genre        = params[:bulk_genre]
    article_type = params[:bulk_article_type]

    base_scope = dashboard_columns_base_scope

    query = base_scope.merge(Column.pending_review_missing_image)
    query = query.where(genre: GenreRegistry.equivalent_keys(genre)) if genre.present? && admin_or_allowed_genre?(genre)
    query = query.merge(Column.with_article_type_filter(article_type)) if article_type.present?

    render json: { count: query.count, is_running: @@bulk_image_generating }
  end

  def bulk_generate_images
    if @@bulk_image_generating
      return redirect_to columns_path, alert: "現在、別の一括画像生成タスクが実行中です。完了までお待ちください。"
    end

    column_ids = Array(params[:column_ids]).map(&:to_i).uniq
    if column_ids.blank?
      return redirect_to columns_path, alert: "画像を生成する記事を選択してください。"
    end

    base_scope = dashboard_columns_base_scope
    Column.reconcile_broken_image_file_refs!(base_scope.where(id: column_ids))

    target_ids = base_scope.merge(Column.pending_review_missing_image).where(id: column_ids).pluck(:id)
    if target_ids.size < column_ids.size
      return redirect_to columns_path, alert: "選択された記事の一部にアクセスできないか、画像生成の対象外です。"
    end

    if client_signed_in?
      remaining = current_client.plan_limits[:image_generations] - current_client.image_generation_usage_count
      if remaining <= 0
        return redirect_to columns_path, alert: current_client.plan_limit_message(:image_generation)
      end
      target_ids = target_ids.first(remaining)
    end

    if target_ids.any?
      @@bulk_image_generating = true
      truncated = client_signed_in? && column_ids.size > target_ids.size

      Thread.new do
        Rails.application.executor.wrap do
          begin
            ActiveRecord::Base.connection_pool.with_connection do
              Column.where(id: target_ids).merge(Column.without_generated_image).find_each do |column|
                begin
                  FluxImageGeneratorService.generate!(column)
                rescue => e
                  Rails.logger.error "[Thread Image Gen Error] ID: #{column.id} - #{e.message}"
                end
              end
            end
          ensure
            @@bulk_image_generating = false
          end
        end
      end

      notice = "#{target_ids.size}件の画像自動生成処理をバックグラウンドで開始しました。"
      notice += "（プラン上限のため選択分の一部のみ処理）" if truncated
      redirect_to columns_path, notice: notice
    else
      redirect_to columns_path, alert: "対象となる画像未設定の記事が見つかりませんでした。"
    end
  end

  # ======================
  # GENERATION ACTIONS
  # ======================
  def draft
    @columns = dashboard_columns_base_scope
                 .merge(Column.without_generated_body)
                 .with_list_attributes
                 .order(created_at: :desc)
                 .page(params[:page]).per(50)
  end

  def approve
    if @column.generated_body?
      return redirect_after_column_action alert: Column::ALREADY_GENERATED_NOTICE
    end

    pending_ids = prepare_columns_for_generation!(@column.id)
    if pending_ids.blank?
      return redirect_after_column_action alert: Column::ALREADY_GENERATED_NOTICE
    end

    spawn_sequential_body_generation!(pending_ids)
    Rails.logger.info("[ApproveGenerate] started column_id=#{@column.id} mode=#{@column.generation_mode}")

    redirect_after_column_action notice: "本文生成を開始しました（#{generation_mode_label(@column.generation_mode)}）"
  end

  def publish
    unless @column.generated_body?
      return redirect_after_column_action alert: t("drafity.columns.manage.publish_no_body")
    end

    @column.publish!
    Rails.logger.info("[Publish] column_id=#{@column.id}")
    redirect_after_column_action notice: t("drafity.columns.manage.published_notice")
  end

  def unpublish
    @column.unpublish!
    Rails.logger.info("[Unpublish] column_id=#{@column.id}")
    redirect_after_column_action notice: t("drafity.columns.manage.unpublished_notice")
  end

  def generate_pillar
    if params[:title].present?
      GptPillarGenerator.generate_full_article(params[:title], params[:genre], params[:choice])
      redirect_to draft_columns_path, notice: "ドラフト作成完了"
    else
      redirect_to new_column_path, alert: "タイトル未入力"
    end
  end

  def generate_from_selected
    ids = params[:column_ids]
    return redirect_to draft_columns_path, alert: "未選択" if ids.blank?

    scope = dashboard_columns_base_scope.where(id: ids, article_type: "pillar")
    if scope.with_generated_body.exists?
      return redirect_to draft_columns_path, alert: Column::ALREADY_GENERATED_NOTICE
    end

    target_ids = scope.pluck(:id)
    pending_ids = prepare_columns_for_generation!(target_ids)
    if pending_ids.blank?
      return redirect_to(draft_columns_path, alert: "対象の記事が見つかりませんでした")
    end

    spawn_sequential_body_generation!(pending_ids)
    Rails.logger.info("[GenerateFromSelected] started #{pending_ids.size} columns (ids=#{pending_ids.join(',')})")
    redirect_to draft_columns_path, notice: "生成開始"
  end

  def generate_title
    unless @column.article_type == "pillar"
      redirect_back fallback_location: pillar_manage_path(@column), alert: "親記事でのみ子タイトルを生成できます"
      return
    end

    return_path = pillar_manage_path(@column)
    remaining = remaining_child_slots_for(@column)
    admin = admin_signed_in?

    unless admin
      if remaining <= 0
        message = @column.client&.plan_limit_message(:child) || "これ以上子記事を作成できません"
        redirect_back fallback_location: return_path, alert: message
        return
      end
    end

    topic_plans = GptTitleGenerator.generate_titles(@column)
    topic_plans = topic_plans.first(remaining) unless admin

    if topic_plans.blank?
      redirect_back fallback_location: return_path,
                    alert: GptTitleGenerator.last_error.presence || "子タイトルの生成に失敗しました"
      return
    end

    ActiveRecord::Base.transaction do
      Thread.current[:column_skip_client_plan_limits] = true if admin
      topic_plans.each do |plan|
        Column.create!(
          parent_id: @column.id,
          title: plan["title"],
          keyword: plan["keyword"].to_s.strip.presence,
          article_type: "child",
          status: "draft",
          genre: @column.genre,
          choice: @column.choice,
          client_id: @column.client_id,
          **Column.attributes_for_child_generation(@column)
        )
      end
    end
    Thread.current[:column_skip_client_plan_limits] = false

    redirect_back fallback_location: return_path, notice: "#{topic_plans.size}件の子タイトルを作成しました"
  rescue ActiveRecord::RecordInvalid => e
    Thread.current[:column_skip_client_plan_limits] = false
    redirect_back fallback_location: return_path, alert: e.record.errors.full_messages.join(", ")
  end

  def create_child_title
    unless @column.article_type == "pillar"
      redirect_back fallback_location: pillar_manage_path(@column), alert: "親記事でのみ子タイトルを作成できます"
      return
    end

    title = params[:child_title].to_s.strip
    if title.blank?
      redirect_back fallback_location: pillar_manage_path(@column), alert: "子記事タイトルを入力してください"
      return
    end

    unless admin_signed_in?
      remaining = remaining_child_slots_for(@column)
      if remaining <= 0
        message = @column.client&.plan_limit_message(:child) || "これ以上子記事を作成できません"
        redirect_back fallback_location: pillar_manage_path(@column), alert: message
        return
      end
    end

    child = Column.new(
      parent_id: @column.id,
      title: title,
      article_type: "child",
      status: "draft",
      genre: @column.genre,
      choice: @column.choice,
      client_id: @column.client_id,
      **Column.attributes_for_child_generation(@column)
    )

    Thread.current[:column_skip_client_plan_limits] = true if admin_signed_in?
    saved = child.save
    Thread.current[:column_skip_client_plan_limits] = false

    if saved
      redirect_back fallback_location: pillar_manage_path(@column), notice: "子記事タイトルを追加しました"
    else
      redirect_back fallback_location: pillar_manage_path(@column), alert: child.errors.full_messages.join(", ")
    end
  end

  # ======================
  # PRIVATE
  # ======================

  private

  # 本文中の関連記事キーワードに、公開済みの親・子・同じ親の記事へのリンクを付ける
  def link_related_columns_in_body(html)
    ids = []
    ids << @column.parent_id if @column.parent_id.present?
    ids.concat(Array(@children).map(&:id)) if @column.article_type == "pillar"
    ids.concat(Array(@sibling_columns).map(&:id))
    ids = ids.compact.uniq - [@column.id]
    return html if ids.empty?

    rows = Column.where(id: ids)
                 .publicly_listed
                 .for_language(@column.language)
                 .where.not(code: [nil, ""])
                 .select(Column.column_names - ["body"])
                 .index_by(&:id)
    targets = ids.filter_map { |id| rows[id] }.map { |c| [c, helpers.public_related_column_path(c)] }
    ColumnInternalLinker.apply(html, targets, language: @column.language)
  rescue StandardError => e
    Rails.logger.warn("[ColumnsController] internal links skipped: #{e.message}")
    html
  end

  def redirect_legacy_columns_index!
    return if current_public_genre_key.present?

    # 管理画面は /columns のまま扱う（カスタムジャンルでも公開ルート制約に依存しない）
    return if columns_manage_view?

    genre_key = default_public_genre_key.to_s
    if genre_key.blank? || !routable_public_genre_key?(genre_key)
      raise ActiveRecord::RecordNotFound, "公開ジャンルが見つかりません"
    end

    redirect_to columns_index_path(request.query_parameters.symbolize_keys.merge(genre: genre_key))
  rescue ActionController::UrlGenerationError
    raise ActiveRecord::RecordNotFound, "公開ジャンルが見つかりません"
  end

  def resolve_columns_layout
    return "admin" if columns_manage_view?

    "application"
  end

  def set_column
    @column = Column.find_by_param(params[:id])
    raise ActiveRecord::RecordNotFound, "Couldn't find Column with code or id: #{params[:id]}" unless @column
  end

  def require_column_access!
    return if acting_as_admin?
    return if client_signed_in? && @column.client_id == current_client.id

    flash[:alert] = "指定された記事にアクセスできません。"
    redirect_to root_path
  end

  def require_readable_column!
    return if readable_column?(@column)

    raise ActiveRecord::RecordNotFound, "Couldn't find Column with code or id: #{params[:id]}"
  end

  # 統合・削除した記事の旧URLは、残す記事へ301で転送する（config/column_redirects.yml）
  def redirect_retired_column!
    return if columns_manage_view?
    return unless request.get? || request.head?

    target_slug = ColumnRedirects.target_for(params[:id])
    return unless target_slug

    target = Column.find_by_param(target_slug)
    return unless target&.publicly_visible?

    redirect_to retired_column_redirect_path(target), status: :moved_permanently
  end

  # 各サービスのドメイン（j-work.jp など）では記事のURLが /columns/記事 になるため、
  # drafity.pro 用の /ジャンル/columns/記事 ではなく、そのドメインの形で転送する
  def retired_column_redirect_path(target)
    return public_column_show_path(target) if platform_host?

    slug = target.public_code.presence || target.code.presence || target.id
    Column.normalize_language(target.language).to_s == "en" ? "/en/columns/#{slug}" : "/columns/#{slug}"
  end

  def redirect_canonical_public_column!
    return if columns_manage_view?
    return unless request.get?
    return unless @column&.publicly_visible?
    return if @column.code.blank?

    if Column.trailing_uuid_code?(@column.code)
      clean = Column.strip_trailing_uuid(@column.code)
      @column.persist_seo_code!(clean) if clean.present?
    end

    slug = @column.public_code.to_s
    return if slug.blank?

    wanted = Column.normalize_language(@column.language)
    canonical =
      if platform_host?
        public_column_show_path(@column, locale: wanted)
      else
        "/columns/#{slug}"
      end
    path = request.path.to_s.sub(%r{/+\z}, "")
    canonical_path = canonical.to_s.sub(%r{\Ahttps?://[^/]+}, "").sub(%r{/+\z}, "")
    return if path == canonical_path
    # ブランド側の nginx は /genre/columns/:slug をブラウザの /columns/:slug に揃える。
    # アプリが見ている path がジャンル付きでも、末尾が公開スラッグなら再転送しない。
    return if !platform_host? && path.split("/").reject(&:blank?).last == slug

    redirect_to canonical, status: :moved_permanently
  end

  def render_404
    render file: "#{Rails.root}/public/404.html", status: :not_found, layout: false
  end

  def set_breadcrumbs
    # トップ → {Genre}LP → {Genre}記事一覧 → 記事
    # Genre名は Draftiy の GenreRegistry。LPのURLだけ nginx の X-Brand-Lp-Path
    add_breadcrumb t("drafity.columns.breadcrumb.top"), locale_root_href

    genre_key = (@column&.genre.presence || params[:genre]).to_s
    genre_key = GenreRegistry.resolve_key(genre_key, client: @column&.client).presence || genre_key
    genre_label = GenreRegistry.label_for(genre_key, client: @column&.client).presence || genre_key.presence || t("drafity.columns.breadcrumb.fallback_genre")

    if platform_host? && genre_key == CrawlPolicy::GENRE_KEY
      add_breadcrumb t("drafity.columns.breadcrumb.ai_articles"), public_columns_index_path(genre: genre_key)
    else
      if (lp_path = brand_lp_path_from_proxy_headers)
        # トップ(/)と同じURLなら LP 段は出さない（二重になるため）
        add_breadcrumb t("drafity.columns.breadcrumb.genre_lp", genre: genre_label), lp_path unless lp_path == "/"
      end
      add_breadcrumb t("drafity.columns.breadcrumb.genre_list", genre: genre_label), consumer_columns_index_path(genre_key)
    end

    return unless action_name == "show" && @column

    parent = @column.parent
    if parent&.publicly_visible? && parent.code.present?
      add_breadcrumb parent.title, consumer_column_show_path(parent)
    end
    add_breadcrumb @column.title
  end

  # ブランドnginxが渡す親LPのURLのみ（ASCII）。ラベル日本語はヘッダーに載せない。
  #   proxy_set_header X-Brand-Lp-Path /pages/cargo;
  def brand_lp_path_from_proxy_headers
    path = request.headers["X-Brand-Lp-Path"].to_s.strip
    path = path.b.force_encoding(Encoding::UTF_8).strip
    return nil if path.blank?
    return nil unless path.match?(%r{\A/[\w\-./]*\z}) && !path.start_with?("//")

    path
  rescue StandardError
    nil
  end

  # ブランドドメインでは nginx で /columns にフラット化されるため、パンくずも合わせる
  def consumer_columns_index_path(genre_key)
    return "/columns" unless platform_host?

    public_columns_index_path(genre: genre_key)
  end

  def consumer_column_show_path(column)
    slug = column.public_code.presence || column.code
    return "/columns/#{slug}" if !platform_host? && slug.present?

    public_column_show_path(column)
  end

  def column_params
    permitted = params.require(:column).permit(
      :title, :file, :choice, :keyword, :description, :genre, :code,
      :body, :status, :article_type, :parent_id, :cluster_limit, :prompt, :sub_genre, :generation_mode, :language,
      :own_service_key, :own_service_url
    )

    if permitted[:generation_mode].present?
      permitted[:generation_mode] = sanitize_generation_mode_for_actor(permitted[:generation_mode])
    end

    if permitted.key?(:language)
      permitted[:language] = Column.language_for_save(permitted[:language], @column)
    end

    permitted
  end

  def inherit_parent_article_language!(column)
    return if column.parent_id.blank?

    parent = Column.find_by(id: column.parent_id)
    column.language = Column.normalize_language(parent.language) if parent
  end

  def assign_column_form_genre_options
    registry = column_form_genre_registry
    @column_form_genre_options = genre_registry_select_options(registry)
    @column_form_sub_categories_json = localized_sub_categories_json(registry)
  end

  def column_form_genre_registry
    if acting_as_admin?
      GenreRegistry.genres
    elsif client_signed_in?
      client_accessible_genre_registry
    else
      GenreRegistry.genres
    end
  end

  def delete_bulk_fallback_path
    if params[:return_pillar_code].present?
      pillar = Column.find_by(code: params[:return_pillar_code])
      return pillar_manage_path(pillar) if pillar
    end

    if params[:return_pillar_id].present?
      pillar = Column.find_by(id: params[:return_pillar_id])
      return pillar_manage_path(pillar) if pillar
    end

    return draft_columns_path if params[:redirect_context] == "draft"

    after_column_action_path
  end

  def after_column_action_path
    safe_dashboard_return_path.presence || dashboard_root_path
  end

  def redirect_after_column_action(**flash)
    path = safe_dashboard_return_path
    if path.present?
      redirect_to path, **flash
    else
      redirect_back fallback_location: dashboard_root_path, **flash
    end
  end

  def prepare_columns_for_generation!(column_ids)
    ids = Array(column_ids).map(&:to_i).uniq
    return [] if ids.blank?

    pending_ids = Column.where(id: ids).merge(Column.without_generated_body).pluck(:id)
    return [] if pending_ids.blank?

    Column.where(id: pending_ids).update_all(
      status: "approved",
      generation_status: "queued",
      updated_at: Time.current
    )
    pending_ids
  end

  def sanitize_generation_mode_for_actor(mode)
    normalized = Column.normalize_generation_mode(mode)
    return normalized if acting_as_admin?
    return normalized if Column::PUBLIC_GENERATION_MODES.include?(normalized)

    "default"
  end

  def generation_mode_label(mode)
    {
      "default" => "通常",
      "comparison" => "比較",
      "recommendation" => "自社宣伝",
      "note" => "Note",
      "qiita" => "Qiita",
      "zenn" => "Zenn"
    }[Column.normalize_generation_mode(mode)] || "通常"
  end

  # 公開中の記事を新しい生成の仕組みで書き直す。新しい本文ができたときだけ差し替える。
  # 1日の利用上限に達したら、残りは止める（管理画面に通知が出る）
  def spawn_sequential_rewrite!(column_ids)
    ids = Array(column_ids).map(&:to_i).uniq
    return if ids.blank?

    Thread.new do
      Rails.application.executor.wrap do
        ActiveRecord::Base.connection_pool.with_connection do
          ids.each do |column_id|
            column = Column.find_by(id: column_id)
            next if column.nil?

            begin
              column.update_columns(generation_status: "generating")
              GenerationChannelBroadcaster.broadcast(column.reload)
              GptGenerationLocale.with_language(column) { SeoArticlePipeline.generate!(column, strict: true) }
              column.reload.update_columns(generation_status: "completed")
              GenerationChannelBroadcaster.broadcast(column.reload)
              BulkRewriteLog.record(column, passed: true, score: column.quality_score)
              Rails.logger.info("[BulkRewrite] completed column_id=#{column_id}")
            rescue SeoArticleFlow::WaitError => e
              # 済んだ分は保存してあり、自動で続きから再開する。表示は「作成中」のままにして、次の記事へ進む
              BulkRewriteLog.record(column, passed: false, score: nil, feedback: e.message)
              ArticleResumer.ensure_started
              Rails.logger.warn("[BulkRewrite] waiting column_id=#{column_id} #{e.message}")
            rescue SeoArticlePipeline::QualityGateError => e
              # 基準点に届かない場合は元の本文のまま次の記事へ進む
              column.update_columns(generation_status: "completed")
              GenerationChannelBroadcaster.broadcast(column.reload)
              BulkRewriteLog.record(column, passed: false, score: e.score, feedback: e.feedback)
              Rails.logger.warn("[BulkRewrite] kept original body column_id=#{column_id} score=#{e.score}")
            rescue GenerationQuota::ExceededError => e
              column.update_columns(generation_status: "completed")
              GenerationChannelBroadcaster.broadcast(column_id: column_id, status: "quota_exceeded", title: column.title, message: e.message)
              Rails.logger.warn("[BulkRewrite] daily limit reached, stopped at column_id=#{column_id}")
              break
            rescue => e
              column.update_columns(generation_status: "completed")
              BulkRewriteLog.record(column, passed: false, score: nil, feedback: "#{e.class}: #{e.message}".truncate(300))
              Rails.logger.error("[BulkRewrite] column_id=#{column_id} #{e.class}: #{e.message}")
            end
          end
        end
      end
    rescue => e
      Rails.logger.error("[BulkRewrite] thread error #{e.class}: #{e.message}")
    end
  end

  # 今ある本文を採点だけする（本文は変えない）。採点できなかった記事は、前の点数のまま次へ進む
  def spawn_sequential_evaluation!(column_ids)
    ids = Array(column_ids).map(&:to_i).uniq
    return if ids.blank?

    Thread.new do
      Rails.application.executor.wrap do
        ActiveRecord::Base.connection_pool.with_connection do
          ids.each do |column_id|
            column = Column.find_by(id: column_id)
            next if column.nil?

            begin
              evaluation = GptGenerationLocale.with_language(column) { SeoArticlePipeline.evaluate_existing!(column) }
              GenerationChannelBroadcaster.broadcast(
                status: "evaluated",
                column_id: column.id,
                quality_score: evaluation[:overall_score],
                evaluation_metrics: evaluation[:metrics]
              )
              Rails.logger.info("[BulkEvaluate] completed column_id=#{column_id} score=#{evaluation[:overall_score]}")
            rescue => e
              BulkRewriteLog.record(column, passed: false, score: nil, feedback: "採点できませんでした: #{e.message}")
              GenerationChannelBroadcaster.broadcast(
                column_id: column_id, status: "evaluation_failed", title: column.title,
                message: "「#{column.title}」を採点できませんでした。点数と本文は変わっていません。時間をおいてもう一度お試しください。"
              )
              Rails.logger.error("[BulkEvaluate] column_id=#{column_id} #{e.class}: #{e.message}")
            end
          end
        end
      end
    rescue => e
      Rails.logger.error("[BulkEvaluate] thread error #{e.class}: #{e.message}")
    end
  end

  def spawn_sequential_body_generation!(column_ids)
    ids = Array(column_ids).map(&:to_i).uniq
    return if ids.blank?

    Thread.new do
      Rails.application.executor.wrap do
        ActiveRecord::Base.connection_pool.with_connection do
          ids.each do |column_id|
            begin
              column = Column.find_by(id: column_id)
              next if column.nil? || column.generated_body?

              GenerateColumnBodyJob.clear_cancellation!(column_id)
              GenerateColumnBodyJob.perform_now(column_id)
            rescue => e
              Rails.logger.error("[BodyGeneration] column_id=#{column_id} #{e.class}: #{e.message}")
            end
          end
        end
      end
    rescue => e
      Rails.logger.error("[BodyGeneration] thread error #{e.class}: #{e.message}")
    end
  end
end