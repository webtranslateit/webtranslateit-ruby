# frozen_string_literal: true

require 'json'
require 'time'

module WebTranslateIt
  module SDK
    # Base class of every error the SDK raises on purpose.
    class Error < StandardError; end

    # The server could not be reached, or the connection broke.
    class ConnectionError < Error
      def initialize(message = 'connection failed', retryable: true)
        super(message)
        @retryable = retryable
      end

      def retryable? = @retryable
    end

    # One entry of an API error's `details`.
    ErrorDetail = Struct.new(:code, :message, :field, :import_id, keyword_init: true)

    # An answer that could not be understood (bad JSON, unexpected content type, a field the
    # generated models reject). `status` is the HTTP status when known.
    class ResponseParseError < Error
      attr_reader :status

      def initialize(message, status: nil)
        super(message)
        @status = status
      end
    end

    # A list answer whose paging cannot be followed (has_more without a cursor, or a repeated one).
    class PaginationError < ResponseParseError; end

    # A file path from the server that would be written outside the target directory.
    class UnsafePathError < Error; end

    # A wait for an import or an archive ran out of time.
    class WaitTimeoutError < Error
      attr_reader :import, :archive

      def initialize(message, import: nil, archive: nil)
        super(message)
        @import = import
        @archive = archive
      end
    end

    # The server could not build an archive of files.
    class ArchiveFailedError < Error
      attr_reader :archive

      def initialize(archive)
        @archive = archive
        super(archive.error&.message || "archive #{archive.id} failed")
      end
    end

    # An import finished with status "failed".
    class ImportFailedError < Error
      attr_reader :import

      def initialize(import)
        @import = import
        super("import #{import.id} failed")
      end

      def errors = import.errors
    end

    # A non-2xx answer. Carries the fields of the API's error body.
    class ApiError < Error
      attr_reader :status, :code, :type, :request_id, :details, :retry_after, :headers, :body

      def initialize(message = nil, status: nil, code: nil, type: nil, request_id: nil, details: [], retry_after: nil,
                     headers: {}, body: nil)
        super(message || "HTTP #{status}")
        @status = status
        @code = code
        @type = type
        @request_id = request_id
        @details = details
        @retry_after = retry_after
        @headers = headers
        @body = body
      end

      # Builds the typed error for an HTTP answer.
      def self.from_response(status, headers, body)
        error = parse_body(body)
        headers ||= {}
        klass = class_for(status)
        klass.new(error['message'] || "HTTP #{status}",
                  status: status, code: error['code'], type: error['type'], request_id: error['request_id'],
                  details: build_details(error['details']), retry_after: retry_after(headers),
                  headers: headers, body: body)
      end

      def self.class_for(status)
        case status
        when 400, 422 then InvalidRequestError
        when 401 then AuthenticationError
        when 402 then PaymentRequiredError
        when 403 then PermissionDeniedError
        when 404 then NotFoundError
        when 409, 412 then ConflictError
        when 413 then PayloadTooLargeError
        when 429 then RateLimitError
        when 500..599 then ServerError
        else ApiError
        end
      end

      def self.parse_body(body)
        parsed = JSON.parse(body.to_s)
        parsed.is_a?(Hash) && parsed['error'].is_a?(Hash) ? parsed['error'] : {}
      rescue JSON::ParserError
        {}
      end

      def self.build_details(list)
        Array(list).grep(Hash).map do |d|
          ErrorDetail.new(code: d['code'], message: d['message'], field: d['field'], import_id: d['import_id'])
        end
      end

      def self.retry_after(headers)
        value = (headers['Retry-After'] || headers['retry-after']).to_s.strip
        seconds = Float(value, exception: false) || http_date_seconds(value)
        seconds unless seconds.nil? || seconds.negative?
      end

      def self.http_date_seconds(value)
        [Time.httpdate(value) - Time.now, 0.0].max
      rescue ArgumentError
        nil
      end

      private_class_method :parse_body, :build_details, :retry_after, :http_date_seconds
    end

    # 400, 422
    class InvalidRequestError < ApiError; end

    # 401
    class AuthenticationError < ApiError; end

    # 402
    class PaymentRequiredError < ApiError; end

    # 403
    class PermissionDeniedError < ApiError; end

    # 404
    class NotFoundError < ApiError; end

    # 409, 412
    class ConflictError < ApiError; end

    # 413
    class PayloadTooLargeError < ApiError; end

    # 429
    class RateLimitError < ApiError; end

    # 5xx
    class ServerError < ApiError; end
  end
end
