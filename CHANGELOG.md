# Changelog

## 0.3.0

Needs an API with the archive operations (December 2026).

- `Client#archive(project_id, locales: nil, timeout:, interval:)`: one zip with every file of some
  languages, built by the server in the background. Returns an `ArchiveResult` (`archive`, `body`);
  raises `ArchiveFailedError` when the server could not build it. `client.archives` has the generated
  operations (`create_archive`, `get_archive`, `download_archive`).
- `Client#wait_for_imports` reads the list of imports, 500 per request, instead of asking for each
  import in turn. Waiting for hundreds of imports usually takes one request per check. An import
  that is gone no longer stops the wait for the others: its `NotFoundError` is raised at the end.
- `WaitTimeoutError#archive`.

## 0.2.0

First final release, for the `wti` 4.0 command line. Same API contract (`2.0.0-beta.1`).

- `Client#download(project_id, file_id, locale_code, etag: nil)`: one file, with `If-None-Match`,
  409 `file_not_ready` retried after `Retry-After`; returns a `DownloadResult` (`status`
  `:downloaded` or `:not_modified`, `body`, `etag`, `checksum`). `sync` uses it.
- `Client#create_file(project_id, path, body, wait: true, timeout:, interval:)`: creates a source
  file and waits for its import (`ImportFailedError` on failure); returns a `CreateFileResult`
  (`file`, `import`).
- `Client#import_status` and `Client#wait_for_imports(project_id, import_ids, interval:, timeout:)`,
  which polls several imports round-robin at 2 requests per second at most and yields each final
  import. `push(..., wait: false)` returns the queued import (`result.import.id`) for it.
- `Client.new` options: `logger:` and `debug:` (requests, headers, status and timing; the
  token is never logged), `on_retry:` (called before each retry sleep), `user_agent:` (suffix)
  and `proxy:`. `http_proxy`/`https_proxy`/`no_proxy` from the environment are honoured.

## 0.1.0.alpha.0

First alpha, built from the API v2 contract `2.0.0-beta.1`.

- Generated client (OpenAPI Generator 7.28.0, Faraday) under `WebTranslateIt::SDK::Generated`.
- `WebTranslateIt::SDK::Client`: bearer token, base URL, timeout, retries, `User-Agent`.
- Typed errors (`ApiError` and one subclass per status family).
- Retries: 429 after `Retry-After`; 502/503/504 and connection errors on safe requests, with
  backoff and jitter. Automatic `Idempotency-Key` on every POST.
- `paginate`, `wait_for_import`, `push`, `push_many` and `sync`.

Note for maintainers: the generated code embeds the gem version, so after bumping
`lib/webtranslateit/sdk/version.rb` run `scripts/generate` and commit the result (CI checks it).
