# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"
require "json"

class DirectorySpecLoaderTest < Minitest::Test
  def test_loads_suite_and_spec_snippets_locales_and_asset_url_base
    Dir.mktmpdir do |dir|
      suite_dir = File.join(dir, "theme_suite")
      FileUtils.mkdir_p(File.join(suite_dir, "snippets"))
      FileUtils.mkdir_p(File.join(suite_dir, "locales"))
      FileUtils.mkdir_p(File.join(suite_dir, "hero", "snippets"))
      FileUtils.mkdir_p(File.join(suite_dir, "hero", "locales"))

      File.write(File.join(suite_dir, "suite.yml"), <<~YML)
        name: "Theme Suite"
        features: [shopify_tags]
        defaults:
          render_errors: false
          asset_url_base: "/assets/"
      YML

      File.write(File.join(suite_dir, "snippets", "shared.liquid"), "shared-snippet")
      File.write(File.join(suite_dir, "snippets", "override.liquid"), "suite-version")
      File.write(File.join(suite_dir, "locales", "en.default.json"), JSON.generate({
        "general" => { "greeting" => "Hello", "keep" => "Kept" },
      }))

      File.write(File.join(suite_dir, "hero", "template.liquid"), "{% render 'shared' %}")
      File.write(File.join(suite_dir, "hero", "environment.yml"), "title: Hero\n")
      File.write(File.join(suite_dir, "hero", "expected.html"), "shared-snippet")
      File.write(File.join(suite_dir, "hero", "snippets", "override.liquid"), "spec-version")
      File.write(File.join(suite_dir, "hero", "locales", "en.default.json"), JSON.generate({
        "general" => { "greeting" => "Hi" },
      }))

      suite = Liquid::Spec::Suite.new(suite_dir)
      specs = Liquid::Spec::SpecLoader.load_suite(suite)

      assert_equal 1, specs.size
      spec = specs.first
      assert_equal "hero", spec.name
      assert_equal "/assets/", spec.asset_url_base
      assert_equal "shared-snippet", spec.raw_filesystem["shared.liquid"]
      assert_equal "spec-version", spec.raw_filesystem["override.liquid"]
      assert_equal "Hi", spec.translations.dig("general", "greeting")
      assert_equal "Kept", spec.translations.dig("general", "keep")
    end
  end

  def test_all_shopify_theme_suites_are_self_contained
    expected_counts = {
      shopify_theme_dawn: 26,
      shopify_theme_horizon: 12,
      shopify_theme_skeleton: 12,
      shopify_theme_snowdevil: 14,
    }

    expected_counts.each do |suite_id, count|
      specs = Liquid::Spec::SpecLoader.load_all(suite: suite_id)
      assert_equal count, specs.size, "#{suite_id} should have #{count} specs"

      specs.each do |spec|
        assert_equal "/assets/", spec.asset_url_base
        assert_kind_of Hash, spec.translations, "#{suite_id}/#{spec.name} should load default locale"
        refute_nil spec.expected, "#{suite_id}/#{spec.name} should have expected.html"
        refute_includes spec.expected, "marcandre-cournoyer.eu.spin.dev"
        refute_includes spec.expected, "Translation missing:"
      end
    end
  end
end
