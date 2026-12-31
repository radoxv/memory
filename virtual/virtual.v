// Module virtual provides an optional, portable OS virtual memory adapter for page
// access advice (madvise), anonymous virtual regions with huge-page capability probing
// and explicit fallback reporting, and best-effort NUMA topology/placement adapters.
// Zero dependency on kernels or cpu.
module virtual

import memory
import memory.mapped
import os
import base.errors
import base.resources

$if !windows {
	#include <sys/mman.h>
	#include <unistd.h>
	#include <fcntl.h>
	#include <errno.h>
}

$if linux {
	#include <sys/syscall.h>
}

$if windows {
	fn C.VirtualFree(lpAddress voidptr, dwSize uint, dwFreeType u32) bool

	const win_mem_commit = u32(0x1000)
	const win_mem_reserve = u32(0x2000)
	const win_mem_release = u32(0x8000)
	const win_page_readwrite = u32(0x04)
}

const huge_2m_size = u64(2) * 1024 * 1024
const huge_1g_size = u64(1024) * 1024 * 1024
const linux_map_hugetlb = i32(0x40000)
const linux_map_huge_shift = i32(26)
const linux_mpol_bind = uint(2)

// Local stable error codes for module virtual (10500..10599).
pub const err_invalid_options = 10501
pub const err_unsupported = 10502
pub const err_os_failed = 10503
pub const err_out_of_bounds = 10504
pub const err_closed = 10505
pub const err_uninitialized = 10506
pub const err_overflow = 10507
pub const err_budget_exceeded = 10508

// PagePolicy expresses a non-destructive OS page-access hint. Zero value .unset fails closed.
// Destructive page discard is exposed separately via VirtualRegion.discard / discard_range.
pub enum PagePolicy {
	unset
	normal
	sequential
	random
	will_need
}

// PageSizeClass selects standard OS pages or large/huge pages. Zero value .unset fails closed.
pub enum PageSizeClass {
	unset
	standard
	huge_2m
	huge_1g
}

// FallbackPolicy selects fail-closed error vs explicit fallback when an OS feature is unavailable.
// Zero value .unset fails closed.
pub enum FallbackPolicy {
	unset
	fail_closed
	allow_fallback
}

// Capabilities reports probed OS virtual-memory support (0 heap allocations).
pub struct Capabilities {
pub:
	page_size           u64
	supports_madvise    bool
	supports_huge_2m    bool
	supports_huge_1g    bool
	supports_numa_query bool
	supports_numa_bind  bool
}

// OperationOutcome explicitly reports whether an optional OS control took effect or fell back.
pub struct OperationOutcome {
pub:
	applied       bool
	fallback_used bool
}

// ReserveOptions configures anonymous virtual memory reservation (no hidden defaults).
pub struct ReserveOptions {
pub:
	byte_len   u64
	page_class PageSizeClass
	fallback   FallbackPolicy
}

// validate verifies byte_len > 0 and non-unset page_class and fallback policy.
pub fn (o ReserveOptions) validate() ! {
	if o.byte_len == 0 || o.page_class == .unset || o.fallback == .unset {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid virtual reserve options')
	}
}

// NumaNode identifies a non-negative NUMA node index. Zero value NumaNode{} is invalid.
// Presence of a NumaNode does not guarantee physical memory locality.
pub struct NumaNode {
	node_id int
	valid   bool
}

// new_numa_node validates id >= 0 and constructs a NumaNode.
pub fn new_numa_node(id int) !NumaNode {
	if id < 0 {
		return errors.new_literal(err_invalid_options, .invalid_input, 'numa node id must be non-negative')
	}
	return NumaNode{
		node_id: id
		valid:   true
	}
}

// id returns the non-negative NUMA node identifier (-1 if invalid).
pub fn (n NumaNode) id() int {
	return if n.valid { n.node_id } else { -1 }
}

// is_valid reports whether n holds a validly constructed NUMA node id.
pub fn (n NumaNode) is_valid() bool {
	return n.valid
}

