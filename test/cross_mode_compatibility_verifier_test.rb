# frozen_string_literal: true

require_relative "test_helper"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"

class CrossModeCompatibilityVerifierTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  VERIFIER = File.join(ROOT, "scripts/verifiers/cross_mode_compatibility.rb")

  # strict2 renders the inline error text of a blank tag and strict hides it,
  # but both raise the same error when errors are raised.
  def test_compares_raised_errors_for_a_spec_without_render_errors
    yaml = <<~YAML
      specs:
      - name: blank_if_raises_in_both_modes
        template: "{% if 5 > 'x' %}{% endif %}"
        error_mode: [strict2, strict]
        errors:
          render_error:
            - comparison of Integer with String failed
        complexity: 750
    YAML

    status, output = run_verifier(yaml)

    assert status.success?, output
    assert_includes output, "OK: all multi-mode specs"
  end

  def test_reports_a_spec_whose_output_differs_across_modes
    yaml = <<~YAML
      specs:
      - name: parses_only_in_lax
        template: "{{ 'a' | upcase | }}"
        error_mode: [lax, strict]
        expected: "A"
        complexity: 300
    YAML

    status, output = run_verifier(yaml)

    refute status.success?
    assert_includes output, "parses_only_in_lax"
  end

  private

  def run_verifier(yaml)
    Dir.mktmpdir do |dir|
      specs = File.join(dir, "specs", "fixture")
      FileUtils.mkdir_p(specs)
      File.write(File.join(specs, "specs.yml"), yaml)
      stdout, stderr, status = Open3.capture3(
        RbConfig.ruby,
        "-I#{File.join(ROOT, "lib")}",
        VERIFIER,
        chdir: dir
      )
      return [status, stdout + stderr]
    end
  end
end
