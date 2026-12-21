# frozen_string_literal: true

# ジャンルごとの記事サイトマップ。ブランドサイト（例: japan-export.pro）は /columns 以下を Drafity に転送しているため、
# https://japan-export.pro/columns/sitemap.xml でこのジャンルの公開記事（日本語・英語）を一覧にする。
# URLはブラウザ側のホスト（X-Forwarded-Host）で組み立てる（XMLは nginx の文字置換の対象外のため）。
class ColumnSitemapsController < ApplicationController
  def show
    genre_key = params[:genre].to_s
    return head(:not_found) unless accessible_public_genre?(genre_key)

    host = public_request_host
    brand = !platform_host?(host)
    @entries = Column.publicly_listed
                     .where(genre: GenreRegistry.equivalent_keys(genre_key))
                     .order(Arel.sql("COALESCE(content_updated_at, updated_at) DESC"))
                     .limit(5000)
                     .map do |c|
      slug = c.public_code.presence || c.code.presence || c.id
      en = Column.normalize_language(c.language) == "en"
      path = if brand
               en ? "/en/columns/#{slug}" : "/columns/#{slug}"
             else
               en ? "/en/#{genre_key}/columns/#{slug}" : "/#{genre_key}/columns/#{slug}"
             end
      { loc: "https://#{host}#{path}", lastmod: (c.content_updated_at || c.updated_at)&.iso8601 }
    end
    render formats: :xml, layout: false
  end
end