$if linux {
	fn read_sysfs_positive_u64(path &char) bool {
		fd := unsafe { C.open(path, C.O_RDONLY | C.O_CLOEXEC | C.O_NOFOLLOW) }
		if fd < 0 {
			return false
		}
		mut buf := [64]u8{}
		n := unsafe { C.read(fd, voidptr(&buf[0]), 63) }
		unsafe { C.close(fd) }
		if n <= 0 {
			return false
		}
		mut val := u64(0)
		mut saw_digit := false
		limit := if n < 64 { int(n) } else { 63 }
		for i in 0 .. limit {
			b := buf[i]
			if !saw_digit && (b == ` ` || b == `\t`) {
				continue
			}
			if b >= `0` && b <= `9` {
				saw_digit = true
				val = val * 10 + u64(b - `0`)
			} else {
				break
			}
		}
		return saw_digit && val > 0
	}

	fn write_ascii_lit(mut buf [96]u8, start int, s string) int {
		mut pos := start
		for i in 0 .. s.len {
			if pos >= 95 {
				return pos
			}
			buf[pos] = s[i]
			pos++
		}
		return pos
	}

	fn write_ascii_nonneg_int(mut buf [96]u8, start int, val int) int {
		mut pos := start
		if val == 0 {
			if pos < 95 {
				buf[pos] = `0`
				pos++
			}
			return pos
		}
		mut digits := [20]u8{}
		mut count := 0
		mut v := val
		for v > 0 && count < 20 {
			digits[count] = u8(`0` + (v % 10))
			v /= 10
			count++
		}
		for count > 0 && pos < 95 {
			count--
			buf[pos] = digits[count]
			pos++
		}
		return pos
	}
}

// probe_capabilities inspects host OS virtual memory capabilities with 0 heap allocations.
pub fn probe_capabilities() Capabilities {
	_ = os.max_path_len
	pg := mapped.page_size()
	$if linux {
		h2m := read_sysfs_positive_u64(c'/sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages')
		h1g := read_sysfs_positive_u64(c'/sys/kernel/mm/hugepages/hugepages-1048576kB/nr_hugepages')
		has_numa := unsafe { C.access(c'/sys/devices/system/node/node0', C.F_OK) == 0 }
		mut can_bind := false
		if has_numa {
			addr := unsafe {
				C.mmap(nil, uint(pg), C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANONYMOUS,
					-1, 0)
			}
			if addr != voidptr(C.MAP_FAILED) && addr != unsafe { nil } {
				mut mask0 := u64(1)
				rc := unsafe {
					C.syscall(C.SYS_mbind, addr, uint(pg), i32(2), &mask0, uint(64),
						u32(0))
				}
				can_bind = (rc == 0)
				unsafe { C.munmap(addr, uint(pg)) }
			}
		}
		return Capabilities{
			page_size:           pg
			supports_madvise:    true
			supports_huge_2m:    h2m
			supports_huge_1g:    h1g
			supports_numa_query: has_numa
			supports_numa_bind:  can_bind
		}
	} $else $if macos || freebsd || openbsd || netbsd {
		return Capabilities{
			page_size:        pg
			supports_madvise: true
		}
	} $else {
		return Capabilities{
			page_size: pg
		}
	}
}

// node_of queries the OS NUMA node associated with cpu_id, returning none if invalid or unavailable.
// Does not guarantee memory locality. 0 heap allocations.
pub fn node_of(cpu_id int) ?NumaNode {
	if cpu_id < 0 {
		return none
	}
	$if linux {
		mut buf := [96]u8{}
		prefix_len := write_ascii_lit(mut buf, 0, '/sys/devices/system/node/node')
		for k in 0 .. 256 {
			mut pos := write_ascii_nonneg_int(mut buf, prefix_len, k)
			pos = write_ascii_lit(mut buf, pos, '/cpu')
			pos = write_ascii_nonneg_int(mut buf, pos, cpu_id)
			if pos < 96 {
				buf[pos] = 0
			}
			if unsafe { C.access(&char(&buf[0]), C.F_OK) == 0 } {
				return NumaNode{
					node_id: k
					valid:   true
				}
			}
		}
	}
	return none
}

// VirtualRegion owns an anonymous OS virtual memory reservation.
// Zero value VirtualRegion{} is invalid/closed.
// Derived views are invalidated immediately on close()/destroy().
// Single owner; call close() or destroy() idempotently under -gc none.
pub struct VirtualRegion {
mut:
	addr             voidptr = unsafe { nil }
	req_len          u64
	res_len          u64
	pg_size          u64
	req_class        PageSizeClass
	act_class        PageSizeClass
	fallback_flag    bool
	has_budget_lease bool
	budget_lease     resources.Lease
	open             bool
	ever_opened      bool
}

