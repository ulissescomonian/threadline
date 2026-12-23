# CZstd

Decoder of [Zstandard](https://github.com/meta/zstd) 1.6.0, used to read session
files that Codex compacted. `lib/` holds unmodified copies of `lib/zstd.h`,
`lib/zstd_errors.h`, `lib/common`, and the C sources of `lib/decompress` from
`zstd-1.6.0.tar.gz`
(SHA-256 `2ba599ae2a257976278e7e71e998433a387bfd18aa7b78678229fd5d84f5e9b8`).

Zstandard is used under the BSD license in [LICENSE](LICENSE). To update it,
replace the same files and adjust the version and checksum above.
