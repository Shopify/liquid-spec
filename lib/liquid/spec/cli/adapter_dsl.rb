# frozen_string_literal: true

require "timeout"

# LiquidSpec DSL for defining adapters
#
# Usage in adapter files:
#   LiquidSpec.setup do |ctx|
#     require "my_liquid"
#     # ctx is a hash you can store adapter state in
#     ctx[:environment] = MyLiquid::Environment.new
#   end
#
#   LiquidSpec.configure do |config|
#     config.suite = :liquid_ruby
#     config.missing_features = [:shopify_tags]
#   end
#
#   LiquidSpec.compile do |ctx, source, parse_options|
#     ctx[:template] = MyLiquid::Template.parse(source, **parse_options)
#   end
#
#   LiquidSpec.render do |ctx, assigns, render_options|
#     ctx[:template].render(assigns, **render_options)
#   end

module LiquidSpec
  DEFAULT_ADAPTER_TIMEOUT = 3
  PARSE_ERROR_MODES = [:strict2, :strict, :lax].freeze
  RENDER_ERROR_MODES = [:raise, :inline].freeze

  # Raised when an adapter compile/render call exceeds the timeout budget
  class AdapterTimeoutError < StandardError
    attr_reader :phase, :spec_name, :template_name, :source_file, :timeout_seconds

    def initialize(phase:, timeout_seconds:, spec_name: nil, template_name: nil, source_file: nil)
      @phase = phase
      @spec_name = spec_name
      @template_name = template_name
      @source_file = source_file
      @timeout_seconds = timeout_seconds

      message = ["Adapter #{phase} timed out after #{format_timeout(timeout_seconds)}"]
      details = []
      details << "spec: #{spec_name}" if spec_name
      details << "template: #{template_name}" if template_name
      details << source_file if source_file
      message << "(#{details.join(", ")})" unless details.empty?
      super(message.join(" "))
    end

    private

    def format_timeout(value)
      value.to_f == value.to_i ? "#{value.to_i}s" : "#{value}s"
    end
  end
  # Standard feature tags that specs/suites can require and adapters can list in
  # config.missing_features. Keep this inventory in sync with CLI::Features::FEATURE_DOCS.
  FEATURES = {
    core: "Full Liquid implementation with drop support",
    inline_errors: "Supports render_errors mode (errors rendered inline instead of raised)",
    ruby_types: "Supports Ruby-specific types (symbols in hash keys/output)",
    lax_parsing: "Supports error_mode: :lax for lenient parsing",
    strict_parsing: "Supports error_mode: :strict",
    strict2_parsing: "Supports error_mode: :strict2 (Liquid 5.12+ relaxed trailing comma/colon syntax)",
    self_environment_shadowing: "Environment variables named self shadow the synthetic SelfDrop",
    shopify_tags: "Shopify-specific tags (schema, style, section, etc.)",
    shopify_objects: "Shopify-specific objects (section, block, content_for_header)",
    shopify_filters: "Shopify-specific filters (asset_url, image_url, etc.)",
    shopify_error_handling: "Shopify-specific error handling and recovery behavior",
    shopify_blank: "Shopify-specific blank keyword semantics",
    shopify_string_access: "Shopify-specific string.first/last character access",
    shopify_error_format: "Shopify-specific error message formatting",
    shopify_includes: "Shopify-specific include/render behavior",
    ruby_drops: "Tests requiring Ruby drop objects with specific behavior",
    to_liquid_call_count: "Tests asserting Ruby's exact to_liquid invocation count",
    drop_class_output: "Tests expecting Ruby Drop class-name output",
    template_factory: "Tests using custom template factories for partial lookup",
    binary_data: "Tests with binary/non-UTF8 data",
    strict2_blank_body_errors: "strict2 surfaces inline errors even when the block body is blank",
    drops: "Standard test drop library (BooleanDrop, MethodDrop, SequenceDrop, etc.)",
    shopify_resource_limits: "Shopify resource limit enforcement (render score tracking, cumulative limits across partials)",
    range_resource_limits: "Post-5.13 range iteration resource-limit accounting",
    randomness: "Specs using generated random values for increased coverage",
    adversarial: "Adversarial, extreme nesting/chain, DoS boundary, and pathological stress specs",
  }.freeze
  class Configuration
    attr_accessor :suite, :filter, :verbose, :strict_only
    attr_reader :known_failures, :suites, :error_modes, :render_error_modes

    def initialize
      @suite = :all
      @suites = nil
      @filter = nil
      @verbose = false
      @strict_only = false
      @missing_features = []
      @known_failures = []
      @error_modes = [:strict2]
      @render_error_modes = [:raise]
    end

    # Set multiple suites to run (overrides suite)
    def suites=(list)
      @suites = Array(list).map(&:to_sym)
    end

    def missing_features=(list)
      @missing_features = Array(list).map(&:to_sym)
    end

    # Parse modes the adapter deliberately supports. Runs always prefer the
    # highest strictness: strict2, then strict, then lax.
    def error_modes=(list)
      modes = Array(list).map(&:to_sym)
      unknown = modes - PARSE_ERROR_MODES
      raise ArgumentError, "Unknown error mode(s): #{unknown.join(", ")}" unless unknown.empty?
      raise ArgumentError, "At least one error mode is required" if modes.empty?

      @error_modes = PARSE_ERROR_MODES.select { |mode| modes.include?(mode) }
    end

    # Raised render errors are the default contract. Inline errors are an
    # optional second rendering mode used only by specs that request them.
    def render_error_modes=(list)
      modes = Array(list).map(&:to_sym)
      unknown = modes - RENDER_ERROR_MODES
      raise ArgumentError, "Unknown render error mode(s): #{unknown.join(", ")}" unless unknown.empty?
      raise ArgumentError, "At least one render error mode is required" if modes.empty?

      @render_error_modes = RENDER_ERROR_MODES.select { |mode| modes.include?(mode) }
    end

    def missing_features
      features = @missing_features.dup
      features << :strict2_parsing unless @error_modes.include?(:strict2)
      features << :strict_parsing unless @error_modes.include?(:strict)
      features << :lax_parsing unless @error_modes.include?(:lax)
      features << :inline_errors unless @render_error_modes.include?(:inline)
      features.uniq
    end

    def known_failures=(list)
      @known_failures = Array(list).map(&:to_s)
    end

    def missing_feature?(name)
      missing_features.include?(name.to_sym)
    end
  end

  # Exception raised when an adapter should be skipped
  class SkipAdapter < StandardError; end

  class << self
    attr_reader :compile_block, :render_block, :dump_artifact_block, :load_artifact_block,
      :config, :setup_block, :ctx
    attr_accessor :cli_options, :adapter_name
    attr_reader :adapter_timeout_seconds, :required_rubyopt

    # Skip this adapter with a reason
    def skip!(reason)
      raise SkipAdapter, reason
    end

    def configure
      @config ||= Configuration.new
      yield @config if block_given?
      @config
    end

    def missing_features
      @config&.missing_features || Configuration.new.missing_features
    end

    # Declare Ruby flags this adapter needs (e.g. "--yjit").
    # bench reads this before spawning the subprocess so the flags
    # are present at Ruby boot time.
    def rubyopt(flags)
      @required_rubyopt = flags
    end

    # Called once before running specs
    # Block receives ctx hash for storing adapter state
    def setup(&block)
      @setup_block = block
    end

    # Define how to compile/parse a template
    # Block receives: ctx, source, parse_options
    # Should store the template in ctx[:template]
    def compile(&block)
      @compile_block = block
    end

    # Define how to render a compiled template
    # Block receives: ctx, assigns, render_options
    # Template should be retrieved from ctx[:template] (set during compile)
    def render(&block)
      @render_block = block
    end

    # OPTIONAL: export the just-compiled template as the exact binary String
    # an application would persist in a shared cache or database. This hook is
    # called immediately after compile, before render can mutate template state.
    #
    # The artifact must be usable without source code by another process running
    # the same implementation. Include all compile-time state needed by load.
    # Block receives ctx and must return a binary-safe String.
    #
    # Declaring BOTH artifact hooks enables payload-size, steady-state load,
    # and same-process load+first-render benchmarks. --bench warns when either
    # is absent because those production-path measurements would otherwise vanish.
    def dump_artifact(&block)
      @dump_artifact_block = block
    end

    # OPTIONAL: import bytes produced by dump_artifact without recompiling the
    # source. Restore every adapter-context value that the regular render hook
    # needs.
    #
    # Block receives ctx, artifact bytes, and the runtime options Hash that the
    # following render will receive. It must leave ctx ready for the normal
    # LiquidSpec.render hook. Runtime assigns,
    # registers, and filesystems still arrive through that render hook and must
    # not be captured in the artifact.
    def load_artifact(&block)
      @load_artifact_block = block
    end

    # True when the adapter implements the artifact protocol (both hooks).
    def artifact_capable?
      !@dump_artifact_block.nil? && !@load_artifact_block.nil?
    end

    def reset!
      @compile_block = nil
      @render_block = nil
      @dump_artifact_block = nil
      @load_artifact_block = nil
      @setup_block = nil
      @config = nil
      @ctx = {}
      @cli_options = {}
      @adapter_name = nil
      @running_from_cli = false
      @setup_done = false
      env_timeout = ENV["LIQUID_SPEC_ADAPTER_TIMEOUT"]
      @adapter_timeout_seconds = DEFAULT_ADAPTER_TIMEOUT
      if env_timeout && !env_timeout.strip.empty?
        begin
          @adapter_timeout_seconds = parse_timeout_value(env_timeout)
        rescue ArgumentError => e
          warn "[liquid-spec] Ignoring invalid LIQUID_SPEC_ADAPTER_TIMEOUT '#{env_timeout}': #{e.message}"
          @adapter_timeout_seconds = DEFAULT_ADAPTER_TIMEOUT
        end
      end
    end

    def run_setup!
      return if @setup_done

      @setup_done = true
      @ctx ||= {}

      # Autoload Liquid so adapters can require it without full path
      Object.autoload(:Liquid, "liquid") unless defined?(::Liquid)

      @setup_block&.call(@ctx)
    end

    def do_compile(source, options = {}, context = nil)
      run_setup!
      raise "No compile block defined. Use LiquidSpec.compile { |ctx, source, options| ... }" unless @compile_block

      invoke_adapter_phase(:compile, context) { @compile_block.call(@ctx, source, options) }
    end

    def do_render(assigns, render_options = {}, context = nil)
      run_setup!
      raise "No render block defined. Use LiquidSpec.render { |ctx, assigns, render_options| ... }" unless @render_block

      invoke_adapter_phase(:render, context) { @render_block.call(@ctx, assigns, render_options) }
    end

    def do_dump_artifact(context = nil)
      run_setup!
      raise "No dump_artifact block defined. Use LiquidSpec.dump_artifact { |ctx| ... }" unless @dump_artifact_block

      invoke_adapter_phase(:dump_artifact, context) { @dump_artifact_block.call(@ctx) }
    end

    def do_load_artifact(blob, load_options = {}, context = nil)
      run_setup!
      raise "No load_artifact block defined. Use LiquidSpec.load_artifact { |ctx, blob, options| ... }" unless @load_artifact_block

      invoke_adapter_phase(:load_artifact, context) { @load_artifact_block.call(@ctx, blob, load_options) }
    end

    def adapter_timeout_seconds=(value)
      raise ArgumentError, "Adapter timeout must be provided" if value.nil?

      @adapter_timeout_seconds = parse_timeout_value(value)
    end

    def adapter_context(spec = nil, overrides = {})
      context = {}

      if spec
        context[:spec_name] = spec.name if spec.respond_to?(:name) && spec.name
        if spec.respond_to?(:template_name) && spec.template_name
          context[:template_name] = spec.template_name
        end
        if spec.respond_to?(:source_file) && spec.source_file
          location = spec.source_file
          if spec.respond_to?(:line_number) && spec.line_number
            location = "#{location}:#{spec.line_number}"
          end
          context[:source_file] = location
        end
        context[:complexity] = spec.complexity if spec.respond_to?(:complexity) && spec.complexity
        context[:features] = spec.features if spec.respond_to?(:features) && spec.features&.any?
        context[:error_mode] = spec.error_mode if spec.respond_to?(:error_mode) && spec.error_mode
      end

      overrides&.each do |key, value|
        if value.nil? && key.to_sym != :adapter_timeout
          next
        end
        context[key.to_sym] = value
      end

      context
    end

    def running_from_cli!
      @running_from_cli = true
    end

    def running_from_cli?
      @running_from_cli
    end

    # Programmatic API for evaluating specs from Ruby code
    def evaluate(adapter_path, yaml_or_hash, options = {})
      require_relative "eval"

      reset!
      @running_from_cli = true
      load(File.expand_path(adapter_path))

      eval_options = {
        verbose: options[:verbose],
        compare: options[:compare],
        assigns: {},
      }
      eval_options[:adapter_timeout] = options[:adapter_timeout] if options.key?(:adapter_timeout)

      if yaml_or_hash.is_a?(Hash)
        eval_options[:liquid] = yaml_or_hash[:template] || yaml_or_hash["template"]
        eval_options[:expected] = yaml_or_hash[:expected] || yaml_or_hash["expected"]
        eval_options[:assigns] = yaml_or_hash[:environment] || yaml_or_hash["environment"] ||
          yaml_or_hash[:assigns] || yaml_or_hash["assigns"] || {}
        eval_options[:spec_data] = yaml_or_hash.transform_keys(&:to_s)
      else
        eval_options[:stdin_yaml] = yaml_or_hash.to_s
      end

      Liquid::Spec::CLI::Eval.run_eval(eval_options, adapter_path)
    end

    private

    def invoke_adapter_phase(phase, context)
      timeout = extract_timeout(context)
      return yield unless timeout && timeout.positive?

      spec_name = context && (context[:spec_name] || context["spec_name"])
      template_name = context && (context[:template_name] || context["template_name"])
      source_file = context && (context[:source_file] || context["source_file"])

      Timeout.timeout(timeout) { yield }
    rescue Timeout::Error
      raise AdapterTimeoutError.new(
        phase: phase,
        timeout_seconds: timeout,
        spec_name: spec_name,
        template_name: template_name,
        source_file: source_file,
      )
    end

    def extract_timeout(context)
      return context[:adapter_timeout] if context&.key?(:adapter_timeout)
      return context["adapter_timeout"] if context&.key?("adapter_timeout")

      @adapter_timeout_seconds
    end

    def parse_timeout_value(value)
      str = value.to_s.strip
      raise ArgumentError, "Adapter timeout must be a positive number of seconds" if str.empty?

      seconds = Float(str)
      raise ArgumentError, "Adapter timeout must be greater than 0 seconds" if seconds <= 0

      seconds
    rescue ArgumentError
      raise ArgumentError, "Adapter timeout must be a positive number of seconds"
    end
  end
end