fn (r &VirtualRegion) check_open() ! {
	if !r.open {
		if !r.ever_opened {
			return errors.new_literal(err_uninitialized, .invalid_input, 'virtual region is uninitialized')
		}
		return errors.new_literal(err_closed, .closed, 'virtual region is closed')
	}
}

fn map_budget_error(err IError) IError {
	code := err.code()
	errors.destroy_error(err)
	if code == resources.err_limit_exceeded {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'virtual region budget exceeded')
	}
	if code == resources.err_closed {
		return errors.new_literal(err_closed, .closed, 'budget is closed')
	}
	return errors.new_literal(err_invalid_options, .invalid_input, 'budget acquire failed')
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

fn alloc_standard_anon(res_len u64) !voidptr {
	$if !windows {
		addr := unsafe {
			C.mmap(nil, uint(res_len), C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANONYMOUS,
				-1, 0)
		}
		if addr == voidptr(C.MAP_FAILED) || addr == unsafe { nil } {
			return errors.new_literal(err_os_failed, .unavailable, 'anonymous mmap failed')
		}
		return addr
	} $else {
		addr := unsafe {
			C.VirtualAlloc(nil, C.ptrdiff_t(res_len), win_mem_commit | win_mem_reserve,
				win_page_readwrite)
		}
		if addr == unsafe { nil } {
			return errors.new_literal(err_os_failed, .unavailable, 'VirtualAlloc failed')
		}
		return addr
	}
}

fn round_up_checked(byte_len u64, align u64) !u64 {
	res := memory.align_up(byte_len, align) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'virtual reserve size overflow')
	}
	if res == 0 || res > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'virtual reserve size exceeds max_int')
	}
	return res
}

struct ReservationPlan {
	target_pg     u64
	res_len       u64
	try_huge      bool
	fallback_only bool
}

fn plan_reservation(opts ReserveOptions, std_pg u64) !ReservationPlan {
	if opts.page_class == .standard {
		res_len := round_up_checked(opts.byte_len, std_pg)!
		return ReservationPlan{
			target_pg: std_pg
			res_len:   res_len
			try_huge:  false
		}
	}
	target_pg := if opts.page_class == .huge_2m { huge_2m_size } else { huge_1g_size }
	if res_len := round_up_checked(opts.byte_len, target_pg) {
		return ReservationPlan{
			target_pg: target_pg
			res_len:   res_len
			try_huge:  true
		}
	} else {
		if opts.fallback == .fail_closed {
			return err
		}
		errors.destroy_error(err)
		std_res_len := round_up_checked(opts.byte_len, std_pg)!
		return ReservationPlan{
			target_pg:     std_pg
			res_len:       std_res_len
			try_huge:      false
			fallback_only: true
		}
	}
}

// reserve allocates and commits an anonymous OS VirtualRegion (MAP_ANONYMOUS / MEM_COMMIT|MEM_RESERVE)
// honoring opts.page_class and opts.fallback.
pub fn reserve(opts ReserveOptions) !VirtualRegion {
	opts.validate()!
	std_pg := mapped.page_size()
	plan := plan_reservation(opts, std_pg)!
	if opts.page_class == .standard {
		addr := alloc_standard_anon(plan.res_len)!
		return VirtualRegion{
			addr:          addr
			req_len:       opts.byte_len
			res_len:       plan.res_len
			pg_size:       std_pg
			req_class:     .standard
			act_class:     .standard
			fallback_flag: false
			open:          true
			ever_opened:   true
		}
	}
	if plan.try_huge {
		$if linux {
			shift := if opts.page_class == .huge_2m { i32(21) } else { i32(30) }
			huge_flags := C.MAP_PRIVATE | C.MAP_ANONYMOUS | linux_map_hugetlb | (shift << linux_map_huge_shift)
			addr := unsafe {
				C.mmap(nil, uint(plan.res_len), C.PROT_READ | C.PROT_WRITE, huge_flags,
					-1, 0)
			}
			if addr != voidptr(C.MAP_FAILED) && addr != unsafe { nil } {
				return VirtualRegion{
					addr:          addr
					req_len:       opts.byte_len
					res_len:       plan.res_len
					pg_size:       plan.target_pg
					req_class:     opts.page_class
					act_class:     opts.page_class
					fallback_flag: false
					open:          true
					ever_opened:   true
				}
			}
		}
		if opts.fallback == .fail_closed {
			return errors.new_literal(err_unsupported, .unsupported, 'requested huge pages unavailable')
		}
	}
	std_res_len := if plan.fallback_only {
		plan.res_len
	} else {
		round_up_checked(opts.byte_len, std_pg)!
	}
	std_addr := alloc_standard_anon(std_res_len)!
	return VirtualRegion{
		addr:          std_addr
		req_len:       opts.byte_len
		res_len:       std_res_len
		pg_size:       std_pg
		req_class:     opts.page_class
		act_class:     .standard
		fallback_flag: true
		open:          true
		ever_opened:   true
	}
}

