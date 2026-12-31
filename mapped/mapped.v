// Module mapped provides cross-platform file-backed memory mappings with explicit access
// modes, explicit portable fallback policy, range-checked views, page views, concurrent
// truncation verification, and explicit flushing distinguished from durable commit.
module mapped

import memory
import os
import base.errors
import base.resources

$if !windows {
	#include <sys/mman.h>
	#include <unistd.h>
	#include <fcntl.h>
	#include <errno.h>

	fn C.pread(fd i32, buf voidptr, count uint, offset i64) C.ptrdiff_t
	fn C.pwrite(fd i32, buf voidptr, count uint, offset i64) C.ptrdiff_t
	fn C.fsync(fd i32) i32
} $else {
	@[typedef]
	struct C.LARGE_INTEGER {
	mut:
		QuadPart i64
	}

	fn C.GetFileSizeEx(hFile voidptr, lpFileSize &C.LARGE_INTEGER) bool
	fn C.SetFilePointerEx(hFile voidptr, liDistanceToMove C.LARGE_INTEGER, lpNewFilePointer &C.LARGE_INTEGER, dwMoveMethod u32) bool
	fn C.SetEndOfFile(hFile voidptr) bool

	const win_generic_read = u32(0x80000000)
	const win_generic_write = u32(0x40000000)
	const win_file_share_read = u32(0x00000001)
	const win_file_share_write = u32(0x00000002)
	const win_open_existing = u32(3)
	const win_create_always = u32(2)
	const win_file_attribute_normal = u32(0x80)
	const win_page_readonly = u32(0x02)
	const win_page_readwrite = u32(0x04)
	const win_page_writecopy = u32(0x08)
	const win_file_map_read = u32(0x0004)
	const win_file_map_write = u32(0x0002)
	const win_file_map_copy = u32(0x0001)
	const win_file_begin = u32(0)
	const win_error_file_not_found = u32(2)
	const win_error_path_not_found = u32(3)
}

const max_io_chunk = u64(0x4000_0000)

// Local stable error codes for module mapped (10400..10499).
pub const err_invalid_options = 10401
pub const err_not_found = 10402
pub const err_empty_file = 10403
pub const err_out_of_bounds = 10404
pub const err_read_only = 10405
pub const err_closed = 10406
pub const err_uninitialized = 10407
pub const err_io_failed = 10408
pub const err_mmap_failed = 10409
pub const err_unsupported = 10410
pub const err_overflow = 10411
pub const err_truncated = 10412
pub const err_budget_exceeded = 10413

// Access selects the mapping protection mode. Zero value .unset fails closed.
pub enum Access {
	unset
	read_only
	read_write
	copy_on_write
}

// FallbackMode chooses whether OS mmap failure fails closed or falls back to a page-aligned copy.
// Zero value .unset fails closed.
pub enum FallbackMode {
	unset
	fail_closed
	portable_copy
}

// OpenOptions configures access mode and portable fallback behavior (no hidden defaults).
pub struct OpenOptions {
pub:
	access   Access
	fallback FallbackMode
}

// validate verifies both access and fallback are explicitly set.
pub fn (o OpenOptions) validate() ! {
	if o.access == .unset || o.fallback == .unset {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid mapping options')
	}
}

// WindowOptions configures a page-aligned file mapping window at a 64-bit file offset.
// All fields must be explicitly set (fail-closed on .unset, zero byte_len, unaligned offset,
// or 64-bit offset/length overflow).
pub struct WindowOptions {
pub:
	access   Access
	fallback FallbackMode
	offset   u64
	byte_len u64
}

// validate verifies access, fallback, non-zero byte_len, 64-bit offset bounds, and OS
// mapping granularity alignment.
pub fn (o WindowOptions) validate() ! {
	if o.access == .unset || o.fallback == .unset || o.byte_len == 0 {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid window mapping options')
	}
	if o.offset > u64(max_i64) || o.byte_len > u64(max_i64) - o.offset {
		return errors.new_literal(err_overflow, .invalid_input, 'window offset or length overflows 64-bit file range')
	}
	if o.byte_len > u64(max_u32) {
		return errors.new_literal(err_overflow, .invalid_input, 'window length exceeds OS map length bound')
	}
	$if !windows {
		if u64(C.ptrdiff_t(o.offset)) != o.offset {
			return errors.new_literal(err_overflow, .invalid_input, 'window offset exceeds platform mmap offset range')
		}
	}
	gran := allocation_granularity()
	if gran == 0 || o.offset % gran != 0 {
		return errors.new_literal(err_invalid_options, .invalid_input, 'window offset must be aligned to allocation granularity')
	}
}

// AlignedWindow holds the OS-aligned mapping base offset, expanded mapping byte length,
// and relative byte offset of the caller's requested span inside the window.
pub struct AlignedWindow {
pub:
	offset       u64
	byte_len     u64
	inner_offset u64
}

// align_window aligns an arbitrary non-empty [offset, offset + byte_len) file span down to
// allocation_granularity(), failing closed on zero length or 64-bit overflow.
pub fn align_window(offset u64, byte_len u64) !AlignedWindow {
	if byte_len == 0 {
		return errors.new_literal(err_invalid_options, .invalid_input, 'window byte_len must be positive')
	}
	if offset > u64(max_i64) || byte_len > u64(max_i64) - offset {
		return errors.new_literal(err_overflow, .invalid_input, 'window span overflows 64-bit file range')
	}
	gran := allocation_granularity()
	rem := offset % gran
	aligned_off := offset - rem
	if byte_len > u64(max_i64) - rem {
		return errors.new_literal(err_overflow, .invalid_input, 'aligned window length overflows 64-bit file range')
	}
	return AlignedWindow{
		offset:       aligned_off
		byte_len:     byte_len + rem
		inner_offset: rem
	}
}

