# frozen_string_literal: true

require "test_helper"

class ColumnRedirectsTest < ActiveSupport::TestCase
  test "retired slugs point to kept articles and never to themselves or each other" do
    map = ColumnRedirects.map
    assert map.any?
    map.each do |from, to|
      refute_equal from, to
      refute map.key?(to), "#{to} is both a redirect source and a target"
    end
    assert_equal "impact-of-chatgpt-on-seo-articles", ColumnRedirects.target_for("role-and-effect-of-chatgpt-in-seo-writing")
    assert_nil ColumnRedirects.target_for("ai-seo-best-practices")
  end
end
