# frozen_string_literal: true

require 'minitest/autorun'
require 'webmock/minitest'
require 'json'
require 'tmpdir'
require 'webtranslateit/sdk'

WebMock.disable_net_connect!

module TestHelper
  BASE = 'https://webtranslateit.com/api/v2'
  JSON_HEADERS = { 'Content-Type' => 'application/json' }.freeze

  def setup
    super
    @sleeps = []
    @now = 0.0 # fake monotonic clock, advanced by the sleeper
    @client = WebTranslateIt::SDK::Client.new(
      token: 'wti_secret', clock: -> { @now }, sleeper: lambda { |seconds|
        @sleeps << seconds
        @now += seconds
      }
    )
  end

  def json(status, body, headers = {})
    { status: status, body: JSON.generate(body), headers: JSON_HEADERS.merge(headers) }
  end

  def error_body(code, type: 'invalid_request_error', message: 'nope', details: [])
    { error: { type: type, code: code, message: message, request_id: 'req_1', details: details } }
  end

  def import_body(id: 7, status: 'succeeded', **extra)
    { id: id, file_id: 1, locale_code: 'fr', path: 'fr.yml', status: status, errors: [], unchanged: false,
      created_by: { type: 'system', id: nil, name: nil }, created_at: '2026-12-01T10:00:00Z' }.merge(extra)
  end

  def archive_body(id: 5, status: 'succeeded', **extra)
    { id: id, project_id: 1, status: status, locale_codes: %w[en fr], files_total: 2, files_done: 0, size: nil,
      checksum: nil, skipped_files: [], error: nil, created_at: '2026-12-01T10:00:00Z', started_at: nil,
      finished_at: nil, expires_at: nil }.merge(extra)
  end

  def segment_body(id)
    { id: id, key: "key#{id}", plural: false, status: 'active', labels: [], attachments: [],
      created_at: '2026-12-01T10:00:00Z', updated_at: '2026-12-01T10:00:00Z' }
  end

  def manifest_item(path, checksum, file_id: 1, locale: 'fr', up_to_date: true)
    { file_id: file_id, locale_code: locale, path: path, source: false, checksum: checksum, size: 1,
      up_to_date: up_to_date, import_status: 'succeeded' }
  end

  def manifest_page(items, has_more: false, next_cursor: nil)
    { data: items, has_more: has_more, next_cursor: next_cursor, generated_at: '2026-12-01T10:00:00Z' }
  end

  def stub_manifest(*items)
    stub_request(:get, "#{BASE}/projects/1/file_manifest").to_return(
      json(200, manifest_page(items))
    )
  end
end
