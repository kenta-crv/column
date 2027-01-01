# 手で直した記事を、本番と同じ判定（2回の採点＋作り話の確認）にかける。記事は変えない。
#   JUDGE=記事.md FACTS=事実.json MATERIAL_RUN=疑問の表がある記録の名前（go と同じ環境変数で動かす）
ENV["JUDGE_ONLY"] = "1"
load File.expand_path("run_flow.rb", __dir__)
progress = JSON.parse(File.read(File.expand_path("~/harness/flow_#{ENV.fetch("MATERIAL_RUN")}/run.json")))["progress"]
col = Column.new(id: nil, title: ENV.fetch("TITLE"), keyword: ENV.fetch("KEYWORD"), article_type: "child")
ArticleRunReport.track(col) do |report|
  P = SeoArticlePipeline
  report.pages = P.symbolize(progress["pages"])
  facts = JSON.parse(File.read(ENV.fetch("FACTS"))).each_with_index.map { |t, i| { id: "F#{i + 1}", fact: t, source_title: "各社の公式サイト", source_url: "https://official.example/#{i}", kind: "vendor", unnamed: true } }
  raw = File.read(ENV.fetch("JUDGE")).sub(/\{::options.*\z/m, "").sub(/^※各社の料金.*$/, "").strip
  research = P.empty_research.merge(facts: facts, market_notes: "")
  result = P.check_article(col, raw, "child", progress["plan"].merge("market_notes" => ""), research, P.flow_insights(progress["own"]), progress["questions"], P.related_articles, runs: ENV.fetch("RUNS", "2").to_i)
  result = P.keep_strict_verdicts(result, JSON.parse(File.read(ENV["BEFORE"]))) if result && ENV["BEFORE"]
  File.write("#{DIR}/judge.json", JSON.pretty_generate(result)) if result
  puts result ? "点数=#{result["score"]} 合格=#{result["passed"]} 勝ち#{result["comparison"][:win]} 同等#{result["comparison"][:even]} 負け#{result["comparison"][:lose]} 費用#{report.cost_usd}" : "判定できませんでした #{P.last_error}"
  report.finish("saved")
end
