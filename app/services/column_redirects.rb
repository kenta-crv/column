# frozen_string_literal: true

# 統合・削除した記事のURLを、残す記事へ301で転送するための対応表。
# 対応表は config/column_redirects.yml（旧スラッグ: 転送先スラッグ）。
module ColumnRedirects
  PATH = Rails.root.join("config", "column_redirects.yml")

  module_function

  def target_for(slug)
    key = slug.to_s.strip.sub(%r{/+\z}, "")
    return nil if key.blank?

    target = map[key]
    target.present? && target != key ? target : nil
  end

  def map
    @map = nil if Rails.env.development?
    @map ||= begin
      data = PATH.exist? ? YAML.safe_load(PATH.read, permitted_classes: [], aliases: false) : {}
      data.is_a?(Hash) ? data.transform_keys(&:to_s).transform_values(&:to_s) : {}
    end
  end
end
