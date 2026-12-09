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
	mut bool_out := false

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
	obs_map['bool_output'] = json2.Any(bool_out)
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
