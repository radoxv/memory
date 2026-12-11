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

fn lcg_next(state u64) u64 {
	return state * u64(6364136223846793005) + u64(1442695040888963407)
}

fn law_temp_path(seq int) string {
	pid := os.getpid()
	tmp := os.temp_dir()
	sep := $if windows { '\\' } $else { '/' }
	res := if tmp.ends_with('/') || tmp.ends_with('\\') {
		'${tmp}rad_ox_virtual_laws_${pid}_${seq}.bin'
	} else {
		'${tmp}${sep}rad_ox_virtual_laws_${pid}_${seq}.bin'
	}
	unsafe { tmp.free() }
	return res
}

fn law_cleanup_file(path string) {
	if os.exists(path) {
		os.rm(path) or { unsafe { err.free() } }
	}
	unsafe { path.free() }
}

fn test_law_page_rounding_and_boundary_isolation() ! {
	pg := mapped.page_size()
	sizes := [u64(1), 13, pg - 1, pg, pg + 1, 3 * pg + 7]!
	for sz in sizes {
		mut reg := box_region(reserve(ReserveOptions{
			byte_len:   sz
			page_class: .standard
			fallback:   .fail_closed
		})!)
		assert reg.requested_len() == sz
		assert reg.reserved_len() >= sz
		assert reg.reserved_len() % pg == 0
		assert reg.reserved_len() - sz < pg

		// Access within [0, sz) must succeed; access at sz must fail.
		mut mv := box_mut_view(reg.mut_view(0, sz)!)
		mv.set(int(sz - 1), 0x5A)!
		free_mut_view(mv)
		rv := reg.view(sz - 1, 1)!
		assert rv.at(0)! == 0x5A

		if _ := reg.view(sz, 1) {
			free_region(mut reg)
			assert false, 'view past requested_len must fail'
		} else {
			assert err.code() == err_out_of_bounds
			errors.destroy_error(err)
		}
		free_region(mut reg)
	}
}

fn test_law_outcome_xor_across_policies() ! {
	pg := mapped.page_size()
	mut reg := reserve(ReserveOptions{
		byte_len:   pg * 2
		page_class: .standard
		fallback:   .fail_closed
	})!

	policies := [PagePolicy.normal, .sequential, .random, .will_need]!
	for p in policies {
		o1 := reg.advise(p, .allow_fallback)!
		assert o1.applied != o1.fallback_used
		o2 := reg.advise_range(0, pg, p, .allow_fallback)!
		assert o2.applied != o2.fallback_used
	}

	d1 := reg.discard(.allow_fallback)!
	assert d1.applied != d1.fallback_used

	n0 := new_numa_node(0)!
	b1 := reg.bind(n0, .allow_fallback)!
	assert b1.applied != b1.fallback_used
	reg.close()

	path := law_temp_path(1)
	defer {
		law_cleanup_file(path)
	}
	mut os_m := mapped.create(path, 128, mapped.OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	})!
	for p in policies {
		om := advise_mapping(&os_m, p, .allow_fallback)!
		assert om.applied != om.fallback_used
	}
	os_m.close()

	mut port_m := mapped.open_portable(path, .read_only)!
	for p in policies {
		pm := advise_mapping(&port_m, p, .allow_fallback)!
		assert !pm.applied && pm.fallback_used
		assert pm.applied != pm.fallback_used
	}
	port_m.close()
}

fn test_law_budget_conservation_fixed_seed() ! {
	pg := mapped.page_size()
	max_pages := u64(4)
	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(pg * max_pages)
			hard: resources.finite_limit(pg * max_pages)
		}
		max_active_leases: 8
	})!
	defer {
		budget.destroy()
	}

	mut regions := []VirtualRegion{len: 8}
	mut expected_sizes := []u64{len: 8}
	mut occupied := []bool{len: 8}
	mut model_used := u64(0)
	defer {
		for i in 0 .. 8 {
			if occupied[i] {
				regions[i].close()
			}
		}
		unsafe {
			regions.free()
			expected_sizes.free()
			occupied.free()
		}
	}

	mut seed := u64(0x9E3779B97F4A7C15)
	for step in 0 .. 40 {
		seed = lcg_next(seed)
		slot := int((seed >> 16) % 8)
		if occupied[slot] {
			model_used -= expected_sizes[slot]
			expected_sizes[slot] = 0
			regions[slot].close()
			occupied[slot] = false
		} else {
			req := ((seed >> 24) % (pg * 2)) + 1
			expected_res := ((req + pg - 1) / pg) * pg
			if mut r := reserve_with_budget(ReserveOptions{
				byte_len:   req
				page_class: .standard
				fallback:   .fail_closed
			}, mut budget)
			{
				assert model_used + expected_res <= pg * max_pages, 'seed=${seed} step=${step}'
				assert r.reserved_len() == expected_res, 'seed=${seed} step=${step}'
				regions[slot] = r
				expected_sizes[slot] = expected_res
				occupied[slot] = true
				model_used += expected_res
			} else {
				assert err.code() == err_budget_exceeded, 'seed=${seed} step=${step}'
				assert model_used + expected_res > pg * max_pages, 'seed=${seed} step=${step}'
				errors.destroy_error(err)
			}
		}
		assert budget.used() == model_used, 'seed=${seed} step=${step}'
	}

	for i in 0 .. 8 {
		if occupied[i] {
			model_used -= expected_sizes[i]
			expected_sizes[i] = 0
			regions[i].close()
			occupied[i] = false
		}
	}
	assert budget.used() == 0, 'seed=${seed} step=cleanup'
	assert budget.active_leases() == 0, 'seed=${seed} step=cleanup'
}