// page_size returns the OS memory page granularity in bytes.
pub fn page_size() u64 {
	_ = os.max_path_len
	$if windows {
		mut si := C.SYSTEM_INFO{}
		C.GetSystemInfo(&si)
		if si.dwPageSize > 0 {
			return u64(si.dwPageSize)
		}
		return 4096
	} $else {
		pg := unsafe { C.sysconf(C._SC_PAGESIZE) }
		if pg > 0 {
			return u64(pg)
		}
		return 4096
	}
}

// allocation_granularity returns the OS mapping offset alignment granularity in bytes
// (page_size() on POSIX, dwAllocationGranularity on Windows).
pub fn allocation_granularity() u64 {
	$if windows {
		mut si := C.SYSTEM_INFO{}
		C.GetSystemInfo(&si)
		if si.dwAllocationGranularity > 0 {
			return u64(si.dwAllocationGranularity)
		}
		return 65536
	} $else {
		return page_size()
	}
}

// Mapping is a single-owner file-backed memory mapping (OS mmap or explicit portable copy).
// Zero value Mapping{} is invalid/closed.
// All derived View[u8], MutView[u8], and PageView handles are invalidated immediately on close().
// Portable-copy mode retains the open fd/handle for positioned write-back on flush() (never reopens path);
// closing a portable-copy mapping without flush() discards unflushed in-memory writes.
// Call close() or destroy() idempotently under -gc none.
pub struct Mapping {
mut:
	addr             voidptr = unsafe { nil }
	file_off         u64
	byte_len         u64
	pg_size          u64
	mode             Access
	os_mapped        bool
	fd               i32     = -1
	win_mapping      voidptr = unsafe { nil }
	win_file         voidptr = unsafe { nil }
	portable_buf     memory.AlignedBuffer[u8]
	has_budget_lease bool
	budget_lease     resources.Lease
	open             bool
}

// PageView is a non-owning read-only view of one OS page inside a Mapping.
// Zero value PageView{} is invalid; has no destroy() method; invalidated on Mapping.close().
pub struct PageView {
	view     memory.View[u8]
	pg_index u64
	offset   u64
	valid    bool
}

fn map_budget_error(err IError) IError {
	if err.code() == resources.err_limit_exceeded {
		errors.destroy_error(err)
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'mapping budget exceeded')
	}
	return err
}

fn compute_effective_align(pg_size u64, offset u64) u64 {
	mut eff := if pg_size > memory.max_alignment { memory.max_alignment } else { pg_size }
	if !memory.is_power_of_two(eff) {
		eff = 4096
	}
	if offset == 0 {
		return eff
	}
	lowbit := offset & (~offset + 1)
	if lowbit < eff {
		eff = lowbit
	}
	return if eff > 0 { eff } else { u64(1) }
}

fn has_interior_nul(path string) bool {
	for i := 0; i < path.len; i++ {
		if path[i] == 0 {
			return true
		}
	}
	return false
}

