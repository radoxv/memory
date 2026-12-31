module virtual

import memory
import memory.mapped
import os
import base.errors
import base.resources

fn box_region(r VirtualRegion) &VirtualRegion {
	mut p := unsafe { &VirtualRegion(vcalloc(int(sizeof(VirtualRegion)))) }
	if p == unsafe { nil } {
		panic('test region allocation failed')
	}
	unsafe {
		*p = r
	}
	return p
}

fn free_region(mut r &VirtualRegion) {
	r.close()
	unsafe { free(voidptr(r)) }
}

fn box_mut_view(v memory.MutView[u8]) &memory.MutView[u8] {
	mut p := unsafe { &memory.MutView[u8](vcalloc(int(sizeof(memory.MutView[u8])))) }
	if p == unsafe { nil } {
		panic('test view allocation failed')
	}
	unsafe {
		*p = v
	}
	return p
}

fn free_mut_view(v &memory.MutView[u8]) {
	unsafe { free(voidptr(v)) }
}

fn make_temp_path(seq int) string {
	pid := os.getpid()
	tmp := os.temp_dir()
	sep := $if windows { '\\' } $else { '/' }
	res := if tmp.ends_with('/') || tmp.ends_with('\\') {
		'${tmp}rad_ox_virtual_test_${pid}_${seq}.bin'
	} else {
		'${tmp}${sep}rad_ox_virtual_test_${pid}_${seq}.bin'
	}
	unsafe { tmp.free() }
	return res
}

fn cleanup_temp_file(path string) {
	if os.exists(path) {
		os.rm(path) or { unsafe { err.free() } }
	}
	unsafe { path.free() }
}

fn test_probe_capabilities() {
	caps := probe_capabilities()
	assert caps.page_size == mapped.page_size()
	assert caps.page_size >= 4096
	assert memory.is_power_of_two(caps.page_size)
	$if linux {
		assert caps.supports_madvise
	}
}

fn test_sysfs_probe_rejects_final_symlink() ! {
	$if linux {
		path := make_temp_path(2)
		link := make_temp_path(3)
		defer {
			cleanup_temp_file(link)
			cleanup_temp_file(path)
		}
		os.write_file(path, '1\n')!
		os.symlink(path, link)!
		assert read_sysfs_positive_u64(&char(path.str))
		assert !read_sysfs_positive_u64(&char(link.str))
	}
}

fn test_unset_reserve_options_fail_closed() {
	bad_opts := [
		ReserveOptions{},
		ReserveOptions{
			byte_len:   0
			page_class: .standard
			fallback:   .fail_closed
		},
		ReserveOptions{
			byte_len:   4096
			page_class: .unset
			fallback:   .fail_closed
		},
		ReserveOptions{
			byte_len:   4096
			page_class: .standard
			fallback:   .unset
		},
	]!
	for o in bad_opts {
		if mut r := reserve(o) {
			r.close()
			assert false, 'expected unset ReserveOptions to fail'
		} else {
			assert err.code() == err_invalid_options
			assert errors.category_of(err) == .invalid_input
			errors.destroy_error(err)
		}
	}
}

fn test_standard_reserve_rw_and_bounds() ! {
	pg := mapped.page_size()
	mut reg := box_region(reserve(ReserveOptions{
		byte_len:   100
		page_class: .standard
		fallback:   .fail_closed
	})!)
	defer {
		free_region(mut reg)
	}

	assert reg.is_open()
	assert reg.requested_len() == 100
	assert reg.reserved_len() == pg
	assert reg.page_size() == pg
	assert reg.requested_page_class() == .standard
	assert reg.actual_page_class() == .standard
	assert !reg.used_fallback()

	mut mv := box_mut_view(reg.mut_view(0, 100)!)
	mv.set(0, 42)!
	mv.set(99, 77)!
	free_mut_view(mv)

	rv := reg.view(0, 100)!
	assert rv.at(0)! == 42
	assert rv.at(99)! == 77

	empty_v := reg.view(100, 0)!
	assert empty_v.len() == 0

	// Boundary isolation: reserved_len() > requested_len(), but view past requested_len() must fail.
	if _ := reg.view(100, 1) {
		assert false, 'expected view past requested_len to fail'
	} else {
		assert err.code() == err_out_of_bounds
		errors.destroy_error(err)
	}
	if _ := reg.mut_view(100, 1) {
		assert false, 'expected mut_view past requested_len to fail'
	} else {
		assert err.code() == err_out_of_bounds
		errors.destroy_error(err)
	}
}