// reserve_with_budget allocates a VirtualRegion and charges its actual page-rounded reserved_len()
// against budget; if the budget lease is denied, the OS reservation is immediately released with 0 leaks.
pub fn reserve_with_budget(opts ReserveOptions, mut budget resources.Budget) !VirtualRegion {
	mut reg := reserve(opts)!
	lease := budget.acquire(reg.reserved_len()) or {
		reg.close()
		return map_budget_error(err)
	}
	reg.has_budget_lease = true
	reg.budget_lease = lease
	return reg
}

// requested_len returns the caller-requested byte length (0 if closed/invalid).
pub fn (r &VirtualRegion) requested_len() u64 {
	return if r.open { r.req_len } else { 0 }
}

// reserved_len returns the page-rounded OS reservation size in bytes (0 if closed/invalid).
pub fn (r &VirtualRegion) reserved_len() u64 {
	return if r.open { r.res_len } else { 0 }
}

// page_size returns the effective page size in bytes used by this reservation.
pub fn (r &VirtualRegion) page_size() u64 {
	return if r.open { r.pg_size } else { 0 }
}

// requested_page_class returns the originally requested PageSizeClass.
pub fn (r &VirtualRegion) requested_page_class() PageSizeClass {
	return if r.open { r.req_class } else { .unset }
}

// actual_page_class returns the PageSizeClass actually obtained from the OS.
pub fn (r &VirtualRegion) actual_page_class() PageSizeClass {
	return if r.open { r.act_class } else { .unset }
}

// used_fallback reports whether reservation fell back from huge pages to standard pages.
pub fn (r &VirtualRegion) used_fallback() bool {
	return r.open && r.fallback_flag
}

// is_open reports whether r currently owns an active OS reservation.
pub fn (r &VirtualRegion) is_open() bool {
	return r.open
}

// view returns a range-checked read-only View[u8] over [offset, offset + byte_len) within requested_len().
pub fn (r &VirtualRegion) view(offset u64, byte_len u64) !memory.View[u8] {
	r.check_open()!
	if offset > r.req_len || byte_len > r.req_len - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'virtual view out of bounds')
	}
	if byte_len > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'virtual view length exceeds max_int')
	}
	eff_align := compute_effective_align(r.pg_size, offset)
	if byte_len == 0 {
		return unsafe { memory.unsafe_view_from_ptr[u8](nil, 0, eff_align)! }
	}
	ptr := unsafe { voidptr(&u8(r.addr) + offset) }
	return unsafe { memory.unsafe_view_from_ptr[u8](ptr, int(byte_len), eff_align)! }
}

// mut_view returns a range-checked mutable MutView[u8] over [offset, offset + byte_len) within requested_len().
pub fn (mut r VirtualRegion) mut_view(offset u64, byte_len u64) !memory.MutView[u8] {
	r.check_open()!
	if offset > r.req_len || byte_len > r.req_len - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'virtual mutable view out of bounds')
	}
	if byte_len > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'virtual mutable view length exceeds max_int')
	}
	eff_align := compute_effective_align(r.pg_size, offset)
	if byte_len == 0 {
		return unsafe { memory.unsafe_mut_view_from_ptr[u8](nil, 0, eff_align)! }
	}
	ptr := unsafe { voidptr(&u8(r.addr) + offset) }
	return unsafe { memory.unsafe_mut_view_from_ptr[u8](ptr, int(byte_len), eff_align)! }
}