$if !windows {
	fn open_cpath_nix(path string, open_flags i32, mode i32) i32 {
		if path.len >= 4096 {
			C.errno = C.ENAMETOOLONG
			return -1
		}
		mut stack_buf := [4096]u8{}
		if path != '' {
			unsafe { vmemcpy(voidptr(&stack_buf[0]), path.str, path.len) }
		}
		stack_buf[path.len] = 0
		return C.open(&char(&stack_buf[0]), open_flags | C.O_CLOEXEC | C.O_NOFOLLOW, mode)
	}

	fn open_fd_nix(path string, open_flags i32) !i32 {
		fd := open_cpath_nix(path, open_flags, 0o644)
		if fd < 0 {
			if C.errno == C.ENOENT {
				return errors.new_literal(err_not_found, .not_found, 'mapping file not found')
			}
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open mapping file')
		}
		return fd
	}

	fn stat_fd_file_size_nix(fd i32) !u64 {
		mut st := unsafe { &C.stat(vcalloc(int(sizeof(C.stat)))) }
		if st == unsafe { nil } {
			return errors.new_literal(err_io_failed, .unavailable, 'stat allocation failed')
		}
		if C.fstat(fd, st) != 0 {
			unsafe { free(voidptr(st)) }
			return errors.new_literal(err_io_failed, .unavailable, 'fstat failed on mapping file')
		}
		sz := st.st_size
		unsafe { free(voidptr(st)) }
		if sz <= 0 {
			return errors.new_literal(err_empty_file, .invalid_input, 'cannot map empty file')
		}
		return u64(sz)
	}

	fn stat_fd_size_nix(fd i32) !u64 {
		byte_len := stat_fd_file_size_nix(fd)!
		if byte_len > u64(max_int) {
			return errors.new_literal(err_overflow, .invalid_input, 'mapping size exceeds max_int')
		}
		return byte_len
	}

	fn load_portable_from_fd(fd i32, file_off u64, byte_len u64, pg u64, access Access) !Mapping {
		if byte_len > u64(max_int) {
			return errors.new_literal(err_overflow, .invalid_input, 'portable mapping size exceeds max_int')
		}
		mut pbuf := unsafe { &memory.AlignedBuffer[u8](vcalloc(int(sizeof(memory.AlignedBuffer[u8])))) }
		if pbuf == unsafe { nil } {
			return errors.new_literal(err_io_failed, .unavailable, 'portable buffer struct allocation failed')
		}
		unsafe {
			*pbuf = memory.aligned[u8](int(byte_len), pg) or {
				free(voidptr(pbuf))
				return err
			}
		}
		buf_addr := pbuf.address() or {
			pbuf.destroy()
			unsafe { free(voidptr(pbuf)) }
			return err
		}
		mut total_read := u64(0)
		for total_read < byte_len {
			rem := byte_len - total_read
			chunk := if rem > max_io_chunk { max_io_chunk } else { rem }
			dst := unsafe { voidptr(&u8(voidptr(buf_addr)) + total_read) }
			n := C.pread(fd, dst, uint(chunk), i64(file_off + total_read))
			if n < 0 {
				if C.errno == C.EINTR {
					continue
				}
				pbuf.destroy()
				unsafe { free(voidptr(pbuf)) }
				return errors.new_literal(err_io_failed, .unavailable, 'pread failed during portable load')
			}
			if n == 0 {
				pbuf.destroy()
				unsafe { free(voidptr(pbuf)) }
				return errors.new_literal(err_truncated, .corrupt, 'unexpected EOF during portable load')
			}
			total_read += u64(n)
		}
		copied_buf := *pbuf
		unsafe { free(voidptr(pbuf)) }
		return Mapping{
			addr:         voidptr(buf_addr)
			file_off:     file_off
			byte_len:     byte_len
			pg_size:      pg
			mode:         access
			os_mapped:    false
			fd:           fd
			portable_buf: copied_buf
			open:         true
		}
	}
} $else {
	fn open_handle_win(path string, desired_access u32, creation u32) !voidptr {
		wide := path.to_wide()
		h_file := C.CreateFileW(wide, desired_access, win_file_share_read | win_file_share_write,
			unsafe { nil }, creation, win_file_attribute_normal, unsafe { nil })
		gle := if h_file == voidptr(-1) { C.GetLastError() } else { u32(0) }
		unsafe { free(wide) }
		if h_file == voidptr(-1) {
			if gle == win_error_file_not_found || gle == win_error_path_not_found {
				return errors.new_literal(err_not_found, .not_found, 'mapping file not found')
			}
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open mapping file')
		}
		return h_file
	}

	fn stat_handle_file_size_win(h_file voidptr) !u64 {
		mut file_size := C.LARGE_INTEGER{}
		if !C.GetFileSizeEx(h_file, &file_size) {
			return errors.new_literal(err_io_failed, .unavailable, 'GetFileSizeEx failed')
		}
		if file_size.QuadPart <= 0 {
			return errors.new_literal(err_empty_file, .invalid_input, 'cannot map empty file')
		}
		return u64(file_size.QuadPart)
	}

	fn stat_handle_size_win(h_file voidptr) !u64 {
		byte_len := stat_handle_file_size_win(h_file)!
		if byte_len > u64(max_int) {
			return errors.new_literal(err_overflow, .invalid_input, 'mapping size exceeds max_int')
		}
		return byte_len
	}

	fn load_portable_from_handle(h_file voidptr, file_off u64, byte_len u64, pg u64, access Access) !Mapping {
		if byte_len > u64(max_int) {
			return errors.new_literal(err_overflow, .invalid_input, 'portable mapping size exceeds max_int')
		}
		mut pbuf := memory.aligned[u8](int(byte_len), pg)!
		buf_addr := pbuf.address() or {
			pbuf.destroy()
			return err
		}
		start_dist := C.LARGE_INTEGER{
			QuadPart: i64(file_off)
		}
		if !C.SetFilePointerEx(h_file, start_dist, unsafe { nil }, win_file_begin) {
			pbuf.destroy()
			return errors.new_literal(err_io_failed, .unavailable, 'SetFilePointerEx failed')
		}
		mut total_read := u64(0)
		for total_read < byte_len {
			rem := byte_len - total_read
			chunk := if rem > max_io_chunk { u32(max_io_chunk) } else { u32(rem) }
			mut got := u32(0)
			dst := unsafe { voidptr(&u8(voidptr(buf_addr)) + total_read) }
			if !C.ReadFile(h_file, dst, chunk, voidptr(&got), unsafe { nil }) {
				pbuf.destroy()
				return errors.new_literal(err_io_failed, .unavailable, 'ReadFile failed during portable load')
			}
			if got == 0 {
				pbuf.destroy()
				return errors.new_literal(err_truncated, .corrupt, 'unexpected EOF during portable load')
			}
			total_read += u64(got)
		}
		return Mapping{
			addr:         voidptr(buf_addr)
			file_off:     file_off
			byte_len:     byte_len
			pg_size:      pg
			mode:         access
			os_mapped:    false
			win_file:     h_file
			portable_buf: pbuf
			open:         true
		}
	}
}

// open maps an existing non-empty file with explicit Access using .fail_closed fallback.
pub fn open(path string, access Access) !Mapping {
	return open_with_options(path, OpenOptions{
		access:   access
		fallback: .fail_closed
	})
}

