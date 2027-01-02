# 手元で、本番と同じ SeoArticleFlow を最後まで動かす（データベースと本番のサイトには触れない）。
# AIの返事は保存し、途中で止まっても同じ命令で続きから進む。済んだ分の費用は二度かからない。
#   RUN=名前 TITLE=... KEYWORD=... PAGES_DIR=... ruby run_flow.rb （英語の記事は LANG_EN=1、韓国語は FLOW_LANG=ko、繁体字は FLOW_LANG=zh-TW を付ける）
# 手元からは検索上位の記事を直接開けないため、最後まで読んで書き起こした内容を PAGES_DIR の p1.txt〜p3.txt と own.txt（自社サービス）で渡す。
# 本番では Drafity が本文そのものを取って渡す。urls.txt は「URL 文字数」を1行ずつ。
require "logger"; require "active_support"; require "active_support/all"; require "net/http"; require "nokogiri"; require "digest"; require "fileutils"
Time.zone = "Tokyo"
REPO = File.expand_path("~/mnt/drafity")
DIR = File.expand_path("~/harness/flow_#{ENV.fetch("RUN")}"); FileUtils.mkdir_p("#{DIR}/cache")
File.read("#{REPO}/.env").each_line { |l| k, v = l.strip.split("=", 2); ENV[k] ||= v.to_s.delete('"') if k&.match?(/\A(GPT_API_KEY|ARTICLE_[A-Z_]+)\z/) }
module Rails; def self.logger; @l ||= Logger.new($stderr, formatter: ->(_s, _t, _p, m) { "#{m}\n" }); end; end
def require_dependency(*); end
class ApplicationRecord; end
module GptGenerationLocale
  # 記事の言語は FLOW_LANG（ko / zh-TW）か LANG_EN=1 で指定する
  def self.current; ENV["FLOW_LANG"].presence || (ENV["LANG_EN"].present? ? "en" : "ja"); end
  def self.english?; current == "en"; end
  def self.toc_heading; { "en" => "Contents", "ko" => "목차", "zh-TW" => "目錄" }.fetch(current, "目次"); end
  def self.prepare_user_prompt(t); t; end
  def self.failed_output?(t); t.to_s.strip.empty?; end
  def self.sampling_parameters_supported?(m); !m.to_s.match?(/\A(o1|o3|o4|gpt-5|gpt-6)/); end
end
module GenerationQuota; class ExceededError < StandardError; end; def self.exhausted?; false; end; def self.daily_limit_response?(*); false; end; end
module ColumnBodyGenerator; class EmptyOutputError < StandardError; end; end
class GenerateColumnBodyJob; class StopRequested < StandardError; end; def self.cancelled?(_); false; end; end
# 本番のジャンルに登録した「自社だけが持つ情報」は TEST_INSIGHTS_FILE（1行1項目）で渡す
GenreRecordStub = Struct.new(:original_insights) { def has_attribute?(n); n.to_sym == :original_insights; end }
module GenreRegistry; def self.service_genre_record_for(*, **); f = ENV["TEST_INSIGHTS_FILE"]; f.present? ? GenreRecordStub.new(File.read(f)) : nil; end; end
module BulkRewriteLog; def self.keep_previous_body(*); end; end
class ArticleRun
  attr_reader :progress, :attempts
  def self.ready?; true; end
  def self.backup!(*); end
  def self.count_chars(b); b.present? ? SeoArticlePipeline.article_text(b).gsub(/\s+/, "").length : nil; end
  def self.create!(**a); new.tap { |r| r.update!(**a) }; end
  def update!(**a); @h = (@h || {}).merge(a); @progress = @h[:progress] || {}; @attempts = @h[:attempts].to_i; File.write("#{DIR}/run.json", JSON.pretty_generate(@h)); end
  def report; @h[:report]; end
  def info; (@h[:report] || {}).deep_symbolize_keys; end
