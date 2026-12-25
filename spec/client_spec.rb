# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'tmpdir'

RSpec.describe DebugBundle::Client do
  let(:transport_events) { [] }
  let(:transport) do
    Class.new do
      define_method(:initialize) do |transport_events|
        @transport_events = transport_events
      end

      define_method(:call) do |request|
        @transport_events << request
        DebugBundle::Transport::Result.new(status_code: 202)
      end
    end.new(transport_events)
  end

  it 'protects context, hook input, final buffer and transport bytes' do
    seen = nil
    client = described_class.new(
      project_token: 'dbundle_proj_test', service: 'checkout-api', environment: 'production', transport: transport,
      before_send: lambda do |event|
        seen = Marshal.load(Marshal.dump(event))
        event['payload']['message'] = 'token=SYNTHETIC_HOOK_SECRET'
        event
      end
    )
    client.set_context('user_password', 'SYNTHETIC_CONTEXT_SECRET')
    client.capture_log('Authorization: Bearer SYNTHETIC_CAPTURE_SECRET', level: :error, context: { 'safe' => 'ok' })
    client.flush

    expect(JSON.generate(seen)).not_to include('SYNTHETIC_')
    event = transport_events.fetch(0).fetch(:events).fetch(0)
    expect(event.fetch('context')).to include('user_password' => '[REDACTED]')
    expect(event.fetch('payload').fetch('message')).to eq('token=[REDACTED]')
    expect(JSON.generate(event)).not_to include('SYNTHETIC_')
    expect(event.fetch('project_token')).to eq('dbundle_proj_test')
  end

  it 'buffers and flushes canonical events' do
    client = described_class.new(
      project_token: 'dbundle_proj_test',
      service: 'checkout-api',
      environment: 'production',
      transport: transport
    )

    client.set_context(:account_id, 'acct_123')
    client.capture_log('payment retry failed', level: :error, context: { trace_id: 'trace-1' })

    expect(client.buffered_event_count).to eq(1)
    expect(client.flush).to be(true)
    expect(client.last_event_at).not_to be_nil

    payload = transport_events.fetch(0)
    event = payload.fetch(:events).fetch(0)

    expect(event.fetch('event_type')).to eq('log_event')
    expect(event.fetch('schema_version')).to eq('2026-03-01')
    expect(event.fetch('sdk_name')).to eq('@debugbundle/sdk-ruby')
    expect(event.fetch('service')).to include('name' => 'checkout-api', 'environment' => 'production')
    expect(event.fetch('correlation')).to include('trace_id' => 'trace-1')
    expect(event.fetch('payload')).to include('level' => 'error', 'message' => 'payment retry failed')
  end

  it 'captures explicit exception blocks and re-raises' do
    client = described_class.new(project_token: 'dbundle_proj_test', transport: transport)

    expect do
      client.with_exception_capture(context: { request_id: 'req-1' }) do
        raise ArgumentError, 'invalid checkout'
      end
    end.to raise_error(ArgumentError, 'invalid checkout')

    client.flush
    event = transport_events.fetch(0).fetch(:events).fetch(0)
    expect(event.fetch('event_type')).to eq('backend_exception')
    expect(event.fetch('payload')).to include('handled' => false)
    expect(event.fetch('correlation')).to include('request_id' => 'req-1')
  end

  it 'registers at-exit capture once and queues shutdown exceptions' do
    client = described_class.new(project_token: 'dbundle_proj_test', transport: transport)
    registered_callback = nil

    allow(client).to receive(:at_exit) do |&block|
      registered_callback = block
    end

    expect(client.capture_exceptions).to be(true)
    expect(client.capture_at_exit).to be(false)
    expect(registered_callback).not_to be_nil

    begin
      raise 'shutdown boom'
    rescue RuntimeError
      registered_callback.call
    end

    expect(client.flush).to be(true)
    event = transport_events.fetch(0).fetch(:events).fetch(0)
    expect(event.fetch('event_type')).to eq('backend_exception')
    expect(event.fetch('payload')).to include('handled' => false, 'message' => 'shutdown boom')
  end

  it 'captures unhandled thread exceptions after hooks are armed' do
    client = described_class.new(project_token: 'dbundle_proj_test', transport: transport)

    allow(client).to receive(:at_exit)

    expect(client.capture_exceptions).to be(true)

    thread = Thread.new do
      raise 'thread boom'
    end

    expect { thread.value }.to raise_error(RuntimeError, 'thread boom')

    expect(client.flush).to be(true)
    event = transport_events.fetch(0).fetch(:events).fetch(0)
    expect(event.fetch('event_type')).to eq('backend_exception')
    expect(event.fetch('payload')).to include('handled' => false, 'message' => 'thread boom')
  end

  it 'suppresses duplicate exceptions and emits an aggregate' do
    client = described_class.new(project_token: 'dbundle_proj_test', transport: transport)
    error = RuntimeError.new('boom')
    error.set_backtrace(['app/models/checkout.rb:10'])

    5.times { client.capture_exception(error) }

    expect(client.buffered_event_count).to eq(3)
    client.flush

    flushed_events = transport_events.fetch(0).fetch(:events)
    expect(flushed_events.count { |event| event.fetch('event_type') == 'backend_exception' }).to eq(3)
    expect(flushed_events.count { |event| event.fetch('event_type') == 'error_suppressed' }).to eq(1)
  end

  it 'wraps list, scalar, and nil probe data before exception attachment' do
    client = described_class.new(project_token: 'dbundle_proj_test', transport: transport)
    client.probe('list', %w[first second])
    client.probe('scalar', 42)
    client.probe('nil', nil)
    client.capture_exception(RuntimeError.new('boom'))

    client.flush

    exception = transport_events.fetch(0).fetch(:events).find do |event|
      event.fetch('event_type') == 'backend_exception'
    end
    items = exception.fetch('payload').fetch('probe_data').fetch('items')
    expect(items.map { |item| item.fetch('data') }).to eq(
      [
        { 'value' => %w[first second] },
        { 'value' => 42 },
        { 'value' => nil }
      ]
    )
  end

  it 'swallows probe callback failures' do
    client = described_class.new(project_token: 'dbundle_proj_test', transport: transport)

    expect { client.probe('unsafe') { raise 'callback failed' } }.not_to raise_error
  end

  it 'runs before_send after redaction and mutates before queueing' do
    observed_passwords = []
    client = described_class.new(
      project_token: 'dbundle_proj_test',
      transport: transport,
      before_send: lambda do |event|
        observed_passwords << event.fetch('context').fetch('password')
        event.fetch('payload')['message'] = 'mutated'
        event
      end
    )
    client.capture_message('original', level: :error, context: { password: 'secret' })

    client.flush

    expect(observed_passwords).to eq(['[REDACTED]'])
    expect(transport_events.fetch(0).fetch(:events).fetch(0).dig('payload', 'message')).to eq('mutated')
  end

  it 'handles before_send drop, invalid return, failure, and sampling safely' do
    calls = 0
    dropping_client = described_class.new(
      project_token: 'dbundle_proj_test',
      transport: transport,
      before_send: lambda do |_event|
        calls += 1
        nil
      end
    )
    dropping_client.capture_message('drop', level: :error)
    dropping_client.flush
    expect(calls).to eq(1)
    expect(transport_events).to be_empty

    invalid_client = described_class.new(
      project_token: 'dbundle_proj_test',
      transport: transport,
      before_send: ->(_event) { { 'invalid' => true } }
    )
    invalid_client.capture_message('preserve invalid', level: :error)
    invalid_client.flush

    failing_client = described_class.new(
      project_token: 'dbundle_proj_test',
      transport: transport,
      before_send: ->(_event) { raise 'hook failed' }
    )
    failing_client.capture_message('preserve failure', level: :error)
    failing_client.flush

    expect(transport_events.map { |request| request.fetch(:events).fetch(0).dig('payload', 'message') }).to eq(
      ['preserve invalid', 'preserve failure']
    )

    sampled_calls = 0
    sampled_client = described_class.new(
      project_token: 'dbundle_proj_test',
      transport: transport,
      sample_rate: 0,
      before_send: lambda do |event|
        sampled_calls += 1
        event
      end
    )
    sampled_client.capture_message('sampled out', level: :error)
    sampled_client.flush
    expect(sampled_calls).to eq(0)
    expect(transport_events.length).to eq(2)
  end

  it 'backs off after 429 responses without dropping buffered events' do
    retry_transport = Class.new do
      def initialize
        @calls = 0
      end

      def call(_request)
        @calls += 1
        return DebugBundle::Transport::Result.new(status_code: 429, retry_after_seconds: 1) if @calls == 1

        DebugBundle::Transport::Result.new(status_code: 202)
      end
    end.new

    current_time = Time.utc(2026, 5, 23, 12, 0, 0)
    time_provider = -> { current_time }

    client = described_class.new(project_token: 'dbundle_proj_test', transport: retry_transport,
                                 time_provider: time_provider)
    client.capture_log('worker started', level: :warning)

    expect(client.flush).to be(false)
    expect(client.buffered_event_count).to eq(1)
    expect(client.status).to eq(:degraded)

    current_time += 2
    expect(client.flush).to be(true)
    expect(client.buffered_event_count).to eq(0)
  end

  it 'retries only the indexed retryable rejection from an acknowledgement' do
    requests = []
    responses = [
      DebugBundle::Transport::Result.new(
        status_code: 202,
        body: {
          'accepted' => 1,
          'rejected' => 1,
          'errors' => [{ 'index' => 1, 'reason' => 'rate_limited' }]
        }
      ),
      DebugBundle::Transport::Result.new(
        status_code: 202,
        body: { 'accepted' => 1, 'rejected' => 0, 'errors' => [] }
      )
    ]
    acknowledgement_transport = lambda do |request|
      requests << request
      responses.shift
    end
    current_time = Time.utc(2026, 5, 23, 12, 0, 0)
    client = described_class.new(
      project_token: 'dbundle_proj_test',
      transport: acknowledgement_transport,
      time_provider: -> { current_time }
    )
    client.capture_log('accepted', level: :warning)
    client.capture_log('retry', level: :warning)

    expect(client.flush).to be(false)
    expect(client.buffered_event_count).to eq(1)
    expect(client.last_event_at).not_to be_nil
    expect(client.status).to eq(:degraded)

    current_time += 2
    expect(client.flush).to be(true)
    expect(requests.fetch(1).fetch(:events).map { |event| event.dig('payload', 'message') }).to eq(['retry'])
  end

  it 'removes terminal rejections without reporting delivery success' do
    calls = 0
    acknowledgement_transport = lambda do |_request|
      calls += 1
      DebugBundle::Transport::Result.new(
        status_code: 202,
        body: {
          'accepted' => 0,
          'rejected' => 1,
          'errors' => [{ 'index' => 0, 'reason' => 'capture_policy_rejected' }]
        }
      )
    end
    client = described_class.new(project_token: 'dbundle_proj_test', transport: acknowledgement_transport)
    client.capture_log('terminal', level: :warning)

    expect(client.flush).to be(false)
    expect(client.buffered_event_count).to eq(0)
    expect(client.last_event_at).to be_nil
    expect(client.status).to eq(:disconnected)
    expect(client.flush).to be(true)
    expect(calls).to eq(1)
  end

  it 'retains the full batch after an inconsistent acknowledgement' do
    requests = []
    responses = [
      DebugBundle::Transport::Result.new(
        status_code: 202,
        body: { 'accepted' => 1, 'rejected' => 0, 'errors' => [] }
      ),
      DebugBundle::Transport::Result.new(
        status_code: 202,
        body: { 'accepted' => 2, 'rejected' => 0, 'errors' => [] }
      )
    ]
    acknowledgement_transport = lambda do |request|
      requests << request
      responses.shift
    end
    current_time = Time.utc(2026, 5, 23, 12, 0, 0)
    client = described_class.new(
      project_token: 'dbundle_proj_test',
      transport: acknowledgement_transport,
      time_provider: -> { current_time }
    )
    client.capture_log('first', level: :warning)
    client.capture_log('second', level: :warning)

    expect(client.flush).to be(false)
    expect(client.buffered_event_count).to eq(2)
    expect(client.last_event_at).to be_nil
    expect(client.status).to eq(:degraded)

    current_time += 2
    expect(client.flush).to be(true)
    expect(requests.fetch(1).fetch(:events).length).to eq(2)
  end

  it 'defaults development captures to secure local event files' do
    Dir.mktmpdir do |directory|
      client = described_class.new(project_token: 'dbundle_proj_test', local_events_dir: directory)

      client.capture_log('local event', level: :error)
      expect(client.flush).to be(true)

      file_name = Dir.children(directory).find { |entry| entry.end_with?('.events.json') }
      event = JSON.parse(File.read(File.join(directory, file_name))).fetch(0)

      expect(event.fetch('event_type')).to eq('log_event')
      expect(event.fetch('payload')).to include('message' => 'local event')
    end
  end

  it 'does not raise for invalid project mode configuration' do
    expect do
      described_class.new(project_token: 'dbundle_proj_test', project_mode: :surprising, transport: transport)
    end.not_to raise_error
  end

  it 'applies sample rate before buffering events' do
    client = described_class.new(
      project_token: 'dbundle_proj_test',
      transport: transport,
      sample_rate: 0.25,
      random_provider: -> { 0.9 }
    )

    client.capture_log('sampled out', level: :error)

    expect(client.buffered_event_count).to eq(0)
  end

  it 'does not include local OS account names in runtime facts' do
    client = described_class.new(project_token: 'dbundle_proj_test', transport: transport)

    client.capture_exception(RuntimeError.new('privacy check'))
    client.flush

    runtime = transport_events.fetch(0).fetch(:events).fetch(0).fetch('payload').fetch('runtime')
    expect(runtime).not_to have_key('user')
  end

  it 'builds a default remote config fetcher for connected remote environments' do
    fetcher_instances = []
    fetcher_class = Class.new do
      define_method(:initialize) do |endpoint, project_token:, sdk_name:, sdk_version:|
        fetcher_instances << {
          endpoint: endpoint,
          project_token: project_token,
          sdk_name: sdk_name,
          sdk_version: sdk_version
        }
      end

      define_method(:call) do |_etag|
        {
          status_code: 200,
          etag: 'cfg-default',
          body: {
            capture_policy: {
              preset: 'minimal',
              capture_logs: 'error',
              capture_request_events: 'failures_only',
              capture_breadcrumbs: 'local_only',
              capture_probe_events: 'buffer_only',
              immediate_client_error_statuses: []
            }
          }
        }
      end
    end

    stub_const('DebugBundle::Transport::HttpConfigFetcher', fetcher_class)

    client = described_class.new(project_token: 'dbundle_proj_test', environment: 'production')
    client.capture_log('warning dropped by default fetched policy', level: :warning)

    expect(fetcher_instances.fetch(0)).to include(
      endpoint: DebugBundle::Config::DEFAULT_ENDPOINT,
      project_token: 'dbundle_proj_test',
      sdk_name: '@debugbundle/sdk-ruby'
    )
    expect(client.buffered_event_count).to eq(0)
  end

  it 'preserves Ruby 3 keyword arguments and block arity across Thread.new, start, and fork' do
    client = described_class.new(project_token: 'dbundle_proj_test', transport: transport)
    allow(client).to receive(:at_exit)
    client.capture_exceptions

    expect(Thread.new(1, key: 2) { |a, key:| [a, key] }.value).to eq([1, 2])
    expect(Thread.start(3, key: 4) { |a, key:| [a, key] }.value).to eq([3, 4])
    expect(Thread.fork(5, key: 6) { |a, key:| [a, key] }.value).to eq([5, 6])
    expect(Thread.new(1, { key: 2 }) { |a, hash| [a, hash] }.value).to eq([1, { key: 2 }])
    expect(Thread.new(1, 2) { |a| a }.value).to eq(1)
    expect(Thread.new([7, 8]) { |a, b| [a, b] }.value).to eq([7, 8])
    expect(Thread.new(9, key: 10, &->(a, key:) { [a, key] }).value).to eq([9, 10])
    expect do
      Thread.new(1, 2, &->(a) { a }).value
    end.to raise_error(ArgumentError)

    thread_subclass = Class.new(Thread) do
      def initialize(val, key:)
        @result = [val, key]
        super() { @result }
      end
    end
    expect(thread_subclass.new('x', key: 'y').value).to eq(%w[x y])
  ensure
    client&.close
  end

  it 'guards shared @context and @probe_buffers under concurrent thread writes and reads' do
    client = described_class.new(
      project_token: 'dbundle_proj_test',
      transport: transport,
      max_probe_labels: 15,
      max_probe_entries_per_label: 4
    )
    errors = Queue.new
    workers = Array.new(8) do |worker_idx|
      Thread.new do
        25.times do |iter|
          client.set_context("worker_#{worker_idx}", "value_#{iter}")
          client.probe("label_#{(worker_idx + iter) % 20}", { worker: worker_idx, iter: iter })
          client.capture_exception(RuntimeError.new("err-#{worker_idx}-#{iter}")) if (iter % 5).zero?
        end
      rescue StandardError => e
        errors << e
      end
    end
    workers.each(&:join)

    expect(errors).to be_empty
    probe_buffers = client.instance_variable_get(:@probe_buffers)
    expect(probe_buffers.size).to be <= 15
    expect(probe_buffers.values.map(&:length).max).to be <= 4
    context_map = client.instance_variable_get(:@context)
    expect(context_map.size).to eq(8)
  ensure
    client&.close
  end

  it 'checks capture policy before redacting or building payloads on routine 200 OK responses' do
    client = described_class.new(project_token: 'dbundle_proj_test', transport: transport)
    redactor = client.instance_variable_get(:@redactor)
    allow(redactor).to receive(:redact_value).and_call_original
    allow(client).to receive(:merge_context).and_call_original
    allow(client).to receive(:request_payload).and_call_original
    allow(client).to receive(:response_payload).and_call_original

    client.capture_request(
      { method: 'GET', path: '/health', query: { 'token' => 'secret' }, headers: { 'user-agent' => 'test' } },
      { status_code: 200, headers: { 'content-type' => 'application/json' } },
      context: { request_id: 'req-200', extra: 'unused' }
    )

    expect(client.buffered_event_count).to eq(0)
    expect(redactor).not_to have_received(:redact_value)
    expect(client).not_to have_received(:merge_context)
    expect(client).not_to have_received(:request_payload)
    expect(client).not_to have_received(:response_payload)
  ensure
    client&.close
  end
end
