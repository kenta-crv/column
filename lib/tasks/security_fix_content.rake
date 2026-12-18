# 防犯カメラ記事の内容チェックで見つかった問題を直す（2026-12-19）。
# 1. 同じ記事の中で、まったく同じ文が2回以上出てくる場合、2回目以降を削除
# 2. 出典のない「カメラ1台20,000円〜、工事費1台あたり30,000円〜」の目安を含む文を削除
#    （他の記事の出典付きの相場と食い違い、根拠を示せないため）
# 変更前の本文は tmp/security_fix_backup_日時.json に保存する。
#   DRY_RUN=1 ... bin/rails security:fix_content   … 変更せず、消す文だけ表示
namespace :security do
  desc "防犯カメラ記事の重複文と出典のない価格目安を取り除く"
  task fix_content: :environment do
    EnvFile.load!
    dry = ENV["DRY_RUN"].present?
    unsourced = /20,000円.{0,30}30,000円|30,000円.{0,30}20,000円/
    backup = {}
    total = 0

    Column.where(genre: "security_camera").find_each do |c|
      next if c.body.blank?
      seen = {}
      removed = []
      lines = c.body.split("\n", -1).map do |line|
        next line if line.match?(/\A\s*(#|\||!\[)/) # 見出し・表・画像はそのまま
        prefix = line[/\A\s*(?:[-*]\s+(?:\[[ x]\]\s+)?|\d+\.\s+)?/].to_s
        rest = line[prefix.size..].to_s
        sentences = rest.split(/(?<=。)/)
        kept = sentences.reject do |s|
          key = s.strip
          drop = false
          if key.match?(unsourced) && !key.match?(/［\d+］|\[\d+\]/)
            drop = true
          elsif key.length > 25 && seen[key]
            drop = true
          end
          seen[key] = true if key.length > 25
          removed << key if drop
          drop
        end
        next line if kept.size == sentences.size
        text = kept.join.strip
        text.empty? ? nil : "#{prefix}#{text}"
      end.compact
      next if removed.empty?
      total += 1
      puts "[fix] id=#{c.id} #{c.code}（#{removed.size}か所）"
      removed.each { |r| puts "    - #{r.truncate(120)}" }
      next if dry
      backup[c.id] = c.body
      c.update_columns(body: lines.join("\n").gsub(/\n{3,}/, "\n\n"), updated_at: Time.current)
    end

    unless dry || backup.empty?
      path = Rails.root.join("tmp", "security_fix_backup_#{Time.current.strftime('%Y%m%d%H%M%S')}.json")
      File.write(path, JSON.pretty_generate(backup))
      puts "[fix] 変更前の本文を保存しました: #{path}"
    end
    puts "[fix] #{dry ? '（DRY_RUN）' : ''}対象 #{total}本 DONE"
  end
end
