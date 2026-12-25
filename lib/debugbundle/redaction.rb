# frozen_string_literal: true

require 'date'
require 'debugbundle/safe_input'

module DebugBundle
  module Redaction
    REDACTED_VALUE = '[REDACTED]'
    CIRCULAR_VALUE = '[Circular]'
    TRUNCATED_DEPTH_VALUE = '[Truncated:depth]'
    TRUNCATED_COLLECTION_VALUE = '[Truncated:collection]'
    UNSUPPORTED_VALUE = '[unsupported value]'
    DEFAULT_MAX_DEPTH = 5
    DEFAULT_MAX_STRING_LENGTH = 1_024
    DEFAULT_MAX_ARRAY_LENGTH = 50
    DEFAULT_MAX_HASH_KEYS = 50
    DEFAULT_SENSITIVE_FIELDS = %w[
      password
      secret
      token
      api_key
      apikey
      access_token
      refresh_token
      private_key
      reference_key
      passwd
      card_number
      credit_card
      cvv
      cvc
      pin
      expiry
      phone
      bearer
      session_id
      otp
      verification_code
      authorization
      cookie
      ssn
    ].freeze

    class Redactor
      def initialize(
        sensitive_fields: DEFAULT_SENSITIVE_FIELDS,
        exact_fields: [],
        max_depth: DEFAULT_MAX_DEPTH,
        max_string_length: DEFAULT_MAX_STRING_LENGTH,
        max_array_length: DEFAULT_MAX_ARRAY_LENGTH,
        max_hash_keys: DEFAULT_MAX_HASH_KEYS
      )
        @sensitive_terms = sensitive_fields.map { |field| compile_sensitive_term(field) }
        @exact_fields = compile_exact_fields(exact_fields)
        @max_depth = max_depth
        @max_string_length = max_string_length
        @max_array_length = max_array_length
        @max_hash_keys = max_hash_keys
      end

      def redact_value(value)
        sanitize(value, depth: 0, seen: {}.compare_by_identity)
      end

      private

      def sanitize(value, depth:, seen:)
        return TRUNCATED_DEPTH_VALUE if depth >= @max_depth

        case value
        when NilClass, TrueClass, FalseClass, Numeric
          value
        when String
          truncate_string(value)
        when Symbol
          truncate_string(value.to_s)
        when Time, DateTime
          value.iso8601
        when Array
          return CIRCULAR_VALUE if circular?(value, seen)

          mark_seen(value, seen)
          value.first(@max_array_length).map { |item| sanitize(item, depth: depth + 1, seen: seen) }.tap do |items|
            items << TRUNCATED_COLLECTION_VALUE if value.length > @max_array_length
          end
        when Hash
          return CIRCULAR_VALUE if circular?(value, seen)

          mark_seen(value, seen)
          sanitize_hash(value, depth: depth + 1, seen: seen)
        else
          # Application conversion methods can block or raise on the capture caller.
          UNSUPPORTED_VALUE
        end
      end

      def sanitize_hash(value, depth:, seen:)
        value.each_with_index.with_object({}) do |((key, nested_value), index), result|
          break result if index >= @max_hash_keys

          key_string = SafeInput.key(key)
          next unless key_string

          result[key_string] =
            sensitive_key?(key_string) ? REDACTED_VALUE : sanitize(nested_value, depth: depth, seen: seen)
        end.tap do |result|
          result['__truncated__'] = TRUNCATED_COLLECTION_VALUE if value.size > @max_hash_keys
        end
      end

      def truncate_string(value)
        return value if value.length <= @max_string_length

        value[0, @max_string_length] + TRUNCATED_COLLECTION_VALUE
      end

      def sensitive_key?(key)
        return true if exact_sensitive_key?(key)

        segments, joined = normalize_key(key)

        @sensitive_terms.any? do |term|
          joined == term[:joined] || contains_contiguous_segments?(segments, term[:segments])
        end
      end

      def exact_sensitive_key?(key)
        return false if @exact_fields.empty?

        text = key.to_s
        text.valid_encoding? && @exact_fields.key?(text.strip.downcase(:ascii))
      end

      def compile_exact_fields(fields)
        Array(fields).each_with_object({}) do |field, map|
          next unless field.is_a?(String) || field.is_a?(Symbol)

          text = field.to_s
          next unless text.valid_encoding?

          normalized = text.strip.downcase(:ascii)
          map[normalized] = true unless normalized.empty?
        end
      end

      def contains_contiguous_segments?(segments, target_segments)
        return false if target_segments.empty? || segments.empty? || target_segments.length > segments.length

        segments.each_index.any? do |index|
          segments[index, target_segments.length] == target_segments
        end
      end

      def normalize_key(key)
        underscored = key.to_s
                         .gsub(/([A-Z]+)([A-Z][a-z])/, '\\1_\\2')
                         .gsub(/([a-z\d])([A-Z])/, '\\1_\\2')
                         .downcase
        segments = underscored.split(/[^a-z0-9]+/).reject(&:empty?)
        [segments, segments.join]
      end

      def compile_sensitive_term(term)
        segments, joined = normalize_key(term)
        { segments: segments, joined: joined }
      end

      def circular?(value, seen)
        seen.key?(value)
      end

      def mark_seen(value, seen)
        seen[value] = true
      end
    end
  end
end
