# frozen_string_literal: true

require_relative "adapter_dsl"

module Liquid
  module Spec
    module CLI
      module Features
        HELP = <<~HELP
          Usage: liquid-spec tools features

          List every feature tag with its spec count, recommendation, and the
          `missing_features` guidance for adapter authors.
        HELP

        FEATURE_DOCS = {
          core: {
            description: "Full Liquid implementation with drop support",
            recommendation: :required,
            note: "Essential for any Liquid implementation. Includes drops and inline_errors.",
          },
          inline_errors: {
            description: "Supports render_errors mode (errors rendered inline instead of raised)",
            recommendation: :required,
            note: "Liquid renders errors inline by default. Included with :core.",
          },
          ruby_types: {
            description: "Supports Ruby-specific types (symbols in hash keys/output)",
            recommendation: :unnecessary,
            note: "Ruby implementation detail. Non-Ruby implementations can skip these tests.",
          },
          lax_parsing: {
            description: "Supports error_mode: :lax for lenient parsing",
            recommendation: :unnecessary,
            note: "Strict parsing should be the default. Lax mode is for legacy compatibility.",
          },
          strict_parsing: {
            description: "Supports error_mode: :strict",
            recommendation: :required,
            note: "Strict parsing is the historical strict Liquid parser mode.",
          },
          strict2_parsing: {
            description: "Supports error_mode: :strict2 (Liquid 5.12+ relaxed trailing comma/colon syntax)",
            recommendation: :required,
            note: "Recommended default for new implementations; many parser-error specs require it.",
          },
          self_environment_shadowing: {
            description: "Environment variables named self shadow the synthetic SelfDrop",
            recommendation: :optional,
            note: "Compatibility behavior for specs that distinguish bare self lookup from the synthetic SelfDrop fallback.",
          },
          shopify_tags: {
            description: "Shopify-specific tags (schema, style, section, etc.)",
            recommendation: :optional,
            note: "Only needed for Shopify theme compatibility.",
          },
          shopify_objects: {
            description: "Shopify-specific objects (section, block, content_for_header)",
            recommendation: :optional,
            note: "Only needed for Shopify theme compatibility.",
          },
          shopify_filters: {
            description: "Shopify-specific filters (asset_url, image_url, etc.)",
            recommendation: :optional,
            note: "Only needed for Shopify theme compatibility.",
          },
          shopify_error_handling: {
            description: "Shopify-specific error handling and recovery behavior",
            recommendation: :optional,
            note: "Only needed for Shopify production compatibility.",
          },
          shopify_blank: {
            description: "Shopify-specific blank keyword with Rails-like semantics",
            recommendation: :optional,
            note: "Shopify's blank matches false, [], {}, whitespace. Standard blank calls blank?.",
          },
          shopify_string_access: {
            description: "Shopify-specific string.first/last character access",
            recommendation: :optional,
            note: "In Shopify, first/last work on strings. Standard liquid-ruby doesn't support this.",
          },
          shopify_error_format: {
            description: "Shopify-specific error message formatting",
            recommendation: :optional,
            note: "Only needed for Shopify production compatibility.",
          },
          shopify_includes: {
            description: "Shopify-specific include/render behavior",
            recommendation: :optional,
            note: "Only needed for Shopify theme compatibility.",
          },
          ruby_drops: {
            description: "Tests requiring Ruby drop objects with specific behavior",
            recommendation: :unnecessary,
            note: "Ruby implementation detail. Tests internal drop mechanics.",
          },
          to_liquid_call_count: {
            description: "Tests asserting Ruby's exact to_liquid invocation count",
            recommendation: :unnecessary,
            note: "Ruby implementation detail. Ruby liquifies a value in find_variable and " \
              "again in filter invoke; engines that liquify once (or lower filters like " \
              "`default` to bytecode) legitimately observe a different count.",
          },
          drop_class_output: {
            description: "Tests expecting drop class name in output (Liquid::Drop)",
            recommendation: :unnecessary,
            note: "Ruby-specific. JSON-RPC renders drops as class name string.",
          },
          template_factory: {
            description: "Tests using custom template factories for partial lookup",
            recommendation: :unnecessary,
            note: "Ruby-specific. JSON-RPC doesn't support custom template factories.",
          },
          binary_data: {
            description: "Tests with binary/non-UTF8 data",
            recommendation: :unnecessary,
            note: "Binary data can't be transmitted in JSON without base64 encoding.",
          },
          strict2_blank_body_errors: {
            description: "strict2 surfaces inline errors even when the block body is blank",
            recommendation: :unnecessary,
            note: "Aspirational 'NEW STRICT2 CONTRACT' not yet implemented by liquid-ruby 5.13 (it still suppresses blank-body errors). Opt out until your implementation deliberately adopts this contract.",
          },
          drops: {
            description: "Standard test drop library (BooleanDrop, MethodDrop, SequenceDrop, etc.)",
            recommendation: :optional,
            note: "Drops make Liquid dynamic — without them, templates can only render static data. See docs/test_drops.md.",
          },
          randomness: {
            description: "Specs using generated random values for increased coverage",
            recommendation: :optional,
            note: "Values are generated before sending to the adapter. On by default; opt out for deterministic runs.",
          },
          shopify_resource_limits: {
            description: "Shopify resource limit enforcement (render score tracking, cumulative limits across partials)",
            recommendation: :optional,
            note: "Score bookkeeping and limit enforcement is implementation plumbing, not Liquid semantics. Recursion depth / stack overflow specs are core; score-counting specs are opt-out.",
          },
          range_resource_limits: {
            description: "Post-5.13 range iteration resource-limit accounting",
            recommendation: :optional,
            note: "Requires the range iteration accounting introduced after Liquid 5.13. Keep it disabled until that behavior is implemented.",
          },
          adversarial: {
            description: "Adversarial, extreme nesting/chain, DoS boundary, and pathological stress specs",
            recommendation: :optional,
            note: "Tests extreme nesting depth limits (100/101-deep blocks, 1000-deep comments), massive boolean chains, integer-overflow range slices, and pathological parser edge cases. Opt out to keep the core ramp focused on standard Liquid semantics.",
          },
        }.freeze

        RECOMMENDATION_LABELS = {
          required: "\e[32mREQUIRED\e[0m",
          unnecessary: "\e[33mUNNECESSARY\e[0m",
          optional: "\e[36mOPTIONAL\e[0m",
        }.freeze

        def self.run(args)
          if args.include?("-h") || args.include?("--help")
            puts HELP
            return
          end

          counts = count_specs_by_feature
          total_specs = count_total_specs

          puts "liquid-spec Features"
          puts "=" * 60
          puts
          puts "Features are tags on specs. Declare what your adapter can't run:"
          puts
          puts "  LiquidSpec.configure do |config|"
          puts "    config.missing_features = [:shopify_tags, :shopify_filters]"
          puts "  end"
          puts
          puts "-" * 60
          puts

          FEATURE_DOCS.each do |feature, doc|
            count = counts[feature] || 0
            label = RECOMMENDATION_LABELS[doc[:recommendation]]

            puts "#{feature}"
            puts "  #{label}  #{count} specs"
            puts "  #{doc[:description]}"
            puts "  → #{doc[:note]}"
            puts
          end

          puts "-" * 60
          puts
          puts "Summary:"
          puts "  Total specs: #{total_specs}"
          puts "  Specs requiring special features:"
          counts.each do |feature, count|
            next if count == 0 || feature == :core
            puts "    #{feature}: #{count}"
          end
          puts
          puts "Adapter with no limitations (runs all specs):"
          puts "  config.missing_features = []"
          puts
        end

        def self.count_specs_by_feature
          counts = Hash.new(0)

          Dir.glob(File.join(spec_root, "**/*.yml")).each do |file|
            begin
              content = File.read(file, encoding: Encoding::UTF_8)
              data = YAML.safe_load(content, permitted_classes: [Symbol, Range], aliases: true)
              next unless data

              specs = data.is_a?(Array) ? data : (data["specs"] || [])
              metadata = data.is_a?(Hash) ? data["_metadata"] : nil

              specs.each do |spec|
                next unless spec.is_a?(Hash)

                # Get features from spec or metadata
                features = spec["features"] ||
                           (metadata && metadata["features"]) ||
                           []

                features = [features] unless features.is_a?(Array)
                features.each do |f|
                  counts[f.to_sym] += 1
                end
              end
            rescue => e
              # Skip files with parse errors
            end
          end

          counts
        end

        def self.count_total_specs
          total = 0

          Dir.glob(File.join(spec_root, "**/*.yml")).each do |file|
            begin
              content = File.read(file, encoding: Encoding::UTF_8)
              data = YAML.safe_load(content, permitted_classes: [Symbol, Range], aliases: true)
              next unless data

              specs = data.is_a?(Array) ? data : (data["specs"] || [])
              total += specs.count { |s| s.is_a?(Hash) && s["name"] }
            rescue
            end
          end

          total
        end

        def self.spec_root
          File.expand_path("../../../../specs", __dir__)
        end
      end
    end
  end
end
