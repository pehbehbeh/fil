# Changelog

All notable changes to this project will be documented in this file.

This project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.5.1](https://github.com/pehbehbeh/fil/compare/v0.5.0...v0.5.1) (2026-12-02)


### Bug Fixes

* leave keys with an empty segment or a leading slash out of listings ([#179](https://github.com/pehbehbeh/fil/issues/179)) ([42e0b43](https://github.com/pehbehbeh/fil/commit/42e0b4335bcb00b83f796ff2c54318443ebde4f1))
* list a name that's a file and a directory once per type on S3 and Azure ([#176](https://github.com/pehbehbeh/fil/issues/176)) ([39f10e2](https://github.com/pehbehbeh/fil/commit/39f10e2868c78d5f331adc252ed1a8bf7957a471))
* **local:** keep the content on a move onto the file the source links to ([#177](https://github.com/pehbehbeh/fil/issues/177)) ([923b60c](https://github.com/pehbehbeh/fil/commit/923b60c189588f8cd58748d53ed0270b3dad8108))
* **local:** remove every name in the root on rm_rf and leave .fil- files out of the count ([#178](https://github.com/pehbehbeh/fil/issues/178)) ([0fe4070](https://github.com/pehbehbeh/fil/commit/0fe4070b1f4cabacd96ac8d04e3d6ed80380d2f5))
* **local:** return a read error while computing a checksum from Fil.stat/3 ([#173](https://github.com/pehbehbeh/fil/issues/173)) ([a45aa03](https://github.com/pehbehbeh/fil/commit/a45aa037f04cce46d48fc29befa68a2943a9b85b))
* **local:** return an error when streaming or reading a range of a file that can't seek ([#175](https://github.com/pehbehbeh/fil/issues/175)) ([c7e1ffc](https://github.com/pehbehbeh/fil/commit/c7e1ffc51075f99ef10497d465f91132caa0bc0c))
* **local:** return Fil.AccessDeniedError from rm_rf of a directory it can't read or empty ([#182](https://github.com/pehbehbeh/fil/issues/182)) ([0a202d3](https://github.com/pehbehbeh/fil/commit/0a202d39f31b6fbe1c12ccac2a386065231fca3a))
* pass a size a plugin declares after update_content/2, also when it equals the found size ([#183](https://github.com/pehbehbeh/fil/issues/183)) ([2b5498e](https://github.com/pehbehbeh/fil/commit/2b5498e29f7adb77a20bbd3f95e0a4919cfd93d6))
* raise ArgumentError for a reversed range or a pattern that isn't UTF-8 in Fil.wildcard/3 ([#184](https://github.com/pehbehbeh/fil/issues/184)) ([28fee8f](https://github.com/pehbehbeh/fil/commit/28fee8f9f88e9fab08b7ba6213b6ca2890599195))
* refuse a negative client size in Fil.LiveView.external/2 instead of crashing the LiveView ([#185](https://github.com/pehbehbeh/fil/issues/185)) ([0258de7](https://github.com/pehbehbeh/fil/commit/0258de726eb24a6e16157ff895f98889e6b2e2e0))
* **zip:** leave out entries with more than 64 path levels ([#181](https://github.com/pehbehbeh/fil/issues/181)) ([96d4d25](https://github.com/pehbehbeh/fil/commit/96d4d25b489d229b106c8d568dfc3bf0e1c8ee50))

## [0.5.0](https://github.com/pehbehbeh/fil/compare/v0.4.0...v0.5.0) (2026-12-01)


### ⚠ BREAKING CHANGES

* `c:Fil.Adapter.signed_upload/3` gets `:signed_at` and `:expires_at` (both a `DateTime`) in `opts` instead of `:expires_in`. Adapters that implement it sign with those and return both in the result, which has a new `:signed_at` field (`t:Fil.signed_upload/0`).
* `Fil.Plugin.URL` raises `NimbleOptions.ValidationError` for a `:secret` shorter than 32 bytes. Use at least 32 random bytes, such as the output of `mix phx.gen.secret`.
* `c:Fil.Adapter.stream/3` returns `{:ok, stream, %Fil.Stat{}}` instead of `{:ok, stream, size}`. An adapter outside `Fil` that still returns an integer size makes `Fil.stream/3` and copies across disks raise `ArgumentError`. Return a `%Fil.Stat{}` with at least `:size` and `:content_type` (`nil` where unknown).
* Paths with control characters, such as a tab or a newline, fail with `Fil.InvalidPathError`, and listings leave out stored files with such names. Refs to those files, for example in an Ecto field, stop working.
* The disk root `"."`, and paths that normalize to it such as `""`, fails with `Fil.InvalidPathError` (`:eisdir`) when it's used as a file: in a read, a write, `Fil.rm/2`, either side of a copy or a move, or a URL.

### Features

* compute the signing time of signed uploads once in Fil ([#151](https://github.com/pehbehbeh/fil/issues/151)) ([e4fae15](https://github.com/pehbehbeh/fil/commit/e4fae1563862e132cd0370e5a5ea8193a0fc384c))
* require a secret of at least 32 bytes in Fil.Plugin.URL ([#145](https://github.com/pehbehbeh/fil/issues/145)) ([2ddd3ce](https://github.com/pehbehbeh/fil/commit/2ddd3ced502cf145b6e2822f94e79cd1b2995d6d))


### Bug Fixes

* answer a copy or move onto its own path the same way on every adapter ([#116](https://github.com/pehbehbeh/fil/issues/116)) ([dfa3569](https://github.com/pehbehbeh/fil/commit/dfa35692911c1424e0f7ed7d799699cd06a69535))
* **azure:** decode blob names that listings mark as encoded ([#137](https://github.com/pehbehbeh/fil/issues/137)) ([06aaa88](https://github.com/pehbehbeh/fil/commit/06aaa88e14a496c38e0e9aa8e5d2b51ef7795a65))
* **azure:** return a conflict when another upload to the same path commits first ([#109](https://github.com/pehbehbeh/fil/issues/109)) ([080ed71](https://github.com/pehbehbeh/fil/commit/080ed716cd3cc2c27963ec1e374e9bef72843231))
* cut 206 downloads to the range and cap error bodies of S3 and Azure Blob ([#143](https://github.com/pehbehbeh/fil/issues/143)) ([e872575](https://github.com/pehbehbeh/fil/commit/e8725751ea0bfd8511b3ca9d19ea8826e87d8053))
* **ecto:** see a ref to the same path on another disk as a change ([#130](https://github.com/pehbehbeh/fil/issues/130)) ([6e9173f](https://github.com/pehbehbeh/fil/commit/6e9173ffc61d4fd118a80f7d062c770acf318d3f))
* end idle cloud download streams after :stream_idle_timeout ([#156](https://github.com/pehbehbeh/fil/issues/156)) ([98728fb](https://github.com/pehbehbeh/fil/commit/98728fb155add82af0a2c7bfcf9077b0d48be7ef))
* find shipped plugins by their callback, whatever name they're attached under ([#144](https://github.com/pehbehbeh/fil/issues/144)) ([0396f51](https://github.com/pehbehbeh/fil/commit/0396f51ed0686510bd7e2fcb629ba40495a2561f))
* keep the content type on a copy across disks ([#153](https://github.com/pehbehbeh/fil/issues/153)) ([5e2d446](https://github.com/pehbehbeh/fil/commit/5e2d4460a8fc02ec2a078dcdf68dbe34968cb2eb))
* keep the file on a move onto its own path from another disk of the same storage ([#98](https://github.com/pehbehbeh/fil/issues/98)) ([569bf0f](https://github.com/pehbehbeh/fil/commit/569bf0f6ddad196e7bc12f3801e6162e92d3ebc2))
* keep the file when a copy or a move between disks with overlapping roots names it twice ([#146](https://github.com/pehbehbeh/fil/issues/146)) ([6964cda](https://github.com/pehbehbeh/fil/commit/6964cda796a2e978f9fbb55c2f900bb24d1caf19)). Adapters outside `Fil` implement the new optional `c:Fil.Adapter.location/2` to get this.
* keep the file when a plugin refuses an empty stream on S3 or Azure Blob ([#102](https://github.com/pehbehbeh/fil/issues/102)) ([b928994](https://github.com/pehbehbeh/fil/commit/b928994a0d9c54e0531987a8d41f4c5fa885a531))
* list only the directory in rm_rf on S3 and Azure Blob ([#128](https://github.com/pehbehbeh/fil/issues/128)) ([8f64178](https://github.com/pehbehbeh/fil/commit/8f64178011eeb2e2db5e7747e480de70ec9b80f1))
* **live_view:** show the size and type messages for Fil.Plugin.Validation's errors ([#132](https://github.com/pehbehbeh/fil/issues/132)) ([8b2c3db](https://github.com/pehbehbeh/fil/commit/8b2c3dbd1a8d63032189031abafc8b5d7b77b19e))
* **local:** accept paths on a disk with the root / ([#114](https://github.com/pehbehbeh/fil/issues/114)) ([099b520](https://github.com/pehbehbeh/fil/commit/099b520881cce840492033c182570119def7945c))
* **local:** keep a file's permissions when a write replaces it ([#133](https://github.com/pehbehbeh/fil/issues/133)) ([ae0ab5c](https://github.com/pehbehbeh/fil/commit/ae0ab5caa68ec398e6fe6aaef227f331336db3ca))
* **local:** replace the destination of a copy instead of writing into it ([#104](https://github.com/pehbehbeh/fil/issues/104)) ([5bf4dc6](https://github.com/pehbehbeh/fil/commit/5bf4dc6701ab386cdc043d44ced6d04ea1415606))
* **local:** report a failed move on the destination when the destination is the problem ([#129](https://github.com/pehbehbeh/fil/issues/129)) ([41c55d6](https://github.com/pehbehbeh/fil/commit/41c55d6cb0f28bed66306db47ef317f94c929778))
* **local:** stay out of symlinked directories in recursive listings and rm_rf counts ([#111](https://github.com/pehbehbeh/fil/issues/111)) ([fe07c77](https://github.com/pehbehbeh/fil/commit/fe07c775b4561a34b12e9ca7fa2c2bfafb588549))
* **local:** treat FIFOs, sockets and devices as missing ([#103](https://github.com/pehbehbeh/fil/issues/103)) ([3612515](https://github.com/pehbehbeh/fil/commit/36125150286a2803a78f94a6f6dddcdf250d1388))
* **plug:** keep query names with brackets as they were signed ([#134](https://github.com/pehbehbeh/fil/issues/134)) ([7fef94f](https://github.com/pehbehbeh/fil/commit/7fef94f15c6e0af3bc24b841299fe424817a8198))
* **plug:** keep signed downloads private to caches when the application set another cache-control ([#148](https://github.com/pehbehbeh/fil/issues/148)) ([d0a8c65](https://github.com/pehbehbeh/fil/commit/d0a8c6514afcf1d2d41c2a316e6ce54a5a1fb041))
* **plug:** match an at: path that needs percent-encoding ([#110](https://github.com/pehbehbeh/fil/issues/110)) ([bd0795c](https://github.com/pehbehbeh/fil/commit/bd0795c7efe19a6edf7bb0b24a5ac9a071bff5bb))
* print a ref's path quoted and escaped when it holds a control character ([#149](https://github.com/pehbehbeh/fil/issues/149)) ([03509d8](https://github.com/pehbehbeh/fil/commit/03509d891c729da868e2b36cb18bc08b09460f1a))
* refuse paths with control characters ([#108](https://github.com/pehbehbeh/fil/issues/108)) ([3a6c2ad](https://github.com/pehbehbeh/fil/commit/3a6c2ad5a5b191ee6ddb6b625a2da8b8d538d3d7))
* refuse storage responses that hide a DTD in UTF-16 ([#106](https://github.com/pehbehbeh/fil/issues/106)) ([c5d63ad](https://github.com/pehbehbeh/fil/commit/c5d63add624c6bd274cdf053acf43997996da38a))
* refuse the disk root as a file, so S3 never deletes or creates the bucket for it ([#141](https://github.com/pehbehbeh/fil/issues/141)) ([bb6605d](https://github.com/pehbehbeh/fil/commit/bb6605dcf71335b5414c85c2fba4ffec5017d37e))
* return Fil.UnavailableError when the connection pool has no free connection ([#155](https://github.com/pehbehbeh/fil/issues/155)) ([5da00a6](https://github.com/pehbehbeh/fil/commit/5da00a69e1df1dfde45fde6663d90de1a4bbcede))
* **s3:** copy and move objects over 5 GiB ([#154](https://github.com/pehbehbeh/fil/issues/154)) ([4862eda](https://github.com/pehbehbeh/fil/commit/4862edac8e85b2277454b3868be8c3add1fd40f5))
* **s3:** list keys URL-encoded, so a key with a control character doesn't break listings ([#135](https://github.com/pehbehbeh/fil/issues/135)) ([5892aff](https://github.com/pehbehbeh/fil/commit/5892aff9dabfd8bc4d4553f18d3102e39a42a277))
* **s3:** report a wrong region only for the errors that mean one ([#138](https://github.com/pehbehbeh/fil/issues/138)) ([311b672](https://github.com/pehbehbeh/fil/commit/311b672629fbc99d00e6ae37251bf4b2bc9b086d))
* **thumbnails:** attach Fil.Plugin.Validation before Fil.Plugin.Thumbnails ([#101](https://github.com/pehbehbeh/fil/issues/101)) ([2450ab1](https://github.com/pehbehbeh/fil/commit/2450ab1052bf1d9d0a431e665c6466991698b025))
* **thumbnails:** refuse content in formats outside :extensions, such as SVG ([#127](https://github.com/pehbehbeh/fil/issues/127)) ([1077dd5](https://github.com/pehbehbeh/fil/commit/1077dd52634f245c01f6d407e66185504bf556b2))
* **validation:** keep JavaScript out of content type wildcards ([#96](https://github.com/pehbehbeh/fil/issues/96)) ([d971368](https://github.com/pehbehbeh/fil/commit/d9713684a82840797ef011ebc348e597782f7542))
* **validation:** refuse a declared content type that lists several types ([#107](https://github.com/pehbehbeh/fil/issues/107)) ([a367ef5](https://github.com/pehbehbeh/fil/commit/a367ef5dbe7412f551c37f0e7ed92df407302efe))
* **zip:** fail a part of an entry whose local header reaches past it ([#97](https://github.com/pehbehbeh/fil/issues/97)) ([1330adf](https://github.com/pehbehbeh/fil/commit/1330adfe4fc61af6c00ad19091ccfc382130358f))
* **zip:** leave out entries with names over 1,024 bytes ([#100](https://github.com/pehbehbeh/fil/issues/100)) ([61d7786](https://github.com/pehbehbeh/fil/commit/61d7786b460cdb84d9b339f4c6aa0598a93f0500))
* **zip:** read archives with an encrypted stored entry ([#112](https://github.com/pehbehbeh/fil/issues/112)) ([fe793b7](https://github.com/pehbehbeh/fil/commit/fe793b74f0e8c6d1dc86c8410ed057c05344edbd))


### Performance Improvements

* list large S3 and Azure directories in linear time ([#105](https://github.com/pehbehbeh/fil/issues/105)) ([b8e1169](https://github.com/pehbehbeh/fil/commit/b8e116987ddce15fae3ba110a170d92505908738))

## [0.4.0](https://github.com/pehbehbeh/fil/compare/v0.3.0...v0.4.0) (2026-11-30)


### ⚠ BREAKING CHANGES

* `c:Fil.Adapter.signed_url/3` and plugins that handle the `:signed_url` operation get `:signed_at` and `:expires_at` (both `DateTime`) in the options instead of `:expires_in`. Adapters sign with those values instead of reading the clock.

### Features

* create Azure containers and S3 buckets for local setups ([#88](https://github.com/pehbehbeh/fil/issues/88)) ([3a6340e](https://github.com/pehbehbeh/fil/commit/3a6340e30e5a79c8574b91b0ce46fbbed1c43ad7))
* let Fil.signed_url/3 take the signing time ([#89](https://github.com/pehbehbeh/fil/issues/89)) ([05dcbc6](https://github.com/pehbehbeh/fil/commit/05dcbc6d5f2507e548e0f43b602b4ed4df2e7171))


### Bug Fixes

* refuse a move off a read-only disk before anything is copied ([#90](https://github.com/pehbehbeh/fil/issues/90)) ([fcf8b50](https://github.com/pehbehbeh/fil/commit/fcf8b502c8926b4ce71abea7f52fdeafc151b5c5))

## [0.3.0](https://github.com/pehbehbeh/fil/compare/v0.2.0...v0.3.0) (2026-11-30)

### Added

- `Fil.Adapter.Zip` reads the files of a zip archive on any disk, read-only. It reads only the parts of the archive it
  needs, with ranged reads, so a file in a large archive on S3 costs a few requests. It reads stored and deflated
  entries and Zip64 archives, checks each whole entry against its CRC-32, never inflates an entry past its declared
  size, and leaves out entries whose names escape the archive's root. Every change returns `Fil.AccessDeniedError` with
  `reason: :read_only`. ([#48](https://github.com/pehbehbeh/fil/pull/48))
- `Fil.Adapter.AzureBlob` stores files in Azure Blob Storage and Azurite, signed with the account key (Shared Key) or
  sent with a SAS token. Streams without a size are uploaded in blocks and committed at the end, `checksum:` is stored
  as blob metadata, and `Fil.signed_url/3` and `Fil.signed_upload/3` return service SAS URLs. A SAS can't bind the
  content type, the size or extra query parameters, so `query:` returns a `Fil.UnsupportedError`, and `Fil.LiveView`
  checks the content type and the size of a direct upload when it's consumed, and `Fil.Plugin.Validation` refuses to
  sign an upload whose size or type its rules need. The Livebook smart cell builds Azure disks too.
  ([#42](https://github.com/pehbehbeh/fil/pull/42))
- `Fil.signed_upload/3` signs a direct upload and returns a map with the method, the URL, the headers and form fields
  the client has to send, and when the URL expires. They come from the disk, so a client passes them on as they are, and
  `Fil.LiveView`'s uploader sends a form when the method is `:post`. Its options are those of an upload URL before
  (`expires_in:`, `content_type:`, `size:`, `if_exists:` and `query:`), and `Fil.disk/1` takes `signed_upload:` with
  defaults for `expires_in:` and `if_exists:`. Adapters sign uploads with the new optional callback
  `c:Fil.Adapter.signed_upload/3` and say with `c:Fil.Adapter.binds_uploads?/1` whether the storage enforces the signed
  size and type, and plugins see uploads as the `:signed_upload` op.
  ([#42](https://github.com/pehbehbeh/fil/pull/42))
- `Fil.Adapter.Null` is a disk that stores nothing: writes succeed and drop the content, and every file is missing.
  It's for dry runs, environments with storage turned off and tests that don't read files back. It reads a stream to
  the end, so a failing stream or a plugin that refuses the content still fails the write.
  ([#46](https://github.com/pehbehbeh/fil/pull/46))
- `Fil.Plugin.ReadOnly` lets reads, listings and URLs pass and refuses every other operation (writes, deletes, copies
  and moves within the disk, signed uploads) with `Fil.AccessDeniedError` and `reason: :read_only`. A copy to another
  disk works. ([#45](https://github.com/pehbehbeh/fil/pull/45))
- `Fil.Backpex.Upload` is a [Backpex](https://backpex.live) upload field for `Fil.Ecto.Ref` and
  `{:array, Fil.Ecto.Ref}` fields. It implements Backpex's upload callbacks itself and gets the disk from the schema,
  so a LiveResource gives it no callbacks. It writes the new files before the save, so a record never points at a
  file that wasn't written, deletes them again when the save fails, deletes the files a successful save drops, and
  refuses a file whose path has an extension that `accept:` or `extensions:` doesn't allow before the record is saved.
  It needs a Backpex version that stores files before the save
  ([naymspace/backpex#2355](https://github.com/naymspace/backpex/pull/2355), in no release yet). Backpex is a new
  optional dependency.
  ([#29](https://github.com/pehbehbeh/fil/pull/29))

### Changed

- `Fil.signed_url/3` signs downloads only, and no longer takes `method:`, `content_type:`, `size:` or `if_exists:`.
  Sign uploads with `Fil.signed_upload/3` instead. The `signed_url:` option of `Fil.disk/1` no longer takes
  `if_exists:`, which moved to `signed_upload:`. `Fil.Plugin.Validation` checks uploads on the `:signed_upload` op.
  ([#42](https://github.com/pehbehbeh/fil/pull/42))
- `Fil.InvalidRequestError` is split by what the caller can do about it. A path the disk can't use (`:ebadpath`,
  `:eisdir`, `:enotdir`, a name that's too long, a symlink loop, S3's `KeyTooLongError`) is the new
  `Fil.InvalidPathError`. Content the disk refuses is a `Fil.InvalidContentError` wherever the refusal comes from:
  content over the storage's size limit, `:too_many_parts`, `Fil.Plugin.Thumbnails` for a file that isn't an image,
  and `Fil.LiveView`'s `:extension`, `:too_large`, `:size` and `:content_type`. S3's `InvalidRequest` and Azure's
  `InvalidHeaderValue`, `InvalidQueryParameterValue` and `OutOfRangeInput` are a `Fil.UnknownError`. `Fil.Plug` keeps
  its statuses, and answers a content error with the body "the content was rejected" wherever it comes from.
  ([#77](https://github.com/pehbehbeh/fil/pull/77))
- `Fil.Adapter.S3` handles a copy or a move onto itself like the other adapters: it leaves the file as it is, and
  returns `Fil.AlreadyExistsError` with `if_exists: :error`, instead of S3's `InvalidRequest`.
  ([#77](https://github.com/pehbehbeh/fil/pull/77))

### Fixed

- `Fil.Plug` serves the right ranges with a plugin that changes the size of reads, once the plugin follows the new rule
  for sizes: `Fil.stat/3` and `Fil.ls/3` report the size of the content as `Fil.read/3` returns it, so such a plugin
  sets `size` in its `:stat` and `:ls` results to the size it delivers, or to `nil` when it can't know it (see
  [Ranges](https://fil.hexdocs.pm/plugins.html#ranges)). A file without a size gets a `200` with the whole file and no
  `accept-ranges`, and `Fil.LiveView` no longer refuses a direct upload without a size as larger than `max_file_size:`.
  ([#75](https://github.com/pehbehbeh/fil/pull/75))

### Security

- `Fil.Plug` and `Fil.Plug.send_file` send `x-content-type-options: nosniff` with every response, and send HTML, XML,
  SVG and JavaScript files, and files without a valid type, as `application/octet-stream` with
  `content-disposition: attachment`, so an uploaded file can't run scripts on your application's domain. With an
  `inline` disposition, such a file keeps its type and gets `content-security-policy: sandbox`, so the browser shows it
  without running its scripts. The new `active_types:` option changes the list (`Fil.Plug.default_active_types/0`
  returns the default), and `active_types: []` sends every file as stored.
  ([#47](https://github.com/pehbehbeh/fil/pull/47))

## [0.2.0](https://github.com/pehbehbeh/fil/compare/v0.1.0...v0.2.0) (2026-10-06)

### Added

- `Fil.Plug.send_file/3` sends a file from a disk as the response of a controller, on every adapter, with the same
  `etag`, `304`, ranges and streaming as the mounted plug, plus `content_type:` and `disposition:`. A missing file
  returns the error before anything is sent, so an `action_fallback` can answer it.
  ([#39](https://github.com/pehbehbeh/fil/pull/39))
- `Fil.disk/1` takes `signed_url:` with default options for `Fil.signed_url/3` on that disk (`expires_in:`,
  `disposition:` and `if_exists:`), so a disk from config can give every signed URL a day and every download the
  `:attachment` disposition. The options of a call replace them, and a default that doesn't fit the method (a
  disposition on an upload) is left out. ([#37](https://github.com/pehbehbeh/fil/pull/37))
- `Fil.ls/3` takes `type: :regular` or `type: :directory` to list only files or only directories. With
  `recursive: true`, `type: :directory` lists every directory of the subtree.
  ([#40](https://github.com/pehbehbeh/fil/pull/40))
- `Fil.wildcard/2,3` lists the paths of a disk that match a pattern, such as `"media/*/{withText,withoutText}"`, with
  `Path.wildcard/2`'s syntax and dotfile rule (`match_dot:`), plus `type:`. No storage matches patterns itself, so
  `Fil` lists one directory level per segment, and the whole subtree once from a `**` on, the same on every adapter.
  ([#40](https://github.com/pehbehbeh/fil/pull/40))
- `Fil.exists?/3` and `Fil.stat/3` take the same `type:` option, and `Fil.regular?/1,2` checks for a file. On S3,
  `Fil.regular?/1` sends one `HEAD` and `Fil.dir?/1` one listing, where a missing path took both before. The listing
  that checks for a directory now asks for two keys instead of reading the whole directory.
  ([#40](https://github.com/pehbehbeh/fil/pull/40))
- `Fil.Plugin.Validation` refuses writes by size (`max_size:`, `min_size:`), by content type (`content_types:`, checked
  against the content's magic bytes, so a GIF named `.png` or HTML in a `.txt` fails, and `image/*` doesn't take SVG)
  and by extension, plus a `check:` of your own. A refused write returns `Fil.InvalidContentError` and writes nothing,
  and a stream fails as soon as it breaks a rule. Upload URLs are checked when they're signed, and a presigned S3 upload
  that would skip a content check is refused unless `presigned_uploads: :check_declared` trusts its signed content type.
  ([#36](https://github.com/pehbehbeh/fil/pull/36))
- `Fil.Op.scan_content/4` and `Fil.Op.scan_result/4` let a plugin read the content of a write or a read as it passes,
  without changing it. A stream keeps its chunks and its `:size`, so S3 still sends it in one request. A plugin refuses
  content by raising the new `Fil.InvalidContentError` from a scan: the write returns the error and writes nothing, on
  every adapter, also when the scan raises after the last chunk. `Fil.Plug` answers an upload refused this way with a
  `413` (too large), a `415` (content type or extension) or a `422`. ([#33](https://github.com/pehbehbeh/fil/pull/33))
- `Fil.read/3` and `Fil.stream/3` take `offset:` and `length:` to read part of a file, on every adapter: S3 sends a
  `Range` header, the local disk reads from the offset, and the memory disk returns a sub-binary. Plugins that
  transform reads get the whole file and `Fil` cuts the part from their result, so offsets count bytes of the content
  as you get it. ([#35](https://github.com/pehbehbeh/fil/pull/35))
- `Fil.Plug` sends `etag`, `last-modified` and `accept-ranges: bytes`, answers `if-none-match` and `if-modified-since`
  with a `304`, and a `GET` with one byte range with a `206` (`416` for a range outside the file, `if-range`
  honoured). Several ranges get the whole file. Signed URLs work with ranges too, so browsers can seek in videos
  served from a local disk. ([#35](https://github.com/pehbehbeh/fil/pull/35))
- A tour of the API as a [Livebook](https://livebook.dev) notebook, under Guides in the docs and linked from the README
  with a "Run in Livebook" badge. ([#34](https://github.com/pehbehbeh/fil/pull/34))
- `Fil.LiveView.external/2` lets the browser upload files straight to a disk, on every adapter: S3 with a presigned PUT,
  local and memory disks through `Fil.Plug`. The consume functions then check each file instead of writing it, and
  refuse one that's older than its upload URL or larger than `max_file_size`. The browser side is one import in
  `app.js`, `import {uploaders} from "phoenix-colocated/fil"`. ([#26](https://github.com/pehbehbeh/fil/pull/26))
- `Fil.signed_url/3` takes `content_type:`, `size:` and `if_exists: :error` for `method: :put`, and the upload has to
  match them, on S3 and through `Fil.Plug`: another `content-type` or `content-length` is a `403`, and with
  `if_exists: :error` the URL writes the file once and can't replace it.
  ([#26](https://github.com/pehbehbeh/fil/pull/26))
- `Fil.LiveView.upload_field/1` is an upload field for LiveView forms, with drag and drop, previews, progress, cancel
  buttons, and remove buttons for the files the record already has. It's styled with daisyUI like the components
  Phoenix 1.8 generates, and a class attribute per part replaces the defaults. `Fil.LiveView.cancel_upload/2` handles
  its cancel buttons, and `Fil.LiveView.upload_error/2` turns LiveView's and Fil's upload errors into
  `{msgid, bindings}` for the app's `translate_error/1`. The [Phoenix guide](https://fil.hexdocs.pm/phoenix.html)
  shows a complete form. ([#27](https://github.com/pehbehbeh/fil/pull/27))
- `Fil.Ecto.Ref` stores refs in Ecto schemas: the column holds the path, and loading returns a `Fil.Ref` on the disk
  the field names. `{:array, Fil.Ecto.Ref}` holds several files in order, and `Fil.Ecto.Ref.removed/2` returns the refs
  a changeset drops, to delete after the commit. A ref fits a field when `Fil.Disk.same_storage?/2` finds its disk on
  the same storage: the same adapter and the same address, which adapters return from the new optional callback
  `c:Fil.Adapter.address/1` (the root on a local disk, the endpoint, region, bucket and prefix on S3), so plugins and
  rotated credentials don't count. Ecto is a new optional dependency. ([#25](https://github.com/pehbehbeh/fil/pull/25))
- `Fil.LiveView` stores LiveView uploads on a disk: `consume_uploaded_entries/4` streams each file into `Fil.write/4` at
  a path you choose, and never replaces a file unless you pass `if_exists: :overwrite`. If a write fails, it deletes the
  files it wrote and keeps the entries, so the form can be submitted again. It needs Phoenix LiveView 1.2, an optional
  dependency. The [Phoenix guide](https://fil.hexdocs.pm/phoenix.html) walks through a form.
  ([#23](https://github.com/pehbehbeh/fil/pull/23))
- `Fil.Disk.resolve/1` returns the disk for a disk, a 0-arity function or an MFA. `Fil.Plug`'s `disk:` goes through it
  and raises an `ArgumentError` when its function returns something other than a disk. It takes a function only as a
  capture such as `&MyApp.Storage.uploads/0`, because plug options can't hold an anonymous function.
  ([#22](https://github.com/pehbehbeh/fil/pull/22))
- `Fil.tmp/0,1` creates a temporary directory and returns a ref to it, or to a file in it, on a local disk, so the
  whole API works on it. The directory belongs to the calling process and is removed when that process exits, also
  when it's killed. `Fil.Tmp.path/1` returns the path for tools that need one, `Fil.Tmp.give_away/2` hands the
  directory to another process, and `Fil.Tmp.cleanup/1` removes it earlier.
  ([#18](https://github.com/pehbehbeh/fil/pull/18))
- A Fil disk smart cell for Livebook, which generates the `Fil.disk/1` call for a Local, S3 or Memory disk, with the S3
  credentials from Livebook secrets. It's there when Kino is installed.
  ([#21](https://github.com/pehbehbeh/fil/pull/21))
- `Fil.Kino.upload/3` is a file field for Livebook that writes each upload to a directory of a disk, streamed from the
  file Livebook keeps. `writable: true` on `Fil.Kino.browser/3` adds it below the browser, together with a delete
  button for each file. ([#20](https://github.com/pehbehbeh/fil/pull/20))
- `Fil.Kino.browser/3` browses a disk in Livebook: one directory at a time, with a preview of images and text and a
  download button. Kino is a new optional dependency. ([#19](https://github.com/pehbehbeh/fil/pull/19))
- `Fil.Plugin.Thumbnails` writes smaller copies of images when they're written, sized per variant, and deletes, copies
  and renames them with the image. They go under `thumbnails/`, or wherever a `:variant_path` function puts them, such
  as next to the image. `generate/1` makes them later, with `mode: :manual` or for images stored before. It needs the
  optional Vix dependency.
  ([#14](https://github.com/pehbehbeh/fil/pull/14))
- Telemetry events for every operation on every disk, `[:fil, :op, :start]`, `[:fil, :op, :stop]` and
  `[:fil, :op, :exception]`, with the operation, the disk, the path, the error and the bytes read or written. Each read
  of a stream from `Fil.stream/3` is a `[:fil, :stream, ...]` span of its own, with the bytes read. See
  `Fil.Telemetry`.
  ([#12](https://github.com/pehbehbeh/fil/pull/12))
- `Fil.Telemetry.attach_default_logger/1` logs every operation and every read of a stream, with its duration.
  ([#12](https://github.com/pehbehbeh/fil/pull/12))
- S3 uploads a stream without a size, a stream with `checksum:`, and content over 5 GiB in parts (a multipart upload),
  with one part in memory at a time: 8 MiB by default, set with the new `:part_size` option. A stream that fits in one
  part is still one PutObject. A part that fails because the storage is unavailable is sent once more, a second later.
  A failed upload is aborted, and so is the upload of a process that's killed. A `:crc32` checksum covers the whole
  file, however it's uploaded. A `:sha256` or `:sha1` checksum of an upload in parts covers each part, and S3 stores a
  checksum of those: `Fil.stat/3` returns `nil` for it, and `verify_checksum: true` checks the content against it.
  ([#11](https://github.com/pehbehbeh/fil/pull/11))
- `Fil.stream/1,2,3` and `Fil.stream!/1,2,3` return a file's content as a stream of binaries, on every disk. They
  check the file right away and read it when the stream is enumerated.
  ([#10](https://github.com/pehbehbeh/fil/pull/10))
- `Fil.write/4` takes a stream as well as iodata, and `{:file, path}` for a local file, such as the `path` of a
  `Plug.Upload`. A stream that raises writes nothing. S3 sends a stream of known size as it's read, in one request, and
  uploads any other in parts. `Fil` finds the size of a local file, of a `File.Stream` of bytes and of a stream from
  `Fil.stream/3` itself, and the new `size:` option gives it for other streams. `size: :unknown` turns finding it off,
  for a file that grows while it's written (a log) or whose stat size may be wrong (`/sys`, network and FUSE file
  systems).
  ([#10](https://github.com/pehbehbeh/fil/pull/10), [#15](https://github.com/pehbehbeh/fil/pull/15),
  [#38](https://github.com/pehbehbeh/fil/pull/38))
- `Fil.Op.update_content/2` and `Fil.Op.update_result/2` take a `stream:` function, which transforms a stream lazily,
  chunk by chunk or with state across chunks. `op.streaming` marks a read from `Fil.stream/3`. A read transform that
  raises one of `Fil`'s errors turns the read into that error. The plugins guide describes what a plugin can rely on.
  ([#10](https://github.com/pehbehbeh/fil/pull/10))
- `Fil.ConflictError`: the file changed while the operation used it, so reading it again and retrying can help. A write
  of a stream whose size `Fil` found, and a copy across disks, return it when the file changes size meanwhile, and
  write nothing. S3 returns it when something else aborted an upload in parts. `Fil.Plug` answers it with a `409`.
  ([#10](https://github.com/pehbehbeh/fil/pull/10), [#11](https://github.com/pehbehbeh/fil/pull/11),
  [#15](https://github.com/pehbehbeh/fil/pull/15))
- `stream/3` is an optional adapter callback. Adapters without it stream the result of `read/3` as one chunk.
  ([#10](https://github.com/pehbehbeh/fil/pull/10))
- `disposition:` on `Fil.signed_url/3` sets the `content-disposition` of the download (`:inline`, `:attachment` or
  `{:attachment, filename}`), on S3 as `response-content-disposition` and on Local and Memory through `Fil.Plug`.
  ([#1](https://github.com/pehbehbeh/fil/pull/1))
- `:public_endpoint` on `Fil.Adapter.S3` builds public and signed URLs for a host other than the one the disk sends its
  requests to, such as `localhost` for a container the application reaches by its service name.
  ([#1](https://github.com/pehbehbeh/fil/pull/1))
- `query:` on `Fil.signed_url/3` signs extra query parameters into the URL, e.g. for a page that reads them.
  ([#1](https://github.com/pehbehbeh/fil/pull/1))

### Changed

- A recursive `c:Fil.Adapter.ls/3` returns the directories of the subtree too, at least every directory that holds a
  file, and `Fil` leaves them out unless the caller asks with `type: :directory`. Adapters of your own need to list
  them, or `type: :directory` and `Fil.wildcard/3` patterns that match directories find nothing below the first level.
  ([#40](https://github.com/pehbehbeh/fil/pull/40))
- `Fil.LiveView` needs Phoenix 1.8: the optional dependency is `{:phoenix, "~> 1.8", optional: true}` now, so an app
  with an older Phoenix can't resolve `fil` at all. The uploader for direct uploads is LiveView colocated JS, and
  LiveView 1.2 raises at compile time when a component with colocated JS compiles below Phoenix 1.8.
  ([#26](https://github.com/pehbehbeh/fil/pull/26))
- `content_type`, `size` and `if_exists` are reserved names in the `query:` option of `Fil.signed_url/3`, which raises
  for them like for `expires` or `disposition`.
  ([#26](https://github.com/pehbehbeh/fil/pull/26))
- S3's `InvalidRequest` error code is a `Fil.InvalidRequestError` instead of a `Fil.UnknownError`. S3 sends it for a
  copy or a move of an object onto itself, for example. `Fil.Plug` still answers it with a `500` and logs it, because S3
  sends it for problems with the request or the bucket's configuration as well.
  ([#16](https://github.com/pehbehbeh/fil/pull/16))
- `Fil.Plug` answers an upload that the disk refuses for its content, a `Fil.InvalidRequestError` that isn't about the
  path, with a `422` instead of a `404`.
  ([#14](https://github.com/pehbehbeh/fil/pull/14))
- `Fil.write/4` raises `ArgumentError` for a list that isn't iodata, such as `[70_000]`, before any plugin sees it.
  Before, a plugin that replaced the content or answered the call itself hid it.
  ([#12](https://github.com/pehbehbeh/fil/pull/12))
- `Fil.Op.update_content/2` and `update_result/2` take `iodata:` instead of `binary:`, which now raises
  `ArgumentError` like any unknown transform. The function gets the same argument as before.
  ([#10](https://github.com/pehbehbeh/fil/pull/10))
- `Fil.Plug` streams uploads into `Fil.write/4`, with the `content-length` as `size:`, and sends downloads as a chunked
  response, so neither has to fit in memory.
  ([#10](https://github.com/pehbehbeh/fil/pull/10))
- A copy or a move across disks streams the file instead of reading it into memory, with the source's size, so S3
  sends it in one request as it's read (in parts when a plugin on the source changes the content).
  ([#10](https://github.com/pehbehbeh/fil/pull/10))
- `if_exists: :error` on a local disk writes to a temporary file and hard-links it into place, so a failed write no
  longer leaves a partial file behind.
  ([#10](https://github.com/pehbehbeh/fil/pull/10))
- Local writes name their temporary file `.fil-` and a short suffix, which listings skip, so a name near the
  filesystem's limit works. A failed write also removes the directories it created. When the writing process is killed,
  its `.fil-` file and those directories are removed as well, as far as possible.
  ([#10](https://github.com/pehbehbeh/fil/pull/10), [#17](https://github.com/pehbehbeh/fil/pull/17))
- `Fil.Plug` refuses a signed URL with a query parameter that wasn't signed, as S3 does. URLs signed by 0.1 still work.
  ([#1](https://github.com/pehbehbeh/fil/pull/1))

### Removed

- Elixir 1.16 and 1.17 are no longer supported; Fil needs Elixir 1.18 or later.
  ([#15](https://github.com/pehbehbeh/fil/pull/15))
- OTP 26 and older are no longer supported; Fil needs OTP 27 or later, and supports the last three OTP releases.
  ([#24](https://github.com/pehbehbeh/fil/pull/24))
- `chunk:` in `Fil.Op.update_content/2` and `update_result/2`: use `stream:` with `Stream.map/2`.
  ([#10](https://github.com/pehbehbeh/fil/pull/10))

### Fixed

- A recursive `Fil.ls/3` on S3 no longer returns directory markers (the empty objects whose key ends in `/` that
  consoles create for a folder) as files. ([#40](https://github.com/pehbehbeh/fil/pull/40))
- `Fil.Plug` answers `403` instead of `500` for signed URLs whose query parameters aren't plain strings.
  ([#1](https://github.com/pehbehbeh/fil/pull/1))
- `Fil.cp/3` and `Fil.rename/3` with `if_exists: :error` replaced an existing file within one disk, and refused only
  across disks. They now return `Fil.AlreadyExistsError` on every adapter and leave both files as they were. The check
  is atomic: a hard link on local disk, `:ets.insert_new/2` in memory, and `If-None-Match: *` on the CopyObject on S3.
  On local disk and in memory, a write that replaces the source during such a move stays, and the move fails with a
  `Fil.ConflictError`. A move without `if_exists: :error` in memory keeps that write too, like one on local disk.
  ([#16](https://github.com/pehbehbeh/fil/pull/16))
- A copy or a move on local disk that failed left behind the directories it created for the destination. It removes
  them now, like a write.
  ([#16](https://github.com/pehbehbeh/fil/pull/16))

## [0.1.0](https://github.com/pehbehbeh/fil/releases/tag/v0.1.0) (2026-09-27)

### Added

- First release.
