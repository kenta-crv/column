# 防犯カメラ記事から「補助金の申請代行（申請料無料・成果報酬20%）」の記述を取り除く（2026-12-19 指示：前面に出さない）。
# 1. 見出しに「代行」を含む小見出し（###）は、その節ごと削除
# 2. 本文・箇条書きで「代行」「成果報酬」を含む文（。区切り）を削除。空になった段落・箇条書き、該当する表の行は行ごと削除
# 3. ジャンルの一次情報から申請代行の行を外す（今後の記事に入らないように）
# 変更前の本文は tmp/security_agency_backup_日時.json に保存する。
#   DRY_RUN=1 ... bin/rails security:strip_agency   … 変更せず、消す文だけ表示
namespace :security do
  desc "防犯カメラ記事から補助金申請代行の記述を取り除く"
  task strip_agency: :environment do
    EnvFile.load!
    dry = ENV["DRY_RUN"].present?
    pattern = /代行|成果報酬/
    backup = {}
    total = 0

    strip = lambda do |body|
      out = []
      skip_level = nil
      removed = []
      body.to_s.split("\n", -1).each do |line|
        if (h = line.match(/\A(\#{2,3})\s/))
          level = h[1].size
          skip_level = nil if skip_level && level <= skip_level
          if level == 3 && line.include?("代行")
            skip_level = 3
            removed << "【節ごと削除】#{line.strip}"
            next
          end
        end
        if skip_level
          removed << line.strip unless line.strip.empty?
          next
        end
        unless line.match?(pattern)
          out << line
          next
        end
        prefix = line[/\A\s*(?:[-*]\s+(?:\[[ x]\]\s+)?|\d+\.\s+|\|)?/].to_s
        if line.lstrip.start_with?("|")
          removed << line.strip # 表の行は行ごと削除
          next
        end
        rest = line[prefix.size..].to_s
        kept = rest.split(/(?<=。)/).reject { |s| s.match?(pattern) }.join.strip
        removed << line.strip
        out << "#{prefix}#{kept}" unless kept.empty?
      end
      text = out.join("\n").gsub(/\n{3,}/, "\n\n")
      [text, removed]
    end

    Column.where(genre: "security_camera").find_each do |c|
      next if c.body.blank? || !c.body.match?(pattern)
      new_body, removed = strip.call(c.body)
      next if removed.empty?
      total += 1
      puts "[agency] id=#{c.id} #{c.code}（#{removed.size}か所）"
      removed.each { |r| puts "    - #{r.truncate(120)}" }
      next if dry
      backup[c.id] = c.body
      c.update_columns(body: new_body, updated_at: Time.current)
    end

    genre = ServiceGenre.find_by(client_id: nil, key: "security_camera")
    if genre
      lines = genre.original_insights.to_s.split(/\r?\n/)
      kept = lines.reject { |l| l.match?(pattern) }
      %i[strong_points columns_index_description].each do |attr|
        v = genre.try(attr).to_s
        puts "[agency] 確認: ジャンルの #{attr} にも代行の記述があります（記事生成には使われていません）: #{v[/[^。\n]*(?:代行|成果報酬)[^。\n]*/]}" if v.match?(pattern)
      end
      if kept.size != lines.size
        puts "[agency] 一次情報から外す行: #{(lines - kept).join(' / ')}"
        genre.update!(original_insights: kept.join("\n")) unless dry
      end
    end

    unless dry || backup.empty?
      path = Rails.root.join("tmp", "security_agency_backup_#{Time.current.strftime('%Y%m%d%H%M%S')}.json")
      File.write(path, JSON.pretty_generate(backup))
      puts "[agency] 変更前の本文を保存しました: #{path}"
    end
    puts "[agency] #{dry ? '（DRY_RUN）' : ''}対象 #{total}本 DONE"
  end
end