fn open_impl(path string, opts OpenOptions, use_budget bool, mut budget resources.Budget) !Mapping {
	opts.validate()!
	if path == '' || has_interior_nul(path) {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid mapping path')
	}
	pg := page_size()
	$if !windows {
		open_flags := if opts.access == .read_write { C.O_RDWR } else { C.O_RDONLY }
		fd := open_fd_nix(path, open_flags)!
		byte_len := stat_fd_size_nix(fd) or {
			C.close(fd)
			return err
		}
		mut lease := resources.Lease{}
		if use_budget {
			lease = budget.acquire(byte_len) or {
				C.close(fd)
				return map_budget_error(err)
			}
		}
		prot := if opts.access == .read_only { C.PROT_READ } else { C.PROT_READ | C.PROT_WRITE }
		map_flags := if opts.access == .copy_on_write { C.MAP_PRIVATE } else { C.MAP_SHARED }
		addr := unsafe { C.mmap(nil, uint(byte_len), prot, map_flags, fd, 0) }
		if addr == voidptr(C.MAP_FAILED) || addr == unsafe { nil } {
			if opts.fallback == .portable_copy {
				mut pm := load_portable_from_fd(fd, 0, byte_len, pg, opts.access) or {
					if use_budget {
						lease.close()
					}
					C.close(fd)
					return err
				}
				if use_budget {
					pm.has_budget_lease = true
					pm.budget_lease = lease
				}
				return pm
			}
			if use_budget {
				lease.close()
			}
			C.close(fd)
			return errors.new_literal(err_mmap_failed, .unavailable, 'os mmap failed')
		}
		return Mapping{
			addr:             addr
			byte_len:         byte_len
			pg_size:          pg
			mode:             opts.access
			os_mapped:        true
			fd:               fd
			has_budget_lease: use_budget
			budget_lease:     lease
			open:             true
		}
	} $else {
		desired_access := if opts.access == .read_write {
			win_generic_read | win_generic_write
		} else {
			win_generic_read
		}
		h_file := open_handle_win(path, desired_access, win_open_existing)!
		byte_len := stat_handle_size_win(h_file) or {
			C.CloseHandle(h_file)
			return err
		}
		mut lease := resources.Lease{}
		if use_budget {
			lease = budget.acquire(byte_len) or {
				C.CloseHandle(h_file)
				return map_budget_error(err)
			}
		}
		protect := match opts.access {
			.read_only { win_page_readonly }
			.read_write { win_page_readwrite }
			.copy_on_write { win_page_writecopy }
			else { win_page_readonly }
		}
		h_map := C.CreateFileMappingW(h_file, unsafe { nil }, protect, u32(0), u32(0),
			unsafe { nil })
		if h_map == unsafe { nil } {
			if opts.fallback == .portable_copy {
				mut pm := load_portable_from_handle(h_file, 0, byte_len, pg, opts.access) or {
					if use_budget {
						lease.close()
					}
					C.CloseHandle(h_file)
					return err
				}
				if use_budget {
					pm.has_budget_lease = true
					pm.budget_lease = lease
				}
				return pm
			}
			if use_budget {
				lease.close()
			}
			C.CloseHandle(h_file)
			return errors.new_literal(err_mmap_failed, .unavailable, 'CreateFileMappingW failed')
		}
		view_access := match opts.access {
			.read_only { win_file_map_read }
			.read_write { win_file_map_read | win_file_map_write }
			.copy_on_write { win_file_map_copy }
			else { win_file_map_read }
		}
		addr := C.MapViewOfFile(h_map, view_access, 0, 0, uint(byte_len))
		if addr == unsafe { nil } {
			C.CloseHandle(h_map)
			if opts.fallback == .portable_copy {
				mut pm := load_portable_from_handle(h_file, 0, byte_len, pg, opts.access) or {
					if use_budget {
						lease.close()
					}
					C.CloseHandle(h_file)
					return err
				}
				if use_budget {
					pm.has_budget_lease = true
					pm.budget_lease = lease
				}
				return pm
			}
			if use_budget {
				lease.close()
			}
			C.CloseHandle(h_file)
			return errors.new_literal(err_mmap_failed, .unavailable, 'MapViewOfFile failed')
		}
		return Mapping{
			addr:             addr
			byte_len:         byte_len
			pg_size:          pg
			mode:             opts.access
			os_mapped:        true
			win_mapping:      h_map
			win_file:         h_file
			has_budget_lease: use_budget
			budget_lease:     lease
			open:             true
		}
	}
}

// open_with_options maps an existing non-empty file with explicit OpenOptions.
// Under .portable_copy, OS mmap is attempted first and portable copy is used only if OS mmap fails.
pub fn open_with_options(path string, opts OpenOptions) !Mapping {
	mut dummy := resources.Budget{}
	return open_impl(path, opts, false, mut dummy)
}

// open_with_budget maps an existing non-empty file after reserving its mapped footprint from budget.
pub fn open_with_budget(path string, opts OpenOptions, mut budget resources.Budget) !Mapping {
	return open_impl(path, opts, true, mut budget)
}

// open_portable loads an existing non-empty file directly into the .portable_copy backend (is_os_mapped() == false).
pub fn open_portable(path string, access Access) !Mapping {
	if access == .unset || path == '' || has_interior_nul(path) {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid portable mapping options')
	}
	pg := page_size()
	$if !windows {
		open_flags := if access == .read_write { C.O_RDWR } else { C.O_RDONLY }
		fd := open_fd_nix(path, open_flags)!
		byte_len := stat_fd_size_nix(fd) or {
			C.close(fd)
			return err
		}
		return load_portable_from_fd(fd, 0, byte_len, pg, access) or {
			C.close(fd)
			return err
		}
	} $else {
		desired_access := if access == .read_write {
			win_generic_read | win_generic_write
		} else {
			win_generic_read
		}
		h_file := open_handle_win(path, desired_access, win_open_existing)!
		byte_len := stat_handle_size_win(h_file) or {
			C.CloseHandle(h_file)
			return err
		}
		return load_portable_from_handle(h_file, 0, byte_len, pg, access) or {
			C.CloseHandle(h_file)
			return err
		}
	}
}

