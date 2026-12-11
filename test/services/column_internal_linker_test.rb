# frozen_string_literal: true

require "test_helper"

class ColumnInternalLinkerTest < ActiveSupport::TestCase
  Target = Struct.new(:title, :keyword)

  test "links the first keyword mention in paragraphs only once per target" do
    html = "<p>海外SEOの始め方を先に決めます。海外SEOの始め方は重要です。</p><h2>海外SEOの始め方</h2>"
    out = ColumnInternalLinker.apply(html, [[Target.new("海外SEOの始め方｜手順", "海外SEO 始め方"), "/columns/start"]])
    assert_equal 1, out.scan('href="/columns/start"').size
    assert_includes out, "<h2>海外SEOの始め方</h2>"
  end

  test "does not link inside existing links or when there is no match" do
    html = %(<p><a href="/x">海外SEOの費用相場</a></p>)
    out = ColumnInternalLinker.apply(html, [[Target.new("海外SEOの費用相場", "海外SEO 費用 相場"), "/columns/cost"]])
    refute_includes out, "/columns/cost"
  end
end
