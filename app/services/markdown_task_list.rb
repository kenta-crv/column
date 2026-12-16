# frozen_string_literal: true

# 記事本文のチェックリスト（Markdownの「- [ ] 項目」）は、Kramdownでは「[ ]」という記号のまま表示される。
# 表示用のHTMLで、チェック欄（☐ / ☑）に置き換える
module MarkdownTaskList
  ITEM = %r{<li>(\s*<p>)?\s*\[( |x|X)\]\s*}.freeze

  module_function

  def apply(html)
    html.to_s.gsub(ITEM) do
      paragraph = Regexp.last_match(1).to_s
      checked = Regexp.last_match(2).strip.present?
      box = %(<i class="task-list-box" aria-hidden="true">#{checked ? "☑" : "☐"}</i>)
      %(<li class="task-list-item">#{paragraph}#{box})
    end
  end
end
