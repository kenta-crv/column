# frozen_string_literal: true

# 途中で止まった記事を、自動で続きから再開する。
#   ・AIの混雑・残高切れで待っている記録は、決めた時刻になったら再開する
#   ・サーバーの再起動で途切れた記録（作成中のまま動きがないもの）も再開する
# 1分ごとに確かめる。サーバーが複数あっても、1つの記録を同時に動かさない（先に取った方だけが進める）
module ArticleResumer
  INTERVAL = 60
  STALE_AFTER = 20.minutes

  module_function

  def ensure_started
    return if Rails.env.test? || (@pid == Process.pid && @thread&.alive?)

    @pid = Process.pid
    @thread = Thread.new do
      loop do
        sleep INTERVAL
        begin
          Rails.application.executor.wrap { tick }
        rescue StandardError => e
          Rails.logger.error("[ArticleResumer] #{e.class}: #{e.message}")
        end
      end
    end
  end

  def tick
    return unless ArticleRun.ready?

    while (run = claim)
      resume(run)
    end
  end

  def claim
    due = ArticleRun.where(kind: "waiting").where("retry_at <= ?", Time.current)
                    .or(ArticleRun.where(kind: "running").where("updated_at < ?", STALE_AFTER.ago))
    due.order(:id).limit(5).each do |run|
      taken = ArticleRun.where(id: run.id, kind: run.kind, updated_at: run.updated_at).update_all(kind: "running", updated_at: Time.current)
      return run.reload if taken == 1
    end
    nil
  end

  def resume(run)
    column = run.column
    return run.update!(kind: "stopped", message: "記事が削除されています") if column.nil?

    improve = run.progress.to_h["improve"] == true
    column.update_columns(generation_status: "generating")
    begin
      GptGenerationLocale.with_language(column) do
        SeoArticlePipeline.generate!(column, strict: run.strict, **(improve ? { improve: run } : { resume: run }))
      end
    rescue SeoArticleFlow::WaitError, GenerationQuota::ExceededError
      return
    rescue StandardError => e
      Rails.logger.warn("[ArticleResumer] run=#{run.id} #{e.class}: #{e.message}")
    end
    column.reload.update_columns(generation_status: "completed")
    GenerationChannelBroadcaster.broadcast(column)
    return if improve

    # 新しい記事は画像の用意まで進める。AI主導生成の途中なら、次の記事へ進める
    GenerateColumnBodyJob.perform_now(column.id) if !run.strict && column.generated_body?
    autonomous = run.reload.progress.to_h["autonomous_run_id"]
    AutonomousContentRun.advance_after_column_generated!(autonomous, column.id) if autonomous
  end
end
