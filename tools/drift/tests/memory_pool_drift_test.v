module main

import drift_v
import memory.pool
import base.errors
import x.json2

fn run_pool_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut int_ter := i64(0)
	mut bool_out := false
	mut bool_sec := false

	match op {
		'pool_exhaustion' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			mut p := pool.new_pool[u64](pool.PoolConfig{
				capacity:        limit
				zero_on_release: true
			})!
			mut l1 := p.acquire()!
			mut l2 := p.acquire()!
			if mut l3 := p.acquire() {
				l3.close()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(p.in_use())
			int_sec = i64(p.available())
			l2.close()
			l1.close()
			p.destroy()
		}
		'lease_double_close' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			val := u64(ctx.when_int(case_id, 'int_input')!)
			mut p := pool.new_pool[u64](pool.PoolConfig{
				capacity:        limit
				zero_on_release: true
			})!
			mut l := p.acquire()!
			l.set(val)!
			l.close()
			l.close()
			int_out = i64(p.in_use())
			int_sec = i64(p.available())
			bool_out = l.is_active()
			if _ := l.get() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			p.destroy()
		}
		'lease_after_destroy' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			val := u64(ctx.when_int(case_id, 'int_input')!)
			mut p := pool.new_pool[u64](pool.PoolConfig{
				capacity:        limit
				zero_on_release: true
			})!
			mut l := p.acquire()!
			l.set(val)!
			p.destroy()
			int_out = i64(l.get()!)
			l.close()
			bool_out = l.is_active()
		}
		'pool_zero_reuse' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			val := u64(ctx.when_int(case_id, 'int_input')!)
			flag_any := ctx.when_any(case_id, 'flag')!
			zero_on_rel := flag_any as bool
			mut p := pool.new_pool[u64](pool.PoolConfig{
				capacity:        limit
				zero_on_release: zero_on_rel
			})!
			mut l1 := p.acquire()!
			l1.set(val)!
			l1.close()
			mut l2 := p.acquire()!
			int_out = i64(l2.get()!)
			l2.close()
			p.destroy()
		}
		'buffer_pool_zero_size' {
			classes := [
				pool.SizeClass{
					block_size: 32
					count:      1
				},
				pool.SizeClass{
					block_size: 128
					count:      1
				},
			]
			mut bp := pool.new_buffer_pool(pool.BufferPoolConfig{
				classes:         classes
				alignment:       16
				spill:           .exact_class
				zero_on_release: true
			})!
			mut valid_l := bp.acquire(16)!
			bool_out = valid_l.is_active()
			valid_l.close()
			if mut inv := bp.acquire(0) {
				inv.close()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bp.destroy()
		}
		'buffer_pool_spill' {
			flag_any := ctx.when_any(case_id, 'flag')!
			allow_spill := flag_any as bool
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			classes := [
				pool.SizeClass{
					block_size: 32
					count:      1
				},
				pool.SizeClass{
					block_size: 128
					count:      1
				},
			]
			spill := if allow_spill {
				pool.SpillPolicy.allow_larger_class
			} else {
				pool.SpillPolicy.exact_class
			}
			mut bp := pool.new_buffer_pool(pool.BufferPoolConfig{
				classes:         classes
				alignment:       16
				spill:           spill
				zero_on_release: true
			})!
			mut l1 := bp.acquire(sz)!
			if mut l2 := bp.acquire(sz) {
				int_out = i64(l2.class_size())
				l2.close()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
				int_out = i64(bp.in_use_in_class(0)!)
			}
			l1.close()
			bp.destroy()
		}
		'slab_stale_token' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			v1 := u64(ctx.when_int(case_id, 'int_input')!)
			v2 := u64(ctx.when_int(case_id, 'int_arg')!)
			mut s := pool.new_slab[u64](pool.SlabConfig{
				capacity:       limit
				alignment:      16
				zero_on_remove: true
			})!
			t1 := s.insert(v1)!
			_ = s.remove(t1)!
			t2 := s.insert(v2)!
			int_out = i64(s.get(t2)!)
			int_sec = i64(s.len())
			if _ := s.get(t1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			s.destroy()
		}
		'slab_cross_slab_token' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			v1 := u64(ctx.when_int(case_id, 'int_input')!)
			v2 := u64(ctx.when_int(case_id, 'int_arg')!)
			cfg := pool.SlabConfig{
				capacity:       limit
				alignment:      16
				zero_on_remove: true
			}
			mut s1 := pool.new_slab[u64](cfg)!
			mut s2 := pool.new_slab[u64](cfg)!
			t1 := s1.insert(v1)!
			t2 := s2.insert(v2)!
			int_out = i64(s1.get(t1)!)
			if _ := s1.get(t2) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			s1.destroy()
			s2.destroy()
		}
		'magazine_batch_flush' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			bcap := int(ctx.when_int(case_id, 'int_arg')!)
			mut p := pool.new_pool[u64](pool.PoolConfig{
				capacity:        limit
				zero_on_release: true
			})!
			mut mag := pool.new_pool_magazine[u64](p, pool.PoolMagazineConfig{
				batch_cap: bcap
			})!
			mut l := mag.acquire()!
			st := p.stats()
			int_out = i64(st.magazine_retained)
			int_sec = i64(st.available)
			mag.release(mut l)!
			mag.flush()
			int_ter = i64(p.available())
			mag.destroy()
			p.destroy()
		}
		'magazine_foreign_lease' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			val := u64(ctx.when_int(case_id, 'int_input')!)
			cfg := pool.PoolConfig{
				capacity:        limit
				zero_on_release: false
			}
			mut p1 := pool.new_pool[u64](cfg)!
			mut p2 := pool.new_pool[u64](cfg)!
			mut mag1 := pool.new_pool_magazine[u64](p1, pool.PoolMagazineConfig{
				batch_cap: 4
			})!
			mut l2 := p2.acquire()!
			l2.set(val)!
			if _ := mag1.release(mut l2) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = l2.is_active()
			int_out = i64(l2.get()!)
			l2.close()
			mag1.destroy()
			p1.destroy()
			p2.destroy()
		}
		'magazine_closed_pool' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			val := u64(ctx.when_int(case_id, 'int_input')!)
			mut p := pool.new_pool[u64](pool.PoolConfig{
				capacity:        limit
				zero_on_release: true
			})!
			mut mag := pool.new_pool_magazine[u64](p, pool.PoolMagazineConfig{
				batch_cap: 4
			})!
			mut l1 := mag.acquire()!
			l1.set(val)!
			p.close()
			if mut l2 := mag.acquire() {
				l2.close()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			p.destroy()
			int_out = i64(l1.get()!)
			mag.release(mut l1)!
			bool_out = l1.is_active()
			mag.destroy()
		}
		'tlsf_coalesce_full' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			s1 := u64(ctx.when_int(case_id, 'int_input')!)
			s2 := u64(ctx.when_int(case_id, 'int_arg')!)
			s3 := u64(ctx.when_int(case_id, 'int_extra')!)
			mut t := pool.new_tlsf(pool.TlsfConfig{
				capacity:        limit
				base_alignment:  64
				max_allocations: 16
				zero_on_release: true
			})!
			mut h1 := t.alloc(s1, 16)!
			mut h2 := t.alloc(s2, 64)!
			mut h3 := t.alloc(s3, 128)!
			t.release(mut h2)!
			t.release(mut h1)!
			t.release(mut h3)!
			st := t.stats()
			int_out = i64(st.free_blocks)
			int_sec = i64(st.largest_free_block)
			int_ter = i64(st.external_fragmentation_ppm())
			t.destroy()
		}
		'tlsf_stale_cross_handle' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			cfg := pool.TlsfConfig{
				capacity:        limit
				base_alignment:  32
				max_allocations: 8
				zero_on_release: false
			}
			mut t1 := pool.new_tlsf(cfg)!
			mut t2 := pool.new_tlsf(cfg)!
			mut h1 := t1.alloc(sz, 16)!
			mut h2 := t2.alloc(sz, 16)!
			if _ := t1.release(mut h2) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = t2.contains(h2)
			mut h1_alias := h1
			t1.release(mut h1)!
			// Re-allocate so the same slot index is live again with a higher generation.
			mut h1_reused := t1.alloc(sz, 16)!
			bool_sec = t1.contains(h1_alias)
			t1.release(mut h1_reused)!
			t2.release(mut h2)!
			t1.destroy()
			t2.destroy()
		}
		'tlsf_realloc_in_place' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			grow_sz := u64(ctx.when_int(case_id, 'int_arg')!)
			shrink_sz := u64(ctx.when_int(case_id, 'int_extra')!)
			mut t := pool.new_tlsf(pool.TlsfConfig{
				capacity:        limit
				base_alignment:  32
				max_allocations: 8
				zero_on_release: true
			})!
			mut h1 := t.alloc(sz, 16)!
			mut h2 := t.alloc(sz, 16)!
			mut h3 := t.alloc(sz, 16)!
			r_blocked := t.realloc_in_place(h1, grow_sz)!
			bool_out = r_blocked == .resized
			t.release(mut h2)!
			r_grow := t.realloc_in_place(h1, grow_sz)!
			bool_sec = r_grow == .resized
			int_out = i64(t.requested_len(h1)!)
			_ = t.realloc_in_place(h1, shrink_sz)!
			int_sec = i64(t.requested_len(h1)!)
			t.release(mut h1)!
			t.release(mut h3)!
			t.destroy()
		}
		'tlsf_zero_reuse' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			mut t := pool.new_tlsf(pool.TlsfConfig{
				capacity:        limit
				base_alignment:  32
				max_allocations: 8
				zero_on_release: true
			})!
			mut h1 := t.alloc(sz, 16)!
			addr := t.address_of(h1)!
			mut fill := []u8{len: int(sz), cap: int(sz), init: 0xCC}
			_ = t.write_from(h1, 0, fill)!
			unsafe { fill.free() }
			t.release(mut h1)!
			// Inspect raw freed backing bytes immediately after release (before any re-alloc),
			// past the 24-byte free-list header and before the 8-byte boundary-tag footer.
			mut non_zero := i64(0)
			for off := u64(32); off + 8 < sz; off++ {
				b := unsafe { *(&u8(voidptr(addr + off))) }
				if b != 0 {
					non_zero++
				}
			}
			int_out = non_zero
			bool_out = non_zero == 0
			t.destroy()
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['int_tertiary'] = json2.Any(int_ter)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			if err_code != '' {
				err_code.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn test_memory_pool_contract() ! {
	cases := [
		'pool-exhaustion-and-conservation',
		'lease-double-close-and-post-release-denied',
		'lease-close-after-pool-destroy-safe',
		'pool-zeroization-before-reuse',
		'pool-no-zeroization-preserves-bytes',
		'buffer-pool-zero-size-rejected',
		'buffer-pool-exact-class-denies-spill',
		'buffer-pool-allow-larger-class-spills',
		'slab-stale-token-rejected',
		'slab-cross-slab-token-rejected',
		'magazine-batch-accounting-and-flush',
		'magazine-foreign-lease-rejected-atomic',
		'magazine-closed-pool-denies-acquire-and-destroys-safely',
		'tlsf-coalesce-and-full-capacity-recovery',
		'tlsf-stale-and-cross-allocator-handle-rejected',
		'tlsf-realloc-in-place-grow-and-shrink',
		'tlsf-zero-on-release-scrubs-before-reuse',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'memory-pool'
		test:     'tools.drift.tests.memory_pool_drift_test#test_memory_pool_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_pool_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