fn test_advise_and_discard() ! {
	pg := mapped.page_size()
	mut reg := box_region(reserve(ReserveOptions{
		byte_len:   pg * 2
		page_class: .standard
		fallback:   .fail_closed
	})!)
	defer {
		free_region(mut reg)
	}

	policies := [PagePolicy.normal, .sequential, .random, .will_need]!
	for p in policies {
		out := reg.advise(p, .allow_fallback)!
		assert out.applied != out.fallback_used
	}

	out_range := reg.advise_range(pg, pg, .sequential, .allow_fallback)!
	assert out_range.applied != out_range.fallback_used

	if probe_capabilities().supports_madvise {
		unaligned_adv := reg.advise_range(17, 64, .sequential, .fail_closed)!
		assert unaligned_adv.applied && !unaligned_adv.fallback_used
	}

	if _ := reg.advise(.unset, .allow_fallback) {
		assert false, 'expected unset PagePolicy to fail'
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if _ := reg.advise(.normal, .unset) {
		assert false, 'expected unset FallbackPolicy to fail'
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if _ := reg.advise_range(pg * 2, 1, .normal, .allow_fallback) {
		assert false, 'expected out of bounds advise_range to fail'
	} else {
		assert err.code() == err_out_of_bounds
		errors.destroy_error(err)
	}

	// Write non-zero bytes, then discard.
	mut mv := box_mut_view(reg.mut_view(0, pg)!)
	mv.set(0, 0xAB)!
	mv.set(int(pg - 1), 0xCD)!

	d_out := reg.discard(.allow_fallback)!
	assert d_out.applied != d_out.fallback_used
	$if linux {
		if d_out.applied {
			rv := reg.view(0, pg)!
			assert rv.at(0)! == 0
			assert rv.at(int(pg - 1))! == 0
		}
	}

	// Also test discard_range.
	mv.set(0, 0xEF)!
	free_mut_view(mv)
	dr_out := reg.discard_range(0, pg, .allow_fallback)!
	assert dr_out.applied != dr_out.fallback_used

	$if linux {
		adv_fc := reg.advise(.sequential, .fail_closed)!
		assert adv_fc.applied && !adv_fc.fallback_used

		disc_fc := reg.discard(.fail_closed)!
		assert disc_fc.applied && !disc_fc.fallback_used

		// 2-page region: discard_range(0, 100, .fail_closed) clears page 0 and leaves page 1 untouched.
		mut mv_p0 := box_mut_view(reg.mut_view(0, pg)!)
		mv_p0.set(0, 0x11)!
		mv_p0.set(100, 0x22)!
		free_mut_view(mv_p0)
		mut mv_p1 := box_mut_view(reg.mut_view(pg, pg)!)
		mv_p1.set(0, 0x33)!
		mv_p1.set(int(pg - 1), 0x44)!
		free_mut_view(mv_p1)

		dr_fc := reg.discard_range(0, 100, .fail_closed)!
		assert dr_fc.applied && !dr_fc.fallback_used

		rv_p0 := reg.view(0, pg)!
		assert rv_p0.at(0)! == 0
		assert rv_p0.at(100)! == 0
		rv_p1 := reg.view(pg, pg)!
		assert rv_p1.at(0)! == 0x33
		assert rv_p1.at(int(pg - 1))! == 0x44
	}

	if _ := reg.discard(.unset) {
		assert false, 'expected unset discard fallback to fail'
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
}

fn test_huge_page_overflow_plan_selection() ! {
	std_pg := mapped.page_size()
	near_max := u64(max_int) - std_pg

	// Under .fail_closed, rounding near_max up to huge_2m overflows max_int.
	if _ := plan_reservation(ReserveOptions{
		byte_len:   near_max
		page_class: .huge_2m
		fallback:   .fail_closed
	}, std_pg) {
		assert false, 'expected huge_2m overflow under fail_closed'
	} else {
		assert err.code() == err_overflow
		errors.destroy_error(err)
	}

	// Under .allow_fallback, it falls back cleanly to standard page rounding without allocating gigabytes.
	plan := plan_reservation(ReserveOptions{
		byte_len:   near_max
		page_class: .huge_2m
		fallback:   .allow_fallback
	}, std_pg)!
	assert !plan.try_huge
	assert plan.fallback_only
	assert plan.target_pg == std_pg
	assert plan.res_len <= u64(max_int)
	assert plan.res_len >= near_max
}

fn test_uninitialized_vs_closed_region_errors() ! {
	mut uninit := VirtualRegion{}
	uninit.close()
	assert !uninit.is_open()

	if _ := uninit.view(0, 1) {
		assert false, 'expected err_uninitialized on zero-value view'
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := uninit.mut_view(0, 1) {
		assert false, 'expected err_uninitialized on zero-value mut_view'
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := uninit.advise(.normal, .allow_fallback) {
		assert false, 'expected err_uninitialized on zero-value advise'
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := uninit.advise_range(0, 1, .normal, .allow_fallback) {
		assert false, 'expected err_uninitialized on zero-value advise_range'
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := uninit.discard(.allow_fallback) {
		assert false, 'expected err_uninitialized on zero-value discard'
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := uninit.discard_range(0, 1, .allow_fallback) {
		assert false, 'expected err_uninitialized on zero-value discard_range'
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	n0 := new_numa_node(0)!
	if _ := uninit.bind(n0, .allow_fallback) {
		assert false, 'expected err_uninitialized on zero-value bind'
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
}

fn test_huge_pages_capability_and_fallback() ! {
	caps := probe_capabilities()

	if mut r2 := reserve(ReserveOptions{
		byte_len:   4096
		page_class: .huge_2m
		fallback:   .fail_closed
	}) {
		assert caps.supports_huge_2m
		assert r2.actual_page_class() == .huge_2m
		assert !r2.used_fallback()
		r2.close()
	} else {
		assert err.code() == err_unsupported
		errors.destroy_error(err)
	}

	mut r2_fb := reserve(ReserveOptions{
		byte_len:   4096
		page_class: .huge_2m
		fallback:   .allow_fallback
	})!
	assert r2_fb.requested_page_class() == .huge_2m
	if !caps.supports_huge_2m {
		assert r2_fb.actual_page_class() == .standard
		assert r2_fb.used_fallback()
		assert r2_fb.reserved_len() == mapped.page_size()
	}
	r2_fb.close()

	mut r1g_fb := reserve(ReserveOptions{
		byte_len:   4096
		page_class: .huge_1g
		fallback:   .allow_fallback
	})!
	assert r1g_fb.requested_page_class() == .huge_1g
	if !caps.supports_huge_1g {
		assert r1g_fb.actual_page_class() == .standard
		assert r1g_fb.used_fallback()
	}
	r1g_fb.close()
}

fn test_advise_mapping_os_and_portable() ! {
	path := make_temp_path(1)
	defer {
		cleanup_temp_file(path)
	}
	mut os_m := mapped.create(path, 64, mapped.OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	})!
	if os_m.is_os_mapped() {
		out := advise_mapping(&os_m, .sequential, .allow_fallback)!
		assert out.applied != out.fallback_used
		out_r := advise_mapping_range(&os_m, 16, 32, .will_need, .allow_fallback)!
		assert out_r.applied != out_r.fallback_used
	}
	os_m.close()

	// Closed mapping must fail with err_closed.
	if _ := advise_mapping(&os_m, .sequential, .allow_fallback) {
		assert false, 'expected closed mapping advise to fail'
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}

	// Portable mapping must reject .fail_closed and report fallback under .allow_fallback.
	mut port_m := mapped.open_portable(path, .read_only)!
	defer {
		port_m.close()
	}
	assert !port_m.is_os_mapped()

	if _ := advise_mapping(&port_m, .sequential, .fail_closed) {
		assert false, 'expected portable advise with fail_closed to fail'
	} else {
		assert err.code() == err_unsupported
		errors.destroy_error(err)
	}

	port_out := advise_mapping(&port_m, .sequential, .allow_fallback)!
	assert !port_out.applied
	assert port_out.fallback_used

	if _ := advise_mapping_range(&port_m, 64, 1, .sequential, .allow_fallback) {
		assert false, 'expected OOB advise_mapping_range to fail'
	} else {
		assert err.code() == err_out_of_bounds
		errors.destroy_error(err)
	}
}

fn test_numa_node_and_bind() ! {
	zero_n := NumaNode{}
	assert !zero_n.is_valid()
	assert zero_n.id() == -1

	if _ := new_numa_node(-1) {
		assert false, 'expected negative numa node id to fail'
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}

	n0 := new_numa_node(0)!
	assert n0.is_valid()
	assert n0.id() == 0

	assert node_of(-1) == none
	caps := probe_capabilities()
	if caps.supports_numa_query {
		q0 := node_of(0) or {
			assert false, 'expected node_of(0) when supports_numa_query is true'
			NumaNode{}
		}
		assert q0.is_valid()
	}

	mut reg := reserve(ReserveOptions{
		byte_len:   4096
		page_class: .standard
		fallback:   .fail_closed
	})!
	defer {
		reg.close()
	}

	b_out := reg.bind(n0, .allow_fallback)!
	assert b_out.applied != b_out.fallback_used

	if _ := reg.bind(zero_n, .allow_fallback) {
		assert false, 'expected invalid NumaNode bind to fail'
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if _ := reg.bind(n0, .unset) {
		assert false, 'expected unset fallback bind to fail'
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
}

fn test_reserve_with_budget_and_close_idempotence() ! {
	pg := mapped.page_size()
	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(pg)
			hard: resources.finite_limit(pg)
		}
		max_active_leases: 2
	})!
	defer {
		budget.destroy()
	}

	mut reg := reserve_with_budget(ReserveOptions{
		byte_len:   64
		page_class: .standard
		fallback:   .fail_closed
	}, mut budget)!
	assert budget.used() == pg
	assert budget.active_leases() == 1

	// Second reservation exceeds budget -> must fail and roll back cleanly.
	if mut reg2 := reserve_with_budget(ReserveOptions{
		byte_len:   64
		page_class: .standard
		fallback:   .fail_closed
	}, mut budget) {
		reg2.close()
		assert false, 'expected budget exceeded'
	} else {
		assert err.code() == err_budget_exceeded
		assert errors.category_of(err) == .limit_exceeded
		errors.destroy_error(err)
	}
	assert budget.used() == pg
	assert budget.active_leases() == 1

	reg.close()
	reg.destroy()
	assert !reg.is_open()
	assert reg.requested_len() == 0
	assert reg.reserved_len() == 0
	assert reg.page_size() == 0
	assert reg.requested_page_class() == .unset
	assert reg.actual_page_class() == .unset
	assert !reg.used_fallback()
	assert budget.used() == 0
	assert budget.active_leases() == 0

	// Post-close operations must fail with err_closed.
	if _ := reg.view(0, 1) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	if _ := reg.mut_view(0, 1) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	if _ := reg.advise(.normal, .allow_fallback) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	if _ := reg.discard(.allow_fallback) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	n0 := new_numa_node(0)!
	if _ := reg.bind(n0, .allow_fallback) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
}

fn test_node_of_and_ascii_int_max_int_no_truncation() {
	assert node_of(max_int) == none
	$if linux {
		mut buf := [96]u8{}
		n := write_ascii_nonneg_int(mut buf, 0, max_int)
		expected := if sizeof(int) == 8 { '9223372036854775807' } else { '2147483647' }
		assert n == expected.len
		for i := 0; i < expected.len; i++ {
			assert buf[i] == expected[i]
		}
	}
}
