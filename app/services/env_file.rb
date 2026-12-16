# frozen_string_literal: true

# 本番の .env は systemd（drafity.service）がWebの起動時にだけ読み込むため、
# cron や手で実行する bin/rails（rake）では .env の値が入っていない。
# rake タスクの先頭でこれを呼び、Webと同じ設定（GOOGLE_CLIENT_ID や SECRET_KEY_BASE など）で動かす。
module EnvFile
  KEY = /\A[A-Za-z_][A-Za-z0-9_]*\z/

  module_function

  # 既に入っている値は上書きしない
  def load!(path = Rails.root.join(".env"))
    return 0 unless File.exist?(path)

    count = 0
    File.foreach(path) do |raw|
      line = raw.strip
      next if line.empty? || line.start_with?("#")

      key, value = line.sub(/\Aexport\s+/, "").split("=", 2)
      next if value.nil? || !key.to_s.strip.match?(KEY)

      key = key.strip
      value = value.strip
      if value.length >= 2 && ((value.start_with?('"') && value.end_with?('"')) || (value.start_with?("'") && value.end_with?("'")))
        value = value[1..-2]
      end
      next if ENV.key?(key)

      ENV[key] = value
      count += 1
    end
    count
  end
end