fn open_window_impl(path string, opts WindowOptions, use_budget bool, mut budget resources.Budget) !Mapping {
	opts.validate()!
	if path == '' || has_interior_nul(path) {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid mapping path')
	}
	pg := page_size()
	$if !windows {
		open_flags := if opts.access == .read_write { C.O_RDWR } else { C.O_RDONLY }
		fd := open_fd_nix(path, open_flags)!
		file_size := stat_fd_file_size_nix(fd) or {
			C.close(fd)
			return err
		}
		if opts.offset > file_size || opts.byte_len > file_size - opts.offset {
			C.close(fd)
			return errors.new_literal(err_out_of_bounds, .invalid_input, 'window extends past end of file')
		}
		mut lease := resources.Lease{}
		if use_budget {
			lease = budget.acquire(opts.byte_len) or {
				C.close(fd)
				return map_budget_error(err)
			}
		}
		prot := if opts.access == .read_only { C.PROT_READ } else { C.PROT_READ | C.PROT_WRITE }
		map_flags := if opts.access == .copy_on_write { C.MAP_PRIVATE } else { C.MAP_SHARED }
		addr := unsafe { C.mmap(nil, uint(opts.byte_len), prot, map_flags, fd, C.ptrdiff_t(opts.offset)) }
		if addr == voidptr(C.MAP_FAILED) || addr == unsafe { nil } {
			if opts.fallback == .portable_copy {
				mut pm := load_portable_from_fd(fd, opts.offset, opts.byte_len, pg, opts.access) or {
					if use_budget {
						lease.close()
					}
					C.close(fd)
					return err
				}
				if use_budget {
					pm.has_budget_lease = true
					pm.budget_lease = lease
				}
				return pm
			}
			if use_budget {
				lease.close()
			}
			C.close(fd)
			return errors.new_literal(err_mmap_failed, .unavailable, 'os window mmap failed')
		}
		return Mapping{
			addr:             addr
			file_off:         opts.offset
			byte_len:         opts.byte_len
			pg_size:          pg
			mode:             opts.access
			os_mapped:        true
			fd:               fd
			has_budget_lease: use_budget
			budget_lease:     lease
			open:             true
		}
	} $else {
		desired_access := if opts.access == .read_write {
			win_generic_read | win_generic_write
		} else {
			win_generic_read
		}
		h_file := open_handle_win(path, desired_access, win_open_existing)!
		file_size := stat_handle_file_size_win(h_file) or {
			C.CloseHandle(h_file)
			return err
		}
		if opts.offset > file_size || opts.byte_len > file_size - opts.offset {
			C.CloseHandle(h_file)
			return errors.new_literal(err_out_of_bounds, .invalid_input, 'window extends past end of file')
		}
		mut lease := resources.Lease{}
		if use_budget {
			lease = budget.acquire(opts.byte_len) or {
				C.CloseHandle(h_file)
				return map_budget_error(err)
			}
		}
		protect := match opts.access {
			.read_only { win_page_readonly }
			.read_write { win_page_readwrite }
			.copy_on_write { win_page_writecopy }
			else { win_page_readonly }
		}
		h_map := C.CreateFileMappingW(h_file, unsafe { nil }, protect, u32(0), u32(0),
			unsafe { nil })
		if h_map == unsafe { nil } {
			if opts.fallback == .portable_copy {
				mut pm := load_portable_from_handle(h_file, opts.offset, opts.byte_len, pg,
					opts.access) or {
					if use_budget {
						lease.close()
					}
					C.CloseHandle(h_file)
					return err
				}
				if use_budget {
					pm.has_budget_lease = true
					pm.budget_lease = lease
				}
				return pm
			}
			if use_budget {
				lease.close()
			}
			C.CloseHandle(h_file)
			return errors.new_literal(err_mmap_failed, .unavailable, 'CreateFileMappingW failed for window')
		}
		view_access := match opts.access {
			.read_only { win_file_map_read }
			.read_write { win_file_map_read | win_file_map_write }
			.copy_on_write { win_file_map_copy }
			else { win_file_map_read }
		}
		addr := C.MapViewOfFile(h_map, view_access, u32(opts.offset >> 32), u32(opts.offset),
			uint(opts.byte_len))
		if addr == unsafe { nil } {
			C.CloseHandle(h_map)
			if opts.fallback == .portable_copy {
				mut pm := load_portable_from_handle(h_file, opts.offset, opts.byte_len, pg,
					opts.access) or {
					if use_budget {
						lease.close()
					}
					C.CloseHandle(h_file)
					return err
				}
				if use_budget {
					pm.has_budget_lease = true
					pm.budget_lease = lease
				}
				return pm
			}
			if use_budget {
				lease.close()
			}
			C.CloseHandle(h_file)
			return errors.new_literal(err_mmap_failed, .unavailable, 'MapViewOfFile failed for window')
		}
		return Mapping{
			addr:             addr
			file_off:         opts.offset
			byte_len:         opts.byte_len
			pg_size:          pg
			mode:             opts.access
			os_mapped:        true
			win_mapping:      h_map
			win_file:         h_file
			has_budget_lease: use_budget
			budget_lease:     lease
			open:             true
		}
	}
}

// open_window maps a page-aligned [opts.offset, opts.offset + opts.byte_len) window of an
// existing file, supporting 64-bit offsets and files larger than max_int (~2 GiB).
pub fn open_window(path string, opts WindowOptions) !Mapping {
	mut dummy := resources.Budget{}
	return open_window_impl(path, opts, false, mut dummy)
}

// open_window_with_budget maps a page-aligned window after reserving opts.byte_len from budget.
pub fn open_window_with_budget(path string, opts WindowOptions, mut budget resources.Budget) !Mapping {
	return open_window_impl(path, opts, true, mut budget)
}

// open_window_portable loads a page-aligned file window directly into the .portable_copy backend.
pub fn open_window_portable(path string, access Access, offset u64, byte_len u64) !Mapping {
	opts := WindowOptions{
		access:   access
		fallback: .portable_copy
		offset:   offset
		byte_len: byte_len
	}
	opts.validate()!
	if path == '' || has_interior_nul(path) {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid portable window mapping options')
	}
	pg := page_size()
	$if !windows {
		open_flags := if access == .read_write { C.O_RDWR } else { C.O_RDONLY }
		fd := open_fd_nix(path, open_flags)!
		file_size := stat_fd_file_size_nix(fd) or {
			C.close(fd)
			return err
		}
		if offset > file_size || byte_len > file_size - offset {
			C.close(fd)
			return errors.new_literal(err_out_of_bounds, .invalid_input, 'window extends past end of file')
		}
		return load_portable_from_fd(fd, offset, byte_len, pg, access) or {
			C.close(fd)
			return err
		}
	} $else {
		desired_access := if access == .read_write {
			win_generic_read | win_generic_write
		} else {
			win_generic_read
		}
		h_file := open_handle_win(path, desired_access, win_open_existing)!
		file_size := stat_handle_file_size_win(h_file) or {
			C.CloseHandle(h_file)
			return err
		}
		if offset > file_size || byte_len > file_size - offset {
			C.CloseHandle(h_file)
			return errors.new_literal(err_out_of_bounds, .invalid_input, 'window extends past end of file')
		}
		return load_portable_from_handle(h_file, offset, byte_len, pg, access) or {
			C.CloseHandle(h_file)
			return err
		}
	}
}

