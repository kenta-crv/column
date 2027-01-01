#!/usr/bin/env bash
# 本番サーバーで、git pull の後に1回だけ実行する。
#   cd /opt/webroot/drafity && git pull && bash script/deploy.sh
# 1 検索順位の鍵を登録 → 2 データベースの変更 → 3 再起動 → 4 表示の確認。表示できなければ前の版に戻す。
set -u
export RAILS_ENV=production DISABLE_SPRING=1
SITE="${SITE:-https://drafity.pro/}"
SERVICE="${SERVICE:-drafity}"
OLD="$(git rev-parse -q --verify ORIG_HEAD || git rev-parse HEAD)"

restart() { sudo systemctl restart "$SERVICE"; }
healthy() {
  for _ in $(seq 1 30); do
    sleep 3
    [ "$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$SITE")" = "200" ] && return 0
  done
  return 1
}

if ! grep -q '^SERPER_API_KEY=.' .env 2>/dev/null; then
  echo "検索順位の鍵（Serper）を貼り付けて Enter を押してください。まだ無ければ、何も入れずに Enter で進めます。"
  echo "（貼り付けた文字は画面に表示されません）"
  read -rs KEY </dev/tty || KEY=""
  KEY="$(printf '%s' "$KEY" | tr -d '[:space:]')"
  if [ -n "$KEY" ]; then
    [ -s .env ] && [ -n "$(tail -c1 .env)" ] && echo >> .env
    printf 'SERPER_API_KEY=%s\n' "$KEY" >> .env
    echo "1. 鍵を登録しました"
  else
    echo "1. 鍵なしで進めます（検索順位は、AIの検索で調べます）"
  fi
else
  echo "1. 鍵は登録済みです"
fi

if ! bin/rails db:migrate > /tmp/drafity_migrate.log 2>&1; then
  tail -5 /tmp/drafity_migrate.log
  git reset --keep "$OLD"
  echo "【失敗】データベースの変更ができませんでした。前の版に戻しました。再起動していないので、サイトはそのまま動いています。"
  exit 1
fi
echo "2. データベースの変更が終わりました"

restart
echo "3. 再起動しました。表示を確かめています（最大90秒）"
if healthy; then
  echo "【完了】反映できました。版: $(git rev-parse --short HEAD)"
else
  git reset --keep "$OLD" && restart
  if healthy; then echo "【失敗】新しい版で表示できなかったため、前の版に戻しました。サイトは動いています。"; else echo "【失敗】前の版に戻しましたが、まだ表示できません。この画面をそのまま送ってください。"; fi
  exit 1
fi
