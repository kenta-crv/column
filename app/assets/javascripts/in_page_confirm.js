// data-confirm の確認を、ブラウザの確認窓（window.confirm）ではなくページ内の確認ボックスで表示する。
// 確認の文言と「キャンセルなら何もしない」動きは従来と同じ。
// OK を押すと、元のリンクやボタンをもう一度押した扱いにして処理を続ける（ボタンの name/value も送られる）。
(function() {
  if (!window.Rails || window.Rails.__inPageConfirm) return;
  window.Rails.__inPageConfirm = true;

  var isEn = (document.documentElement.lang || '').toLowerCase().indexOf('en') === 0;
  var LABEL_OK = 'OK';
  var LABEL_CANCEL = isEn ? 'Cancel' : 'キャンセル';

  function buildDialog(message, onOk) {
    var overlay = document.createElement('div');
    overlay.className = 'in-page-confirm';
    overlay.setAttribute('style',
      'position:fixed;inset:0;z-index:10000;background:rgba(15,23,42,.45);' +
      'display:flex;align-items:center;justify-content:center;padding:16px;');

    var box = document.createElement('div');
    box.setAttribute('role', 'dialog');
    box.setAttribute('aria-modal', 'true');
    box.setAttribute('aria-label', message);
    box.setAttribute('style',
      'background:#fff;border-radius:12px;max-width:420px;width:100%;padding:20px 20px 16px;' +
      'box-shadow:0 10px 30px rgba(0,0,0,.2);font-size:15px;line-height:1.6;color:#1e293b;');

    var text = document.createElement('p');
    text.textContent = message;
    text.setAttribute('style', 'margin:0 0 16px;white-space:pre-wrap;');

    var actions = document.createElement('div');
    actions.setAttribute('style', 'display:flex;gap:8px;justify-content:flex-end;');

    var cancel = document.createElement('button');
    cancel.type = 'button';
    cancel.textContent = LABEL_CANCEL;
    cancel.setAttribute('style', 'min-width:96px;padding:8px 16px;border-radius:8px;font-size:14px;font-weight:600;cursor:pointer;line-height:1.4;' + 'background:#e2e8f0;color:#1e293b;border:1px solid #cbd5e1;');

    var ok = document.createElement('button');
    ok.type = 'button';
    ok.textContent = LABEL_OK;
    ok.setAttribute('style', 'min-width:96px;padding:8px 16px;border-radius:8px;font-size:14px;font-weight:600;cursor:pointer;line-height:1.4;' + 'background:#4f46e5;color:#fff;border:1px solid #4f46e5;');

    function close() {
      document.removeEventListener('keydown', onKey);
      if (overlay.parentNode) overlay.parentNode.removeChild(overlay);
    }
    function onKey(e) { if (e.key === 'Escape') close(); }

    cancel.addEventListener('click', close);
    overlay.addEventListener('click', function(e) { if (e.target === overlay) close(); });
    ok.addEventListener('click', function() { close(); onOk(); });
    document.addEventListener('keydown', onKey);

    actions.appendChild(cancel);
    actions.appendChild(ok);
    box.appendChild(text);
    box.appendChild(actions);
    overlay.appendChild(box);
    document.body.appendChild(overlay);
    ok.focus();
  }

  // ページ内のスクリプトから使う版：inPageConfirm(文言, OKのとき実行する関数)
  window.inPageConfirm = function(message, onOk) { buildDialog(message, onOk); };

  window.Rails.confirm = function(message, element) {
    if (!element) return window.confirm(message);
    buildDialog(message, function() {
      var saved = element.getAttribute('data-confirm');
      element.removeAttribute('data-confirm');
      try {
        element.click();
      } finally {
        if (saved !== null) element.setAttribute('data-confirm', saved);
      }
    });
    return false;
  };
})();
