# frozen_string_literal: true

require "json"
require "yaml"
require_relative "lazy_spec"

module Liquid
  module Spec
    # Registry for instantiating custom objects used in specs
    # Maps "instantiate:ClassName" strings to lambdas that create instances
    module ClassRegistry
      @factories = {}

      class << self
        # Register a factory lambda for a class name
        # The lambda receives params hash and returns an instance
        def register(name, klass = nil, &block)
          if block_given?
            @factories[name] = block
          elsif klass
            # Default factory: call klass.new(params)
            @factories[name] = ->(params) { klass.new(params) }
          end
        end

        # Instantiate an object by name with given params
        def instantiate(name, params)
          factory = @factories[name]
          return unless factory

          factory.call(params)
        end

        def registered?(name)
          @factories.key?(name)
        end

        def all
          @factories.dup
        end

        def clear!
          @factories.clear
        end
      end
    end

    # Shared YAML loading with permitted classes for specs
    # Regexp is permitted so error patterns can use !ruby/regexp /.../i for
    # flexible matching (string patterns are matched case-insensitively as
    # literal substrings; Regexp patterns are used as-is).
    def self.safe_yaml_load(content)
      YAML.safe_load(content, permitted_classes: [Symbol, Date, Time, Range, Regexp], aliases: true)
    end

    # Loads specs from YAML files without instantiating drop objects
    module SpecLoader
      # Valid keys at each level - unknown keys raise errors
      VALID_FILE_KEYS = %w[_metadata specs].freeze
      VALID_METADATA_KEYS = %w[hint doc required_options render_errors minimum_complexity complexity features data_files sequential_complexity].freeze
      VALID_SPEC_KEYS = %w[
        name template expected expected_pattern environment filesystem complexity hint doc
        error_mode render_errors features errors template_name resource_limits
        generate url caller_location message issue exception_renderer template_factory context_klass
      ].freeze

      class << self
        # Load all specs from the default suites
        def load_all(suite: :all, filter: nil, random_seed: nil)
          require_relative "suite"

          specs = []
          # Normal runs vary generated values; adversarial runs pass a seed so
          # their complete input corpus, not just mutation selection, reproduces.
          random_seed.nil? ? srand : srand(random_seed)

          case suite
          when :all
            Suite.defaults.each do |s|
              specs.concat(load_suite(s))
            end
          else
            s = Suite.find(suite)
            specs.concat(load_suite(s)) if s
          end

          # Apply filter if provided
          if filter
            regex = filter.is_a?(Regexp) ? filter : Regexp.new(filter.to_s, Regexp::IGNORECASE)
            specs = specs.select { |s| s.name =~ regex }
          end

          specs
        end

        # Load specs from a suite
        def load_suite(suite)
          specs = []
          suite_path = suite.path

          # Load YAML spec files
          Dir[File.join(suite_path, "*.yml")].each do |file|
            next if File.basename(file) == "suite.yml"

            begin
              file_specs = load_yaml_file(file, suite: suite)
              specs.concat(file_specs)
            rescue ArgumentError, NameError => e
              if e.message.include?("undefined class/module") || e.message.include?("uninitialized constant")
                warn("Skipping #{file}: missing class/module")
              else
                raise
              end
            end
          end

          # Load directory-based specs (template.liquid + environment.yml + expected.html)
          Dir[File.join(suite_path, "*")].each do |dir|
            next unless File.directory?(dir)
            next unless File.exist?(File.join(dir, "template.liquid"))

            spec = load_directory_spec(dir, suite: suite)
            specs << spec if spec
          end

          specs
        end

        # Load specs from a single YAML file
        # Returns array of LazySpec objects
        def load_yaml_file(path, suite: nil)
          content = File.read(path, encoding: Encoding::UTF_8)
          specs = []

          # Fail fast if file contains dangerous !ruby/ tags (e.g. !ruby/object)
          # which must be converted to instantiate format. !ruby/regexp is allowed
          # for flexible error-pattern matching.
          if content.match?(/!ruby\/(?!regexp\b)/)
            bad_lines = []
            content.each_line.with_index do |line, idx|
              bad_lines << (idx + 1) if line.match?(/!ruby\/(?!regexp\b)/)
            end
            raise "YAML file contains !ruby/ tags which are not allowed. " \
              "Convert to instantiate format.\n" \
              "File: #{path}\n" \
              "Lines: #{bad_lines.first(10).join(", ")}#{bad_lines.size > 10 ? "..." : ""}"
          end

          # Parse YAML AST to extract line numbers
          doc = Psych.parse(content)
          line_numbers = extract_line_numbers_from_ast(doc) if doc

          # Safe to load - no custom objects
          data = safe_load_with_permitted_classes(content)
          return specs unless data

          # Validate file structure and extract data
          metadata = {}
          spec_list = []

          if data.is_a?(Hash)
            # Validate file-level keys
            unknown_file_keys = data.keys.map(&:to_s) - VALID_FILE_KEYS
            if unknown_file_keys.any?
              raise "Unknown top-level keys in #{path}: #{unknown_file_keys.join(", ")}\n" \
                    "Valid keys are: #{VALID_FILE_KEYS.join(", ")}\n" \
                    "Did you mean 'specs' instead of '#{unknown_file_keys.first}'?" if unknown_file_keys.include?("tests")
            end

            metadata = data["_metadata"] || {}
            spec_list = data["specs"] || []

            # Validate _metadata keys
            if metadata.is_a?(Hash)
              unknown_meta_keys = metadata.keys.map(&:to_s) - VALID_METADATA_KEYS
              if unknown_meta_keys.any?
                raise "Unknown _metadata keys in #{path}: #{unknown_meta_keys.join(", ")}\n" \
                      "Valid keys are: #{VALID_METADATA_KEYS.join(", ")}"
              end
            end
          elsif data.is_a?(Array)
            spec_list = data
          end

          # Validate each spec's keys
          spec_list.each_with_index do |spec_data, idx|
            next unless spec_data.is_a?(Hash)
            spec_name = spec_data["name"] || "(spec ##{idx + 1})"
            unknown_spec_keys = spec_data.keys.map(&:to_s) - VALID_SPEC_KEYS
            if unknown_spec_keys.any?
              line_num = line_numbers ? line_numbers[idx] : nil
              location = line_num ? "#{path}:#{line_num}" : path
              hint = unknown_spec_keys.include?("expect") ? "\nDid you mean 'expected' instead of 'expect'?" : ""
              raise "Unknown keys in spec '#{spec_name}' at #{location}: #{unknown_spec_keys.join(", ")}\n" \
                    "Valid keys are: #{VALID_SPEC_KEYS.join(", ")}#{hint}"
            end
          end

          # Load shared data files referenced in metadata
          shared_data = load_data_files(metadata["data_files"], File.dirname(path))

          # Build source-level defaults
          source_hint = metadata["hint"]
          source_doc = metadata["doc"]
          source_required_options = (metadata["required_options"] || {}).transform_keys(&:to_sym)
          minimum_complexity = suite&.minimum_complexity || metadata["minimum_complexity"] || metadata["complexity"] || 1000
          # Suite capabilities apply to every spec, including YAML-backed specs.
          # Without this, matrix (and local YAML suites) can run a Shopify-only
          # case against an adapter that explicitly opted out of Shopify support.
          source_features = ((suite&.features || []) + (metadata["features"] || [])).map(&:to_s).uniq

          # Suite defaults
          suite_defaults = suite&.defaults || {}
          default_render_errors = suite_defaults[:render_errors]
          default_error_mode = suite_defaults[:error_mode]&.to_sym
          default_expected = suite_defaults[:expected]
          skip_validation = suite&.timings?

          # Convert each spec hash to LazySpec
          spec_list.each_with_index do |spec_data, idx|
            next unless spec_data.is_a?(Hash)

            # Determine render_errors: spec > metadata > suite default
            spec_render_errors = if spec_data.key?("render_errors")
              spec_data["render_errors"]
            elsif metadata.key?("render_errors")
              metadata["render_errors"]
            else
              default_render_errors
            end

            # Determine error_mode: spec > metadata > suite default
            # Can be a single mode (:lax, :strict, :strict2) or an array
            # of compatible modes. The first mode is the "primary" mode
            # used for testing; all modes generate feature tags.
            spec_error_mode = if spec_data.key?("error_mode")
              mode = spec_data["error_mode"]
              if mode.is_a?(Array)
                mode.map(&:to_sym)
              else
                mode&.to_sym
              end
            elsif source_required_options.key?(:error_mode)
              source_required_options[:error_mode]
            else
              default_error_mode
            end

            # Keep environment as-is (may contain tagged objects or plain data)
            raw_env = spec_data["environment"] || {}

            # Deep merge shared data into environment (spec-level overrides shared)
            raw_env = deep_merge_hashes(shared_data, raw_env) if shared_data

            # Process instantiate strings in environment
            raw_env = process_instantiate_strings(raw_env)

            # Get line number for this spec from AST
            spec_line_number = line_numbers ? line_numbers[idx] : nil

            # Determine expected: spec > suite default
            spec_expected = spec_data.key?("expected") ? spec_data["expected"] : default_expected

            # Process generate: random value substitution
            generate_spec = spec_data["generate"]
            if generate_spec.is_a?(Hash)
              generated = {}
              generate_spec.each do |var_name, config|
                case config
                when Hash
                  # Explicit format: {type: numeric, min: 0, max: 1000}
                  type = config["type"] || "numeric"
                  min = config["min"] || 0
                  max = config["max"] || 1000
                  case type
                  when "numeric", "integer"
                    generated[var_name] = rand(min..max)
                  else
                    generated[var_name] = rand(min..max)
                  end
                when Array
                  # Shorthand: [min, max]
                  generated[var_name] = rand(config[0]..config[1])
                when Integer
                  # Fixed value (not random, but available for interpolation)
                  generated[var_name] = config
                end
              end
              spec_data["template"] = substitute_generated(spec_data["template"], generated) if spec_data["template"]
              spec_expected = substitute_generated(spec_expected, generated) if spec_expected
              # Add randomness feature
              source_features += [:randomness] unless source_features.include?(:randomness)
            end
            spec = LazySpec.new(
              name: spec_data["name"],
              template: spec_data["template"],
              template_name: spec_data["template_name"],
              expected: spec_expected,
              expected_pattern: spec_data["expected_pattern"],
              errors: spec_data["errors"] || {},
              hint: spec_data["hint"],
              doc: spec_data["doc"] || source_doc,
              complexity: spec_data["complexity"] || minimum_complexity,
              error_mode: spec_error_mode,
              render_errors: spec_render_errors || false,
              features: (source_features + (spec_data["features"] || [])).uniq,
              source_file: path,
              line_number: spec_line_number,
              raw_environment: raw_env,
              raw_filesystem: spec_data.key?("filesystem") ? spec_data["filesystem"] : {},
              raw_template_factory: spec_data["template_factory"],
              raw_resource_limits: spec_data["resource_limits"],
              source_hint: source_hint,
              source_required_options: source_required_options,
            )

            # Validate spec - raises SpecValidationError if invalid
            # Skip validation for timing/benchmark suites
            spec.validate! unless skip_validation

            specs << spec
          end

          specs
        rescue SpecValidationError
          # Re-raise validation errors - these are fatal
          raise
        rescue Psych::SyntaxError => e
          warn("YAML syntax error in #{path}: #{e.message}")
          []
        rescue StandardError => e
          warn("Error loading #{path}: #{e.class}: #{e.message.split("\n").first}")
          []
        end

        # Load a spec from a directory structure
        def load_directory_spec(dir, suite: nil)
          template_file = File.join(dir, "template.liquid")
          return unless File.exist?(template_file)

          template = File.read(template_file, encoding: Encoding::UTF_8)
          name = File.basename(dir)

          # Load environment
          env_file = File.join(dir, "environment.yml")
          raw_environment = if File.exist?(env_file)
            safe_load_with_permitted_classes(File.read(env_file, encoding: Encoding::UTF_8)) || {}
          else
            {}
          end

          # Load expected output
          expected_file = File.join(dir, "expected.html")
          expected = File.exist?(expected_file) ? File.read(expected_file, encoding: Encoding::UTF_8) : nil

          suite_dir = suite&.path || File.dirname(dir)

          # Load suite-level snippets and merge optional per-spec snippets
          raw_filesystem = load_snippets_dir(File.join(suite_dir, "snippets"))
            .merge(load_snippets_dir(File.join(dir, "snippets")))

          # Load suite-level default locale and deep-merge optional per-spec locale
          translations = load_locale_file(File.join(suite_dir, "locales"))
          spec_translations = load_locale_file(File.join(dir, "locales"))
          if translations && spec_translations
            translations = deep_merge_hashes(translations, spec_translations)
          elsif spec_translations
            translations = spec_translations
          end

          suite_defaults = suite&.defaults || {}
          minimum_complexity = suite&.minimum_complexity || 1000

          LazySpec.new(
            name: name,
            template: template,
            expected: expected,
            errors: {},
            hint: nil,
            complexity: minimum_complexity,
            error_mode: suite_defaults[:error_mode]&.to_sym,
            render_errors: suite_defaults[:render_errors] || false,
            features: suite&.features || [],
            source_file: template_file,
            line_number: nil,
            raw_environment: raw_environment,
            raw_filesystem: raw_filesystem,
            translations: translations,
            asset_url_base: suite_defaults[:asset_url_base],
            source_hint: suite&.hint,
            source_required_options: {},
          )
        end

        # Load specs from a single file (YAML or directory)
        def load_file(path, suite: nil)
          if File.directory?(path)
            spec = load_directory_spec(path, suite: suite)
            spec ? [spec] : []
          elsif path.end_with?(".yml")
            load_yaml_file(path, suite: suite)
          else
            []
          end
        end

        private

        def safe_load_with_permitted_classes(content)
          Liquid::Spec.safe_yaml_load(content)
        end

        # Extract line numbers from YAML AST for each spec
        def extract_line_numbers_from_ast(doc)
          return unless doc&.root

          root = doc.root
          spec_nodes = case root
          when Psych::Nodes::Sequence
            root.children
          when Psych::Nodes::Mapping
            # Check for specs key
            found = nil
            root.children.each_slice(2) do |key, value|
              if key.is_a?(Psych::Nodes::Scalar) && key.value == "specs"
                found = value.children if value.is_a?(Psych::Nodes::Sequence)
                break
              end
            end
            found || []
          else
            []
          end

          # Extract line number from each spec node (Psych uses 0-based, convert to 1-based)
          spec_nodes.map do |node|
            (node.start_line + 1) if node.respond_to?(:start_line)
          end
        end

        # Load external YAML data files and merge them into a single hash
        # data_files: array of paths relative to the spec file's directory
        def load_data_files(data_files, base_dir)
          return unless data_files.is_a?(Array) && data_files.any?

          merged = {}
          data_files.each do |relative_path|
            file_path = File.expand_path(relative_path, base_dir)
            unless File.exist?(file_path)
              raise "Data file not found: #{file_path} (referenced from spec in #{base_dir})"
            end
            file_data = safe_load_with_permitted_classes(File.read(file_path, encoding: Encoding::UTF_8))
            next unless file_data.is_a?(Hash)

            merged = deep_merge_hashes(merged, file_data)
          end
          merged
        end

        # Deep merge two hashes - right side wins on conflicts
        def deep_merge_hashes(base, override)
          return override unless base.is_a?(Hash) && override.is_a?(Hash)

          result = base.dup
          override.each do |key, value|
            result[key] = if result.key?(key) && result[key].is_a?(Hash) && value.is_a?(Hash)
              deep_merge_hashes(result[key], value)
            else
              value
            end
          end
          result
        end

        # Substitute #{expr} in a string with generated random values
        # expr is evaluated as Ruby code with generated values as local variables
        def substitute_generated(str, generated)
          return str unless str.is_a?(String)
          return str if generated.empty?
          # Create a binding with the generated values
          ctx = binding
          generated.each do |name, value|
            ctx.local_variable_set(name.to_sym, value)
          end
          str.gsub(/#\{([^}]*)\}/) do
            expr = $1
            ctx.eval(expr).to_s
          end
        end
        # Placeholder - no instantiate processing needed yet
        def process_instantiate_strings(data)
          data
        end

        def load_snippets_dir(snippets_dir)
          return {} unless File.directory?(snippets_dir)

          Dir[File.join(snippets_dir, "*.liquid")].sort.each_with_object({}) do |file, files|
            files[File.basename(file)] = File.read(file, encoding: Encoding::UTF_8)
          end
        end

        def load_locale_file(locales_dir)
          return nil unless File.directory?(locales_dir)

          default_file = Dir[File.join(locales_dir, "*.default.json")].sort.first
          default_file ||= File.join(locales_dir, "en.json") if File.exist?(File.join(locales_dir, "en.json"))
          return nil unless default_file && File.exist?(default_file)

          JSON.parse(File.read(default_file, encoding: Encoding::UTF_8))
        end
      end
    end
  end
end