fn apply_madvise_range(addr voidptr, pg_size u64, offset u64, byte_len u64, advice i32, fallback FallbackPolicy) !OperationOutcome {
	if byte_len == 0 {
		return OperationOutcome{
			applied:       true
			fallback_used: false
		}
	}
	$if !windows {
		aligned_off := offset - (offset % pg_size)
		prefix := offset - aligned_off
		if byte_len > max_u64 - prefix {
			return errors.new_literal(err_overflow, .invalid_input, 'madvise range overflow')
		}
		adv_len := prefix + byte_len
		adv_addr := unsafe { voidptr(&u8(addr) + aligned_off) }
		if unsafe { C.madvise(adv_addr, uint(adv_len), int(advice)) } == 0 {
			return OperationOutcome{
				applied:       true
				fallback_used: false
			}
		}
		err_no := C.errno
		if err_no == C.EINVAL || err_no == C.ENOSYS || err_no == C.ENOTSUP || err_no == C.EPERM {
			if fallback == .fail_closed {
				return errors.new_literal(err_unsupported, .unsupported, 'madvise unsupported')
			}
			return OperationOutcome{
				applied:       false
				fallback_used: true
			}
		}
		return errors.new_literal(err_os_failed, .unavailable, 'madvise failed')
	} $else {
		_ = addr
		_ = pg_size
		_ = offset
		_ = advice
		if fallback == .fail_closed {
			return errors.new_literal(err_unsupported, .unsupported, 'madvise unsupported on windows')
		}
		return OperationOutcome{
			applied:       false
			fallback_used: true
		}
	}
}

fn page_policy_to_madvise(policy PagePolicy) i32 {
	$if !windows {
		return match policy {
			.normal { i32(C.MADV_NORMAL) }
			.sequential { i32(C.MADV_SEQUENTIAL) }
			.random { i32(C.MADV_RANDOM) }
			.will_need { i32(C.MADV_WILLNEED) }
			.unset { i32(C.MADV_NORMAL) }
		}
	} $else {
		_ = policy
		return 0
	}
}

// advise applies non-destructive PagePolicy to the full region with explicit FallbackPolicy.
pub fn (mut r VirtualRegion) advise(policy PagePolicy, fallback FallbackPolicy) !OperationOutcome {
	return r.advise_range(0, r.req_len, policy, fallback)
}

// advise_range applies non-destructive PagePolicy to [offset, offset + byte_len) with explicit FallbackPolicy.
pub fn (mut r VirtualRegion) advise_range(offset u64, byte_len u64, policy PagePolicy, fallback FallbackPolicy) !OperationOutcome {
	if policy == .unset || fallback == .unset {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid advise options')
	}
	r.check_open()!
	if offset > r.req_len || byte_len > r.req_len - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'advise range out of bounds')
	}
	return apply_madvise_range(r.addr, r.pg_size, offset, byte_len, page_policy_to_madvise(policy),
		fallback)
}

// discard explicitly releases physical pages backing the full region (e.g. Linux MADV_DONTNEED).
// DESTRUCTIVE: bytes in the region become undefined/zeroed when applied; requires exclusive mut access.
pub fn (mut r VirtualRegion) discard(fallback FallbackPolicy) !OperationOutcome {
	if fallback == .unset {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid discard fallback policy')
	}
	r.check_open()!
	$if linux {
		return apply_madvise_range(r.addr, r.pg_size, 0, r.res_len, i32(C.MADV_DONTNEED),
			fallback)
	} $else {
		if fallback == .fail_closed {
			return errors.new_literal(err_unsupported, .unsupported, 'destructive discard unsupported')
		}
		return OperationOutcome{
			applied:       false
			fallback_used: true
		}
	}
}

