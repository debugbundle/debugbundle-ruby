# frozen_string_literal: true

require 'uri'

module DebugBundle
  # Bounded pattern and assignment scrubbers for TelemetryPrivacy.
  module TelemetryPrivacyText
    REDACTED = '[REDACTED]'
    PEM_START = /-----BEGIN (?:RSA |EC |DSA |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY(?: BLOCK)?-----/i
    PEM_COMPLETE = Regexp.new(
      '-----BEGIN (?:RSA |EC |DSA |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY(?: BLOCK)?-----[\\s\\S]*?' \
      '-----END (?:RSA |EC |DSA |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY(?: BLOCK)?-----',
      Regexp::IGNORECASE
    )
    HEADER_PATTERN = /\b(Authorization|Proxy-Authorization|Cookie|Set-Cookie)\s*:\s*[^\r\n]*/i
    BEARER_PATTERN = %r{\b(Bearer|Basic)\s+[A-Za-z0-9._~+/-]{4,}={0,2}}i
    DEBUGBUNDLE_TOKEN_PATTERN =
      /\bdbundle_(?:proj|mem|sec|probe|agent|invite|org_invite|org_transfer|whsec|asec)_[A-Za-z0-9_-]+\b/
    HIGH_CONFIDENCE_TOKENS = [
      /\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/,
      /\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/,
      /\b(?:(?:sk|rk)_(?:live|test)_[0-9A-Za-z]{16,}|whsec_[0-9A-Za-z]{16,})\b/,
      /\b(?:gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,})\b/,
      /\bsk-(?:proj-|ant-)[A-Za-z0-9_-]{20,}\b/,
      /\bAIza[0-9A-Za-z_-]{35}\b/,
      /\bxox[bpears]-[0-9A-Za-z-]{10,}\b/,
      /\bSG\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{43}\b/,
      /\bsbp_[a-f0-9]{40}\b/,
      /\bre_[A-Za-z0-9_]{20,}\b/,
      /\b(?:npm_[A-Za-z0-9]{36}|pypi-[A-Za-z0-9_-]{20,})\b/
    ].freeze
    SSN_PATTERN = /(?<![A-Za-z0-9_-])(?!000|666|9\d{2})\d{3}-(?!00)\d{2}-(?!0000)\d{4}(?![A-Za-z0-9_-])/
    CARD_PATTERN = /(?<![A-Za-z0-9_-])(?:[0-9][ -]?){12,18}[0-9](?![A-Za-z0-9_-])/
    URL_PATTERN = Regexp.new(
      '\b(?:https?|postgres(?:ql)?|mysql|mariadb|mongodb(?:\+srv)?|rediss?|amqps?|s?ftp|wss?)://[^\s<>"\']+',
      Regexp::IGNORECASE
    )
    GENERIC_ASSIGNMENT_PATTERN = /([A-Za-z0-9_.-]+)(["']?\s*[:=]\s*)(?:"[^"]*"|'[^']*'|[^\s&,;]+)/
    ALREADY_REDACTED_VALUES = [REDACTED, "\"#{REDACTED}\"", "'#{REDACTED}'", '%5BREDACTED%5D'].freeze

    module_function

    def scrub_provider_tokens(text)
      result = text.include?('dbundle_') ? text.gsub(DEBUGBUNDLE_TOKEN_PATTERN, REDACTED) : text
      HIGH_CONFIDENCE_TOKENS.each { |pattern| result = result.gsub(pattern, REDACTED) }
      result.include?('-') ? result.gsub(SSN_PATTERN, REDACTED) : result
    end

    def scrub_assignments(text, work)
      return text unless text.include?('=') || text.include?(':')

      output = +''
      offset = 0
      last_written = 0
      changed = false

      while offset < text.length
        match = GENERIC_ASSIGNMENT_PATTERN.match(text, offset)
        break unless match

        key_start = match.begin(1)
        key_end = match.end(1)
        sep_end = match.end(2)
        match_end = match.end(0)
        if key_end - key_start > 128 || (key_start.positive? && assignment_ident_char?(text[key_start - 1]))
          offset = sep_end
          next
        end

        lhs = match[1]
        raw_val = text[sep_end...match_end]
        unless !ALREADY_REDACTED_VALUES.include?(raw_val) &&
               (TelemetryPrivacy.sensitive_key?(lhs, work[:fields]) ||
                TelemetryPrivacy.exact_sensitive_key?(lhs, work[:exact_fields]))
          offset = sep_end
          next
        end

        output << text[last_written...sep_end] << REDACTED
        last_written = match_end
        offset = match_end
        changed = true
      end

      return text unless changed

      output << text[last_written..]
      output
    end

    def assignment_ident_char?(char)
      char.match?(/\A[A-Za-z0-9_.-]\z/)
    end
  end
end
