# frozen_string_literal: true

require "digest"

module Liquid
  module Spec
    module Adversarial
      # Grammar-guided synthetic template generator.
      #
      # Unlike Mutators, which make small surface changes to existing spec
      # templates, this builds fresh, structurally valid Liquid programs from a
      # small AST-like grammar. The generator deliberately composes the
      # constructs that tend to expose implementation gaps: nested control flow
      # with break/continue, shadowed assign/increment/decrement, forloop and
      # tablerowloop dot and bracket lookups, mixed-type case/when arms,
      # multi-line {% liquid %} blocks, cycle/raw/doc/ifchanged, standard
      # collection/string/encoding/math filters, and render/include partials.
      #
      # Output is deterministic for a given seed and can be compared against
      # the reference implementation just like any other generated case.
      class Grammar
        ENVIRONMENT = {
          "arr" => [1, 2, 3],
          "nums" => [0, -1, 2, 2.5],
          "mixed" => [nil, "b", "A", "a", nil, "B"],
          "items" => [
            { "name" => "beta", "price" => 10, "active" => true },
            { "name" => "Alpha", "price" => 2, "active" => false },
            { "name" => "gamma", "price" => nil, "active" => true },
          ],
          "str" => "Hello World",
          "html" => "<p>A &amp; B &lt; 3</p>\nline2",
          "b64" => "SGVsbG8=",
          "uni" => "Straße ﬁle Σίσυφος",
          "empty_arr" => [],
          "obj" => { "a" => 1, "b" => "two" },
          "flag" => true,
          "num" => 5,
          "big" => 9_007_199_254_740_993,
          "dt" => "2024-06-15 13:45:30 UTC",
        }.freeze

        FILESYSTEM = {
          "part" => "P[{{ item }}|{{ x }}|{{ forloop.index }}]",
          "item" => "I({{ item }}:{{ tablerowloop.col }})",
          "shadow" => "{{ x }}:{{ y }}",
        }.freeze

        EXPRESSIONS = [
          "1",
          "-2",
          "0.1",
          "-0.5",
          "9223372036854775807",
          "9007199254740993",
          "'Straße'",
          '"ﬁle"',
          "arr",
          "arr[0]",
          "arr[1]",
          "nums",
          "mixed",
          "items",
          "str",
          "html",
          "b64",
          "uni",
          "obj.a",
          "num",
          "big",
          "dt",
          "flag",
          "empty_arr",
          "missing_var",
        ].freeze

        FILTERS = [
          "plus: 1",
          "minus: 2",
          "times: 3",
          "divided_by: 2",
          "divided_by: 2.0",
          "modulo: 3",
          "abs",
          "ceil",
          "floor",
          "round: 2",
          "round: -1",
          "at_least: 0",
          "at_most: 9999999999",
          "upcase",
          "downcase",
          "capitalize",
          "strip",
          "lstrip",
          "rstrip",
          "strip_newlines",
          "strip_html",
          "newline_to_br",
          "escape",
          "escape_once",
          "url_encode",
          "url_decode",
          "base64_encode",
          "base64_url_safe_encode",
          "append: 'x'",
          "prepend: 'y'",
          "replace: 'a', 'b'",
          "replace_first: 'l', 'L'",
          "replace_last: 'l', 'L'",
          "remove: 'a'",
          "remove_first: 'l'",
          "remove_last: 'l'",
          "slice: 0, 2",
          "slice: -2, 2",
          "truncate: 5",
          "truncatewords: 1",
          "split: ' '",
          "join: ','",
          "size",
          "first",
          "last",
          "reverse",
          "compact",
          "uniq",
          "default: 'd'",
          "default: 'd', allow_false: true",
          "date: '%Y-%m-%d'",
        ].freeze

        ARRAY_FILTERS = [
          "items | where: 'active', true | map: 'name' | join: ','",
          "items | reject: 'active', true | map: 'name' | join: ','",
          "items | find: 'active', true | size",
          "items | find_index: 'name', 'Alpha'",
          "items | has: 'active', false",
          "items | map: 'price' | compact | sum",
          "items | sum: 'price'",
          "mixed | compact | sort_natural | join: '|'",
          "mixed | compact | sort | join: '|'",
          "arr | concat: nums | uniq | join: ','",
          "b64 | base64_decode",
          "b64 | base64_url_safe_decode",
        ].freeze

        COMPARISONS = ["==", "!=", ">", "<", ">=", "<=", "contains"].freeze

        UNICODE_TEXT = [
          "α",
          "\u00A0",
          " ",
          "\n",
          "Straße",
          "ﬁ",
        ].freeze

        def initialize(seed: 1)
          @random = Random.new(seed)
          @counter = 0
        end

        # Returns an array of synthetic case hashes with :name, :template,
        # :environment, and :filesystem.
        def generate(limit: 10)
          Array.new(limit) do |index|
            template = top_level_template
            {
              name: "synthetic_grammar_#{index}_#{Digest::SHA256.hexdigest(template)[0, 8]}",
              template: template,
              environment: ENVIRONMENT,
              filesystem: FILESYSTEM,
            }
          end
        end

        private

        def next_id
          @counter += 1
        end

        def pick(list)
          list[@random.rand(list.length)]
        end

        def maybe(probability)
          @random.rand < probability
        end

        def output_expr
          return "{{ #{pick(ARRAY_FILTERS)} }}" if maybe(0.22)

          expr = pick(EXPRESSIONS)
          return "{{ #{expr} }}" unless maybe(0.55)

          "{{ #{expr} | #{pick(FILTERS)} }}"
        end

        def top_level_template
          parts = ["#{pick(UNICODE_TEXT)}grammar#{next_id}:"]
          parts << output_expr
          (1 + @random.rand(2)).times do
            parts << block(depth: 2)
          end
          parts << output_expr
          parts.join("\n")
        end

        def block(depth:)
          return output_expr if depth <= 0

          case @random.rand(17)
          when 0 then assign_block
          when 1 then increment_block
          when 2 then capture_block(depth)
          when 3 then if_block(depth)
          when 4 then unless_block(depth)
          when 5 then case_block(depth)
          when 6 then for_block(depth)
          when 7 then tablerow_block(depth)
          when 8 then ifchanged_block(depth)
          when 9 then liquid_block(depth)
          when 10 then render_block
          when 11 then include_block
          when 12 then comment_block
          when 13 then cycle_block
          when 14 then raw_block
          when 15 then doc_block
          else output_expr
          end
        end

        def body(depth:)
          Array.new(1 + @random.rand(3)) { block(depth: depth - 1) }.join
        end

        def assign_block
          var = ["x", "y", "cap"][@random.rand(3)]
          if maybe(0.35)
            "{% assign #{var} = #{pick(EXPRESSIONS)} | #{pick(FILTERS)} %}{{ #{var} }}"
          else
            "{% assign #{var} = #{pick(EXPRESSIONS)} %}{{ #{var} }}"
          end
        end

        def increment_block
          name = ["counter", "c"][@random.rand(2)]
          tag = @random.rand(2).zero? ? "increment" : "decrement"
          if maybe(0.3)
            "{% assign #{name} = 10 %}{% #{tag} #{name} %}[{{ #{name} }}]{% #{tag} #{name} %}"
          else
            "{% #{tag} #{name} %}{% #{tag} #{name} %}"
          end
        end

        def capture_block(depth)
          var = "cap_#{next_id}"
          "{% capture #{var} %}#{body(depth: depth)}{% endcapture %}C[{{ #{var} }}]"
        end

        def if_block(depth)
          expr = pick(EXPRESSIONS)
          op = pick(COMPARISONS)
          rhs = pick(EXPRESSIONS)
          condition = "#{expr} #{op} #{rhs}"
          condition = "#{expr} #{pick(%w[and or])} #{rhs}" if maybe(0.25)
          result = "{% if #{condition} %}#{body(depth: depth)}"
          result += "{% elsif #{pick(EXPRESSIONS)} %}#{body(depth: depth)}" if maybe(0.35)
          result += "{% else %}#{body(depth: depth)}" if maybe(0.5)
          "#{result}{% endif %}"
        end

        def unless_block(depth)
          "{% unless #{pick(EXPRESSIONS)} %}#{body(depth: depth)}{% else %}#{body(depth: depth)}{% endunless %}"
        end

        def case_block(depth)
          expr = pick(EXPRESSIONS)
          arms = []
          arms << "{% when 1 %}#{body(depth: depth)}"
          arms << "{% when 2, 3 %}#{body(depth: depth)}"
          arms << "{% when 4 or 5 %}#{body(depth: depth)}"
          arms << "{% when (4..6) %}#{body(depth: depth)}"
          arms << "{% when empty %}#{body(depth: depth)}"
          arms << "{% when 'a' %}#{body(depth: depth)}"
          arms << "{% else %}#{body(depth: depth)}"
          "{% case #{expr} %}#{arms.sample(random: @random)}{% endcase %}"
        end

        def for_block(depth)
          var = "i"
          collection = pick(["arr", "(1..3)", "nums", "empty_arr", "arr[0]"])
          attrs = []
          attrs << "reversed" if maybe(0.3)
          attrs << pick(["limit: 2", "limit: 0", "offset: 1", "offset: -1"]) if maybe(0.5)
          attr_text = attrs.empty? ? "" : " #{attrs.join(" ")}"
          inside = +""
          inside << "[{{ #{var} }}:{{ forloop.index }}:{{ forloop['length'] }}:{{ forloop.length }}]"
          inside << "{% if forloop.first %}F{% endif %}"
          inside << "{% if forloop.index == 2 %}{% continue %}{% endif %}" if maybe(0.35)
          inside << "{% if forloop.last %}{% break %}{% endif %}" if maybe(0.35)
          inside << body(depth: depth) if maybe(0.4)
          else_body = maybe(0.35) ? "{% else %}E" : ""
          "{% for #{var} in #{collection}#{attr_text} %}#{inside}#{else_body}{% endfor %}"
        end

        def tablerow_block(depth)
          var = "i"
          cols = pick(["cols: 2", "cols: 1", "", "limit: 2"])
          cols = cols.empty? ? "" : " #{cols}"
          inside = "I[{{ #{var} }}:{{ tablerowloop.col }}:{{ tablerowloop.row }}:{{ tablerowloop['col'] }}]"
          inside << body(depth: depth) if maybe(0.35)
          "{% tablerow #{var} in arr#{cols} %}#{inside}{% endtablerow %}"
        end

        def ifchanged_block(depth)
          "{% ifchanged %}#{body(depth: depth)}{% endifchanged %}"
        end

        def liquid_block(_depth)
          lines = [
            "# inline comment #{next_id}",
            "assign lq = #{pick(EXPRESSIONS)}",
            "echo lq",
            "if lq",
            "echo 'T'",
            "else",
            "echo 'F'",
            "endif",
            "comment",
            "ignored liquid comment",
            "endcomment",
            "for li in (1..3)",
            "echo li",
            "endfor",
          ]
          "{% liquid\n#{lines.join("\n")}\n%}"
        end

        def render_block
          if maybe(0.2)
            "{% render 'missing_partial_#{next_id}' %}"
          elsif maybe(0.5)
            "{% render 'part' for arr as item, x: #{pick(EXPRESSIONS)} %}"
          else
            "{% render 'shadow', x: #{pick(EXPRESSIONS)}, y: #{pick(EXPRESSIONS)} %}"
          end
        end

        def include_block
          if maybe(0.5)
            "{% include 'part' with num %}"
          else
            "{% include 'shadow', x: num %}"
          end
        end

        def comment_block
          "{% comment %}hidden #{next_id}{% endcomment %}#{output_expr}"
        end

        def cycle_block
          if maybe(0.5)
            "{% cycle 'g': 'a', 'b' %}{% cycle 'g': 'a', 'b' %}{% cycle 'g': 'a', 'b' %}"
          else
            "{% cycle 'x', 'y' %}{% cycle 'x', 'y' %}{% cycle 'x', 'y' %}"
          end
        end

        def raw_block
          "{% raw %}{{ not_rendered }} {% if x %}{% endraw %}"
        end

        def doc_block
          "{% doc %}documented #{next_id} {{ ignored }}{% enddoc %}#{output_expr}"
        end
      end
    end
  end
end
