# Rails を起動せずに SeoArticlePipeline を実際のAPIで動かす検証用スクリプト
require "json"; require "uri"
class Object; def blank?; respond_to?(:empty?) ? !!empty? : !self; end; def present?; !blank?; end; def presence; present? ? self : nil; end; end
class Object; def try(m, *a); respond_to?(m) ? send(m, *a) : nil; end; end
class NilClass; def blank?; true; end; end
class String; def blank?; strip.empty?; end; def truncate(n); length > n ? self[0, n] : self; end; end
module Enumerable; def index_by; each_with_object({}) { |e, h| h[yield(e)] = e }; end; end
module Rails; class L; def method_missing(n, *a); warn "[#{n}] #{a.first}"; end; end; def self.logger; @l ||= L.new; end; end
class Hash; def with_indifferent_access; self; end; end
module Enumerable; def index_with; each_with_object({}) { |e, h| h[e] = yield(e) }; end; end
class ApplicationJob; def self.queue_as(*); end; end
module GptGenerationLocale
  def self.prepare_user_prompt(t); t; end
  def self.english?; false; end
  def self.toc_heading; "目次"; end
  def self.failed_output?(t); t.to_s.strip.empty? || t.to_s.match?(/生成に失敗/); end
  def self.sampling_parameters_supported?(m); n = m.to_s.downcase; return true if n.include?("chat"); !n.match?(/\A(o1|o3|o4|gpt-5|gpt-6)/); end
end
class Hash; def deep_dup; Marshal.load(Marshal.dump(self)); end; end
module GenerationQuota; class ExceededError < StandardError; end; def self.exhausted?; false; end; def self.notice_message; "上限"; end; def self.daily_limit_response?(c, b); c.to_s == "429" && b.to_s.include?("quota"); end; def self.mark_exhausted!(*); end; end
module ColumnBodyGenerator; class EmptyOutputError < StandardError; end; end
module GenerateColumnBodyJob; def self.cancelled?(_); false; end; end
module GenreRegistry
  Rec = Struct.new(:original_insights, :market_notes) { def has_attribute?(_); true; end }
  def self.service_genre_record_for(*); f = ENV["TEST_INSIGHTS_FILE"]; m = ENV["TEST_MARKET_FILE"]; f ? Rec.new(File.read(f), m ? File.read(m) : nil) : nil; end
end
module GptArticleGenerator; def self.sanitize_markdown_table(t); t; end; def self.build_industry_context(*); ""; end; end
class Column
  attr_accessor :id, :title, :keyword, :prompt, :article_type, :description, :saved
  def initialize(h); h.each { |k, v| send("#{k}=", v) }; end
  def parent; nil; end
  def has_attribute?(_); false; end
  def seo_code_assignment(c); { code: c }; end
  def update!(a); @saved = a; end
  def self.sanitize_seo_code(r); r.to_s.downcase.gsub(/[^a-z0-9\s\-]/, "").strip.gsub(/[\s_]+/, "-"); end
  def self.where(*); Q.new; end
  def self.find_by(*); ENV["PARENT_TITLE"] ? Column.new(id: 1, title: ENV["PARENT_TITLE"], keyword: ENV["PARENT_KEYWORD"], prompt: nil, article_type: "pillar") : nil; end
  def genre; nil; end
  def client; nil; end
  def parent_id; ENV["PARENT_TITLE"] && article_type == "child" ? 1 : nil; end
  class Q; def where(*); self; end; def not(*); self; end; def limit(*); self; end; def pluck(*); []; end; end
end
File.read(File.expand_path("~/mnt/drafity/.env")).each_line do |l|
  k, v = l.strip.split("=", 2)
  ENV[k] ||= v.to_s.delete('"') if k&.match?(/\A(GPT_API_KEY|ANTHROPIC_API_KEY|GEMINI_API_KEY|ARTICLE_[A-Z_]+)\z/)
end
load File.expand_path("~/mnt/drafity/app/services/seo_article_pipeline.rb")
$usage = Hash.new(0)
class << SeoArticlePipeline
  alias_method :orig_post_json, :post_json
  def post_json(url, payload, read_timeout:, headers: nil)
    t = Time.now; r = orig_post_json(url, payload, read_timeout: read_timeout, headers: headers)
    u = r && (r["usage"] || r["usageMetadata"]) || {}
    i = u["prompt_tokens"] || u["input_tokens"] || u["promptTokenCount"] || 0; o = u["completion_tokens"] || u["output_tokens"] || (u["candidatesTokenCount"].to_i + u["thoughtsTokenCount"].to_i)
    s = Array(r && r["output"]).count { |x| x["type"] == "web_search_call" }
    m = payload[:model] || url[%r{models/([^:]+)}, 1]; $usage["#{m}:in"] += i; $usage["#{m}:out"] += o; $usage["search"] += s
    warn "API #{url.split('/').last} #{m} in=#{i} out=#{o} search=#{s} #{(Time.now - t).round}s"
    r
  end
  if ENV["TEST_RESEARCH_FILE"] && File.exist?(ENV["TEST_RESEARCH_FILE"])
    def research(*); d = JSON.parse(File.read(ENV["TEST_RESEARCH_FILE"]), symbolize_names: true); d[:facts] = d[:facts].map { |f| f.transform_keys(&:to_sym) }; d[:top_results] = d[:top_results].map { |f| f.transform_keys(&:to_sym) }; d; end
  end
  if ENV["TEST_PAGES_FILE"]
    def fetch_page_outline(url, **); d = JSON.parse(File.read(ENV["TEST_PAGES_FILE"]), symbolize_names: true); p = d.find { |x| x[:url] == url }; p && p.merge(url: url); end
  end
  def resolve_genre(*); { code: "other", sub_key: nil, genre_data: {}, sub_data: nil, category: ARGV[2] || "Webマーケティング" }; end
end
col = Column.new(id: nil, title: ARGV[0], keyword: ENV["KEYWORD"], prompt: nil, article_type: ARGV[1] || "child")
if ENV["STAGE"] == "research"
  g = SeoArticlePipeline.resolve_genre(col, :ja)
  r = SeoArticlePipeline.research(col, g, "", :ja)
  File.write(ENV["OUT_RESEARCH"], JSON.pretty_generate(r)); puts JSON.pretty_generate(r[:top_results]); puts "facts=#{r[:facts].size}"; exit
end
SeoArticlePipeline.generate!(col)
out = File.expand_path("~/harness/out_#{Time.now.strftime('%H%M%S')}.md")
File.write(out, "# #{col.title}\n\nkeyword: #{col.saved[:keyword]}\ndescription: #{col.saved[:description]}\nscore: #{col.saved[:quality_score]}\nmetrics: #{JSON.generate(col.saved[:evaluation_metrics] || {})}\n\n#{col.saved[:body]}")
puts "OUT=#{out}"; puts JSON.pretty_generate($usage)
