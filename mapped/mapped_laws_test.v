module mapped

import memory
import os
import base.errors

struct Prng {
mut:
	s u64
}

fn (mut p Prng) next() u64 {
	mut x := p.s
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	p.s = x
	return x
}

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

fn make_law_temp_path(seq int) string {
	pid := os.getpid()
	tmp := os.temp_dir()
	sep := $if windows { '\\' } $else { '/' }
	res := if tmp.ends_with('/') || tmp.ends_with('\\') {
		'${tmp}rad_ox_mapped_law_${pid}_${seq}.bin'
	} else {
		'${tmp}${sep}rad_ox_mapped_law_${pid}_${seq}.bin'
	}
	unsafe { tmp.free() }
	return res
}

fn cleanup_law_temp_file(path string) {
	if os.exists(path) {
		os.rm(path) or { unsafe { err.free() } }
	}
	unsafe { path.free() }
}

fn expected_offset_align(pg u64, off u64) u64 {
	if off == 0 {
		return pg
	}
	lowbit := off & (~off + 1)
	return if lowbit < pg { lowbit } else { pg }
}

fn verify_mapping_against_oracle(m &Mapping, oracle []u8, pg u64, mut rng Prng, seed u64, step int) ! {
	assert m.len() == u64(oracle.len), 'seed=${seed} step=${step}'
	expected_pages := u64(oracle.len) / pg + u64(if u64(oracle.len) % pg != 0 { 1 } else { 0 })
	assert m.page_count() == expected_pages, 'seed=${seed} step=${step}'

	// PageView partition concatenation law.
	mut concat := []u8{cap: oracle.len}
	defer {
		unsafe { concat.free() }
	}
	for pi := u64(0); pi < expected_pages; pi++ {
		pv := m.page_view(pi)!
		assert pv.is_valid(), 'seed=${seed} step=${step}'
		assert pv.page_index() == pi, 'seed=${seed} step=${step}'
		assert pv.file_offset() == pi * pg, 'seed=${seed} step=${step}'
		v := pv.as_view()!
		assert v.len() == pv.len(), 'seed=${seed} step=${step}'
		for j := 0; j < pv.len(); j++ {
			b := pv.at(j)!
			assert b == v.at(j)!, 'seed=${seed} step=${step}'
			concat << b
		}
	}
	assert concat.len == oracle.len, 'seed=${seed} step=${step}'
	for i := 0; i < oracle.len; i++ {
		assert concat[i] == oracle[i], 'seed=${seed} step=${step}'
	}

	// Random range views & alignment law.
	for rstep in 0 .. 12 {
		off := rng.next() % u64(oracle.len)
		max_span := u64(oracle.len) - off
		span := (rng.next() % max_span) + 1
		sv := m.view(off, span)!
		assert sv.alignment() == expected_offset_align(pg, off), 'seed=${seed} step=${step}:${rstep}'
		assert sv.len() == int(span), 'seed=${seed} step=${step}:${rstep}'
		assert sv.at(0)! == oracle[int(off)], 'seed=${seed} step=${step}:${rstep}'
		assert sv.at(int(span) - 1)! == oracle[int(off + span - 1)], 'seed=${seed} step=${step}:${rstep}'
	}
}