// discard_range explicitly releases physical pages covering [offset, offset + byte_len) (page-aligned).
// DESTRUCTIVE: bytes in the affected pages become undefined/zeroed when applied; requires exclusive mut access.
pub fn (mut r VirtualRegion) discard_range(offset u64, byte_len u64, fallback FallbackPolicy) !OperationOutcome {
	if fallback == .unset {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid discard fallback policy')
	}
	r.check_open()!
	if offset > r.req_len || byte_len > r.req_len - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'discard range out of bounds')
	}
	if byte_len == 0 {
		return OperationOutcome{
			applied:       true
			fallback_used: false
		}
	}
	$if linux {
		aligned_start := offset - (offset % r.pg_size)
		end := offset + byte_len
		mut aligned_end := memory.align_up(end, r.pg_size) or {
			errors.destroy_error(err)
			r.res_len
		}
		if aligned_end > r.res_len {
			aligned_end = r.res_len
		}
		discard_len := aligned_end - aligned_start
		return apply_madvise_range(r.addr, r.pg_size, aligned_start, discard_len, i32(C.MADV_DONTNEED),
			fallback)
	} $else {
		if fallback == .fail_closed {
			return errors.new_literal(err_unsupported, .unsupported, 'destructive discard unsupported')
		}
		return OperationOutcome{
			applied:       false
			fallback_used: true
		}
	}
}

// bind attempts NUMA placement onto node, honoring FallbackPolicy and returning explicit OperationOutcome.
// Never guarantees physical locality silently.
pub fn (mut r VirtualRegion) bind(node NumaNode, fallback FallbackPolicy) !OperationOutcome {
	r.check_open()!
	if !node.is_valid() || fallback == .unset {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid numa bind options')
	}
	$if linux {
		nid := node.id()
		if nid >= 0 && nid < 64 {
			mut mask := u64(1) << u64(nid)
			rc := unsafe {
				C.syscall(C.SYS_mbind, r.addr, voidptr(uint(r.res_len)), voidptr(linux_mpol_bind),
					voidptr(&mask), voidptr(uint(65)), voidptr(uint(0)))
			}
			if rc == 0 {
				return OperationOutcome{
					applied:       true
					fallback_used: false
				}
			}
		}
	}
	if fallback == .fail_closed {
		return errors.new_literal(err_unsupported, .unsupported, 'numa bind unsupported or unpermitted')
	}
	return OperationOutcome{
		applied:       false
		fallback_used: true
	}
}

// close releases the OS virtual reservation and any budget lease idempotently.
pub fn (mut r VirtualRegion) close() {
	if !r.open {
		return
	}
	$if !windows {
		if r.addr != unsafe { nil } && r.res_len > 0 {
			unsafe { C.munmap(r.addr, uint(r.res_len)) }
		}
	} $else {
		if r.addr != unsafe { nil } {
			C.VirtualFree(r.addr, 0, win_mem_release)
		}
	}
	if r.has_budget_lease {
		r.budget_lease.close()
	}
	r = VirtualRegion{
		ever_opened: true
	}
}

// destroy is an idempotent alias for close().
pub fn (mut r VirtualRegion) destroy() {
	r.close()
}

// advise_mapping applies non-destructive PagePolicy to an open mapped.Mapping with explicit FallbackPolicy.
// Rejects portable-copy mappings under .fail_closed or reports fallback_used under .allow_fallback.
pub fn advise_mapping(m &mapped.Mapping, policy PagePolicy, fallback FallbackPolicy) !OperationOutcome {
	return advise_mapping_range(m, 0, m.len(), policy, fallback)
}

// advise_mapping_range applies non-destructive PagePolicy to [offset, offset + byte_len) of an open mapped.Mapping.
pub fn advise_mapping_range(m &mapped.Mapping, offset u64, byte_len u64, policy PagePolicy, fallback FallbackPolicy) !OperationOutcome {
	if policy == .unset || fallback == .unset {
		return errors.new_literal(err_invalid_options, .invalid_input, 'invalid mapping advise options')
	}
	if !m.is_open() {
		return errors.new_literal(err_closed, .closed, 'mapping is closed')
	}
	m_len := m.len()
	if offset > m_len || byte_len > m_len - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'advise mapping range out of bounds')
	}
	if !m.is_os_mapped() {
		if fallback == .fail_closed {
			return errors.new_literal(err_unsupported, .unsupported, 'madvise unsupported on portable mapping')
		}
		return OperationOutcome{
			applied:       false
			fallback_used: true
		}
	}
	base_addr := unsafe { m.raw_addr() }
	return apply_madvise_range(base_addr, m.page_size(), offset, byte_len, page_policy_to_madvise(policy),
		fallback)
}