end
class Column
  attr_accessor :id, :title, :keyword, :prompt, :article_type, :description, :saved, :body, :target_keyword, :client_id, :client, :parent_id, :genre
  def initialize(**h); h.each { |k, v| send("#{k}=", v) }; end
  def has_attribute?(_); false; end
  def generated_body?; false; end
  def update!(a); @saved = a; end
  def seo_code_assignment(c); { code: c }; end
  def self.sanitize_seo_code(r); r.to_s.downcase.gsub(/[^a-z0-9\-]/, ""); end
end
# 記事の表を整える本番の処理も、そのまま使う（AIの部品は手元では読み込まない）
$LOADED_FEATURES << "openai.rb"
module Kernel; alias_method :plain_require, :require; def require(n); n == "openai" ? true : plain_require(n); end; end
module OpenAI; class Client; def initialize(*); end; end; end
load "#{REPO}/app/services/gpt_article_generator.rb"
%w[article_run_report seo_article_competition seo_article_flow_en seo_article_flow_ko seo_article_flow_zh seo_article_flow seo_article_pipeline_en_prompts seo_article_pipeline].each { |f| load "#{REPO}/app/services/#{f}.rb" }
MATERIAL_DIR = ENV.fetch("PAGES_DIR")
$n = Hash.new(0); $lock = Mutex.new
class << SeoArticlePipeline
  def resolve_genre(*); { code: "app", sub_key: nil, sub_data: nil, category: ENV.fetch("GENRE_LABEL"), genre_data: { keywords: ENV.fetch("GENRE_KEYWORDS").split(","), source_policy: ENV["GENRE_SOURCE_POLICY"] } }; end
  def related_articles(*); ENV["RELATED"].to_s.split("|").map { |t| { title: t, raw_keyword: nil } }; end
  def top_articles(*)
    File.readlines("#{MATERIAL_DIR}/urls.txt").map(&:split).each_with_index.map { |(url, chars), i| { "rank" => i + 1, "url" => url, "title" => url, "chars" => chars.to_i, "text" => File.read("#{MATERIAL_DIR}/p#{i + 1}.txt") } }
  end
  # own*.txt は、自社のサービスページの文章を本番と同じ読み方で取ったもの（1ページ1ファイル）。人が書き直した文章は使わない
  def own_service_pages(*); Dir["#{MATERIAL_DIR}/own*.txt"].sort.map { |f| { title: File.basename(f), text: File.read(f) } }; end
  def fetch_source_body(*); nil; end
  alias_method :live_post_json, :post_json
  def post_json(url, payload, read_timeout:, headers: nil)
    key = Digest::SHA256.hexdigest(url + JSON.generate(payload))[0, 20]
    i = $lock.synchronize { c = $n[key]; $n[key] += 1; c }
    f = "#{DIR}/cache/#{key}_#{i}.json"
    if File.exist?(f)
      r = JSON.parse(File.read(f)); ArticleRunReport.current&.add_usage(payload[:model], r); return r
    end
    limit = ENV.fetch("STOP_USD", "0.7").to_f # 手元の試験だけの安全装置
    abort "#{limit}ドルに達したため止めました" if ArticleRunReport.current.cost_usd.to_f > limit
    t = Time.now; r = live_post_json(url, payload, read_timeout: read_timeout, headers: headers)
    File.write(f, JSON.generate(r)) if r
    warn "AI #{payload[:model]} #{(Time.now - t).round}秒 合計#{ArticleRunReport.current.cost_usd}ドル #{r ? "" : "失敗: #{last_error}"}"
    r
  end
end
col = Column.new(id: nil, title: ENV.fetch("TITLE"), keyword: ENV.fetch("KEYWORD"), article_type: ENV.fetch("TYPE", "child"))
begin
  exit_early = ENV["JUDGE_ONLY"]
  unless exit_early
    SeoArticlePipeline.generate!(col)
    File.write("#{DIR}/body.md", col.saved[:body])
    puts "保存しました 点数=#{col.saved[:quality_score]}"
  end
rescue StandardError => e
  puts "#{e.class}: #{e.message}"; puts e.backtrace.first(6)
end