fn test_law_mapping_range_page_partition_and_roundtrip() ! {
	seed := u64(0x517cc1b727220a95)
	mut rng := Prng{
		s: seed
	}
	pg := page_size()
	sizes := [u64(13), pg, 2 * pg + 17]!

	for idx, sz in sizes {
		path := make_law_temp_path(idx)
		defer {
			cleanup_law_temp_file(path)
		}

		// Independent reference oracle.
		mut oracle := []u8{len: int(sz)}
		defer {
			unsafe { oracle.free() }
		}
		for i := 0; i < int(sz); i++ {
			oracle[i] = u8(rng.next() & 0xff)
		}

		// 1. Write via OS-mapped .read_write + flush(), verify on fresh OS-mapped & portable reopen.
		mut rw := box_mapping(create(path, sz, OpenOptions{
			access:   .read_write
			fallback: .fail_closed
		})!)
		mut mv := box_mut_view(rw.mut_view(0, sz)!)
		for i := 0; i < int(sz); i++ {
			mv.set(i, oracle[i])!
		}
		free_mut_view(mv)
		rw.flush()!
		free_mapping(mut rw)

		mut ro_os := box_mapping(open(path, .read_only)!)
		verify_mapping_against_oracle(ro_os, oracle, pg, mut rng, seed, idx)!
		if _ := ro_os.mut_view(0, 1) {
			assert false
		} else {
			assert err.code() == err_read_only
			errors.destroy_error(err)
		}
		if _ := ro_os.flush() {
			assert false
		} else {
			assert err.code() == err_read_only
			errors.destroy_error(err)
		}
		free_mapping(mut ro_os)

		mut ro_port := box_mapping(open_portable(path, .read_only)!)
		assert !ro_port.is_os_mapped(), 'seed=${seed} step=${idx}'
		verify_mapping_against_oracle(ro_port, oracle, pg, mut rng, seed, idx)!
		free_mapping(mut ro_port)

		// 2. Copy-on-write isolation law: local mutation does not alter backing file.
		mut cow := box_mapping(open(path, .copy_on_write)!)
		mut cow_mv := box_mut_view(cow.mut_view(0, sz)!)
		cow_mv.set(0, oracle[0] ^ u8(0xff))!
		free_mut_view(cow_mv)
		assert cow.view(0, 1)!.at(0)! == oracle[0] ^ u8(0xff), 'seed=${seed} step=${idx}'
		free_mapping(mut cow)

		mut ro_verify := box_mapping(open(path, .read_only)!)
		assert ro_verify.view(0, 1)!.at(0)! == oracle[0], 'seed=${seed} step=${idx}'
		free_mapping(mut ro_verify)

		// 3. Portable .read_write + flush_range() round-trip.
		mut port_rw := box_mapping(open_portable(path, .read_write)!)
		mut port_mv := box_mut_view(port_rw.mut_view(0, sz)!)
		new_b0 := oracle[0] ^ u8(0x5a)
		oracle[0] = new_b0
		port_mv.set(0, new_b0)!
		free_mut_view(port_mv)
		port_rw.flush_range(0, 1)!
		free_mapping(mut port_rw)

		mut ro_after := box_mapping(open(path, .read_only)!)
		verify_mapping_against_oracle(ro_after, oracle, pg, mut rng, seed, idx)!
		free_mapping(mut ro_after)
	}
}

fn test_law_concurrent_truncate_detection_and_close_idempotence() ! {
	pg := page_size()
	sizes := [u64(64), u64(256), pg + 31]!

	for idx, sz in sizes {
		path := make_law_temp_path(100 + idx)
		defer {
			cleanup_law_temp_file(path)
		}

		mut rw := create(path, sz, OpenOptions{
			access:   .read_write
			fallback: .fail_closed
		})!
		rw.close()

		mut pm := open_portable(path, .read_only)!
		assert pm.verify_file_size()! == sz
		os.truncate(path, sz / 2)!
		if _ := pm.verify_file_size() {
			assert false
		} else {
			assert err.code() == err_truncated
			errors.destroy_error(err)
		}
		pm.close()
		pm.close()
		pm.destroy()

		if _ := pm.view(0, 1) {
			assert false
		} else {
			assert err.code() == err_closed
			errors.destroy_error(err)
		}
		if _ := pm.mut_view(0, 1) {
			assert false
		} else {
			assert err.code() == err_closed
			errors.destroy_error(err)
		}
		if _ := pm.flush() {
			assert false
		} else {
			assert err.code() == err_closed
			errors.destroy_error(err)
		}
		if _ := pm.verify_file_size() {
			assert false
		} else {
			assert err.code() == err_closed
			errors.destroy_error(err)
		}
	}
}
