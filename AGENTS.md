# Fil agent guide

`Fil` is a pluggable file storage abstraction for Elixir with one API for many kinds of storage.
The Hex package is `fil`.

## Core rules

- **Return values:** every function that can fail returns `{:ok, result} | {:error, exception}`. Actions on files
  return `{:ok, %Fil.Ref{}}`. Bang variants raise the same exception.
- **Before 1.0:** the best API takes priority over compatibility. Renaming or removing public API is fine, as a
  breaking change (`feat!:`, see Releases). Don't keep the old name as a deprecated alias. A removed option raises
  instead of being ignored.
- **Names and semantics:** the API, the adapter callbacks and the `Fil.Op` names use `File`'s vocabulary (`read`,
  `write`, `stream`, `stat`, `ls`, `cp`, `rename`, `rm`, `rm_rf`, `exists?`, `dir?`), but the semantics follow the
  object store model on every adapter: `rm` is idempotent, `write` creates parents, paths are jailed to the disk root.
  Every difference from `File` is a row in the contract table in `Fil.Adapter`. Keep that table current, and link to
  it instead of repeating it.
- **Refs:** every public function accepts `disk, path` or a `%Fil.Ref{}`, built with `Fil.ref/2`. There's
  no tuple form and no other input union type, so there are exactly two ways to name a file.
- **Plugins:** a plugin is a callback `(op, next, opts)` attached with `Fil.attach/4`, with no behaviour. The
  callback is a function or a `{module, function}` pair. The `plugins:` option of `Fil.disk/1` takes
  `{module, function, opts}` entries and attaches each under the module's name, so disks built from config need no
  functions. Plugin modules have a public `call/3` (`@doc false`) that validates its own options, because entries from
  config skip `attach/2`.
- Options come only from `attach`; there are no registered or global options. Callbacks match on `op.name`, change
  content only through the `Fil.Op` helpers (`update_content/2`, `update_result/2`), inspect it with `scan_content/4`
  and `scan_result/4` (which keep the chunks and the `:size`), and refuse it by raising `Fil.InvalidContentError` from a
  scan, so they work on iodata and streams alike. `Fil.stream/3` runs as a `:read` with `op.streaming: true`, so a
  plugin that transforms reads covers it without knowing. Every operation goes through `Fil.Op.run/1`. Plugin docs
  live in `guides/plugins.md` only, not in the README. A new plugin goes into the list of shipped plugins at the top of
  that guide, by hand.
- **Same behaviour on every adapter:** critical behaviour (read, write, stream, list, copy, checksums, public and signed
  URLs) works on every disk (except `Fil.Adapter.Null`, whose writes never read back, and the writes of the read-only
  `Fil.Adapter.Zip`). When the storage lacks a feature, `Fil` fills the gap with a plugin (`Fil.Plugin.URL` builds and
  signs URLs for Local and Memory, and `Fil.Plug` serves them) instead of leaving the user with a
  `Fil.UnsupportedError`. Differences that remain are edge cases, documented on the adapter's own page and nowhere else.
  A table with a column per adapter stops fitting on a page once there are many adapters, and readers usually care
  about one or two. New behaviour gets a conformance test in `Fil.AdapterCase`.
