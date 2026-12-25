# frozen_string_literal: true

require 'spec_helper'
require 'socket'

RSpec.describe DebugBundle::Transport::HttpTransport do
  let(:http) { instance_double(Net::HTTP) }
  let(:response) { Net::HTTPAccepted.new('1.1', '202', 'Accepted') }

  before do
    allow(Net::HTTP).to receive(:new).and_return(http)
    allow(http).to receive(:use_ssl=)
    allow(http).to receive(:open_timeout=)
    allow(http).to receive(:read_timeout=)
  end

  it 'negotiates evidence on the existing POST and reads bounded response chunks' do
    allow(http).to receive(:post) do |path, body, headers, &consume|
      expect(path).to eq('/v1/events')
      expect(JSON.parse(body)).to eq('events' => [])
      expect(headers).to include('X-DebugBundle-Evidence' => '1', 'Accept-Encoding' => 'identity')
      consume.call('{"accepted":')
      consume.call('0,"rejected":0,"errors":[]}')
      response
    end
    result = described_class.new('https://example.invalid/v1/events').call(project_token: 'synthetic', events: [])
    expect(result.status_code).to eq(202)
    expect(result.body).to eq('accepted' => 0, 'rejected' => 0, 'errors' => [])
  end

  it 'rejects oversize bodies before retaining more than the response budget' do
    consumed = 0
    allow(http).to receive(:post) do |_path, _body, _headers, &consume|
      20.times do
        consumed += 1
        consume.call('x' * 32_768)
      end
      response
    end
    result = described_class.new('https://example.invalid/v1/events').call(project_token: 'synthetic', events: [])
    expect(result.status_code).to eq(500)
    expect(consumed).to eq(9)
  end

  it 'streams a real local chunked reply with identity encoding and evidence negotiation' do
    allow(Net::HTTP).to receive(:new).and_call_original
    server = TCPServer.new('127.0.0.1', 0)
    headers = []
    worker = Thread.new do
      socket = server.accept
      while (line = socket.gets) && line != "\r\n"
        headers << line
      end
      socket.write("HTTP/1.1 202 Accepted\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
      ['{"accepted":0,', '"rejected":0,"errors":[]}'].each do |chunk|
        socket.write("#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n")
      end
      socket.write("0\r\n\r\n")
    ensure
      socket&.close
    end
    result = described_class.new("http://127.0.0.1:#{server.addr[1]}/v1/events").call(
      project_token: 'synthetic', events: []
    )
    expect(result.body).to eq('accepted' => 0, 'rejected' => 0, 'errors' => [])
    expect(headers.join.downcase).to include("accept-encoding: identity\r\n", "x-debugbundle-evidence: 1\r\n")
  ensure
    server&.close
    worker&.join(2)
    worker&.kill if worker&.alive?
  end

  it 'reuses a persistent keep-alive connection, reconnects on EOF, and closes cleanly on dispose' do
    allow(Net::HTTP).to receive(:new).and_call_original
    server = TCPServer.new('127.0.0.1', 0)
    accepts = 0
    requests = 0
    body = '{"accepted":0,"rejected":0,"errors":[]}'
    worker = Thread.new do
      loop do
        socket = begin
          server.accept
        rescue IOError, Errno::EBADF
          break
        end
        accepts += 1
        loop do
          line = socket.gets
          break unless line

          content_length = 0
          while (header = socket.gets) && header != "\r\n"
            content_length = Regexp.last_match(1).to_i if header =~ /\AContent-Length:\s*(\d+)/i
          end
          socket.read(content_length) if content_length.positive?
          requests += 1
          reply = "HTTP/1.1 202 Accepted\r\nContent-Length: #{body.bytesize}\r\nConnection: keep-alive\r\n\r\n#{body}"
          socket.write(reply)
          # Drop the socket after the second request to exercise stale-socket reconnect.
          break if requests == 2
        end
        socket.close
      end
    end

    transport = described_class.new("http://127.0.0.1:#{server.addr[1]}/v1/events")
    client = DebugBundle::Client.new(project_token: 'synthetic', transport: transport, flush_interval: 3600)

    first = transport.call(project_token: 'synthetic', events: [])
    second = transport.call(project_token: 'synthetic', events: [])
    expect([first.status_code, second.status_code]).to eq([202, 202])
    expect(accepts).to eq(1)
    expect(requests).to eq(2)

    third = transport.call(project_token: 'synthetic', events: [])
    expect(third.status_code).to eq(202)
    expect(accepts).to eq(2)
    expect(requests).to eq(3)

    http_handle = transport.instance_variable_get(:@http)
    expect(http_handle).to be_started
    client.dispose
    expect(http_handle).not_to be_started
    expect(transport.instance_variable_get(:@http)).to be_nil
  ensure
    client&.dispose
    server&.close
    worker&.join(2)
    worker&.kill if worker&.alive?
  end

  it 'reconnects once when a reused keep-alive connection raises EOFError or ECONNRESET' do
    attempts = 0
    allow(http).to receive(:post) do |_path, _body, _headers, &consume|
      attempts += 1
      raise Errno::ECONNRESET, 'peer reset' if attempts == 2

      consume.call('{"accepted":0,"rejected":0,"errors":[]}')
      response
    end

    transport = described_class.new('https://example.invalid/v1/events')
    expect(transport.call(project_token: 'synthetic', events: []).status_code).to eq(202)
    expect(transport.call(project_token: 'synthetic', events: []).status_code).to eq(202)
    expect(attempts).to eq(3)
    expect(Net::HTTP).to have_received(:new).twice
  end
end
