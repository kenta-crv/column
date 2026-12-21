# frozen_string_literal: true

# japan-export.pro 英語記事の手直し（参考資料の日本語表記を英語にする・5346の証明書の説明の誤りを直す）。
#   DRY_RUN=1 bin/rails japan_export:fix_en  … 変更箇所の表示だけ
#   bin/rails japan_export:fix_en            … 実行（tmp/ にバックアップを保存）
namespace :japan_export do
  task fix_en: :environment do
    dry = ENV["DRY_RUN"].present?
    ref_map = {
      "国税庁（National Tax Agency）— 法人番号公表サイト" => "National Tax Agency — Corporate Number Publication Site",
      "国税庁（National Tax Agency）" => "National Tax Agency",
      "IPA（独立行政法人情報処理推進機構）— ビジネスメール詐欺のパターンとは" => "Information-technology Promotion Agency, Japan (IPA) — Common Business Email Compromise Patterns",
      "日本税関（Customs）『5502 Customs Procedures for Exporting Used Vehicles』" => "Japan Customs — 5502 Customs Procedures for Exporting Used Vehicles",
      "国土交通省 東北運輸局『自動車の登録（抹消登録　輸出に関する手続き）』" => "Tohoku District Transport Bureau, MLIT — Vehicle Deregistration and Export Procedures",
      "日本税関（Customs）『５００６ 自動車の輸出通関手続』" => "Japan Customs — 5006 Export Customs Procedures for Automobiles",
      "経済産業省・環境省『End of Life Vehicle (ELV) Recycling Law』" => "Ministry of Economy, Trade and Industry / Ministry of the Environment — End of Life Vehicle (ELV) Recycling Law",
      "公益財団法人 自動車リサイクル促進センター（JARC）『中古車輸出に伴う自動車リサイクル料金返還に係る手数料改定のお知らせ』" => "Japan Automobile Recycling Promotion Center (JARC) — Revised Fees for Recycling Fee Refunds on Used Car Exports",
      "組合入会申込書類" => "Membership Application Documents",
      "新しい抹消登録制度について" => "About the New Deregistration System",
      "警察庁／警視庁" => "National Police Agency / Tokyo Metropolitan Police Department",
      "JETRO（日本貿易振興機構）" => "Japan External Trade Organization (JETRO)",
      "経済産業省（METI）" => "Ministry of Economy, Trade and Industry (METI)",
      "国土交通省（地方運輸局）" => "Ministry of Land, Infrastructure, Transport and Tourism (Regional Transport Bureau)",
      "Japan Customs（税関）" => "Japan Customs",
      "国税庁／JETRO" => "National Tax Agency / JETRO",
      "No.6551 輸出取引の免税" => "No.6551 Tax Exemption for Export Transactions",
      "2024年の中古車輸出、前年比2％増の156万台" => "Used Car Exports in 2024 Up 2% Year on Year to 1.56 Million Units",
      "（" => " (", "）" => ")"
    }
    body_fixes = {
      5346 => [
        [/For a registered vehicle, Japan Customs describes a process in which the exporter first notifies the intention to export and obtains a Certificate of Notice of Planned Export\.( ?(?:\[\d+\] ?)*)The notice is needed for export procedures involving a deregistered vehicle\.( ?(?:\[\d+\])*)/,
         "For a vehicle that is still registered in Japan, export temporary deregistration produces a Certificate of Registration Deletion. For a vehicle that has already been deregistered, the exporter obtains a Certificate of Notice of Planned Export instead.\\2"],
        [/Obtain the Certificate of Notice of Planned Export for a registered vehicle where the procedure applies\./,
         "Obtain the applicable certificate: a Certificate of Registration Deletion for a registered vehicle, or a Certificate of Notice of Planned Export for a vehicle already deregistered."]
      ]
    }

    backup = {}
    Column.where(genre: "japan_export", language: "en").find_each do |col|
      body = col.body.to_s
      idx = body.index(/^## References/)
      head = idx ? body[0...idx] : body
      refs = idx ? body[idx..] : ""
      new_refs = refs.dup
      ref_map.each { |from, to| new_refs = new_refs.gsub(from, to) }
      new_head = head.dup
      Array(body_fixes[col.id]).each do |re, rep|
        before = new_head
        new_head = new_head.sub(re, rep)
        puts "[fix_en] id=#{col.id} 本文の修正: #{before == new_head ? '該当なし' : '適用'} (#{re.source[0, 50]}…)"
      end
      new_body = new_head + new_refs
      next if new_body == body

      left = new_refs.scan(/[\p{Hiragana}\p{Katakana}\p{Han}]+/).uniq
      puts "[fix_en] id=#{col.id} 変更あり。参考資料に残る日本語: #{left.empty? ? 'なし' : left.join(' ')}"
      backup[col.id] = body
      col.update_columns(body: new_body) unless dry
    end
    unless dry || backup.empty?
      path = Rails.root.join("tmp", "japan_export_fix_en_backup_#{Time.current.strftime('%Y%m%d%H%M%S')}.json")
      File.write(path, JSON.pretty_generate(backup))
      puts "[fix_en] バックアップ: #{path}"
    end
    puts "[fix_en] #{dry ? '下見' : '完了'}: #{backup.size}本"
  end
end
