# 防犯カメラ記事の構成整理（2026-12-18 了承済みの定義）を1回で実行する。
#   DRY_RUN=1 ... bin/rails security:restructure   … 変更せず、予定だけ表示
#   DISABLE_SPRING=1 RAILS_ENV=production nohup bin/rails security:restructure > log/security_restructure.log 2>&1 &
# 何度実行しても同じ状態になる（済んだ作業は飛ばす。書き直しと新規作成は毎回行うので、再実行時は SKIP_GENERATE=1）。
namespace :security do
  desc "防犯カメラ記事の構成整理（親記事3本・統合2本・タイトル変更・一次情報・新規2本・書き直し30本）"
  task restructure: :environment do
    EnvFile.load!
    dry = ENV["DRY_RUN"].present?
    log = ->(msg) { puts "[security] #{msg}" }
    find = lambda do |slug|
      Column.find_by_param(slug) || abort("[security] 記事が見つかりません: #{slug}")
    end

    pillars = {
      "how-to-choose-security-cameras" => %w[
        security-camera-types-usage-guide indoor-outdoor-security-camera-separation-selection-guide
        security-camera-night-vision-ir security-camera-power-options-selection
        bousin-camera-network-wifi-wired-poe-lte security-camera-nvr-dvr-retention
        security-camera-how-many-cameras where-to-install-security-cameras-entrance-parking-dead-zones-priority
        domestic-vs-overseas-security-camera-selection
        what-is-needed-for-security-cameras-recording-wiring-installation-checklist
      ],
      "security-camera-install-flow" => %w[
        security-camera-install-cost-factors security-camera-quote-breakdown security-camera-quote-checklist
        security-camera-cheap-quote-risk security-camera-bulk-quote-vs-individual
        where-to-request-security-camera-installation-how-to-choose bohan-camera-installation-which-to-choose
        buyout-vs-maintenance-security-cameras security-camera-maintenance
        security-camera-ops-check-after-installation security-camera-multi-site
      ],
      "security-camera-selection-guide" => %w[
        security-camera-office security-camera-retail-store security-camera-factory-warehouse
        security-camera-school security-camera-hospital-care security-camera-parking-lot
      ]
    }

    titles = {
      "security-camera-quote-checklist" => "防犯カメラの見積依頼前に用意する情報チェックリスト",
      "security-camera-night-vision-ir" => "防犯カメラの夜間撮影｜赤外線とカラー暗視の見え方の違い",
      "security-camera-nvr-dvr-retention" => "防犯カメラの録画機（NVR/DVR）の選び方と保存日数の目安",
      "security-camera-power-options-selection" => "防犯カメラはコンセントなしでも使える？充電式・ソーラー・有線の選び方",
      "security-camera-bulk-quote-vs-individual" => "防犯カメラの一括見積と個別見積の違い｜選び方と注意点",
      "security-camera-cheap-quote-risk" => "防犯カメラの安い見積で業者を選ぶリスク｜確認すべき項目",
      "indoor-outdoor-security-camera-separation-selection-guide" => "防犯カメラは屋内用と屋外用で分けるべき？違いと選び方",
      "domestic-vs-overseas-security-camera-selection" => "防犯カメラは国内メーカーと海外メーカーどっち？価格と品質の違い",
      "buyout-vs-maintenance-security-cameras" => "防犯カメラは買い切りと保守付きどっち？費用と選び方",
      "security-camera-selection-guide" => "業種・施設別の防犯カメラ導入ガイド｜オフィス・店舗・工場・学校・病院"
    }

    # 「防犯カメラ 見積」を取り合っていた4本の狙う語句（手動指定＝夜間の自動決定で変えない）
    keywords = {
      "security-camera-quote-breakdown" => "防犯カメラ 見積 内訳",
      "security-camera-quote-checklist" => "防犯カメラ 見積 依頼",
      "security-camera-cheap-quote-risk" => "防犯カメラ 見積 安い",
      "what-is-needed-for-security-cameras-recording-wiring-installation-checklist" => "防犯カメラ 必要なもの"
    }

    merged = %w[security-camera-types-dome-bullet-ptz security-camera-wired-vs-wireless] # 転送先は config/column_redirects.yml

    # 一次情報：ご本人から伺った3行だけ。首都圏の行が入っていれば外す。
    insights = [
      "機器は、本体価格が安い海外製、施工業者向けの中間層、日本製の3区分から、用途と予算に合わせて選べる",
      "補助金の申請代行は、申請料無料・成果報酬（補助申請額の20%）で行っている",
      "受注の流れは、Web見積→仮契約→現地調査・詳細見積→補助金申請→本契約後に着手"
    ]

    new_articles = [
      ["防犯カメラ 設置 費用", "防犯カメラの設置費用の相場｜機器代・工事費・保守費の内訳"],
      ["防犯カメラ 補助金", "防犯カメラの補助金｜法人が使える制度と申請の流れ"]
    ]

    # --- 0. 事前確認（全部そろっているか） ---
    all_slugs = pillars.keys + pillars.values.flatten + merged
    all_slugs.each { |s| find.call(s) }
    log.call("対象記事 #{all_slugs.size}本をすべて確認しました")

    # --- 1. 一次情報 ---
    genre = ServiceGenre.find_by(client_id: nil, key: "security_camera") || abort("[security] ジャンル security_camera が見つかりません")
    current = genre.original_insights.to_s.split(/\r?\n/).map(&:strip).reject(&:empty?)
    updated = current.reject { |l| l.include?("首都圏") }
    updated += insights.reject { |l| updated.include?(l) }
    log.call("一次情報 変更前:\n#{current.join("\n")}\n[security] 一次情報 変更後:\n#{updated.join("\n")}")
    genre.update!(original_insights: updated.join("\n")) unless dry || updated == current

    # --- 2. 統合する2本を非公開に ---
    merged.each do |s|
      c = find.call(s)
      target = ColumnRedirects.target_for(s)
      abort("[security] 転送先が未設定です: #{s}") if target.blank?
      log.call("非公開: #{s} → 転送先 #{target}#{c.published? ? '' : '（非公開済み）'}")
      c.unpublish! if !dry && c.published?
    end

    # --- 3. 親子関係・タイトル・狙う語句 ---
    pillars.each do |pslug, children|
      p = find.call(pslug)
      p.update_columns(article_type: "pillar", parent_id: nil) unless dry
      children.each do |cslug|
        c = find.call(cslug)
        next if c.parent_id == p.id && c.article_type != "pillar"
        log.call("親子: #{cslug} → 親 #{pslug}")
        c.update_columns(parent_id: p.id, article_type: "child") unless dry
      end
    end
    titles.each do |slug, t|
      c = find.call(slug)
      next if c.title == t
      log.call("タイトル: #{c.title} → #{t}")
      c.update_columns(title: t) unless dry
    end
    keywords.each do |slug, k|
      c = find.call(slug)
      next if c.try(:target_keyword) == k && c.try(:target_keyword_source) == "manual"
      log.call("狙う語句: #{slug} #{c.try(:target_keyword)} → #{k}")
      c.update_columns(target_keyword: k, target_keyword_source: "manual") unless dry
    end

    if dry || ENV["SKIP_GENERATE"].present?
      log.call(dry ? "DRY_RUN のため、ここで終了（新規作成・書き直しは行っていません）" : "SKIP_GENERATE のため、新規作成・書き直しは行いません")
      next
    end

    # --- 4. 新規2本（親B、公開はしない） ---
    new_articles.each do |kw, title|
      if Column.where(genre: "security_camera", title: title).exists?
        log.call("新規: 作成済みのため飛ばします #{title}")
        next
      end
      Rake::Task["columns:create"].reenable
      Rake::Task["columns:create"].invoke("security_camera", "security-camera-install-flow", kw, title)
    end

    # --- 5. 書き直し30本（子記事→親記事の順。80点未満は元の本文のまま） ---
    rewrite = pillars.values.flatten + pillars.keys
    Rake::Task["columns:rewrite"].reenable
    Rake::Task["columns:rewrite"].invoke(rewrite.join(" "))
    log.call("ALL_DONE")
  end
end
