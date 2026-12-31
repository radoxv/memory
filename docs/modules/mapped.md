# Module `memory.mapped` (P2 — Layer 1)

- **Import:** `import memory.mapped`
- **Directory:** `mapped/` (`module mapped`)
- **Runtime imports:** `memory`, `base.errors`, `base.resources`, `os` (vlib).
- **Canonical owner of:** `Access`, `FallbackMode`, `OpenOptions`, `Mapping`, `PageView`, `page_size`.

Provides cross-platform (Linux, macOS, Windows) file-backed memory mappings with explicit access modes, explicit portable fallback policy, range-checked `View[u8]` / `MutView[u8]` and page-granularity `PageView`, concurrent truncation detection (`verify_file_size`), explicit `flush()` / `flush_range()`, and 0-leak teardown under both default GC and `-gc none`.

## Error Codes (`10400..10499`)

| Constant | Code | Category | Meaning |
|---|---|---|---|
| `err_invalid_options` | `10401` | `.invalid_input` | `.unset` `Access` or `FallbackMode`, empty path, `byte_len == 0` on `create`, or non-`.read_write` on `create` |
| `err_not_found` | `10402` | `.not_found` | Backing file does not exist |
| `err_empty_file` | `10403` | `.invalid_input` | Backing file has 0 bytes (cannot be mapped) |
| `err_out_of_bounds` | `10404` | `.invalid_input` | Byte range `[offset, offset + byte_len)` or `page_index` out of bounds |
| `err_read_only` | `10405` | `.conflict` | `mut_view`, `flush`, or `flush_range` attempted on `.read_only` mapping (or `flush` on `.copy_on_write`) |
| `err_closed` | `10406` | `.closed` | Operation attempted after `close()` / unmap |
| `err_uninitialized` | `10407` | `.invalid_input` | Operation on zero-value `Mapping{}` or `PageView{}` |
| `err_io_failed` | `10408` | `.unavailable` | OS open, `fstat`/`GetFileSizeEx`, `ftruncate`, read/write, or `msync`/`FlushViewOfFile` failed |
| `err_mmap_failed` | `10409` | `.unavailable` | OS `mmap`/`MapViewOfFile` failed under `.fail_closed` |
| `err_unsupported` | `10410` | `.unsupported` | Requested mode unsupported on target OS under `.fail_closed` |
| `err_overflow` | `10411` | `.invalid_input` | Size/offset overflow or length exceeding V representable limit |
| `err_truncated` | `10412` | `.corrupt` | `verify_file_size()` detected backing file shrunk below mapped length |
| `err_budget_exceeded` | `10413` | `.limit_exceeded` | Optional `base.resources.Budget` denied reservation |

## Public Types & Operations

### Enums, Options & OS Query
- `Access { unset, read_only, read_write, copy_on_write }` — zero value `.unset` fails closed.
- `FallbackMode { unset, fail_closed, portable_copy }` — zero value `.unset` fails closed.
  - `.fail_closed`: requires real OS mapping (`mmap`/`MapViewOfFile`).
  - `.portable_copy`: in `open_with_options`, OS mmap is attempted first and portable copy is used only if OS mmap fails; `open_portable` selects the portable-copy backend directly (`is_os_mapped() == false`). Portable-copy mode retains the open fd/handle for positioned write-back on `flush()` / `flush_range()` (never reopens path); **closing a portable-copy mapping without calling `flush()` discards unflushed writes** (unlike OS mmap which shares the OS page cache).
- `OpenOptions { access Access, fallback FallbackMode }`.
- `pub fn page_size() u64` — queries OS page granularity (`sysconf(_SC_PAGESIZE)` on POSIX, `GetSystemInfo` on Windows).

### `Mapping` (Single-Owner Mapped File)
On POSIX, all open and create operations (including windows and portable copies) reject a symbolic link in the final path component with `err_io_failed`. The OS checks this during `open`, before truncation. Parent directories may still be symlinks.

- `open(path string, access Access) !Mapping` — concise default path using `.fail_closed` (fails if `access == .unset`).
- `open_with_options(path string, opts OpenOptions) !Mapping`
- `open_with_budget(path string, opts OpenOptions, mut budget resources.Budget) !Mapping`
- `open_portable(path string, access Access) !Mapping` — directly selects `.portable_copy` backend (`is_os_mapped() == false`).
- `create(path string, byte_len u64, opts OpenOptions) !Mapping` — creates/truncates file to `byte_len > 0` zero-filled bytes and maps with `opts.access == .read_write`. Note: creates/truncates before mapping (not transactional rename); on post-create map failure the file on disk may already exist at `byte_len`.
- `create_with_budget(path string, byte_len u64, opts OpenOptions, mut budget resources.Budget) !Mapping`
- Queries: `len() u64`, `access() Access`, `is_open() bool`, `is_os_mapped() bool`, `page_size() u64`, `page_count() u64` (overflow-proof quotient-plus-remainder).
- Views & data access:
  - `view(offset u64, byte_len u64) !memory.View[u8]` — range-checked non-owning read-only view (invalidated on `close()`).
  - `mut_view(offset u64, byte_len u64) !memory.MutView[u8]` — range-checked mutable view (allowed on `.read_write` and `.copy_on_write`, rejected with `err_read_only` on `.read_only`).
  - `page_view(page_index u64) !PageView` — non-owning read-only view of page `page_index` (`[page_index * pg, min((page_index+1)*pg, len))`).
  - `copy_into(offset u64, mut dst []u8) !int` — bounds-checked copy into caller buffer.
- Integrity & flushing:
  - `verify_file_size() !u64` — point-in-time check of live backing file size via retained fd/handle; returns `err_truncated` if the size is below `file_offset() + len()`. Does not prevent subsequent external truncation or POSIX `SIGBUS`. (On Windows, OS-mapped files refuse concurrent external truncation with `ERROR_USER_MAPPED_FILE`; `.portable_copy` allows portable truncation verification across all 3 OSes.)
  - `flush() !`, `flush_range(offset u64, byte_len u64) !` — flushes dirty pages via page-aligned `msync(MS_SYNC)` / `FlushViewOfFile`+`FlushFileBuffers` (or positioned write-back on retained handle in `.portable_copy`). Rejects `.read_only` and `.copy_on_write` with `err_read_only`. **Explicitly does not guarantee atomic crash-safe transaction commit.**
  - `@[unsafe] raw_addr() voidptr` — base mapped address while open (returns `nil` when closed; consumed by `memory.virtual.advise_mapping`).
- Teardown:
  - `close()` / `destroy()` — strictly idempotent; unmaps OS mapping (or frees portable buffer), closes retained fd/handle, releases optional `Budget` lease, zeroes fields.

### `PageView` (Non-Owning Read-Only Page View)
- No `destroy()` method; invalidated immediately when the owning `Mapping` closes.
- Methods: `page_index() u64`, `file_offset() u64`, `len() int`, `is_valid() bool`, `at(index int) !u8`, `as_view() !memory.View[u8]`, `copy_into(mut dst []u8) !int`.
