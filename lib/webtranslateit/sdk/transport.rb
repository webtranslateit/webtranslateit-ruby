# frozen_string_literal: true

require 'securerandom'

module WebTranslateIt
  module SDK
    # Faraday middleware for debug: logs each request line, status and timing, with headers.
    # The Authorization header is never written.
    class RequestLogger < Faraday::Middleware
      REDACTED = %w[authorization proxy-authorization].freeze

      def initialize(app, logger)
        super(app)
        @logger = logger
      end

      def call(env)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @logger.debug("--> #{env.method.to_s.upcase} #{env.url}#{lines(env.request_headers)}")
        @app.call(env).on_complete do |res|
          @logger.debug("<-- #{res.status} #{env.method.to_s.upcase} #{env.url} (#{elapsed(started)} ms)" \
                        "#{lines(res.response_headers)}")
        end
      rescue Faraday::Error => e
        @logger.debug("<-- #{e.class}: #{e.message} (#{elapsed(started)} ms)")
        raise
      end

      private

      def elapsed(started) = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round

      def lines(headers)
        headers.map { |k, v| "\n    #{k}: #{REDACTED.include?(k.to_s.downcase) ? '[REDACTED]' : v}" }.join
      end
    end

    # The generated ApiClient plus what the generator does not do: typed errors, retries with
    # backoff, and Idempotency-Key on POST. Generated operations go through #call_api; raw
    # byte endpoints go through #request, so both share the same rules.
    class Transport < Generated::ApiClient
      IDEMPOTENT_METHODS = %w[GET HEAD PUT DELETE].freeze
      RETRYABLE_STATUSES = [502, 503, 504].freeze
      BASE_DELAY = 0.5
      MAX_DELAY = 30.0

      attr_reader :max_retry_wait

      def initialize(config, max_retries:, sleeper:, max_retry_wait: 60, on_retry: nil, logger: nil)
        super(config)
        @max_retries = max_retries
        @sleeper = sleeper
        @max_retry_wait = max_retry_wait
        @on_retry = on_retry
        @logger = logger
      end

      # Never shows the token or the configuration.
      def inspect = "#<#{self.class} base_url=#{config.base_url}>"
      alias to_s inspect

      # Generated deserialization raises RuntimeError, JSON::ParserError or the models' ArgumentError.
      def deserialize(response, return_type)
        super
      rescue JSON::ParserError, ArgumentError, TypeError, RuntimeError => e
        raise ResponseParseError.new("unreadable #{response.status} answer: #{e.message}", status: response.status)
      end

      # Generated operations: auth and serialization are the generator's.
      def call_api(http_method, path, opts = {})
        method = http_method.to_s.upcase
        headers = (opts[:header_params] ||= {})
        add_idempotency_key(headers) if method == 'POST'
        with_retries(idempotent?(method, headers)) { super }
      end

      # Raw HTTP on the same configuration. Returns the Faraday response for 2xx and for any
      # status in `accept`; raises a typed error otherwise. `idempotency_key: false` sends none.
      def request(method, path, headers: {}, query: {}, body: nil, accept: [], idempotency_key: nil)
        method = method.to_s.upcase
        headers = default_headers.merge('Authorization' => "Bearer #{config.access_token}").merge(headers)
        if method == 'POST' && idempotency_key != false && headers.keys.none? { |k| k.to_s.casecmp?('Idempotency-Key') }
          headers['Idempotency-Key'] = idempotency_key || SecureRandom.uuid
        end
        with_retries(idempotent?(method, headers)) { send_raw(method, path, headers, query, body, accept) }
      end

      private

      def send_raw(method, path, headers, query, body, accept)
        url = build_request_url(path)
        response = connection_regular.run_request(method.downcase.to_sym, url, body, headers) do |req|
          req.params = query
          req.options.timeout = config.timeout if config.timeout
        end
        return response if response.success? || accept.include?(response.status)

        raise ApiError.from_response(response.status, response.headers, response.body)
      rescue Faraday::Error => e
        retryable = e.is_a?(Faraday::ConnectionFailed) || e.is_a?(Faraday::TimeoutError)
        raise ConnectionError.new(e.message, retryable: retryable)
      end

      def add_idempotency_key(headers)
        return if headers.keys.any? { |k| k.to_s.casecmp?('Idempotency-Key') }

        headers[:'Idempotency-Key'] = SecureRandom.uuid # set once: every retry reuses it
      end

      def idempotent?(method, headers)
        IDEMPOTENT_METHODS.include?(method) || headers.keys.any? { |k| k.to_s.casecmp?('Idempotency-Key') }
      end

      def with_retries(idempotent)
        attempt = 0
        loop do
          attempt += 1
          begin
            return yield
          rescue Generated::ApiError => e
            error = from_generated(e)
          rescue Error => e
            error = e
          rescue Faraday::Error => e
            error = ConnectionError.new(e.message, retryable: false)
          end
          delay = retry_delay(error, attempt, idempotent)
          raise error unless delay

          @on_retry&.call(attempt: attempt, wait: delay, error: error)
          @sleeper.call(delay)
        end
      end

      # The generated connection, plus the request logger when debugging.
      def build_connection
        super do |conn|
          conn.use RequestLogger, @logger if @logger
          yield conn if block_given?
        end
      end

      def from_generated(error)
        return ConnectionError.new(error.message.lines.first.strip) unless error.code.to_i.positive?

        ApiError.from_response(error.code, error.response_headers, error.response_body)
      end

      def retry_delay(error, attempt, idempotent)
        return nil if attempt > @max_retries

        return nil if error.is_a?(ApiError) && error.retry_after.to_f > @max_retry_wait # the server asks too much

        case error
        when RateLimitError then (error.retry_after || backoff(attempt)) + (rand * 0.5) # 429: nothing ran
        when ServerError then retry_server_error(error, attempt) if idempotent && RETRYABLE_STATUSES.include?(error.status)
        when ConnectionError then backoff(attempt) if idempotent && error.retryable?
        end
      end

      def too_long?(error)
        error.is_a?(ApiError) && error.retry_after.to_f > @max_retry_wait # the server asks too much
      end

      def retry_server_error(error, attempt)
        [backoff(attempt), error.retry_after].compact.max
      end

      def backoff(attempt)
        [BASE_DELAY * (2**(attempt - 1)), MAX_DELAY].min * (0.5 + (rand / 2))
      end
    end
  end
end
