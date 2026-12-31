module mapped

import os
import base.errors
import base.resources

fn box_mapping(m Mapping) &Mapping {
	mut p := unsafe { &Mapping(vcalloc(int(sizeof(Mapping)))) }
	if p == unsafe { nil } {
		panic('test mapping allocation failed')
	}
	unsafe {
		*p = m
	}
	return p
}

fn free_mapping(mut m &Mapping) {
	m.close()
	unsafe { free(voidptr(m)) }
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
		'${tmp}rad_ox_mapped_test_${pid}_${seq}.bin'
	} else {
		'${tmp}${sep}rad_ox_mapped_test_${pid}_${seq}.bin'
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

fn read_all_bytes(path string, byte_len int) ![]u8 {
	mut m := open(path, .read_only)!
	defer {
		m.close()
	}
	mut buf := []u8{len: byte_len}
	mut ok := false
	defer {
		if !ok {
			unsafe { buf.free() }
		}
	}
	n := m.copy_into(0, mut buf)!
	assert n == byte_len
	ok = true
	return buf
}

fn test_page_size_and_options_validation() ! {
	pg := page_size()
	assert pg >= 4096
	assert (pg & (pg - 1)) == 0

	bad_opts := [
		OpenOptions{},
		OpenOptions{
			access:   .read_only
			fallback: .unset
		},
		OpenOptions{
			access:   .unset
			fallback: .fail_closed
		},
	]!
	for o in bad_opts {
		if _ := o.validate() {
			assert false
		} else {
			assert err.code() == err_invalid_options
			errors.destroy_error(err)
		}
		if _ := open_with_options('some_file.bin', o) {
			assert false
		} else {
			assert err.code() == err_invalid_options
			errors.destroy_error(err)
		}
	}

	if _ := open('', .read_only) {
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if _ := open_portable('', .read_only) {
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if _ := open_portable('some_file.bin', .unset) {
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}

	path := make_temp_path(1)
	defer {
		cleanup_temp_file(path)
	}

	rw_opts := OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	}
	if _ := create('', 64, rw_opts) {
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if _ := create(path, 0, rw_opts) {
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if _ := create(path, 64, OpenOptions{ access: .read_only, fallback: .fail_closed }) {
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if _ := create(path, 64, OpenOptions{ access: .copy_on_write, fallback: .fail_closed }) {
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if _ := create(path, u64(max_int) + 1, rw_opts) {
		assert false
	} else {
		assert err.code() == err_overflow
		errors.destroy_error(err)
	}
}

fn test_open_missing_and_empty_file() ! {
	missing := make_temp_path(2)
	defer {
		cleanup_temp_file(missing)
	}
	if _ := open(missing, .read_only) {
		assert false
	} else {
		assert err.code() == err_not_found
		errors.destroy_error(err)
	}
	if _ := open_portable(missing, .read_only) {
		assert false
	} else {
		assert err.code() == err_not_found
		errors.destroy_error(err)
	}

	empty := make_temp_path(3)
	defer {
		cleanup_temp_file(empty)
	}
	os.write_file(empty, '')!
	if _ := open(empty, .read_only) {
		assert false
	} else {
		assert err.code() == err_empty_file
		errors.destroy_error(err)
	}
	if _ := open_portable(empty, .read_only) {
		assert false
	} else {
		assert err.code() == err_empty_file
		errors.destroy_error(err)
	}
}

fn test_read_only_rejects_mut_view_and_flush() ! {
	path := make_temp_path(4)
	defer {
		cleanup_temp_file(path)
	}

	mut cm := create(path, 64, OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	})!
	cm.close()

	mut ro := open(path, .read_only)!
	defer {
		ro.close()
	}
	assert ro.is_open()
	assert ro.len() == 64
	assert ro.access() == .read_only

	if _ := ro.mut_view(0, 8) {
		assert false
	} else {
		assert err.code() == err_read_only
		errors.destroy_error(err)
	}
	if _ := ro.flush() {
		assert false
	} else {
		assert err.code() == err_read_only
		errors.destroy_error(err)
	}
	if _ := ro.flush_range(0, 8) {
		assert false
	} else {
		assert err.code() == err_read_only
		errors.destroy_error(err)
	}

	v := ro.view(0, 64)!
	assert v.len() == 64
	mut dst := []u8{len: 16}
	defer {
		unsafe { dst.free() }
	}
	copied := ro.copy_into(0, mut dst)!
	assert copied == 16
}

fn test_read_write_flush_and_flush_range_persists() ! {
	path := make_temp_path(5)
	defer {
		cleanup_temp_file(path)
	}

	mut rw := box_mapping(create(path, 64, OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	})!)
	defer {
		free_mapping(mut rw)
	}
	mut mv1 := box_mut_view(rw.mut_view(0, 5)!)
	for i := 0; i < 5; i++ {
		mv1.set(i, u8(i + 1))!
	}
	free_mut_view(mv1)
	rw.flush_range(0, 5)!

	mut mv2 := box_mut_view(rw.mut_view(32, 3)!)
	mv2.set(0, 9)!
	mv2.set(1, 8)!
	mv2.set(2, 7)!
	free_mut_view(mv2)
	rw.flush()!
	rw.close()

	mut ro := box_mapping(open(path, .read_only)!)
	defer {
		free_mapping(mut ro)
	}
	v := ro.view(0, 64)!
	for i := 0; i < 5; i++ {
		assert v.at(i)! == u8(i + 1)
	}
	assert v.at(32)! == 9
	assert v.at(33)! == 8
	assert v.at(34)! == 7
}

fn test_os_mapped_flush_range_unaligned_offset_persists() ! {
	path := make_temp_path(55)
	defer {
		cleanup_temp_file(path)
	}

	mut rw := box_mapping(create(path, 64, OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	})!)
	defer {
		free_mapping(mut rw)
	}
	assert rw.is_os_mapped()
	mut mv := box_mut_view(rw.mut_view(7, 13)!)
	for i := 0; i < 13; i++ {
		mv.set(i, u8(0x40 + i))!
	}
	free_mut_view(mv)
	rw.flush_range(7, 13)!
	rw.close()

	mut ro := box_mapping(open(path, .read_only)!)
	defer {
		free_mapping(mut ro)
	}
	v := ro.view(0, 64)!
	assert v.at(6)! == 0
	for i := 0; i < 13; i++ {
		assert v.at(7 + i)! == u8(0x40 + i)
	}
	assert v.at(20)! == 0
}

fn test_copy_on_write_isolation() ! {
	path := make_temp_path(6)
	defer {
		cleanup_temp_file(path)
	}

	mut rw := box_mapping(create(path, 16, OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	})!)
	defer {
		free_mapping(mut rw)
	}
	mut init_mv := box_mut_view(rw.mut_view(0, 4)!)
	init_mv.set(0, 10)!
	init_mv.set(1, 20)!
	init_mv.set(2, 30)!
	init_mv.set(3, 40)!
	free_mut_view(init_mv)
	rw.flush()!
	rw.close()

	mut cow := box_mapping(open(path, .copy_on_write)!)
	defer {
		free_mapping(mut cow)
	}
	mut mv := box_mut_view(cow.mut_view(0, 4)!)
	mv.set(0, 99)!
	free_mut_view(mv)
	assert cow.view(0, 4)!.at(0)! == 99

	if _ := cow.flush() {
		assert false
	} else {
		assert err.code() == err_read_only
		errors.destroy_error(err)
	}
	cow.close()

	mut ro := box_mapping(open(path, .read_only)!)
	defer {
		free_mapping(mut ro)
	}
	assert ro.view(0, 4)!.at(0)! == 10
}

fn test_multipage_pageview_partition_and_bounds() ! {
	path := make_temp_path(7)
	defer {
		cleanup_temp_file(path)
	}

	pg := page_size()
	total := pg + 17

	mut rw := box_mapping(create(path, total, OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	})!)
	defer {
		free_mapping(mut rw)
	}
	mut mv := box_mut_view(rw.mut_view(0, total)!)
	for i := 0; i < int(total); i++ {
		mv.set(i, u8((i * 13 + 7) & 0xff))!
	}
	free_mut_view(mv)
	rw.flush()!
	rw.close()

	mut ro := box_mapping(open(path, .read_only)!)
	defer {
		free_mapping(mut ro)
	}
	assert ro.page_count() == 2
	assert ro.page_size() == pg

	pv0 := ro.page_view(0)!
	pv1 := ro.page_view(1)!
	assert pv0.is_valid()
	assert pv1.is_valid()
	assert pv0.page_index() == 0
	assert pv0.file_offset() == 0
	assert pv0.len() == int(pg)
	assert pv1.page_index() == 1
	assert pv1.file_offset() == pg
	assert pv1.len() == 17

	mut p0_buf := []u8{len: pv0.len()}
	mut p1_buf := []u8{len: pv1.len()}
	defer {
		unsafe {
			p0_buf.free()
			p1_buf.free()
		}
	}
	assert pv0.copy_into(mut p0_buf)! == int(pg)
	assert pv1.copy_into(mut p1_buf)! == 17

	v0 := pv0.as_view()!
	v1 := pv1.as_view()!
	for i := 0; i < int(pg); i++ {
		expected := u8((i * 13 + 7) & 0xff)
		assert pv0.at(i)! == expected
		assert v0.at(i)! == expected
		assert p0_buf[i] == expected
	}
	for i := 0; i < 17; i++ {
		expected := u8(((int(pg) + i) * 13 + 7) & 0xff)
		assert pv1.at(i)! == expected
		assert v1.at(i)! == expected
		assert p1_buf[i] == expected
	}

	if _ := ro.page_view(2) {
		assert false
	} else {
		assert err.code() == err_out_of_bounds
		errors.destroy_error(err)
	}
	if _ := pv1.at(17) {
		assert false
	} else {
		assert err.code() == err_out_of_bounds
		errors.destroy_error(err)
	}
	if _ := ro.view(total, 1) {
		assert false
	} else {
		assert err.code() == err_out_of_bounds
		errors.destroy_error(err)
	}
	empty_v := ro.view(total, 0)!
	assert empty_v.is_valid()
	assert empty_v.is_empty()

	zero_pv := PageView{}
	assert !zero_pv.is_valid()
	if _ := zero_pv.at(0) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zero_pv.as_view() {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zero_pv.copy_into(mut p1_buf) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
}

fn test_portable_backend_unflushed_vs_flushed() ! {
	path := make_temp_path(8)
	defer {
		cleanup_temp_file(path)
	}

	mut rw := box_mapping(create(path, 16, OpenOptions{
		access:   .read_write
		fallback: .portable_copy
	})!)
	defer {
		free_mapping(mut rw)
	}
	mut init_mv := box_mut_view(rw.mut_view(0, 4)!)
	init_mv.set(0, 10)!
	init_mv.set(1, 20)!
	init_mv.set(2, 30)!
	init_mv.set(3, 40)!
	free_mut_view(init_mv)
	rw.flush()!
	rw.close()

	mut pm := box_mapping(open_portable(path, .read_write)!)
	defer {
		free_mapping(mut pm)
	}
	assert pm.is_open()
	assert !pm.is_os_mapped()
	mut mv1 := box_mut_view(pm.mut_view(0, 4)!)
	mv1.set(0, 99)!
	free_mut_view(mv1)
	assert pm.view(0, 4)!.at(0)! == 99
	// Close without flush: portable copy discards unflushed writes.
	pm.close()

	mut disk1 := read_all_bytes(path, 16)!
	assert disk1[0] == 10
	unsafe { disk1.free() }

	mut pm2 := box_mapping(open_portable(path, .read_write)!)
	defer {
		free_mapping(mut pm2)
	}
	mut mv2 := box_mut_view(pm2.mut_view(1, 3)!)
	mv2.set(0, 7)!
	mv2.set(1, 8)!
	mv2.set(2, 9)!
	free_mut_view(mv2)
	pm2.flush_range(1, 3)!
	pm2.close()

	mut disk2 := read_all_bytes(path, 16)!
	assert disk2[0] == 10
	assert disk2[1] == 7
	assert disk2[2] == 8
	assert disk2[3] == 9
	unsafe { disk2.free() }
}

fn test_verify_file_size_and_truncation() ! {
	path := make_temp_path(9)
	defer {
		cleanup_temp_file(path)
	}

	mut rw := create(path, 128, OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	})!
	rw.close()

	mut pm := open_portable(path, .read_only)!
	assert pm.verify_file_size()! == 128
	os.truncate(path, 32)!
	if _ := pm.verify_file_size() {
		assert false
	} else {
		assert err.code() == err_truncated
		errors.destroy_error(err)
	}
	pm.close()

	$if !windows {
		path2 := make_temp_path(10)
		defer {
			cleanup_temp_file(path2)
		}
		mut rw2 := create(path2, 128, OpenOptions{
			access:   .read_write
			fallback: .fail_closed
		})!
		rw2.close()

		mut os_m := open(path2, .read_only)!
		defer {
			os_m.close()
		}
		assert os_m.verify_file_size()! == 128
		os.truncate(path2, 32)!
		if _ := os_m.verify_file_size() {
			assert false
		} else {
			assert err.code() == err_truncated
			errors.destroy_error(err)
		}
	}
}

fn test_budget_open_create_and_denial() ! {
	path1 := make_temp_path(11)
	path2 := make_temp_path(12)
	defer {
		cleanup_temp_file(path1)
		cleanup_temp_file(path2)
	}

	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(128)
			hard: resources.finite_limit(128)
		}
		max_active_leases: 16
	})!
	defer {
		budget.destroy()
	}

	rw_opts := OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	}
	mut m1 := create_with_budget(path1, 64, rw_opts, mut budget)!
	assert budget.used() == 64

	if _ := create_with_budget(path2, 128, rw_opts, mut budget) {
		assert false
	} else {
		assert err.code() == err_budget_exceeded
		errors.destroy_error(err)
	}
	assert budget.used() == 64

	m1.close()
	assert budget.used() == 0

	mut m2 := open_with_budget(path1, OpenOptions{
		access:   .read_only
		fallback: .fail_closed
	}, mut budget)!
	assert budget.used() == 64
	m2.close()
	assert budget.used() == 0

	mut rw_big := create(path2, 256, rw_opts)!
	rw_big.close()
	if _ := open_with_budget(path2, OpenOptions{
		access:   .read_only
		fallback: .fail_closed
	}, mut budget) {
		assert false
	} else {
		assert err.code() == err_budget_exceeded
		errors.destroy_error(err)
	}
	assert budget.used() == 0
	assert budget.active_leases() == 0

	if _ := open_with_budget(path2, OpenOptions{
		access:   .read_only
		fallback: .portable_copy
	}, mut budget) {
		assert false
	} else {
		assert err.code() == err_budget_exceeded
		errors.destroy_error(err)
	}
	assert budget.used() == 0
	assert budget.active_leases() == 0
}

