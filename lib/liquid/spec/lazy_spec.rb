# frozen_string_literal: true

require_relative "spec_loader"

module Liquid
  module Spec
    # Error raised when a spec fails validation
    class SpecValidationError < StandardError
      attr_reader :spec_name, :source_file, :line_number, :errors

      def initialize(spec_name:, source_file:, line_number:, errors:)
        @spec_name = spec_name
        @source_file = source_file
        @line_number = line_number
        @errors = errors

        location = source_file
        location = "#{location}:#{line_number}" if line_number
        message = "Invalid spec '#{spec_name}' at #{location}:\n"
        errors.each { |e| message += "  - #{e}\n" }
        super(message)
      end
    end

    # A lazy spec that delays drop instantiation until render time
    # Environment data may be stored as a YAML string for deferred instantiation
    class LazySpec
      VALID_ERROR_KEYS = ["parse_error", "render_error", "output", "line", "position"].freeze

      attr_reader :name, :template, :template_name, :expected, :expected_pattern, :errors, :hint, :doc, :complexity
      attr_reader :error_mode, :error_modes, :render_errors, :features
      attr_reader :source_file, :line_number
      attr_reader :raw_environment, :raw_filesystem, :raw_template_factory, :raw_resource_limits
      attr_reader :translations, :asset_url_base

      def initialize(
        name:,
        template:,
        template_name: nil,
        expected: nil,
        expected_pattern: nil,
        errors: {},
        hint: nil,
        doc: nil,
        complexity: 1000,
        error_mode: nil,
        render_errors: false,
        features: [],
        source_file: nil,
        line_number: nil,
        raw_environment: {},
        raw_filesystem: nil,
        raw_template_factory: nil,
        raw_resource_limits: {},
        translations: nil,
        asset_url_base: nil,
        source_hint: nil,
        source_required_options: {}
      )
        @name = name
        @template = template
        @template_name = template_name
        @expected = expected
        @expected_pattern = expected_pattern
        @errors = errors || {}
        @hint = hint
        @doc = doc
        @complexity = complexity
        @error_modes = Array(error_mode || source_required_options[:error_mode])
        @error_mode = @error_modes.first
        @render_errors = render_errors
        @features = Array(features).map(&:to_sym)
        @source_file = source_file
        @line_number = line_number
        @raw_environment = raw_environment || {}
        @raw_filesystem = raw_filesystem
        @raw_template_factory = raw_template_factory
        @raw_resource_limits = raw_resource_limits || {}
        @translations = translations
        @asset_url_base = asset_url_base
        @source_hint = source_hint
        @source_required_options = source_required_options || {}
        # Add parsing mode requirement for the primary error_mode (first
        # in the list). Multi-mode specs declare all compatible modes,
        # but only the primary mode is used for testing — adapters only
        # need to support the primary mode to run the spec.
        case @error_mode
        when :lax
          @features << :lax_parsing unless @features.include?(:lax_parsing)
        when :strict
          @features << :strict_parsing unless @features.include?(:strict_parsing)
        when :strict2
          @features << :strict2_parsing unless @features.include?(:strict2_parsing)
        end
        # render_errors: true means errors are rendered inline instead of
        # raised — the adapter must support inline_errors to run this spec.
        if @render_errors
          @features << :inline_errors unless @features.include?(:inline_errors)
        end
      end

      # Location string for error messages
      def location
        if source_file && line_number
          "#{source_file}:#{line_number}"
        elsif source_file
          source_file
        else
          name
        end
      end

      # Returns true if the adapter's missing_features prevent this spec from running
      def skipped_by?(missing_features)
        missing_set = missing_features.is_a?(Set) ? missing_features : Set.new(missing_features.map(&:to_sym))
        features.any? { |f| missing_set.include?(f) }
      end

      # Return an isolated execution variant for one concrete parse mode.
      # Multi-mode declarations are expanded by the runner in strictness order.
      def with_error_mode(mode, label: false)
        mode = mode.to_sym
        copy = dup
        copy.instance_variable_set(:@error_mode, mode)
        copy.instance_variable_set(:@error_modes, [mode])

        parse_features = [:strict2_parsing, :strict_parsing, :lax_parsing]
        features = @features.reject { |feature| parse_features.include?(feature) }
        features << :"#{mode}_parsing"
        copy.instance_variable_set(:@features, features)
        copy.instance_variable_set(:@name, "#{@name} [error_mode=#{mode}]") if label
        copy
      end

      # Check if this spec expects a parse error
      def expects_parse_error?
        errors.key?("parse_error") || errors.key?(:parse_error)
      end

      # Check if this spec expects a render error
      def expects_render_error?
        errors.key?("render_error") || errors.key?(:render_error)
      end

      # Check if this spec expects output to match patterns
      def expects_output_patterns?
        errors.key?("output") || errors.key?(:output)
      end

      # Check if this spec uses expected_pattern for regex matching
      def expects_pattern?
        !expected_pattern.nil?
      end

      # Get the expected pattern as a Regexp
      def expected_pattern_regex
        return unless expected_pattern
        expected_pattern.is_a?(Regexp) ? expected_pattern : Regexp.new(expected_pattern)
      end

      # Get patterns for a specific error type
      # String patterns are escaped (literal match) and case-insensitive
      # Regex patterns are used as-is
      def error_patterns(type)
        patterns = errors[type.to_s] || errors[type.to_sym] || []
        Array(patterns).map { |p| p.is_a?(Regexp) ? p : Regexp.new(Regexp.escape(p.to_s), Regexp::IGNORECASE) }
      end

      # Returns the effective hint (spec-level hint takes precedence over source-level)
      def effective_hint
        base_hint = @hint || @source_hint
        return base_hint unless doc

        doc_path = resolve_doc_path
        if doc_path && base_hint
          "#{base_hint.chomp}\n\nSee: #{doc_path}"
        elsif doc_path
          "See: #{doc_path}"
        else
          base_hint
        end
      end

      # Returns source-level required options
      attr_reader :source_required_options

      # Validate the spec and raise SpecValidationError if invalid
      def validate!
        validation_errors = []

        # Rule 1: Must have name
        if name.nil? || name.to_s.strip.empty?
          validation_errors << "missing required field 'name'"
        end

        # Rule 2: Must have template (can be empty string, but not nil)
        if template.nil?
          validation_errors << "missing required field 'template'"
        end

        # Rule 3: Must have either expected, expected_pattern, or errors
        if expected.nil? && expected_pattern.nil? && (errors.nil? || errors.empty?)
          validation_errors << "must have either 'expected', 'expected_pattern', or 'errors' (got neither)"
        end

        # Rule 3b: Cannot have both expected and expected_pattern
        if expected && expected_pattern
          validation_errors << "cannot have both 'expected' and 'expected_pattern' (use one or the other)"
        end

        # Rule 4: Check for unknown error keys
        if errors && !errors.empty?
          error_keys = errors.keys.map(&:to_s)
          unknown_keys = error_keys - VALID_ERROR_KEYS
          if unknown_keys.any?
            validation_errors << "unknown error type(s): #{unknown_keys.join(", ")} (valid: #{VALID_ERROR_KEYS.join(", ")})"
          end
        end

        # Rule 5: render_errors: true should only have output errors, not thrown errors
        if render_errors && errors && !errors.empty?
          has_thrown_errors = errors.key?("parse_error") || errors.key?(:parse_error) ||
            errors.key?("render_error") || errors.key?(:render_error)
          if has_thrown_errors
            validation_errors << "render_errors: true but has parse_error/render_error (use errors.output for rendered errors)"
          end
        end

        # Rule 6: render_errors: false (or not set) should not have output errors
        if !render_errors && errors && !errors.empty?
          has_output_errors = errors.key?("output") || errors.key?(:output)
          if has_output_errors
            validation_errors << "has errors.output but render_errors is not true (output errors require render_errors: true)"
          end
        end

        # Rule 7: If expected contains "Liquid error", render_errors should be true
        if expected.is_a?(String) && expected =~ /\ALiquid(?: \w+)? error/i && !render_errors
          validation_errors << "expected contains 'Liquid error' but render_errors is not true (error output requires render_errors: true, or use errors.output)"
        end

        # Raise if any validation errors
        if validation_errors.any?
          raise SpecValidationError.new(
            spec_name: name || "(unnamed)",
            source_file: source_file,
            line_number: line_number,
            errors: validation_errors,
          )
        end

        true
      end

      # Check if spec is valid without raising
      def valid?
        validate!
        true
      rescue SpecValidationError
        false
      end

      # Get validation errors without raising
      def validation_errors
        validate!
        []
      rescue SpecValidationError => e
        e.errors
      end

      # Instantiate environment for this spec
      # Deep copy and instantiate any deferred objects
      def instantiate_environment
        return {} unless @raw_environment.is_a?(Hash)

        deep_instantiate(@raw_environment)
      end

      # Instantiate filesystem for this spec
      # Returns an object that responds to read_template_file
      # Filesystem is always a simple hash of filename => content
      # Special key '_error-message' sets the error message for missing files
      def instantiate_filesystem
        return if @raw_filesystem.nil?

        # Filesystem is always a plain hash - no instantiate: patterns
        # Just filename keys mapping to template content strings
        # An empty hash {} means "filesystem exists but has no files" (returns not found errors)
        # nil means "no filesystem" (includes not allowed)
        files = case @raw_filesystem
        when Hash
          # Filter out any non-string values (legacy instantiate: patterns)
          @raw_filesystem.reject { |k, _| k.to_s == "instantiate" }
        else
          {}
        end

        # Extract special _error-message key if present
        error_message = files.delete("_error-message")

        SimpleFileSystem.new(files, error_message: error_message)
      end

      # Instantiate template_factory for this spec
      def instantiate_template_factory
        return if @raw_template_factory.nil?

        deep_instantiate(@raw_template_factory)
      end

      private

      # Deep copy a hash and instantiate any deferred objects
      def deep_instantiate(obj, seen = {}.compare_by_identity)
        return seen[obj] if seen.key?(obj)

        case obj
        when Hash
          # Check if this is an instantiate definition (single key starting with "instantiate:")
          if obj.size == 1
            key = obj.keys.first
            value = obj.values.first
            if key.is_a?(String) && key.start_with?("instantiate:")
              class_name = key.sub("instantiate:", "").chomp(":")
              # Deep instantiate the parameters first
              params = deep_instantiate(value, seen)
              # Create a fresh instance via the registry
              instance = ClassRegistry.instantiate(class_name, params)
              return instance if instance
            end
          end

          # Otherwise, do a deep copy
          copy = {}
          seen[obj] = copy
          obj.each do |k, v|
            copy[deep_instantiate(k, seen)] = deep_instantiate(v, seen)
          end
          copy
        when Array
          copy = []
          seen[obj] = copy
          obj.each { |v| copy << deep_instantiate(v, seen) }
          copy
        when String
          # Handle string formats:
          #   "instantiate:ClassName"           → no args
          #   "instantiate:ClassName.new(arg)"  → single arg
          if obj.start_with?("instantiate:")
            if obj =~ /\Ainstantiate:(\w+)\.new\((.+)\)\z/
              class_name = ::Regexp.last_match(1)
              arg_str = ::Regexp.last_match(2)
              arg = begin
                Integer(arg_str)
              rescue ArgumentError
                arg_str
              end
              instance = ClassRegistry.instantiate(class_name, arg)
              return instance if instance
            elsif obj =~ /\Ainstantiate:(\w+)\z/
              class_name = ::Regexp.last_match(1)
              instance = ClassRegistry.instantiate(class_name, {})
              return instance if instance
            end
          end
          obj
        else
          # Already instantiated or primitive
          obj
        end
      end

      # Resolve the doc path relative to liquid-spec/docs
      def resolve_doc_path
        return unless doc

        # Find liquid-spec root (where docs/ lives)
        spec_root = File.expand_path("../../..", __dir__)
        doc_file = File.join(spec_root, "docs", doc)

        if File.exist?(doc_file)
          doc_file
        else
          # Try without docs/ prefix
          alt_path = File.join(spec_root, doc)
          File.exist?(alt_path) ? alt_path : nil
        end
      end

      # Simple filesystem implementation for specs
      # Supports a custom error_message for missing files via _error-message key
      class SimpleFileSystem
        attr_reader :templates

        def initialize(templates, error_message: nil)
          @templates = (templates || {}).transform_keys do |key|
            key.to_s.downcase
          end
          @error_message = error_message
        end

        def read_template_file(template_path)
          original_path = template_path.to_s
          path = original_path.downcase
          return @templates[path] if @templates.key?(path)

          if path.end_with?(".liquid")
            stem = path.delete_suffix(".liquid")
            return @templates[stem] if !stem.empty? && @templates.key?(stem)
          elsif @templates.key?("#{path}.liquid")
            return @templates["#{path}.liquid"]
          end

          raise Liquid::FileSystemError, @error_message || "Could not find asset #{original_path}"
        end

        def to_h
          @templates.dup
        end
      end
    end
  end
end