// create creates or truncates path to byte_len > 0 zero-filled bytes and maps it read-write.
// Rejects opts.access != .read_write or byte_len == 0.
// Note: creates/truncates the file before mapping (not transactional rename); on post-create map failure
// the file on disk may already exist at byte_len.
pub fn create(path string, byte_len u64, opts OpenOptions) !Mapping {
	opts.validate()!
	if path == '' || has_interior_nul(path) || opts.access != .read_write || byte_len == 0 {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid create mapping options')
	}
	if byte_len > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'mapping size exceeds max_int')
	}
	pg := page_size()
	$if !windows {
		fd := open_cpath_nix(path, C.O_RDWR | C.O_CREAT | C.O_TRUNC, 0o644)
		if fd < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to create mapping file')
		}
		if C.ftruncate(fd, byte_len) != 0 {
			C.close(fd)
			return errors.new_literal(err_io_failed, .unavailable, 'ftruncate failed on create')
		}
		addr := unsafe { C.mmap(nil, uint(byte_len), C.PROT_READ | C.PROT_WRITE, C.MAP_SHARED, fd, 0) }
		if addr == voidptr(C.MAP_FAILED) || addr == unsafe { nil } {
			if opts.fallback == .portable_copy {
				mut pbuf := unsafe { &memory.AlignedBuffer[u8](vcalloc(int(sizeof(memory.AlignedBuffer[u8])))) }
				if pbuf == unsafe { nil } {
					C.close(fd)
					return errors.new_literal(err_io_failed, .unavailable, 'portable buffer struct allocation failed')
				}
				unsafe {
					*pbuf = memory.aligned[u8](int(byte_len), pg) or {
						free(voidptr(pbuf))
						C.close(fd)
						return err
					}
				}
				buf_addr := pbuf.address() or {
					pbuf.destroy()
					unsafe { free(voidptr(pbuf)) }
					C.close(fd)
					return err
				}
				copied_buf := *pbuf
				unsafe { free(voidptr(pbuf)) }
				return Mapping{
					addr:         voidptr(buf_addr)
					byte_len:     byte_len
					pg_size:      pg
					mode:         .read_write
					os_mapped:    false
					fd:           fd
					portable_buf: copied_buf
					open:         true
				}
			}
			C.close(fd)
			return errors.new_literal(err_mmap_failed, .unavailable, 'os mmap failed on create')
		}
		return Mapping{
			addr:      addr
			byte_len:  byte_len
			pg_size:   pg
			mode:      .read_write
			os_mapped: true
			fd:        fd
			open:      true
		}
	} $else {
		h_file := open_handle_win(path, win_generic_read | win_generic_write, win_create_always)!
		target_dist := C.LARGE_INTEGER{
			QuadPart: i64(byte_len)
		}
		if !C.SetFilePointerEx(h_file, target_dist, unsafe { nil }, win_file_begin)
			|| !C.SetEndOfFile(h_file) {
			C.CloseHandle(h_file)
			return errors.new_literal(err_io_failed, .unavailable, 'failed to size created file')
		}
		h_map := C.CreateFileMappingW(h_file, unsafe { nil }, win_page_readwrite, u32(byte_len >> 32),
			u32(byte_len), unsafe { nil })
		if h_map == unsafe { nil } {
			if opts.fallback == .portable_copy {
				mut pbuf := memory.aligned[u8](int(byte_len), pg) or {
					C.CloseHandle(h_file)
					return err
				}
				buf_addr := pbuf.address() or {
					pbuf.destroy()
					C.CloseHandle(h_file)
					return err
				}
				return Mapping{
					addr:         voidptr(buf_addr)
					byte_len:     byte_len
					pg_size:      pg
					mode:         .read_write
					os_mapped:    false
					win_file:     h_file
					portable_buf: pbuf
					open:         true
				}
			}
			C.CloseHandle(h_file)
			return errors.new_literal(err_mmap_failed, .unavailable, 'CreateFileMappingW failed on create')
		}
		addr := C.MapViewOfFile(h_map, win_file_map_read | win_file_map_write, 0, 0, uint(byte_len))
		if addr == unsafe { nil } {
			C.CloseHandle(h_map)
			if opts.fallback == .portable_copy {
				mut pbuf := memory.aligned[u8](int(byte_len), pg) or {
					C.CloseHandle(h_file)
					return err
				}
				buf_addr := pbuf.address() or {
					pbuf.destroy()
					C.CloseHandle(h_file)
					return err
				}
				return Mapping{
					addr:         voidptr(buf_addr)
					byte_len:     byte_len
					pg_size:      pg
					mode:         .read_write
					os_mapped:    false
					win_file:     h_file
					portable_buf: pbuf
					open:         true
				}
			}
			C.CloseHandle(h_file)
			return errors.new_literal(err_mmap_failed, .unavailable, 'MapViewOfFile failed on create')
		}
		return Mapping{
			addr:        addr
			byte_len:    byte_len
			pg_size:     pg
			mode:        .read_write
			os_mapped:   true
			win_mapping: h_map
			win_file:    h_file
			open:        true
		}
	}
}

// create_with_budget creates and maps path after reserving byte_len from budget.
pub fn create_with_budget(path string, byte_len u64, opts OpenOptions, mut budget resources.Budget) !Mapping {
	opts.validate()!
	if path == '' || has_interior_nul(path) || opts.access != .read_write || byte_len == 0 {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid create mapping options')
	}
	if byte_len > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'mapping size exceeds max_int')
	}
	mut lease := budget.acquire(byte_len) or { return map_budget_error(err) }
	mut m := create(path, byte_len, opts) or {
		lease.close()
		return err
	}
	m.has_budget_lease = true
	m.budget_lease = lease
	return m
}

// len returns the mapped byte length (0 if closed/invalid).
pub fn (m &Mapping) len() u64 {
	return if m.open { m.byte_len } else { 0 }
}

// file_offset returns the starting 64-bit byte offset of this mapping within its backing file (0 if closed/invalid).
pub fn (m &Mapping) file_offset() u64 {
	return if m.open { m.file_off } else { 0 }
}

// access returns the configured Access mode (.unset if closed/invalid).
pub fn (m &Mapping) access() Access {
	return if m.open { m.mode } else { .unset }
}

