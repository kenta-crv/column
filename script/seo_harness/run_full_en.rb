# 本番の SeoArticlePipeline.generate!(column, strict: true) を、そのままローカルで最後まで動かす。
# 1回の実行は180秒で止まるため、APIの応答をキャッシュし、同じ呼び出しはキャッシュから返して続きから進める。
#   RUN=名前 KEYWORD=狙う語句 TITLE=... TYPE=child ruby run_full.rb
require "digest"; require "fileutils"
src = File.read(File.expand_path("~/harness/run_pipeline.rb")); eval(src.split("col = Column.new").first)
module GptGenerationLocale; def self.english?; true; end; def self.toc_heading; "Contents"; end; end
class Column; def language; "en"; end; end
RUN = ENV.fetch("RUN"); DIR = File.expand_path("~/harness/full_#{RUN}"); FileUtils.mkdir_p("#{DIR}/cache")
$count = Hash.new(0); $lock = Mutex.new
class << SeoArticlePipeline
  alias_method :live_post_json, :post_json
  def post_json(url, payload, read_timeout:, headers: nil)
    base = Digest::SHA256.hexdigest(url + JSON.generate(payload))[0, 24]
    n = $lock.synchronize { c = $count[base]; $count[base] += 1; c }
    f = "#{DIR}/cache/#{base}_#{n}.json"
    return JSON.parse(File.read(f)) if File.exist?(f)
    r = live_post_json(url, payload, read_timeout: read_timeout, headers: headers)
    File.write(f, JSON.generate(r)) if r && r.dig("choices", 0, "finish_reason") != "length"
    r
  end
  def fetch_page_outline(*); nil; end # 手元では上位ページを取得できない（本番では取得する）
  def resolve_genre(*); { code: ENV.fetch("GENRE_CODE", "ai_article"), sub_key: nil, genre_data: { keywords: ENV.fetch("GENRE_KEYWORDS", "AI記事生成,SEO記事,ピラー記事,クラスター記事,コンテンツSEO,E-E-A-T,オウンドメディア,記事量産,AIライティング,コンテンツ資産化,SEO記事 生成AI,AI 記事作成 ツール,SEO記事 量産").split(",") }, sub_data: nil, category: ENV.fetch("GENRE_LABEL", "AI記事生成") }; end
end
module BulkRewriteLog; def self.keep_previous_body(*); end; end
class Column
  attr_accessor :target_keyword, :target_keyword_source, :client_id
  def has_attribute?(a); %i[target_keyword].include?(a.to_sym); end
  def persisted?; false; end
  def assign_attributes(h); h.each { |k, v| send("#{k}=", v) }; end
  def body; "old"; end
end
module ColumnKeywordSelector; def self.choose(c); { keyword: "（毎晩の決定が無い場合）", source: "keyword_field" }; end; end
col = Column.new(id: nil, title: ENV.fetch("TITLE"), keyword: ENV["KEYWORD_FIELD"], prompt: nil, article_type: ENV.fetch("TYPE", "child"))
col.target_keyword = ENV.fetch("KEYWORD"); col.target_keyword_source = "search_console"
t = Time.now
begin
  SeoArticlePipeline.generate!(col, strict: true)
  File.write("#{DIR}/body.md", col.saved[:body]); File.write("#{DIR}/eval.json", JSON.pretty_generate(col.saved[:evaluation_metrics] || {}))
  puts "DONE score=#{col.saved[:quality_score]} chars=#{col.saved[:body].size} keyword=#{col.target_keyword} (#{(Time.now - t).round}s)"
rescue SeoArticlePipeline::QualityGateError => e
  puts "GATE #{e.score} #{e.feedback}"
end
