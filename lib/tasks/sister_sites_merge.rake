# frozen_string_literal: true

# Okurite・Meetia・Recrivo の、狙う語が重なる記事62本を非公開にする（2026-12-28 了承済み）。
# 転送先は config/column_redirects.yml の「2026-12-28」の3つの見出しから読む。記事のデータは消さない。
#   DRY_RUN=1 RAILS_ENV=production bin/rails sister_sites:merge … 変更せず予定だけ表示
#   RAILS_ENV=production bin/rails sister_sites:merge           … 実行（元の状態を log/sister_sites_merge_backup.json に保存）
#   RAILS_ENV=production bin/rails sister_sites:restore         … 元に戻す（転送設定も戻す必要あり）
namespace :sister_sites do
  backup_path = -> { Rails.root.join("log", "sister_sites_merge_backup.json") }

  desc "Okurite・Meetia・Recrivo の重なる記事62本を非公開にし、親子関係を残す記事へ付け替える"
  task merge: :environment do
    dry = ENV["DRY_RUN"].present?
    log = ->(msg) { puts "[sister_sites] #{msg}" }
    genres = { "Okurite" => "app", "Meetia" => "ai_sales_agent", "Recrivo" => "ai_interview" }

    pairs = []
    site = nil
    ColumnRedirects::PATH.each_line do |line|
      if line.start_with?("# ---")
        site = line[/\A# --- (Okurite|Meetia|Recrivo): .*（2026-12-28）/, 1]
      elsif site && (m = line.match(/\A([\w-]+):\s*([\w-]+)\s*\z/))
        pairs << [site, m[1], m[2]]
      end
    end
    abort("[sister_sites] 対象が62本ではありません（#{pairs.size}本）") unless pairs.size == 62

    # 転送が効くこと、残す記事が公開中であることを、変更の前にすべて確かめる
    columns = {}
    problems = []
    pairs.each do |name, from, to|
      [from, to].each { |slug| columns[slug] ||= Column.find_by(code: slug) || Column.find_by_param(slug) }
      problems << "見つかりません: #{from}" if columns[from].nil?
      problems << "残す記事が見つかりません: #{to}" if columns[to].nil?
      next if columns[from].nil? || columns[to].nil?

      keys = GenreRegistry.equivalent_keys(genres.fetch(name)).map(&:to_s)
      [from, to].each do |slug|
        problems << "#{name}以外の記事です: #{slug}（#{columns[slug].genre}）" unless keys.include?(columns[slug].genre.to_s)
      end
      problems << "残す記事が公開されていません: #{to}" unless columns[to].published?
      problems << "転送先が違います: #{from}" unless ColumnRedirects.target_for(from) == to
    end
    abort("[sister_sites] 中止:\n#{problems.uniq.join("\n")}") if problems.any?

    targets = pairs.to_h { |_, from, to| [columns[from].id, columns[to]] }
    retiring = pairs.map { |_, from, _| columns[from] }
    # 以前の統合で転送済みになった記事を親にしたままの記事も、残す記事へ付け替える
    all_keys = genres.values.flat_map { |g| GenreRegistry.equivalent_keys(g).map(&:to_s) }.uniq
    published = Column.where(genre: all_keys).where.not(id: targets.keys).to_a.select(&:published?)
    published.map(&:parent_id).compact.uniq.each do |parent_id|
      next if targets.key?(parent_id)

      parent = Column.find_by(id: parent_id)
      slug = parent && ColumnRedirects.target_for(parent.code)
      next if slug.blank?

      to = Column.find_by(code: slug) || Column.find_by_param(slug)
      abort("[sister_sites] 中止: 親記事の転送先が見つからないか非公開です: #{parent.code} → #{slug}") unless to&.published?
      targets[parent_id] = to
    end
    children = published.select { |c| targets.key?(c.parent_id) }

    unless dry || File.exist?(backup_path.call)
      rows = (retiring + children).uniq.map do |c|
        { id: c.id, code: c.code, published_at: c.published_at&.iso8601(6), parent_id: c.parent_id, article_type: c.article_type }
      end
      File.write(backup_path.call, JSON.pretty_generate(rows))
      log.call("元の状態を保存しました: #{backup_path.call}（#{rows.size}件）")
    end

    # 親が非公開になる記事は、親の転送先の記事へ付け替える。転送先が子記事なら、その親までたどる。
    # たどった先が自分自身なら、その記事を親記事にする。変更前の親子関係で全件の行き先を決めてから反映する
    parent_after = lambda do |column|
      seen = []
      current = column
      while current.parent_id.present? && !seen.include?(current.id)
        seen << current.id
        parent = targets[current.parent_id] || Column.find(current.parent_id)
        return nil if parent.id == column.id
        break if parent.id == current.id

        current = parent
      end
      current.id == column.id ? nil : current
    end
    plan = children.map { |c| [c, parent_after.call(c)] }
    wrong = plan.select { |_, parent| parent && (!parent.published? || targets.key?(parent.id) || ColumnRedirects.target_for(parent.code)) }
    abort("[sister_sites] 中止: 公開されない記事が親になります:\n#{wrong.map { |c, parent| "#{c.code} → #{parent.code}" }.join("\n")}") if wrong.any?

    plan.each do |c, parent|
      log.call("親の付け替え: #{c.code} → #{parent ? parent.code : '親なし（親記事にする）'}")
      next if dry

      parent ? c.update_columns(parent_id: parent.id) : c.update_columns(parent_id: nil, article_type: "pillar")
    end

    count = 0
    pairs.each do |name, from, to|
      c = columns[from]
      log.call("#{name} 非公開: #{from} → #{to}#{c.published? ? '' : '（非公開済み）'}")
      next unless c.published?

      count += 1
      c.unpublish! unless dry
    end
    log.call("#{dry ? '予定' : '完了'}: 非公開 #{count}本、親の付け替え #{children.size}本")
  end

  desc "sister_sites:merge の前の公開状態と親子関係に戻す"
  task restore: :environment do
    JSON.parse(File.read(backup_path.call)).each do |row|
      Column.find(row["id"]).update_columns(
        published_at: row["published_at"] && Time.zone.parse(row["published_at"]),
        parent_id: row["parent_id"], article_type: row["article_type"]
      )
      puts "[sister_sites] 戻しました: #{row['code']}"
    end
  end
end
