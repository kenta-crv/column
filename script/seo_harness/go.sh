#!/bin/bash
# 使い方: ./go.sh RUN  （記事ごとの設定は下の case）
export TEST_INSIGHTS_FILE=$HOME/harness/insights_ai.txt RUN=$1
case $1 in
  c3537*) export TITLE="AIコンテンツはGoogleに評価される？ペナルティの基準と対策" KEYWORD="ai コンテンツ google 評価" KEYWORD_FIELD="AIコンテンツ Google" TYPE=child ;;
  c3542*) export TITLE="ピラーページとは？AIでクラスター記事まで作る方法" KEYWORD="ピラーページ ai" KEYWORD_FIELD="AI記事生成 ピラー記事" TYPE=child ;;
  c4550*) export TITLE="SEO記事生成AIとは？品質を落とさず記事を量産する方法" KEYWORD="seo記事 量産" KEYWORD_FIELD="SEO記事 生成AI" TYPE=child ;;
  c3544*) export TITLE="AI記事が上位表示されない原因と対策" KEYWORD="AI記事生成 失敗" KEYWORD_FIELD="AI記事生成 失敗" TYPE=child ;;
  v1*) export TITLE="自動販売機サイズ別の設置費用とランニングコスト比較" KEYWORD="自販機 ランニングコスト" KEYWORD_FIELD="自販機 ランニングコスト" TYPE=child GENRE_CODE=vender GENRE_LABEL="自販機設置" GENRE_KEYWORDS="自販機,自動販売機 設置,自販機 設置,自動販売機" TEST_INSIGHTS_FILE=$HOME/harness/insights_vender.txt TEST_MARKET_FILE=$HOME/harness/market_vender.txt ;;
  s1*) export TITLE="防犯カメラの設置費用の相場｜機器代・工事費・保守費の内訳" KEYWORD="防犯カメラ 設置 費用" KEYWORD_FIELD="防犯カメラ 設置 費用" TYPE=child GENRE_CODE=security_camera GENRE_LABEL="防犯カメラ" GENRE_KEYWORDS="防犯カメラ,防犯カメラ 設置,防犯カメラ 見積" TEST_INSIGHTS_FILE=$HOME/harness/insights_security.txt ;;
  e1*) export TITLE="How to Import a Used Car from Japan to Kenya: Rules, Costs and Steps" KEYWORD="import car from japan to kenya" KEYWORD_FIELD="import car from japan to kenya" TYPE=child GENRE_CODE=japan_export GENRE_LABEL="Japanese used car export" GENRE_KEYWORDS="import used cars from japan,japanese used car exporter,buy used car from japan,japan car auction,import car from japan" TEST_INSIGHTS_FILE=$HOME/harness/insights_export.txt SCRIPT=run_full_en.rb TEST_SERVICE_NAME="JAPAN Export" ;;
  e2*|e3*) export TITLE="Landed Cost and Pricing: How Car Importers Calculate Profit" KEYWORD="car import landed cost" KEYWORD_FIELD="car import landed cost" TYPE=child GENRE_CODE=japan_export GENRE_LABEL="Japanese used car export" GENRE_KEYWORDS="import used cars from japan,japanese used car exporter,buy used car from japan,japan car auction,import car from japan" TEST_INSIGHTS_FILE=$HOME/harness/insights_export.txt SCRIPT=run_full_en.rb TEST_SERVICE_NAME="JAPAN Export" ;;
esac
timeout 172 ruby ${SCRIPT:-run_full.rb} 2>&1 | grep -E "score=|DONE|GATE|factual|patch|warn\]|error" | tail -12
