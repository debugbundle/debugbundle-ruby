# frozen_string_literal: true

require 'spec_helper'
require 'json'

RSpec.describe DebugBundle::TelemetryPrivacy do
  it 'checks identity values without masking identity field names' do
    expect(described_class.safe_event_identity?({ 'correlation' => { 'session_id' => 'session-123' } })).to be(true)
    unsafe = { 'correlation' => { 'trace_id' => 'dbundle_proj_SYNTHETIC_SECRET' } }
    expect(described_class.safe_event_identity?(unsafe)).to be(false)
    source = { 'correlation' => { 'trace_id' => 'dbundle_sec_SYNTHETIC_SECRET' } }
    expect(described_class.safe_event_identity?(source)).to be(false)
    expect(described_class.protect({ 'referenceKey' => '2' * 64, 'text' => "referenceKey=#{'2' * 64}" }))
      .to eq({ 'referenceKey' => '[REDACTED]', 'text' => 'referenceKey=[REDACTED]' })
    expect(described_class.safe_event_identity?({ 'sdk_version' => 'password=SYNTHETIC_SECRET' })).to be(false)
  end

  it 'matches the shared portable privacy corpus' do
    fixture = JSON.parse(File.read(File.expand_path('../tests/fixtures/privacy-conformance.json', __dir__)))
    expect(fixture.fetch('policy')).to eq('telemetry-privacy-v1')
    fixture.fetch('cases').each do |entry|
      expect(described_class.protect(entry.fetch('input'))).to eq(entry.fetch('expected')), entry.fetch('id')
    end
    fixture.fetch('exact_key_cases').each do |entry|
      additional = entry.fetch('additional_keys', [])
      exact = entry.fetch('exact_keys', [])
      protected = described_class.protect(
        entry.fetch('input'),
        additional_fields: additional,
        exact_fields: exact
      )
      expect(protected).to eq(entry.fetch('expected')), entry.fetch('id')
      expect(
        described_class.protect(protected, additional_fields: additional, exact_fields: exact)
      ).to eq(protected), "#{entry.fetch('id')} idempotent"
    end
  end

  it 'enforces combined custom key bounds and rejects blank, oversized, or regex keys' do
    half_broad = Array.new(64) { |index| "broad_#{index}" }
    half_exact = Array.new(64) { |index| "exact_#{index}" }
    expect(
      described_class.protect({ 'safe' => 1 }, additional_fields: half_broad, exact_fields: half_exact)
    ).to eq('safe' => 1)

    expect do
      described_class.protect({ 'safe' => 1 }, additional_fields: half_broad, exact_fields: half_exact + ['exact_64'])
    end.to raise_error(ArgumentError, 'unsafe_input')

    expect do
      described_class.protect({ 'safe' => 1 }, exact_fields: Array.new(129) { |index| "exact_#{index}" })
    end.to raise_error(ArgumentError, 'unsafe_input')

    ['', '   ', 'a' * 65, /tag/].each do |invalid_key|
      expect do
        described_class.protect({ 'safe' => 1 }, exact_fields: [invalid_key])
      end.to raise_error(ArgumentError, 'unsafe_input')
      expect do
        described_class.protect({ 'safe' => 1 }, additional_fields: [invalid_key])
      end.to raise_error(ArgumentError, 'unsafe_input')
    end

    expect(described_class.protect({ 'a' * 64 => 'SYNTHETIC' }, exact_fields: ['a' * 64])).to eq(
      'a' * 64 => '[REDACTED]'
    )
    expect(
      described_class.protect(
        { 'foo.bar' => 'SYNTHETIC', 'fooXbar' => 'keep', 'msg' => 'foo.bar=SYNTHETIC fooXbar=keep' },
        exact_fields: ['foo.bar']
      )
    ).to eq('foo.bar' => '[REDACTED]', 'fooXbar' => 'keep', 'msg' => 'foo.bar=[REDACTED] fooXbar=keep')
  end

  it 'checks event identity values with exact fields and fails closed on invalid field lists' do
    expect(
      described_class.safe_event_identity?(
        { 'correlation' => { 'trace_id' => 'tag=SYNTHETIC_SECRET' } },
        exact_fields: ['tag']
      )
    ).to be(false)
    expect(
      described_class.safe_event_identity?(
        { 'correlation' => { 'trace_id' => 'tag_name=script' } },
        exact_fields: ['tag']
      )
    ).to be(true)
    expect(
      described_class.safe_event_identity?(
        { 'correlation' => { 'session_id' => 'session-123' } },
        exact_fields: Array.new(129) { |index| "exact_#{index}" }
      )
    ).to be(false)
  end

  it 'keeps additional keys additive and does not modify caller data' do
    input = { 'password' => 'SYNTHETIC_SECRET', 'tenant_pin_code' => 123, 'status' => 503 }
    safe = described_class.protect(input, additional_fields: ['tenant_pin_code'])
    expect(safe).to eq('password' => '[REDACTED]', 'tenant_pin_code' => '[REDACTED]', 'status' => 503)
    expect(described_class.protect(safe, additional_fields: ['tenant_pin_code'])).to eq(safe)
    expect(input.fetch('password')).to eq('SYNTHETIC_SECRET')
  end

  it 'redacts multiple assignment names in one text while retaining ordinary words' do
    text = 'password=alpha token=beta tenant_pin_code=gamma status=ok'

    expect(described_class.protect(text, additional_fields: ['tenant_pin_code'])).to eq(
      'password=[REDACTED] token=[REDACTED] tenant_pin_code=[REDACTED] status=ok'
    )
  end

  it 'redacts every mandatory assignment label without consuming adjacent text' do
    DebugBundle::TelemetryPrivacy::FIELDS.each do |field|
      expect(described_class.protect("before #{field}=synthetic after")).to eq(
        "before #{field}=[REDACTED] after"
      ), field
    end
  end

  it 'checks repeated frame keys once per bounded projection without sharing output ownership' do
    frames = Array.new(48) { { 'classification' => 'unknown', 'file' => 'app/job.rb', 'user_token' => 'synthetic' } }
    allow(described_class).to receive(:sensitive_key?).and_call_original
    allow(described_class).to receive(:scrub_text).and_call_original

    protected = described_class.protect(frames)

    expect(protected).to all(eq('classification' => 'unknown', 'file' => 'app/job.rb', 'user_token' => '[REDACTED]'))
    expect(described_class).to have_received(:sensitive_key?).with('classification', anything).once
    expect(described_class).to have_received(:scrub_text).with('classification', anything).once
    expect(described_class).to have_received(:scrub_text).with('unknown', anything).once
    expect(described_class).to have_received(:scrub_text).with('app/job.rb', anything).once
    protected.first['file'].replace('changed')
    expect(protected.last['file']).to eq('app/job.rb')
    expect(frames.first['file']).to eq('app/job.rb')
  end

  it 'isolates repeated-key decisions between custom privacy policies' do
    input = Array.new(4) { { 'tenant_code' => 'synthetic', 'user_token' => 'synthetic' } }

    expect(described_class.protect(input).first.fetch('tenant_code')).to eq('synthetic')
    expect(described_class.protect(input, additional_fields: ['tenant_code'])).to all(
      eq('tenant_code' => '[REDACTED]', 'user_token' => '[REDACTED]')
    )
    expect(described_class.protect(input).first.fetch('tenant_code')).to eq('synthetic')
  end

  it 'still protects new keys after a projection fills its repeated-key cache' do
    allow(described_class).to receive(:sensitive_key?).and_call_original
    input = [Array.new(256) { |index| ["field_#{index}", 'safe'] }.to_h,
             { 'field_256' => 'safe', 'nested_access_token' => 'synthetic',
               'password=synthetic' => 'withheld' },
             { 'field_256' => 'safe', 'nested_access_token' => 'synthetic' }]

    protected = described_class.protect(input)
    expected = { 'field_256' => 'safe', 'nested_access_token' => '[REDACTED]' }
    expect(protected.last(2)).to all(eq(expected))
    expect(described_class).to have_received(:sensitive_key?).with('field_256', anything).twice
  end

  it 'charges every repeated key and value against the projection byte budget' do
    input = Array.new(20) { { 'same_field' => 'x' * 16_384 } }

    expect { described_class.protect(input) }.to raise_error(ArgumentError, 'budget_exceeded')
  end

  it 'bounds short-text reuse and keeps redaction dependent on the current policy' do
    allow(described_class).to receive(:scrub_text).and_call_original
    input = Array.new(256) { |index| "safe-#{index}" } + %w[new-safe new-safe]
    # Keep each array within the existing 256-element collection limit.
    expect(described_class.protect([input.first(256), input.last(2)]).last).to eq(%w[new-safe new-safe])
    expect(described_class).to have_received(:scrub_text).with('new-safe', anything).twice
    expect(described_class.protect(['tenant_code=synthetic'])).to eq(['tenant_code=synthetic'])
    expect(described_class.protect(['tenant_code=synthetic'], additional_fields: ['tenant_code'])).to eq(
      ['tenant_code=[REDACTED]']
    )
    expect(described_class.protect(['token=synthetic', 'token=synthetic'])).to eq(
      ['token=[REDACTED]', 'token=[REDACTED]']
    )
  end

  it 'redacts connection strings, provider tokens, RSA PEM blocks, compound assignments, and valid SSNs' do
    input = {
      'pg' => 'postgres://admin:SYNTHETIC@db.internal:5432/app?sslmode=require',
      'redis' => 'redis://:SYNTHETIC@cache.internal:6379/0',
      'mongo' => 'mongodb+srv://u:SYNTHETIC@cluster.internal/app',
      'mysql' => 'mysql://root:SYNTHETIC@mysql.internal:3306/app',
      'amqp' => 'amqp://guest:SYNTHETIC@rabbit.internal:5672/%2f',
      'tokens' => [
        'dbundle_whsec_SYNTHETIC',
        'dbundle_asec_SYNTHETIC',
        %w[AKIA IOSFODNN7EXAMPLE].join,
        %w[ghp_ 1234567890abcdefghijklmnopqrstuvwxyz].join,
        %w[xoxb- 1234567890-abcdef].join,
        %w[sk_live_ 1234567890abcdef].join
      ].join(' '),
      'pem' => [
        ['-----BEGIN', 'RSA PRIVATE KEY-----'].join(' '),
        'SYNTHETIC_BODY',
        ['-----END', 'RSA PRIVATE KEY-----'].join(' ')
      ].join("\n"),
      'tax_note' => 'id 123-45-6789; invalid 000-12-3456, 666-12-3456, 900-12-3456, ' \
                    '123-00-4567, 123-45-0000, slug-123-45-6789',
      'assign' => 'user_password=SYNTHETIC DBPassword=SYNTHETIC JWTToken=SYNTHETIC ' \
                  'HTTPAuthorization=SYNTHETIC SSLPrivateKey=SYNTHETIC'
    }

    protected = described_class.protect(input)
    expect(protected).to eq(
      'pg' => 'postgres://REDACTED@db.internal:5432/app?sslmode=require',
      'redis' => 'redis://REDACTED@cache.internal:6379/0',
      'mongo' => 'mongodb+srv://REDACTED@cluster.internal/app',
      'mysql' => 'mysql://REDACTED@mysql.internal:3306/app',
      'amqp' => 'amqp://REDACTED@rabbit.internal:5672/%2f',
      'tokens' => '[REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED]',
      'pem' => '[REDACTED]',
      'tax_note' => 'id [REDACTED]; invalid 000-12-3456, 666-12-3456, 900-12-3456, ' \
                    '123-00-4567, 123-45-0000, slug-123-45-6789',
      'assign' => 'user_password=[REDACTED] DBPassword=[REDACTED] JWTToken=[REDACTED] ' \
                  'HTTPAuthorization=[REDACTED] SSLPrivateKey=[REDACTED]'
    )
    expect(described_class.protect(protected)).to eq(protected)
  end
end