- **Adapter docs:** every adapter's `@moduledoc` has the same sections, in this order: an intro with an example, Options
  (generated), Operations, Details with a `###` heading per topic of its own (Stores, Uploads in parts, Interrupted
  writes), and Errors. Operations starts with what the section covers, then has a `###` heading per `Fil` function the
  adapter implements (`Fil.read/3`, not `read/3`) with bullet points: the storage call as a sentence of its own ("Uses
  `File.read/1`"), then each place where the adapter departs from the contract in `Fil.Adapter`. The callbacks stay
  without `@doc` (`@impl` hides them), because users call `Fil`, never the adapter; calling it directly would skip path
  checks, plugins and the error fields `Fil.Op` fills in.
- **Storage features stay in adapters:** anything the storage has to do itself (checksums, conditional writes, URLs
  the storage signs) is an adapter option, not a plugin. So is addressing (root, bucket, prefix).
- **Wording:** "adapter" is the module (`Fil.Adapter.S3`), "storage" is what's behind it (S3, the filesystem): "the same
  on every adapter", "the storage refused access". Don't say "backend".
- **Namespaces:** `Fil.Adapter.*` is only for adapters and their private parts, `Fil.Plugin.*` only for plugins. A large
  adapter keeps the moduledoc, the schema and every callback in one module, and moves the concepts of its own into
  `@moduledoc false` submodules: the wire (`Fil.Adapter.S3.Client`), signatures Fil computes itself
  (`AzureBlob.Signing`), an upload with state and steps (`S3.MultipartUpload`), a process (`S3.UploadGuard`), a format
  (`S3.Checksums`). Not groups of callbacks. `Fil.Plug` is the Plug that serves public and signed URLs (compiled only
  when the optional Plug dependency is there, listed under Integrations in the docs). `Fil.Kino` is the Livebook
  integration, compiled only when the optional Kino dependency is there, with its `@moduledoc false` modules under
  `Fil.Kino.*`. Their JS and CSS share `lib/fil/kino/assets/`, with an entrypoint per module (`use Kino.JS, entrypoint:
  "browser.js"`) and Livebook's palette and fonts in `theme.css`, which every widget imports first. `Fil.LiveView` is
  the LiveView integration, compiled only when the optional `phoenix_live_view` dependency is there. Its JS for apps
  (the uploader of direct uploads) is colocated JS in a `@moduledoc false` component that's never rendered
  (`Fil.LiveView.Uploader`), exported under a `key:`, so apps import it from `"phoenix-colocated/fil"`. The 120 columns
  apply to it too. LiveView's compiler writes only the manifest of the project it runs in, so `compilers:` in `mix.exs`
  adds it when LiveView is loaded, which is the case when an app compiles Fil (not in Fil's own checkout). The upload
  component `upload_field/1` declares its attributes in `Fil.LiveView`, so remote calls get their compile-time checks,
  and renders in `Fil.LiveView.UploadField` (`@moduledoc false`): daisyUI classes by default, a class attribute per part
  that replaces its default, and every text of its own through `translate`. `Fil.Ecto.Ref` is the Ecto type, compiled
  only when the optional Ecto dependency is there. `Fil.Backpex.Upload` is a Backpex field, compiled only when the
  optional `backpex` dependency is there; `Fil.Backpex.*` holds only Backpex integrations. It implements the upload
  callbacks of `Backpex.Field` and works out the disk and single or multiple files from the schema type when Backpex
  calls it, so it never overrides `validate_config!/2`. Integrations take a disk as a `%Fil.Disk{}`, a 0-arity function
  or an MFA and turn it into a disk with `Fil.Disk.resolve/1` each time they use it: as a `disk:` option typed and
  documented by `Fil.Support.DiskOption` (`Fil.Plug`, `Fil.Ecto.Ref`), or as an argument that may also be a `%Fil.Ref{}`
  for a directory (`Fil.LiveView`). Options that end up in compiled code, such as a plug's or an Ecto field's, take a
  function only as a capture with its module (`:remote_fun`), because they can't hold an anonymous function.
  `Fil.Ecto.Ref` takes no `%Fil.Disk{}` either, so no credentials end up in the beam. Shared internal helpers go in
  `Fil.Support.*` (`@moduledoc false`).
- **Errors:** every `{:error, _}` contains an exception struct, one per thing the caller can do about it, such as
  `Fil.NotFoundError` or `Fil.UnavailableError`. Adapters return the structs with `:reason` set (the POSIX atom,
  the S3 error code), and `Fil.Op` fills in `:op`, `:path` and `:disk`. Messages are built in `message/1`, never
  stored. A new storage failure maps onto an existing struct; `Fil.UnknownError` is for responses nobody has mapped
  yet. A new error goes into `lib/fil/exceptions.ex` and `t:Fil.error/0`; the docs sidebar picks it up by name
  (`Fil.*Error`). Bad options raise, because they're programming errors. `{:error, _}` is only for storage conditions.
  Building functions (`Fil.disk/1`, `Fil.ref/2`, `Fil.tmp/0,1`) return the value itself and raise: `Fil.tmp/0,1`
  raises the mapped error struct when it can't create its directory, as `System.tmp_dir!/0` raises without one.
- **Telemetry:** `Fil.Op.run/1` wraps every operation in an `[:fil, :op]` span (`Fil.Support.Telemetry`), so a new
  operation emits events without code of its own. An operation made of others (a copy across disks) or refused before
  the plugins (a path outside the root) gets its span from `Fil.Op.span/3`, so nothing else calls the telemetry. Each
  enumeration of a stream from `Fil.stream/3` is a `[:fil, :stream]` span, emitted where
  `Fil.Support.Content.put_context/3` already wraps the stream. The event reference is the `Fil.Telemetry` moduledoc
  and nowhere else. Metadata never holds content, results or options. Adding a metadata key is fine, removing one
  breaks handlers. Events must never change what a call returns.
- **Options:** every options list is validated with NimbleOptions. Schemas have `:doc` strings, and the docs are
  generated from them (`NimbleOptions.docs/1`). No ad-hoc validation with `Keyword.get`.
- **Line length:** 120 columns everywhere, prose included: `@moduledoc`, `@doc`, option `doc:` strings and `#`
  comments in every file (config files like `.credo.exs` and `compose.yml` too). Fill paragraphs up to 120 instead of
  wrapping early, and keep inline code and links on one line. `mix format` doesn't rewrap prose, so this is done by
  hand.
- **Credo:** `.credo.exs` enables every check Credo ships and overrides only the ones in `overwrite_checks`, each with
  a reason. Quokka reads the same file, so enabling a check can switch on a rewrite in `mix format`. `AliasUsage` stays
  off because lifted aliases break `@moduledoc` interpolations and option schemas above the alias. After changing
  `.credo.exs`, pass the files explicitly (`mix format "lib/**/*.{ex,exs}" "test/**/*.{ex,exs}"`); a plain
  `mix format` left unchanged files alone here.
- **`do:` one-liners:** only for bodies that fit on one line without a pipe chain. Quokka puts each pipe on its own
  line, which turns a piped `do:` body into a multi-line `do:` block; write those as `do ... end` instead.
- **Imports:** call `Fil`'s own modules qualified, with an `alias` where it helps, in tests too. `import` is for DSLs
  and other libraries only, such as `Plug.Conn`, `Ecto.Query` or `Phoenix.LiveViewTest`.
- **Nested calls:** `f(g(x))` is a credo error (`NestedFunctionCalls`), in tests too. Pipe it, bind a variable, or give
  the step a function of its own. Credo doesn't see calls nested inside a list literal, so watch for those by hand. Bind
  a variable before a `case` rather than writing `case x |> g() do`: Quokka turns that into `|> case do`, which credo
  rejects as well.
- **Docs:** operation functions have `@doc section: :operations` (and so on). The ExDoc groups are built from these
  tags, so never maintain function lists by hand.
- **HTTP:** cloud adapters call Req directly, with a `req_options:` adapter option that's merged into every request.
  The adapter always sets `retry: false` and `raw: true`, so user options can't change the storage semantics. Req signs
  S3 requests (its `aws_sigv4:` option), presigned URLs use the private `Req.Utils.aws_sigv4_url/1` (Req is deliberately
  not pinned for it; if a release drops it, presigning crashes), and XML is parsed with OTP's `:xmerl_sax_parser`. Req
  has no Azure signing, so `Fil.Adapter.AzureBlob.Signing` builds Shared Key signatures and service SAS tokens as pure
  functions. The cloud adapters share `Fil.Support.Download` for streamed downloads and `Fil.Support.ObjectStore` for
  the rest object stores have in common (names and prefixes, listings, write routing by size, request headers, request
  errors, response values), so a new cloud adapter starts from those. There's no HTTP client behaviour. Bodiless
  requests send `body: nil`, never `""`: Req 0.8.0-rc.0 turns a GET with a body into a POST.

## Commands

```sh
mix deps.get
mix test                    # unit tests only (no network)
docker compose up -d        # RustFS (S3, verifies SigV4) and Azurite (Azure Blob, verifies Shared Key and SAS)
mix test.integration        # runs the @tag :integration suites against the compose.yml services
mix format                  # 120 columns, Quokka plugin
mix credo                   # strict, every check enabled (see .credo.exs)
bin/check-notebooks         # runs every guides/*.livemd against this checkout (see Etiquette)
```

## CI

`.github/workflows/ci.yml` checks formatting, `mix credo` and `mix docs --warnings-as-errors` on the latest Elixir, and
runs `mix test` on every supported Elixir minor version (1.18 and later), each with the newest
OTP it supports. Fil supports the last three OTP releases, the ones OTP still maintains (27, 28 and 29 now), and the
matrix covers each of them. The integration suites run once, on the latest Elixir, against RustFS and Azurite started
from `compose.yml`. The notebooks job runs `bin/check-notebooks` on the latest Elixir. When `elixir:` in `mix.exs`
changes or a new OTP release comes out, update the matrix.

The checks job also compiles `fil` without its optional dependencies (`mix compile --no-optional-deps` in its own build
path), so a module that uses Plug, Vix, Kino, Phoenix LiveView, Ecto or Backpex without a compile guard
(`if Code.ensure_loaded?(...)`) fails the build. Mix keeps the dependencies of an optional dependency in that compile,
so one that needs another optional dependency of Fil is listed as optional itself (`phoenix_ecto`, which needs Plug).

The job `CI passed` fails if any job it needs failed, was cancelled or was skipped. The ruleset on `main` requires it
and `Conventional PR title` (`.github/workflows/pr-title.yml`), so the ruleset stays the same when the matrix changes. A
new test job goes into its `needs:`. The `release` and `publish` jobs run after it (see Releases).

## Releases

[release-please](https://github.com/googleapis/release-please) builds the changelog and the next version from the
commits on `main`, configured in `release-please-config.json` and `.release-please-manifest.json`. The reasons are in
[ADR 0013](docs/adr/0013-releases-from-conventional-commits.md).

- **Pull requests** are squashed (merge commits and rebase merging are off), with the title as the commit message and
  the description as its body. The title is a Conventional Commit (`feat(zip): read Zip64 archives`,
  `fix: keep the content type on copy`), and the issue goes into the description (`Closes #73`), not the title. `feat`
  and `fix` titles become changelog entries as they are, so write them for users. A breaking change gets a `!` after
  the type (`feat!: sign uploads with Fil.signed_upload/3`) and a `BREAKING CHANGE:` footer in the description that
  says what users have to change. Before 1.0, `feat` and breaking changes bump the minor version, everything else
  the patch version.
- **Releasing:** after each push to `main`, the `release` job in `ci.yml` opens or updates a release PR with the next
  version, its changelog section and the version in the docs examples (the `x-release-please` markers in `README.md`,
  `guides/` and `Fil.Kino`). They say `{:fil, "~> 0.3.0"}`, because release-please can only replace a whole version.
  The release PR comes from `GITHUB_TOKEN`, which starts no workflows, so it has no CI and is merged with the admin
  bypass of the ruleset. Merging it tags `vX.Y.Z` and creates the GitHub release, and the `publish` job publishes to
  Hex with Hex's workload identity, which trusts `ci.yml` and the `hex` environment, so there's no API key.
- **Backports:** create the branch from the release (`git checkout -b v0.3 v0.3.0`) and push it, then open a pull
  request against `v0.3` with the fix cherry-picked. CI runs on `v[0-9]*` branches too, so release-please opens a
  patch release PR there. A `v0.N` branch is never merged anywhere.
- **Bad release:** `mix hex.retire fil 0.3.0 security --message "..."` warns users on `mix deps.get`. A version can't be
  replaced, so the fix is the next patch version.

The sections up to 0.3.0 in `CHANGELOG.md` predate release-please and keep their Keep a Changelog categories. The file
is in the Hex package and a Guides tab on HexDocs, so each published version includes its changelog. The testing
conventions are in `test/CLAUDE.md`.

## Etiquette

- README and `guides/installation.md` examples have to keep working against the actual API. The guide is listed under
  the Guides tab on HexDocs (`extras` in `mix.exs`).
- Notebooks in `guides/*.livemd` run in CI against the repo's code, like the README examples they have to match.
  `bin/check-notebooks` runs their Elixir cells in order and swaps the setup cell's `{:fil, "~> ..."}` for a `path:`
  dependency, so a notebook needs exactly one such tuple. Write them in an editor: Livebook rewrites the file when
  it saves, which undoes the 120-column wrapping.
- Examples name refs after the file they hold (`report`, `backup`, `reports`), not `ref` or `refs`.
- Only `guides/installation.md` calls `MyApp.Storage.uploads()`, because that module is one way to set up disks among
  many. Other examples take a disk in `disk`. Options that are compiled, such as a plug's or an Ecto field's `disk:`,
  can't hold a disk and keep the capture `&MyApp.Storage.uploads/0`.
- The README links every module at its first mention, to its page on HexDocs (`File` to Elixir's docs). Everything
  after `<!-- MDOC -->`, so all but the logo and the badges, is the `Fil` moduledoc, the front page on HexDocs. Write
  it for both: no GitHub-only syntax such as `> [!NOTE]`, and no table of contents (both sites build one).

## Agent skills

### Issue tracker

GitHub Issues on `pehbehbeh/fil`, through the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Triage labels

The five default labels (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). See
`docs/agents/triage-labels.md`.

### Domain docs

Single-context, with `GLOSSARY.md` at the repo root and the ADRs in `docs/adr/`. See `docs/agents/domain.md`.
