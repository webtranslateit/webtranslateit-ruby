# webtranslateit-sdk

Ruby SDK for the [WebTranslateIt](https://webtranslateit.com) API v2.

> **Alpha: the API and this SDK may change without notice.** Built from API contract
> `2.0.0-beta.1` (`WebTranslateIt::SDK::CONTRACT_VERSION`). Use API v1 in production.

The contract is published at <https://webtranslateit.com/api/v2/openapi.json>. A copy is kept
in this repository (`openapi.yaml`); the client in `lib/webtranslateit/sdk/generated` is generated
from it and never edited by hand.

## Install

```ruby
gem 'webtranslateit-sdk', '0.3.0'
```

Ruby 3.3 or newer. Runtime dependencies: `faraday` (pure Ruby, no libcurl) plus `faraday-multipart`
and `marcel`, which the generated code requires.

## Quick start

```ruby
require 'webtranslateit/sdk'

client = WebTranslateIt::SDK::Client.new(token: ENV.fetch('WTI_TOKEN')) # "wti_..."

# 1. List projects, across all pages
client.paginate(:projects, :list_projects).each { |project| puts "#{project.id} #{project.name}" }

# 2. Push the source file; waits for the import (raises ImportFailedError if it fails)
result = client.push(1, 10, 'en', Pathname('config/locales/en.yml'), merge: true)
puts result.status # :unchanged (nothing to import) or :imported

# 3. Pull the translations that changed
summary = client.sync(1, 'config/locales') { |entry| puts "#{entry.status} #{entry.path}" }
puts "#{summary.downloaded.size} downloaded, #{summary.unchanged.size} unchanged"
summary.skipped.each { |e| warn "skipped #{e.path}: #{e.reason}" }
```

Every generated tag class is a method of the client, already configured: `client.projects`,
`client.locales`, `client.files`, `client.archives`, `client.imports`, `client.segments`, `client.translations`,
`client.glossary`, `client.members`, `client.teams`, `client.invitations`, `client.discussions`,
`client.webhooks`, `client.attachments`, `client.tokens`, `client.meta`. Operations take path
parameters positionally and the rest in a trailing hash, as the generator makes them:

```ruby
client.segments.list_segments(1, limit: 50, status: 'active')
```

### Client options

`token:` (required), `base_url:` (default `https://webtranslateit.com/api/v2`; must be https,
plain http only for localhost, no credentials or query), `timeout:` (seconds, default 60),
`max_retries:` (integer >= 0, default 4, so 5 attempts), `max_retry_wait:` (longest `Retry-After`
the SDK will sleep, default 60 s; a longer request raises the typed error instead), `sleeper:`
and `clock:` (callables; replace them in tests). `inspect` never shows the token.

- `logger:` (a `Logger`) and `debug: true` log every request line, status and timing at debug
  level, with request and response headers; `Authorization` is redacted and the token never
  logged. `debug: true` without a logger writes to `$stderr`.
- `on_retry: ->(attempt:, wait:, error:) { ... }` is called before each retry sleep (a
  429 or 5xx retry, or a `file_not_ready` wait in `download`).
- `user_agent: 'wti/4.0.0'` is appended to `webtranslateit-ruby/<version>`.
- `proxy: 'http://host:3128'`. Without it the `http_proxy`, `https_proxy` and `no_proxy`
  environment variables apply (Faraday's Net::HTTP adapter reads them).

### Pagination

```ruby
client.paginate(:segments, :list_segments, project_id: 1, limit: 100).each { |s| ... }
client.paginate(:segments, :list_segments, project_id: 1).lazy.select { ... }.first(10)
```

Path parameters and filters are keywords. Without a block you get an `Enumerator`.

### Imports, push and sync

- `wait_for_import(project_id, import_id, timeout: 300, interval: 1.0) { |import| ... }` polls
  until the import succeeded (returns it) or failed (raises `ImportFailedError`, which holds
  `#import` and `#errors`). It raises `WaitTimeoutError` when it takes too long.
- `push(project_id, file_id, locale_code, source, wait: true, merge:, keep_missing:,
  minor_changes:, if_match:)` uploads raw bytes. `if_match` is an ETag as the API returned it,
  quotes included; a bare 32-character hex value is quoted for you. `source` is a `Pathname`, an IO, or a `String`
  of **bytes** (a String is never taken for a path). Returns a `PushResult` (`status` is
  `:unchanged`, `:imported` or `:queued`, plus `import`). A running import
  (409 `import_in_progress`) is waited for, then the upload is tried once more.
  With `wait: false` a 202 returns `:queued`; `result.import.id` is the import to poll.
- `import_status(project_id, import_id)` is one `getImport`. `wait_for_imports(project_id,
  import_ids, interval: 1.0, timeout: 300) { |import| ... }` waits for several imports at
  once. It reads the list of imports, 500 per request, every `interval` seconds (0.5 at least), yields each import
  when it succeeded or failed (a failure is not raised) and returns them in finishing order. An import
  that is gone raises its `NotFoundError` once the others have ended.
- `download(project_id, file_id, locale_code, etag: nil)` downloads one file in one language and
  returns a `DownloadResult`: `status` (`:downloaded`, or `:not_modified` when `etag:` still
  matches; a bare MD5 is quoted for you), `body` (bytes, nil when not modified), `etag` and
  `checksum`. A 409 `file_not_ready` is waited for (5 retries, never above `max_retry_wait`), then
  raised as `ConflictError`.
- `archive(project_id, locales: nil, timeout: 1800, interval: 1.0) { |archive| ... }` gets one zip
  with every file of some languages (all by default), built by the server in the background. Use it
  instead of `sync` when thousands of files are missing, on a CI machine for instance: it takes a few
  requests, not one per file. Returns an `ArchiveResult` with `archive` and `body` (the zip's bytes, held
  in memory). Files the server left out are in `archive.skipped_files`: get those with `download`.
  Raises `ArchiveFailedError` when the server could not build it.
- `create_file(project_id, path, body, wait: true, timeout: 300, interval: 1.0)` adds a source
  file from raw bytes (`Pathname`, IO or String, as `push`) and waits for its import (raises
  `ImportFailedError` on failure). Returns a `CreateFileResult` with `file` and `import`; an
  existing path is a `ConflictError` (`duplicate_file`).
- `push_many(project_id, uploads, **options) { |result| ... }` pushes `{file_id:, locale_code:,
  source:}` hashes in order, yields one `PushResult` per file and keeps going after a failure
  (that file's result has `status: :failed` and `error`). Authentication errors are raised.
- `sync(project_id, directory, locales: nil, concurrency: 4) { |entry| ... }` lists the file
  manifest, skips local files whose MD5 matches and are up to date, downloads the rest 4 at a time
  (`If-None-Match` when a copy exists), writes through a temp file and a rename, and retries 409
  `file_not_ready` after `Retry-After`. A path that would land outside `directory` (absolute,
  `..`, symlink) is skipped, never written. Returns a `SyncSummary` with `downloaded`, `unchanged`,
  `skipped` (with `reason`) and `failed` (with `error`); the block sees each entry as it finishes.

## Errors and retries

Every non-2xx answer raises a subclass of `WebTranslateIt::SDK::ApiError` (`status`, `code`,
`type`, `message`, `request_id`, `details`, `retry_after`):

| Status | Class |
| --- | --- |
| 400, 422 | `InvalidRequestError` |
| 401 | `AuthenticationError` |
| 402 | `PaymentRequiredError` |
| 403 | `PermissionDeniedError` |
| 404 | `NotFoundError` |
| 409, 412 | `ConflictError` |
| 413 | `PayloadTooLargeError` |
| 429 | `RateLimitError` |
| 5xx | `ServerError` |

Network failures raise `ConnectionError`. The generator's own exception is never exposed.

- **429** is retried after `Retry-After` plus jitter, up to 5 attempts, for any method.
- **502, 503, 504** and connection errors are retried with exponential backoff and jitter, but
  only for GET, HEAD, PUT, DELETE and POSTs that carry an `Idempotency-Key`.
- Other 4xx and 500 are never retried.
- Every POST without an `Idempotency-Key` gets a random UUID, the same one across its retries.
  Pass your own with `idempotency_key:` in the options hash.
- `Retry-After` may be seconds or an HTTP date. Waits above `max_retry_wait` are not slept.
- An answer the SDK cannot read (bad JSON, a field the generated models reject) raises
  `ResponseParseError`; a list that cannot be paged raises `PaginationError`.

## Development

```sh
bundle install
bundle exec rake          # rubocop, load check (ruby -w over every file), tests
scripts/generate          # regenerate the client from openapi.yaml (needs Docker)
```

CI regenerates the client with the same pinned image and fails when the result differs.

## Releasing

1. Bump `VERSION` in `lib/webtranslateit/sdk/version.rb`.
2. Run `scripts/generate`, because the generated client embeds the version.
3. Add a `## <version>` entry to `CHANGELOG.md`.
4. Merge to `main`.

The release workflow then:
- runs the checks again;
- publishes the gem to rubygems.org through trusted publishing;
- tags the version and creates a GitHub release with the changelog entry as notes.

It skips any version that already has a tag. Run it by hand from the Actions tab to retry a release that failed.

## License

MIT, Copyright (c) 2026 WebTranslateIt Software S.L
