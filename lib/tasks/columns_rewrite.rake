# 管理画面の「選択項目の本文を書き直す」と同じ処理を、コマンドから実行する。
#   DISABLE_SPRING=1 RAILS_ENV=production bin/rails "columns:rewrite[causes-of-ai-article-failure-in-search-ranking]"
#   （記事のIDまたはスラッグ。複数はスペース区切り）
# 80点未満なら本文は差し替えず、元の本文のまま残す。書き直す前の本文は「元に戻す」用に保存する。
namespace :columns do
  desc "記事の本文を新しい生成の仕組みで書き直す（80点未満なら差し替えない）"
  task :rewrite, [:targets] => :environment do |_t, args|
    EnvFile.load!
    args[:targets].to_s.split(/\s+/).reject(&:blank?).each do |token|
      column = Column.find_by_param(token)
      if column.nil?
        puts "[rewrite] #{token}: 記事が見つかりません"
        next
      end

      started = Time.current
      begin
        column.update_columns(generation_status: "generating")
        GptGenerationLocale.with_language(column) { SeoArticlePipeline.generate!(column, strict: true) }
        column.reload.update_columns(generation_status: "completed")
        BulkRewriteLog.record(column, passed: true, score: column.quality_score)
        puts "[rewrite] id=#{column.id} #{column.title}: 差し替えました score=#{column.quality_score} keyword=#{column.try(:target_keyword)} (#{(Time.current - started).round}秒)"
      rescue SeoArticlePipeline::QualityGateError => e
        column.update_columns(generation_status: "completed")
        BulkRewriteLog.record(column, passed: false, score: e.score, feedback: e.feedback)
        puts "[rewrite] id=#{column.id} #{column.title}: #{e.score}点のため、差し替え案として保存しました（公開中の本文は変えていません。管理画面の「生成の記録」で採用できます）（#{e.feedback.to_s.truncate(300)}）"
      rescue StandardError => e
        column.update_columns(generation_status: "completed")
        BulkRewriteLog.record(column, passed: false, score: nil, feedback: "#{e.class}: #{e.message}".truncate(300))
        puts "[rewrite] id=#{column.id} #{column.title}: 失敗 #{e.class}: #{e.message.truncate(300)}"
      end
    end
  end
end