// is_open reports whether m currently holds an active mapping.
pub fn (m &Mapping) is_open() bool {
	return m.open
}

// is_os_mapped reports whether m is backed by a true OS mapping (false for .portable_copy).
pub fn (m &Mapping) is_os_mapped() bool {
	return m.open && m.os_mapped
}

// page_size returns the page granularity used to partition m.
pub fn (m &Mapping) page_size() u64 {
	return if m.open { m.pg_size } else { 0 }
}

// page_count returns the overflow-proof number of pages covering [0, len()).
pub fn (m &Mapping) page_count() u64 {
	if !m.open || m.pg_size == 0 {
		return 0
	}
	return m.byte_len / m.pg_size + u64(if m.byte_len % m.pg_size != 0 { 1 } else { 0 })
}

// view returns a range-checked non-owning read-only View[u8] over [offset, offset + byte_len).
pub fn (m &Mapping) view(offset u64, byte_len u64) !memory.View[u8] {
	if !m.open {
		return errors.new_literal(err_closed, .closed, 'mapping is closed')
	}
	if offset > m.byte_len || byte_len > m.byte_len - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'mapping view out of bounds')
	}
	if byte_len > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'mapping view length exceeds max_int')
	}
	eff_align := compute_effective_align(m.pg_size, offset)
	if byte_len == 0 {
		return unsafe { memory.unsafe_view_from_ptr[u8](nil, 0, eff_align)! }
	}
	ptr := unsafe { voidptr(&u8(m.addr) + offset) }
	return unsafe { memory.unsafe_view_from_ptr[u8](ptr, int(byte_len), eff_align)! }
}

// mut_view returns a range-checked non-owning MutView[u8]; fails with err_read_only for .read_only.
pub fn (mut m Mapping) mut_view(offset u64, byte_len u64) !memory.MutView[u8] {
	if !m.open {
		return errors.new_literal(err_closed, .closed, 'mapping is closed')
	}
	if m.mode == .read_only {
		return errors.new_literal(err_read_only, .conflict, 'cannot create mutable view of read-only mapping')
	}
	if offset > m.byte_len || byte_len > m.byte_len - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'mapping mutable view out of bounds')
	}
	if byte_len > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'mapping mutable view length exceeds max_int')
	}
	eff_align := compute_effective_align(m.pg_size, offset)
	if byte_len == 0 {
		return unsafe { memory.unsafe_mut_view_from_ptr[u8](nil, 0, eff_align)! }
	}
	ptr := unsafe { voidptr(&u8(m.addr) + offset) }
	return unsafe { memory.unsafe_mut_view_from_ptr[u8](ptr, int(byte_len), eff_align)! }
}

// page_view returns a non-owning PageView for page page_index in [0, page_count()).
pub fn (m &Mapping) page_view(page_index u64) !PageView {
	if !m.open {
		return errors.new_literal(err_closed, .closed, 'mapping is closed')
	}
	if page_index >= m.page_count() {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'page index out of bounds')
	}
	off := page_index * m.pg_size
	rem := m.byte_len - off
	span := if rem < m.pg_size { rem } else { m.pg_size }
	v := m.view(off, span)!
	return PageView{
		view:     v
		pg_index: page_index
		offset:   m.file_off + off
		valid:    true
	}
}

// copy_into copies dst.len() bytes starting at offset into dst.
pub fn (m &Mapping) copy_into(offset u64, mut dst []u8) !int {
	if !m.open {
		return errors.new_literal(err_closed, .closed, 'mapping is closed')
	}
	byte_len := u64(dst.len)
	if offset > m.byte_len || byte_len > m.byte_len - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'copy_into range out of bounds')
	}
	if dst.len == 0 {
		return 0
	}
	src := unsafe { &u8(m.addr) + offset }
	unsafe { vmemcpy(dst.data, src, dst.len) }
	return dst.len
}

// verify_file_size performs a point-in-time OS size check via the retained fd/handle and fails with
// err_truncated if the file ends before file_offset() + len(). Does not prevent later truncation or SIGBUS.
pub fn (m &Mapping) verify_file_size() !u64 {
	if !m.open {
		return errors.new_literal(err_closed, .closed, 'mapping is closed')
	}
	mut live := u64(0)
	$if !windows {
		if m.fd < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'missing file descriptor')
		}
		mut st := unsafe { &C.stat(vcalloc(int(sizeof(C.stat)))) }
		if st == unsafe { nil } {
			return errors.new_literal(err_io_failed, .unavailable, 'stat allocation failed')
		}
		if C.fstat(m.fd, st) != 0 {
			unsafe { free(voidptr(st)) }
			return errors.new_literal(err_io_failed, .unavailable, 'fstat failed')
		}
		sz := st.st_size
		unsafe { free(voidptr(st)) }
		if sz < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'negative file size')
		}
		live = u64(sz)
	} $else {
		if m.win_file == unsafe { nil } {
			return errors.new_literal(err_io_failed, .unavailable, 'missing file handle')
		}
		mut file_size := C.LARGE_INTEGER{}
		if !C.GetFileSizeEx(m.win_file, &file_size) {
			return errors.new_literal(err_io_failed, .unavailable, 'GetFileSizeEx failed')
		}
		if file_size.QuadPart < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'negative file size')
		}
		live = u64(file_size.QuadPart)
	}
	if live < m.file_off || live - m.file_off < m.byte_len {
		return errors.new_literal(err_truncated, .corrupt, 'backing file truncated below mapped window')
	}
	return live
}

// flush synchronizes dirty pages to the backing file (not equivalent to an atomic durable commit).
// Rejects .read_only and .copy_on_write mappings with err_read_only.
pub fn (mut m Mapping) flush() ! {
	m.flush_range(0, m.byte_len)!
}

