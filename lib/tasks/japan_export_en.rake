# frozen_string_literal: true

# japan-export.pro の英語記事（親3本＋子14本）を1回で作る。
#   bin/rails japan_export:create_en            … 作成（公開はしない）
#   DRY_RUN=1 bin/rails japan_export:create_en  … 何をするかの表示だけ
# 一次情報はユーザーが記事用に伝えた4つの事実だけを英語で登録する（それ以外は足さない）。
# 同じタイトルの記事がすでに本文ありで存在する場合は作り直さない（途中で止まっても再実行できる）。
namespace :japan_export do
  desc "japan-export.pro の英語記事17本を作成（非公開）"
  task create_en: :environment do
    EnvFile.load!
    dry = ENV["DRY_RUN"].present?
    genre_key = "japan_export"

    insights = [
      "JAPAN Export connects overseas companies that want to source Japanese used cars with Japanese used car dealers who can supply them.",
      "On JAPAN Export, overseas companies browse the vehicle list, save cars to favorites and send a match request; Japanese dealers who can supply the car then offer to provide it.",
      "After a dealer makes an offer, both companies negotiate through in-platform messages with automatic translation.",
      "On JAPAN Export, browsing and favorites are free; match requests and messaging require the Standard plan at USD 699 per month."
    ]

    plan = [
      { title: "How to Import Used Cars from Japan: A Guide for Dealers and Importers", keyword: "import used cars from japan", children: [
        ["Japanese Car Auctions vs Exporter Stock: Which Should Importers Use?", "japan car auction vs exporter"],
        ["Paying a Japanese Car Exporter Safely: Payment Methods and Scam Warning Signs", "japanese car exporter scam"],
        ["RoRo vs Container Shipping from Japan: Costs, Transit Times and Risks", "roro vs container shipping japan"],
        ["Export Documents for Used Cars from Japan: What Importers Need", "used car export documents japan"],
        ["How to Choose a Reliable Japanese Used Car Exporter", "reliable japanese used car exporter"]
      ] },
      { title: "How to Import a Car from Japan to Tanzania: Rules, Taxes and Steps", keyword: "import car from japan to tanzania", children: [
        ["Tanzania Car Import Tax: Duties and Extra Charges for Older Vehicles", "tanzania car import tax"],
        ["Pre-Shipment Inspection for Japanese Cars Shipped to Tanzania", "tanzania pre shipment inspection"],
        ["Clearing a Car at Dar es Salaam Port: Process and Documents", "car clearing dar es salaam port"],
        ["Best Japanese Used Cars for Tanzania: Choosing Models That Sell", "best japanese cars for tanzania"]
      ] },
      { title: "How to Start a Used Car Import Business with Cars from Japan", keyword: "start used car import business", children: [
        ["How to Start a Used Car Import Business in Tanzania", "used car import business tanzania"],
        ["Landed Cost and Pricing: How Car Importers Calculate Profit", "car import landed cost"],
        ["Which Japanese Used Cars Sell Best? Using Export Data to Choose Stock", "best selling japanese used cars export"],
        ["Buying Multiple Cars from Japan: Bulk Orders and Shared Containers", "buy multiple cars from japan"]
      ] }
    ]

    # 1. 一次情報（英語4行）を登録
    genre = ServiceGenre.order(:id).find_by(key: genre_key)
    abort "[japan_export] ジャンル japan_export の設定（ServiceGenre）が見つかりません。作成は行っていません。" unless genre
    current = genre.original_insights.to_s.split(/\r?\n/).map(&:strip).reject(&:empty?)
    missing = insights.reject { |l| current.include?(l) }
    puts "[japan_export] 一次情報: 既存#{current.size}行、追加#{missing.size}行"
    current.each { |l| puts "  既存: #{l.truncate(120)}" }
    genre.update!(original_insights: (current + missing).join("\n")) unless dry || missing.empty?

    find_or_build = lambda do |title, keyword, type, parent|
      col = Column.where(genre: genre_key, title: title).order(:id).first
      if col.nil?
        puts "[japan_export] 新規 #{type}: #{title}"
        next nil if dry

        col = Column.create!(title: title, keyword: keyword, genre: genre_key, article_type: type,
                             parent_id: parent&.id, status: "draft", language: "en")
      else
        puts "[japan_export] 既存 #{type} id=#{col.id}: #{title}"
        next col if dry

        col.update_columns(parent_id: parent&.id, article_type: type, language: "en")
      end
      col.update_columns(target_keyword: keyword, target_keyword_source: "manual") if col.has_attribute?(:target_keyword)
      col
    end

    generate = lambda do |col|
      return if col.nil?
      if Column.with_generated_body.where(id: col.id).exists?
        puts "[japan_export] id=#{col.id} 本文作成済みのため飛ばします: #{col.title}"
        return
      end
      started = Time.current
      begin
        col.update_columns(generation_status: "generating")
        GptGenerationLocale.with_language(col) { SeoArticlePipeline.generate!(col) }
        col.reload.update_columns(generation_status: "completed", published_at: nil)
        puts "[japan_export] id=#{col.id} 作成 score=#{col.quality_score} slug=#{col.code} (#{(Time.current - started).round}秒) #{col.title}"
      rescue StandardError => e
        col.update_columns(generation_status: "failed")
        puts "[japan_export] id=#{col.id} 失敗 #{e.class}: #{e.message.truncate(300)} #{col.title}"
      end
    end

    # 2. 親を先に枠だけ作り、子を作成 → 最後に親の本文を作成（親は子の一覧を見て書く）
    pillars = plan.map do |p|
      pillar = find_or_build.call(p[:title], p[:keyword], "pillar", nil)
      kids = p[:children].map { |t, kw| find_or_build.call(t, kw, "child", pillar) }
      [pillar, kids]
    end
    next if dry

    pillars.each { |_pillar, kids| kids.each { |c| generate.call(c) } }
    pillars.each { |pillar, _kids| generate.call(pillar) }

    ids = pillars.flat_map { |pl, kids| [pl, *kids] }.compact.map(&:id)
    puts "[japan_export] 完了: #{Column.where(id: ids).with_generated_body.count}/#{ids.size}本に本文あり（すべて非公開）"
  end
end
