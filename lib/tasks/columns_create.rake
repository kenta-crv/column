# 新しい記事を1本作って本文を生成する（管理画面で記事を作って「本文生成」するのと同じ処理）。
# 公開はしない（レビュー待ちのまま）。確認後に公開する。
#   DISABLE_SPRING=1 RAILS_ENV=production bin/rails "columns:create[ジャンルキー,親記事のスラッグ,狙う語句,タイトル]"
namespace :columns do
  desc "新しい子記事を作って本文を生成する（公開はしない）"
  task :create, [:genre, :parent, :keyword, :title] => :environment do |_t, args|
    EnvFile.load!
    parent = args[:parent].present? ? Column.find_by_param(args[:parent]) : nil
    abort "[create] 親記事が見つかりません: #{args[:parent]}" if args[:parent].present? && parent.nil?

    column = Column.create!(
      title: args[:title].to_s.strip,
      keyword: args[:keyword].to_s.strip,
      genre: args[:genre].to_s.strip,
      article_type: "child",
      parent_id: parent&.id,
      status: "draft",
      language: "ja"
    )
    column.update_columns(target_keyword: args[:keyword].to_s.strip, target_keyword_source: "manual") if column.has_attribute?(:target_keyword)
    started = Time.current
    begin
      column.update_columns(generation_status: "generating")
      GptGenerationLocale.with_language(column) { SeoArticlePipeline.generate!(column) }
      column.reload.update_columns(generation_status: "completed")
      puts "[create] id=#{column.id} #{column.title}: 作成しました score=#{column.quality_score} slug=#{column.code} (#{(Time.current - started).round}秒)"
    rescue StandardError => e
      column.update_columns(generation_status: "failed")
      puts "[create] id=#{column.id} #{column.title}: 失敗 #{e.class}: #{e.message.truncate(300)}"
    end
  end
end
