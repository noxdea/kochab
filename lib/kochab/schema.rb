# frozen_string_literal: true

module Kochab
  # Typed settings metadata, source-aware validation, and safe layer merging.
  class Schema
    UNSET = Object.new.freeze
    TYPES = %i[any array boolean integer map null number object string].freeze
    Rule = Struct.new(:field, :type, :children, :patterns, :prefix, :item, :additional, :required, :constraints,
      :default_set, :default, keyword_init: true) do
      # Rules for an object member, most specific first. Empty when undeclared.
      def members(name)
        matching = patterns.filter_map { |pattern, rule| rule if Schema.match?(pattern, name) }
        found = [children[name], *matching].compact
        found.empty? && additional.is_a?(Rule) ? [additional] : found
      end

      def element(index) = prefix[index] || item
    end
    private_constant :UNSET, :TYPES, :Rule

    def self.define(&block)
      raise ArgumentError, "a schema block is required" unless block

      builder = Builder.new
      block.arity.zero? ? builder.instance_eval(&block) : block.call(builder)
      new(rule(nil, :object, children: builder.rules))
    end

    # Without strict, keywords added after 0.2.0 are ignored as they were then.
    def self.from_json_schema(hash, strict: false, schemas: {})
      raise TypeError, "JSON Schema must be a Hash" unless hash.is_a?(Hash)

      compiler = JsonCompiler.new(hash, strict: strict, schemas: schemas)
      root = compiler.compile_root
      new(root)
    end

    def initialize(root)
      @root = root
      validate_defaults!
    end

    def defaults
      copy(default_for(@root) || {})
    end

    def describe(path)
      rule, found = find_rule(path)
      rule && located_field(rule, found)
    end

    # Collected on first use, since there is one field for every path.
    def fields
      fields = @fields || collect_fields(@root).freeze
      @fields = fields unless frozen?
      fields.dup
    end

    class << self
      def rule(field, type, children: [], item: nil, additional: true, required: [], constraints: {}, default_set: false)
        Rule.new(field: field, type: type, children: children.to_h { |child| [child.field.path.last, child] }.freeze, patterns: [].freeze, prefix: [].freeze, item: item, additional: additional,
          required: required.freeze, constraints: constraints.freeze, default_set: default_set,
          default: default_set ? field&.default : nil)
      end

      def rule_for_type(type, path)
        type = normalize_type(type)
        field = Field.new(path: frozen_copy(path), type: type, default: nil, items: nil, deprecated: false).freeze
        rule(field, type)
      end

      def normalize_type(type)
        unless type.is_a?(Array) || type.respond_to?(:to_sym)
          raise ArgumentError, "Unsupported schema type #{type.inspect}"
        end

        normalized = type.is_a?(Array) ? type.map { |entry| normalize_type(entry) }.freeze : type.to_sym
        raise ArgumentError, "Unsupported schema type #{type.inspect}" if normalized.is_a?(Array) && normalized.empty?

        valid = normalized.is_a?(Array) ? normalized.all? { |entry| TYPES.include?(entry) } : TYPES.include?(normalized)
        raise ArgumentError, "Unsupported schema type #{type.inspect}" unless valid

        normalized
      end

      def type_of(value)
        case value
        when nil then :null
        when true, false then :boolean
        when Integer then :integer
        when Numeric then :number
        when String then :string
        when Array then :array
        when Hash then :object
        else :any
        end
      end

      # A pattern that exceeds its time limit is reported as not matching.
      def match?(pattern, text)
        pattern.match?(text)
      rescue RegexpError
        false
      end

      def public_item(rule)
        rule.field&.type
      end

      def copy(value)
        case value
        when Hash then value.to_h { |key, entry| [copy(key), copy(entry)] }
        when Array then value.map { |entry| copy(entry) }
        else value.dup
        end
      rescue TypeError
        value
      end

      def frozen_copy(value)
        freeze_value(copy(value))
      end

      def freeze_value(value)
        case value
        when Hash then value.each { |key, entry| freeze_value(key); freeze_value(entry) }
        when Array then value.each { |entry| freeze_value(entry) }
        end
        value.freeze
      end
    end

    private

    def validate_defaults!
      diagnostics = []
      defaults = default_for(@root) || {}
      validate_rule(@root, defaults, [], nil, diagnostics, check_required: false)
      return if diagnostics.empty?

      raise ArgumentError, "Invalid schema default at #{diagnostics.first.path.join(".")}: #{diagnostics.first.message}"
    end

    def collect_fields(rule, path = [], ancestors = {}, fields = [])
      return fields if ancestors[rule.object_id]

      ancestors[rule.object_id] = true
      fields << located_field(rule, path) if rule.field
      nested = [*rule.children, *rule.patterns.map { |_, child| ["*", child] },
        *rule.prefix.each_with_index.map { |child, index| [index, child] }, [rule.prefix.length, rule.item], ["*", rule.additional]]
      nested.each { |part, child| collect_fields(child, path + [part], ancestors, fields) if child.is_a?(Rule) }
      ancestors.delete(rule.object_id)
      fields
    end

    # Imported rules are shared between paths, so their fields have none.
    def located_field(rule, path)
      field = rule.field
      return field if field.nil? || field.path

      field.dup.tap { |located| located.path = self.class.frozen_copy(path) }.freeze
    end

    def default_for(rule, ancestors = {})
      return copy(rule.default) if rule.default_set
      return unless default_below?(rule, ancestors.dup)

      ancestors[rule.object_id] = true
      values = rule.children.each_with_object({}) do |(name, child), result|
        value = default_for(child, ancestors)
        result[name] = value unless value.nil? && !child.default_set
      end
      ancestors.delete(rule.object_id)
      values
    end

    # Avoids walking every path through definitions that refer to each other.
    def default_below?(rule, seen)
      return true if rule.default_set
      return false if seen[rule.object_id] || ![:object, :map].include?(rule.type)

      seen[rule.object_id] = true
      rule.children.each_value.any? { |child| default_below?(child, seen) }
    end

    # Returns the rule and the path of its field. A path that returns to a
    # definition it is already inside leads to the field of that definition.
    def find_rule(path)
      raise TypeError, "path must be an Array" unless path.is_a?(Array)

      path.reduce([[@root, []]]) do |trail, part|
        rule, found = trail.last
        child, name = child_rule(rule, part)
        return nil unless child

        known = trail.index { |ancestor, _| ancestor.equal?(child) }
        known ? trail.first(known + 1) : trail + [[child, found + [name]]]
      end.last
    end

    def child_rule(rule, part)
      case rule.type
      when :object
        [rule.members(part).first, rule.children.key?(part) ? part : "*"] if part.is_a?(String)
      when :map
        [rule.item, rule.prefix.length] if part.is_a?(String)
      when :array
        [rule.element(part), [part, rule.prefix.length].min] if part.is_a?(Integer) && part >= 0
      end
    end

    def copy(value) = self.class.copy(value)

  end
end

require_relative "schema/builder"
require_relative "schema/json_compiler"
require_relative "schema/validation"
require_relative "schema/merge"
