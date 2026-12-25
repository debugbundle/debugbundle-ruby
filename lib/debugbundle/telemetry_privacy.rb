# frozen_string_literal: true

require 'json'
require 'uri'
require 'debugbundle/telemetry_privacy_text'

module DebugBundle
  # Mandatory bounded policy for application data; protocol-owned identifiers stay outside this projection.
  module TelemetryPrivacy
    REDACTED = '[REDACTED]'
    MAX_BYTES = 262_144
    MAX_CUSTOM_FIELDS = 128
    MAX_CUSTOM_FIELD_LENGTH = 64
    EMPTY_ARRAY = [].freeze
    EMPTY_HASH = {}.freeze
    FIELDS = %w[
      password secret token api_key apikey access_token refresh_token private_key reference_key passwd
      card_number credit_card cvv cvc pin expiry phone bearer session_id otp
      verification_code authorization cookie ssn client_secret x_api_key set_cookie
      proxy_authorization accessToken refreshToken privateKey referenceKey clientSecret
    ].freeze

    module_function

    def protect(value, additional_fields: EMPTY_ARRAY, exact_fields: EMPTY_ARRAY)
      validate_custom_fields!(additional_fields, exact_fields)

      trimmed_exact = exact_fields.empty? ? EMPTY_ARRAY : exact_fields.map(&:strip)
      exact_map = if trimmed_exact.empty?
                    EMPTY_HASH
                  else
                    trimmed_exact.to_h { |field| [field.downcase(:ascii), true] }
                  end
      work = { nodes: 0, bytes: 0, seen: {}.compare_by_identity, key_policy: {}, safe_text: {},
               fields: if additional_fields.empty?
                         CANONICAL_FIELDS
                       else
                         CANONICAL_FIELDS + additional_fields.map { |field| canonical(field) }.reject(&:empty?)
                       end,
               exact_fields: exact_map }
      result = visit(value, work, 0, true)
      raise ArgumentError, 'budget_exceeded' if JSON.generate(result).bytesize > MAX_BYTES

      result
    rescue JSON::GeneratorError, Encoding::InvalidByteSequenceError
      raise ArgumentError, 'unsafe_input'
    end

    def safe_event_identity?(event, additional_fields: EMPTY_ARRAY, exact_fields: EMPTY_ARRAY)
      validate_custom_fields!(additional_fields, exact_fields)
      correlation = event['correlation'] || EMPTY_HASH
      return false unless correlation.is_a?(Hash) && correlation.size <= 8

      values = event.values_at('schema_version', 'sdk_name', 'sdk_version') + correlation.values
      values.all? do |value|
        value.nil? || (value.is_a?(String) &&
          protect(value, additional_fields: additional_fields, exact_fields: exact_fields) == value)
      end
    rescue ArgumentError
      false
    end

    def validate_custom_fields!(additional_fields, exact_fields)
      unless additional_fields.is_a?(Array) && exact_fields.is_a?(Array) &&
             additional_fields.length + exact_fields.length <= MAX_CUSTOM_FIELDS
        raise ArgumentError, 'unsafe_input'
      end

      return if valid_custom_field_list?(additional_fields) && valid_custom_field_list?(exact_fields)

      raise ArgumentError, 'unsafe_input'
    end

    def valid_custom_field_list?(fields)
      fields.all? do |field|
        field.is_a?(String) && field.valid_encoding? &&
          field.length.between?(1, MAX_CUSTOM_FIELD_LENGTH) && !field.strip.empty?
      end
    end

    def canonical(value)
      value.downcase.gsub(/[^a-z0-9]/, '')
    end

    # Mandatory terms are immutable policy. Reuse their normalised form while
    # each projection still owns its counters, seen set and configured keys.
    CANONICAL_FIELDS = FIELDS.map { |field| canonical(field).freeze }.freeze

    def sensitive_key?(key, fields)
      segments = key
                 .gsub(/([A-Z]+)([A-Z][a-z])/, '\\1_\\2')
                 .gsub(/([a-z0-9])([A-Z])/, '\\1_\\2')
                 .downcase
                 .split(/[^a-z0-9]+/)
                 .reject(&:empty?)
      segments.each_index.any? do |start|
        combined = +''
        segments.drop(start).any? do |segment|
          combined << segment
          fields.include?(combined)
        end
      end
    end

    def exact_sensitive_key?(key, exact_fields)
      !exact_fields.empty? && exact_fields.key?(key.strip.downcase(:ascii))
    end

    def key_policy(name, work)
      cached = work[:key_policy][name]
      return cached if cached

      policy = if scrub_text(name, work) != name
                 :omit
               elsif sensitive_key?(name, work[:fields]) || exact_sensitive_key?(name, work[:exact_fields])
                 :redact
               else
                 :retain
               end
      # Stack frames repeat the same keys. Cache decisions only in this bounded
      # projection; values, byte accounting and later policies remain independent.
      work[:key_policy][name] = policy if work[:key_policy].size < 256
      policy
    end

    def visit(value, work, depth, structured)
      work[:nodes] += 1
      raise ArgumentError, 'budget_exceeded' if work[:nodes] > 4096
      return REDACTED if depth > 16

      case value
      when String then string(value, work, structured)
      when Hash, Array then collection(value, work, depth, structured)
      when NilClass, TrueClass, FalseClass, Integer then value
      when Float
        raise ArgumentError, 'unsafe_input' unless value.finite?

        value
      else
        raise ArgumentError, 'unsafe_input'
      end
    end

    def collection(value, work, depth, structured)
      marked = false
      return '[Circular]' if work[:seen].key?(value)
      return REDACTED if value.length > 256

      work[:seen][value] = true
      marked = true
      if value.is_a?(Array)
        value.map { |item| visit(item, work, depth + 1, structured) }
      else
        value.each_with_object({}) do |(key, nested), result|
          raise ArgumentError, 'unsafe_input' unless key.is_a?(String) || key.is_a?(Symbol)

          name = key.to_s
          next if name.bytesize > 128

          count_bytes(work, name)
          policy = key_policy(name, work)
          next if policy == :omit

          result[name] = policy == :redact ? REDACTED : visit(nested, work, depth + 1, structured)
        end
      end
    ensure
      work[:seen].delete(value) if marked
    end

    def count_bytes(work, value)
      work[:bytes] += value.bytesize
      raise ArgumentError, 'budget_exceeded' if work[:bytes] > MAX_BYTES
    end

    def string(value, work, structured)
      raise ArgumentError, 'unsafe_input' unless value.valid_encoding?
      return REDACTED if value.bytesize > 16_384

      count_bytes(work, value)
      if structured && value.start_with?('{', '[')
        begin
          nested = JSON.parse(value, max_nesting: 17)
          return JSON.generate(visit(nested, work, 0, false)) if nested.is_a?(Hash) || nested.is_a?(Array)
        rescue JSON::ParserError
          # Malformed structured content with a credential label is withheld below.
        end
      end
      result = scrub_value_text(value, work)
      return REDACTED if result == value && value.start_with?('{', '[') &&
                         /(?:password|token|secret|authorization|cookie|api_key|apikey)["']?\s*[:=]/i.match?(value)

      result
    end

    def scrub_value_text(value, work)
      # Only short, unchanged scalar text is reusable. Structured containers and
      # redacted values always take the full path; every return owns its string.
      cacheable = value.bytesize <= 128 && !value.start_with?('{', '[')
      cached = work[:safe_text][value] if cacheable
      return cached.dup if cached

      result = scrub_text(value, work)
      work[:safe_text][value] = result.dup.freeze if cacheable && result == value && work[:safe_text].size < 256
      result
    end

    def valid_card?(candidate)
      digits = candidate.delete(' -')
      return false unless digits.length.between?(13, 19) && digits.chars.uniq.length > 1

      digits.reverse.chars.each_with_index.sum do |char, index|
        number = char.to_i * (index.odd? ? 2 : 1)
        number > 9 ? number - 9 : number
      end.modulo(10).zero?
    end

    def scrub_text(value, work, scan_urls: true)
      if value.include?('-----') &&
         TelemetryPrivacyText::PEM_START.match?(value) && !TelemetryPrivacyText::PEM_COMPLETE.match?(value)
        return REDACTED
      end

      result = value
      if result.include?('%3') && /(?:password|token|secret|authorization|cookie)%3[ad]/i.match?(result)
        result = URI.decode_www_form_component(result)
      end
      result = result.gsub(TelemetryPrivacyText::PEM_COMPLETE, REDACTED) if result.include?('-----')
      result = result.gsub(TelemetryPrivacyText::HEADER_PATTERN, '\\1: [REDACTED]') if result.include?(':')
      if scan_urls && result.include?('://')
        result = result.gsub(TelemetryPrivacyText::URL_PATTERN) do |candidate|
          raw = candidate.sub(/[).,;]+\z/, '')
          scrub_url(raw, work) + candidate.delete_prefix(raw)
        end
      end
      if result.include?(' ') || result.include?("\t")
        result = result.gsub(TelemetryPrivacyText::BEARER_PATTERN, '\\1 [REDACTED]')
      end
      result = TelemetryPrivacyText.scrub_provider_tokens(result)
      result = TelemetryPrivacyText.scrub_assignments(result, work)
      return result unless result.count('0-9') >= 13

      result.gsub(TelemetryPrivacyText::CARD_PATTERN) { |candidate| valid_card?(candidate) ? REDACTED : candidate }
    rescue URI::InvalidURIError, ArgumentError
      REDACTED
    end

    def scrub_url(raw, work)
      uri = URI.parse(raw)
      return REDACTED unless uri.host

      if uri.userinfo
        uri.user = 'REDACTED'
        uri.password = nil
      end
      uri.path = '/' if uri.path.empty? && %w[http https].include?(uri.scheme&.downcase)
      if uri.query
        encoded = URI.encode_www_form(URI.decode_www_form(uri.query).filter_map do |key, value|
          next if key.bytesize > 128 || scrub_text(key, work, scan_urls: false) != key

          unsafe = sensitive_key?(key, work[:fields]) || exact_sensitive_key?(key, work[:exact_fields]) ||
                   scrub_text(value, work, scan_urls: false) != value
          [key, unsafe ? REDACTED : value]
        end)
        uri.query = encoded.empty? ? nil : encoded
      end
      uri.fragment = nil
      uri.to_s
    rescue URI::InvalidURIError
      REDACTED
    end
  end
end