fn test_close_idempotence_and_post_close_rejected() ! {
	path := make_temp_path(13)
	defer {
		cleanup_temp_file(path)
	}

	mut rw := create(path, 32, OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	})!
	rw.close()
	rw.close()
	rw.destroy()

	assert !rw.is_open()
	assert !rw.is_os_mapped()
	assert rw.len() == 0
	assert rw.access() == .unset
	assert rw.page_size() == 0
	assert rw.page_count() == 0
	assert unsafe { rw.raw_addr() } == unsafe { nil }

	if _ := rw.view(0, 1) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	if _ := rw.mut_view(0, 1) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	if _ := rw.page_view(0) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	if _ := rw.flush() {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	if _ := rw.flush_range(0, 1) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	if _ := rw.verify_file_size() {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	mut dst := []u8{len: 4}
	defer {
		unsafe { dst.free() }
	}
	if _ := rw.copy_into(0, mut dst) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
}

fn verify_nul_path_budget_rejection(nul_path string, rw_opts OpenOptions) ! {
	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(128)
			hard: resources.finite_limit(128)
		}
		max_active_leases: 2
	})!
	defer {
		budget.destroy()
	}
	if mut m := open_with_budget(nul_path, OpenOptions{
		access:   .read_only
		fallback: .fail_closed
	}, mut budget)
	{
		m.close()
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	assert budget.used() == 0
	if mut m := create_with_budget(nul_path, 32, rw_opts, mut budget) {
		m.close()
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	assert budget.used() == 0
}

fn test_path_interior_nul_rejected_and_non_nul_terminated_view() ! {
	path := make_temp_path(14)
	defer {
		cleanup_temp_file(path)
	}

	rw_opts := OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	}
	mut seed := box_mapping(create(path, 16, rw_opts)!)
	mut smv := box_mut_view(seed.mut_view(0, 16)!)
	smv.set(0, 0xA5)!
	free_mut_view(smv)
	seed.flush()!
	free_mapping(mut seed)

	// Build a path containing an interior NUL: "<existing_path>\0x".
	mut nul_buf := []u8{len: path.len + 2, cap: path.len + 2}
	defer {
		unsafe { nul_buf.free() }
	}
	for i := 0; i < path.len; i++ {
		nul_buf[i] = path[i]
	}
	nul_buf[path.len] = 0
	nul_buf[path.len + 1] = `x`
	nul_path := unsafe { tos(nul_buf.data, nul_buf.len) }

	if mut m := open(nul_path, .read_only) {
		m.close()
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if mut m := open_with_options(nul_path, OpenOptions{
		access:   .read_only
		fallback: .portable_copy
	})
	{
		m.close()
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if mut m := open_portable(nul_path, .read_only) {
		m.close()
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if mut m := create(nul_path, 32, rw_opts) {
		m.close()
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}

	verify_nul_path_budget_rejection(nul_path, rw_opts)!

	// Original file must remain intact (exact length 16 and sentinel byte 0xA5 preserved).
	mut verify_len := box_mapping(open(path, .read_only)!)
	assert verify_len.verify_file_size()! == 16
	assert verify_len.view(0, 16)!.at(0)! == 0xA5
	free_mapping(mut verify_len)

	// Paths >= 4096 bytes fail closed on POSIX without heap allocation.
	$if !windows {
		mut long_buf := []u8{len: 4096, cap: 4096, init: `a`}
		defer {
			unsafe { long_buf.free() }
		}
		long_buf[0] = `/`
		long_path := unsafe { tos(long_buf.data, long_buf.len) }
		if mut m := open(long_path, .read_only) {
			m.close()
			assert false
		} else {
			assert err.code() == err_io_failed
			errors.destroy_error(err)
		}
	}

	// Non-NUL-terminated exact-size heap view must not read out-of-bounds under ASan/LSan.
	raw_path := unsafe { vcalloc(path.len) }
	if raw_path == unsafe { nil } {
		panic('test raw path alloc failed')
	}
	defer {
		unsafe { free(raw_path) }
	}
	unsafe { vmemcpy(raw_path, path.str, path.len) }
	unterminated := unsafe { tos(raw_path, path.len) }

	mut m_ro := box_mapping(open(unterminated, .read_only)!)
	assert m_ro.view(0, 16)!.at(0)! == 0xA5
	free_mapping(mut m_ro)

	mut m_port := box_mapping(open_portable(unterminated, .read_only)!)
	assert m_port.view(0, 16)!.at(0)! == 0xA5
	free_mapping(mut m_port)

	mut m_cr := box_mapping(create(unterminated, 24, rw_opts)!)
	assert m_cr.len() == 24
	free_mapping(mut m_cr)
}

fn test_mapping_rejects_final_symlink_without_truncating_target() ! {
	$if !windows {
		path := make_temp_path(15)
		link := make_temp_path(16)
		defer {
			cleanup_temp_file(link)
			cleanup_temp_file(path)
		}
		os.write_file(path, 'abc')!
		os.symlink(path, link)!
		if mut m := open(link, .read_only) {
			m.close()
			assert false
		} else {
			assert err.code() == err_io_failed
			errors.destroy_error(err)
		}
		if mut m := open_window_portable(link, .read_write, 0, 3) {
			m.close()
			assert false
		} else {
			assert err.code() == err_io_failed
			errors.destroy_error(err)
		}
		if mut m := create(link, 16, OpenOptions{
			access:   .read_write
			fallback: .portable_copy
		}) {
			m.close()
			assert false
		} else {
			assert err.code() == err_io_failed
			errors.destroy_error(err)
		}
		mut target := open(path, .read_only)!
		defer {
			target.close()
		}
		assert target.len() == 3
		assert read_mapped_byte(target, 0, 3, 0)! == `a`
	}
}

fn test_window_options_and_align_window_fail_closed() ! {
	gran := allocation_granularity()
	assert gran >= page_size()
	assert gran > 0 && (gran & (gran - 1)) == 0

	// Zero / unset / zero-len / unaligned / overflow WindowOptions fail closed.
	zero_opts := WindowOptions{}
	if _ := zero_opts.validate() {
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	unaligned := WindowOptions{
		access:   .read_only
		fallback: .fail_closed
		offset:   1
		byte_len: 64
	}
	if _ := unaligned.validate() {
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	overflowed := WindowOptions{
		access:   .read_only
		fallback: .fail_closed
		offset:   u64(max_i64) - gran + 1
		byte_len: gran
	}
	if _ := overflowed.validate() {
		assert false
	} else {
		assert err.code() == err_overflow
		errors.destroy_error(err)
	}

	// align_window aligns down to allocation_granularity and tracks inner_offset.
	aw := align_window(gran + 37, 128)!
	assert aw.offset == gran
	assert aw.inner_offset == 37
	assert aw.byte_len == 165
	if _ := align_window(0, 0) {
		assert false
	} else {
		assert err.code() == err_invalid_options
		errors.destroy_error(err)
	}
	if _ := align_window(u64(max_i64), 1) {
		assert false
	} else {
		assert err.code() == err_overflow
		errors.destroy_error(err)
	}
}

fn read_mapped_byte(m &Mapping, off u64, span u64, idx int) !int {
	v := m.view(off, span)!
	b := v.at(idx)!
	return int(b)
}

fn test_open_window_read_write_portable_and_budget() ! {
	gran := allocation_granularity()
	total_size := gran * 3
	path := make_temp_path(21)
	defer {
		cleanup_temp_file(path)
	}
	rw_opts := OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	}
	mut full := box_mapping(create(path, total_size, rw_opts)!)
	mut mv := box_mut_view(full.mut_view(0, total_size)!)
	mv.set(int(gran), 0x42)!
	mv.set(int(gran + 7), 0x77)!
	mv.set(int(gran * 2 - 1), 0x99)!
	free_mut_view(mv)
	full.flush()!
	free_mapping(mut full)

	// Map middle page window with explicit budget.
	mut b := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(gran)
			hard: resources.finite_limit(gran)
		}
		max_active_leases: 4
	})!
	defer {
		b.destroy()
	}
	mut win := box_mapping(open_window_with_budget(path, WindowOptions{
		access:   .read_write
		fallback: .fail_closed
		offset:   gran
		byte_len: gran
	}, mut b)!)
	assert win.file_offset() == gran
	assert win.len() == gran
	assert b.used() == gran
	b0 := read_mapped_byte(win, 0, 8, 0)!
	b7 := read_mapped_byte(win, 0, 8, 7)!
	assert b0 == 0x42
	assert b7 == 0x77
	pv := win.page_view(0)!
	assert pv.file_offset() == gran
	assert win.verify_file_size()! == total_size

	// Out-of-bounds window past EOF fails closed.
	if mut bad := open_window(path, WindowOptions{
		access:   .read_only
		fallback: .fail_closed
		offset:   gran * 2
		byte_len: gran + 1
	}) {
		bad.close()
		assert false
	} else {
		assert err.code() == err_out_of_bounds
		errors.destroy_error(err)
	}

	// Mutate and flush via OS window, verify via portable window at the same 64-bit offset.
	mut wmv := box_mut_view(win.mut_view(0, 16)!)
	wmv.set(3, 0xAB)!
	free_mut_view(wmv)
	win.flush_range(0, 16)!
	free_mapping(mut win)
	assert b.used() == 0

	mut pwin := box_mapping(open_window_portable(path, .read_write, gran, gran)!)
	assert !pwin.is_os_mapped()
	assert pwin.file_offset() == gran
	pb3 := read_mapped_byte(pwin, 0, 16, 3)!
	assert pb3 == 0xAB
	mut pmv := box_mut_view(pwin.mut_view(4, 4)!)
	pmv.set(0, 0xCD)!
	free_mut_view(pmv)
	pwin.flush_range(4, 4)!
	free_mapping(mut pwin)

	mut verify := box_mapping(open_window(path, WindowOptions{
		access:   .read_only
		fallback: .fail_closed
		offset:   gran
		byte_len: gran
	})!)
	vb4 := read_mapped_byte(verify, 0, 16, 4)!
	assert vb4 == 0xCD
	free_mapping(mut verify)
}

fn test_open_window_sparse_offsets() ! {
	check_sparse_window(u64(0x8000_0000))!
	if sizeof(voidptr) == 8 {
		check_sparse_window(u64(0x1_0000_0000) + allocation_granularity())!
	}
}

fn check_sparse_window(high_off u64) ! {
	$if !windows {
		gran := allocation_granularity()
		if high_off % gran != 0 {
			return
		}
		path := make_temp_path(22)
		defer {
			cleanup_temp_file(path)
		}
		fd := open_cpath_nix(path, C.O_RDWR | C.O_CREAT | C.O_TRUNC, 0o644)
		assert fd >= 0
		trunc_rc := C.ftruncate(fd, i64(high_off + gran))
		C.close(fd)
		assert trunc_rc == 0

		// OS and portable backends must address the same bytes at the sparse file's end.
		mut w_os := box_mapping(open_window(path, WindowOptions{
			access:   .read_write
			fallback: .fail_closed
			offset:   high_off
			byte_len: gran
		})!)
		assert w_os.file_offset() == high_off
		assert w_os.len() == gran
		assert w_os.verify_file_size()! == high_off + gran
		mut mv := box_mut_view(w_os.mut_view(0, 8)!)
		mv.set(0, 0x5A)!
		mv.set(7, 0xC3)!
		free_mut_view(mv)
		w_os.flush_range(0, 8)!
		free_mapping(mut w_os)

		mut w_port := box_mapping(open_window_portable(path, .read_only, high_off, gran)!)
		assert w_port.file_offset() == high_off
		assert w_port.view(0, 8)!.at(0)! == 0x5A
		assert w_port.view(0, 8)!.at(7)! == 0xC3
		os.truncate(path, high_off + gran - 1)!
		if _ := w_port.verify_file_size() {
			assert false
		} else {
			assert err.code() == err_truncated
			errors.destroy_error(err)
		}
		free_mapping(mut w_port)
	}
}