// flush_range synchronizes [offset, offset + byte_len) to the backing file (page-aligned internally).
// Rejects .read_only and .copy_on_write mappings with err_read_only.
pub fn (mut m Mapping) flush_range(offset u64, byte_len u64) ! {
	if !m.open {
		return errors.new_literal(err_closed, .closed, 'mapping is closed')
	}
	if m.mode != .read_write {
		return errors.new_literal(err_read_only, .conflict, 'flush requires read_write mapping')
	}
	if offset > m.byte_len || byte_len > m.byte_len - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'flush_range out of bounds')
	}
	if byte_len == 0 {
		return
	}
	if m.os_mapped {
		$if !windows {
			aligned_off := offset - (offset % m.pg_size)
			prefix := offset - aligned_off
			sync_len := prefix + byte_len
			sync_addr := unsafe { voidptr(&u8(m.addr) + aligned_off) }
			if unsafe { C.msync(sync_addr, uint(sync_len), C.MS_SYNC) } != 0 {
				return errors.new_literal(err_io_failed, .unavailable, 'msync failed')
			}
		} $else {
			flush_addr := unsafe { voidptr(&u8(m.addr) + offset) }
			if C.FlushViewOfFile(flush_addr, uint(byte_len)) == 0 {
				return errors.new_literal(err_io_failed, .unavailable, 'FlushViewOfFile failed')
			}
			if !C.FlushFileBuffers(m.win_file) {
				return errors.new_literal(err_io_failed, .unavailable, 'FlushFileBuffers failed')
			}
		}
		return
	}
	// Portable copy mode: positioned write-back on retained handle at file_off + offset.
	$if !windows {
		mut written := u64(0)
		for written < byte_len {
			rem := byte_len - written
			chunk := if rem > max_io_chunk { max_io_chunk } else { rem }
			src := unsafe { voidptr(&u8(m.addr) + offset + written) }
			n := C.pwrite(m.fd, src, uint(chunk), i64(m.file_off + offset + written))
			if n < 0 {
				if C.errno == C.EINTR {
					continue
				}
				return errors.new_literal(err_io_failed, .unavailable, 'pwrite failed during portable flush')
			}
			if n == 0 {
				return errors.new_literal(err_io_failed, .unavailable, 'short pwrite during portable flush')
			}
			written += u64(n)
		}
		if C.fsync(m.fd) != 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'fsync failed during portable flush')
		}
	} $else {
		off_dist := C.LARGE_INTEGER{
			QuadPart: i64(m.file_off + offset)
		}
		if !C.SetFilePointerEx(m.win_file, off_dist, unsafe { nil }, win_file_begin) {
			return errors.new_literal(err_io_failed, .unavailable, 'SetFilePointerEx failed during portable flush')
		}
		mut written := u64(0)
		for written < byte_len {
			rem := byte_len - written
			chunk := if rem > max_io_chunk { u32(max_io_chunk) } else { u32(rem) }
			mut did_write := u32(0)
			src := unsafe { &u8(m.addr) + offset + written }
			if !C.WriteFile(m.win_file, src, chunk, voidptr(&did_write), unsafe { nil }) {
				return errors.new_literal(err_io_failed, .unavailable, 'WriteFile failed during portable flush')
			}
			if did_write == 0 {
				return errors.new_literal(err_io_failed, .unavailable, 'short WriteFile during portable flush')
			}
			written += u64(did_write)
		}
		if !C.FlushFileBuffers(m.win_file) {
			return errors.new_literal(err_io_failed, .unavailable, 'FlushFileBuffers failed during portable flush')
		}
	}
}

// raw_addr returns the base address of the mapping while open (nil when closed).
@[unsafe]
pub fn (m &Mapping) raw_addr() voidptr {
	return if m.open { m.addr } else { unsafe { nil } }
}

// close unmaps the region, closes OS handles, frees portable buffers, and releases any budget lease idempotently.
pub fn (mut m Mapping) close() {
	if !m.open {
		return
	}
	if m.os_mapped {
		$if !windows {
			if m.addr != unsafe { nil } && m.byte_len > 0 {
				unsafe { C.munmap(m.addr, uint(m.byte_len)) }
			}
		} $else {
			if m.addr != unsafe { nil } {
				C.UnmapViewOfFile(m.addr)
			}
			if m.win_mapping != unsafe { nil } {
				C.CloseHandle(m.win_mapping)
			}
		}
	} else {
		m.portable_buf.destroy()
	}
	$if !windows {
		if m.fd >= 0 {
			C.close(m.fd)
		}
	} $else {
		if m.win_file != unsafe { nil } {
			C.CloseHandle(m.win_file)
		}
	}
	if m.has_budget_lease {
		m.budget_lease.close()
	}
	m = Mapping{}
}

// destroy is an idempotent alias for close().
pub fn (mut m Mapping) destroy() {
	m.close()
}

// page_index returns the 0-based page index of p.
pub fn (p PageView) page_index() u64 {
	return if p.valid { p.pg_index } else { 0 }
}

// file_offset returns the byte offset of this page within the mapped file.
pub fn (p PageView) file_offset() u64 {
	return if p.valid { p.offset } else { 0 }
}

// len returns the byte length of this page (may be < page_size() for the final page).
pub fn (p PageView) len() int {
	return if p.valid { p.view.len() } else { 0 }
}

// is_valid reports whether p references a valid page span.
pub fn (p PageView) is_valid() bool {
	return p.valid
}

// at reads byte index within this page.
pub fn (p PageView) at(index int) !u8 {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized page view')
	}
	if index < 0 || index >= p.view.len() {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'page view index out of bounds')
	}
	return p.view.at(index)!
}

// as_view returns the underlying read-only memory.View[u8] for this page.
pub fn (p PageView) as_view() !memory.View[u8] {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized page view')
	}
	return p.view
}

// copy_into copies the page bytes into dst (requiring dst.len >= p.len()).
pub fn (p PageView) copy_into(mut dst []u8) !int {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized page view')
	}
	n := p.view.len()
	if dst.len < n {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'destination buffer smaller than page view')
	}
	if n == 0 {
		return 0
	}
	src := unsafe { p.view.raw_ptr() }
	unsafe { vmemcpy(dst.data, src, n) }
	return n
}
