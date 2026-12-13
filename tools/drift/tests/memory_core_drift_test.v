module main

import drift_v
import memory
import base.errors
import base.resources
import x.json2

struct CoreCustomHarness {
mut:
	fail_alloc bool
}

fn core_custom_alloc_fn(user_data voidptr, size u64) voidptr {
	h := unsafe { &CoreCustomHarness(user_data) }
	if h != unsafe { nil } && h.fail_alloc {
		return unsafe { nil }
	}
	return voidptr(unsafe { vcalloc(int(size)) })
}

fn core_custom_free_fn(_ voidptr, ptr voidptr) {
	if ptr != unsafe { nil } {
		unsafe { free(ptr) }
	}
}

fn decode_u8_samples(any_val json2.Any) ![]u8 {
	arr := any_val as []json2.Any
	mut out := []u8{cap: arr.len}
	for item in arr {
		match item {
			i64 { out << u8(item) }
			int { out << u8(item) }
			f64 { out << u8(item) }
			else { return error('sample item is not an integer') }
		}
	}
	return out
}

fn run_core_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut int_ter := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	mut items_out := []json2.Any{}

	match op {
		'align_up_and_padding' {
			val := u64(ctx.when_int(case_id, 'int_input')!)
			align := u64(ctx.when_int(case_id, 'int_arg')!)
			aligned_v := memory.align_up(val, align)!
			pad_v := memory.padding_for(val, align)!
			int_out = i64(aligned_v)
			int_sec = i64(pad_v)
		}
		'aligned_buffer_invalid' {
			size := int(ctx.when_int(case_id, 'int_input')!)
			invalid_align := u64(ctx.when_int(case_id, 'int_arg')!)
			mut valid_buf := memory.aligned[u8](size, 64)!
			bool_out = valid_buf.is_valid()
			valid_buf.destroy()
			if mut inv := memory.aligned[u8](size, invalid_align) {
				inv.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'aligned_buffer' {
			size := int(ctx.when_int(case_id, 'int_input')!)
			align := u64(ctx.when_int(case_id, 'int_arg')!)
			mut buf := memory.aligned[u8](size, align)!
			addr := buf.address()!
			int_out = i64(buf.len())
			int_sec = i64(buf.alignment())
			bool_out = (addr % align) == 0
			buf.destroy()
		}
		'view_range' {
			size := int(ctx.when_int(case_id, 'int_input')!)
			start := int(ctx.when_int(case_id, 'int_arg')!)
			end := int(ctx.when_int(case_id, 'int_limit')!)
			mut buf := memory.buffer[u8](size)!
			full := buf.view(0, size)!
			int_out = i64(full.len())
			if _ := buf.view(start, end) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			buf.destroy()
		}
		'copy_overlap' {
			flag_any := ctx.when_any(case_id, 'flag')!
			flag := flag_any as bool
			samples_any := ctx.when_any(case_id, 'samples')!
			samples := decode_u8_samples(samples_any)!
			defer {
				unsafe { samples.free() }
			}
			mut buf := memory.buffer[u8](samples.len)!
			for i, b in samples {
				buf.set(i, b)!
			}
			src := buf.view(0, 4)!
			mut dst := buf.mut_view(1, 5)!
			policy := if flag {
				memory.AliasPolicy.allow_overlap
			} else {
				memory.AliasPolicy.forbid_overlap
			}
			if _ := src.copy_into(mut dst, policy) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			items_out = []json2.Any{cap: buf.len()}
			for i in 0 .. buf.len() {
				items_out << json2.Any(i64(buf.at(i)!))
			}
			buf.destroy()
		}
		'copy_reverse_and_empty' {
			samples_any := ctx.when_any(case_id, 'samples')!
			samples := decode_u8_samples(samples_any)!
			defer {
				unsafe { samples.free() }
			}
			mut buf := memory.buffer[u8](samples.len)!
			for i, b in samples {
				buf.set(i, b)!
			}
			src := buf.view(2, 6)!
			mut dst := buf.mut_view(1, 5)!
			_ = src.copy_into(mut dst, .allow_overlap)!
			empty_src := buf.view(0, 0)!
			mut empty_dst := buf.mut_view(0, 0)!
			copied_empty := empty_src.copy_into(mut empty_dst, .forbid_overlap)!
			int_out = i64(copied_empty)
			items_out = []json2.Any{cap: buf.len()}
			for i in 0 .. buf.len() {
				items_out << json2.Any(i64(buf.at(i)!))
			}
			buf.destroy()
		}
		'allocator_ceiling' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz1 := u64(ctx.when_int(case_id, 'int_input')!)
			sz2 := u64(ctx.when_int(case_id, 'int_arg')!)
			mut a := memory.new_heap_allocator(memory.AllocatorConfig{
				max_bytes:       limit
				max_alignment:   64
				max_allocations: 4
			})!
			mut b1 := a.alloc(sz1, 1)!
			if mut b2 := a.alloc(sz2, 1) {
				b2.close()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(a.live_bytes())
			int_sec = i64(a.live_allocations())
			b1.close()
			a.destroy()
		}
		'allocator_cross_owner' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			cfg := memory.AllocatorConfig{
				max_bytes:       limit
				max_alignment:   64
				max_allocations: 4
			}
			mut a := memory.new_heap_allocator(cfg)!
			mut b := memory.new_heap_allocator(cfg)!
			mut blk := b.alloc(sz, 8)!
			if _ := a.release(mut blk) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(b.live_allocations())
			b.release(mut blk)!
			int_sec = i64(b.live_allocations())
			a.destroy()
			b.destroy()
		}
		'allocator_late_close' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			mut a := memory.new_heap_allocator(memory.AllocatorConfig{
				max_bytes:       limit
				max_alignment:   64
				max_allocations: 4
			})!
			mut blk := a.alloc(sz, 8)!
			a.destroy()
			blk.close()
			bool_out = blk.is_valid()
		}
		'buffer_budget_lifecycle' {
			sz1 := int(ctx.when_int(case_id, 'int_input')!)
			sz2 := int(ctx.when_int(case_id, 'int_arg')!)
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			opts := resources.BudgetOptions{
				limits:            resources.Limits{
					soft: resources.finite_limit(limit)
					hard: resources.finite_limit(limit)
				}
				max_active_leases: 4
			}
			mut budget := resources.new_budget(opts)!
			mut b1 := memory.buffer_with_budget[u8](sz1, mut budget)!
			int_out = i64(budget.used())
			if mut b2 := memory.buffer_with_budget[u8](sz2, mut budget) {
				b2.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			b1.destroy()
			int_sec = i64(budget.used())
			int_ter = i64(budget.active_leases())
			budget.destroy()
		}
		'allocator_stats_identity_and_epoch' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			zero_a := memory.Allocator{}
			zst := zero_a.stats()

			mut parent := resources.new_budget(resources.BudgetOptions{
				limits:            resources.Limits{
					soft: resources.finite_limit(limit)
					hard: resources.finite_limit(limit)
				}
				max_active_leases: 8
			})!
			defer {
				parent.destroy()
			}
			mut harness := unsafe { &CoreCustomHarness(voidptr(vcalloc(int(sizeof(CoreCustomHarness))))) }
			if harness == unsafe { nil } {
				return error('failed to allocate custom harness')
			}
			defer {
				unsafe { free(harness) }
			}
			cfg := memory.AllocatorConfig{
				max_bytes:       limit
				max_alignment:   64
				max_allocations: 4
			}
			mut a1 := memory.new_heap_allocator(cfg)!
			mut a2 := memory.new_budgeted_allocator(cfg, mut parent)!
			mut a3 := memory.new_custom_allocator(cfg, memory.AllocatorVTable{
				alloc_fn:  core_custom_alloc_fn
				free_fn:   core_custom_free_fn
				user_data: voidptr(harness)
			})!
			s1 := a1.stats()
			s2 := a2.stats()
			s3 := a3.stats()
			a1.destroy()
			st_destroyed := a1.stats()
			a2.destroy()
			a3.destroy()

			int_out = i64(s1.epoch)
			bool_out = s1.allocator_id > 0 && s2.allocator_id > 0 && s3.allocator_id > 0
				&& s1.allocator_id != s2.allocator_id && s2.allocator_id != s3.allocator_id
				&& s1.allocator_id != s3.allocator_id
			bool_sec = zst.closed && !zst.counters_overflowed && !s1.closed
				&& !s1.counters_overflowed && !s2.closed && !s3.closed && st_destroyed.closed
			items_out = []json2.Any{cap: 7}
			items_out << json2.Any(i64(zst.allocator_id))
			items_out << json2.Any(i64(zst.epoch))
			items_out << json2.Any(i64(s1.epoch))
			items_out << json2.Any(i64(s2.epoch))
			items_out << json2.Any(i64(s3.epoch))
			items_out << json2.Any(i64(st_destroyed.allocator_id))
			items_out << json2.Any(i64(st_destroyed.epoch))
		}
		'allocator_stats_lifecycle' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz1 := u64(ctx.when_int(case_id, 'int_input')!)
			sz2 := u64(ctx.when_int(case_id, 'int_arg')!)
			sz3 := u64(ctx.when_int(case_id, 'int_extra')!)
			mut a := memory.new_heap_allocator(memory.AllocatorConfig{
				max_bytes:       limit
				max_alignment:   64
				max_allocations: 4
			})!
			defer {
				a.destroy()
			}
			init_st := a.stats()
			mut b1 := a.alloc(sz1, 16)!
			mut b2 := a.alloc(sz2, 32)!
			a.release(mut b1)!
			b1.close()
			a.release(mut b1)!
			st_after_free := a.stats()

			mut b3 := a.alloc(sz3, 1)!
			a.close()
			b2.close()
			b3.close()
			st_drained := a.stats()

			int_out = i64(st_drained.peak_live_bytes)
			int_sec = i64(st_drained.total_payload_bytes_freed)
			int_ter = i64(st_drained.total_backing_bytes_freed)
			bool_out = st_drained.allocator_id == init_st.allocator_id && st_drained.epoch == 1
				&& st_drained.closed && st_after_free.live_bytes == sz2
				&& st_drained.reserved_bytes == 0 && st_drained.live_allocations == 0
			bool_sec = st_drained.counters_overflowed
			items_out = []json2.Any{cap: 10}
			items_out << json2.Any(i64(st_after_free.total_frees))
			items_out << json2.Any(i64(st_after_free.peak_live_bytes))
			items_out << json2.Any(i64(st_drained.total_allocations))
			items_out << json2.Any(i64(st_drained.total_frees))
			items_out << json2.Any(i64(st_drained.total_payload_bytes_allocated))
			items_out << json2.Any(i64(st_drained.total_payload_bytes_freed))
			items_out << json2.Any(i64(st_drained.total_backing_bytes_allocated))
			items_out << json2.Any(i64(st_drained.total_backing_bytes_freed))
			items_out << json2.Any(i64(st_drained.peak_live_bytes))
			items_out << json2.Any(i64(st_drained.live_bytes))
		}
		'allocator_stats_failure_rollback' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz1 := u64(ctx.when_int(case_id, 'int_input')!)
			sz_ceil := u64(ctx.when_int(case_id, 'int_arg')!)
			sz_fail := u64(ctx.when_int(case_id, 'int_extra')!)

			mut harness := unsafe { &CoreCustomHarness(voidptr(vcalloc(int(sizeof(CoreCustomHarness))))) }
			if harness == unsafe { nil } {
				return error('failed to allocate custom harness')
			}
			defer {
				unsafe { free(harness) }
			}
			mut ca := memory.new_custom_allocator(memory.AllocatorConfig{
				max_bytes:       limit
				max_alignment:   32
				max_allocations: 2
			}, memory.AllocatorVTable{
				alloc_fn:  core_custom_alloc_fn
				free_fn:   core_custom_free_fn
				user_data: voidptr(harness)
			})!
			mut other := memory.new_heap_allocator(memory.AllocatorConfig{
				max_bytes:       limit
				max_alignment:   32
				max_allocations: 2
			})!
			mut tight_parent := resources.new_budget(resources.BudgetOptions{
				limits:            resources.Limits{
					soft: resources.finite_limit(32)
					hard: resources.finite_limit(32)
				}
				max_active_leases: 2
			})!
			mut ba := memory.new_budgeted_allocator(memory.AllocatorConfig{
				max_bytes:       limit
				max_alignment:   16
				max_allocations: 2
			}, mut tight_parent)!
			defer {
				ba.destroy()
				tight_parent.destroy()
				other.destroy()
				ca.destroy()
			}

			mut b1 := ca.alloc(sz1, 16)!
			defer {
				b1.close()
			}
			before := ca.stats()
			other_before := other.stats()
			ba_before := ba.stats()

			mut all_failed_cleanly := true
			if mut x := ca.alloc(0, 1) {
				x.close()
				all_failed_cleanly = false
			} else {
				if errors.code_of(err) != memory.err_invalid_size {
					all_failed_cleanly = false
				}
				errors.destroy_error(err)
			}
			if mut x := ca.alloc(8, 3) {
				x.close()
				all_failed_cleanly = false
			} else {
				if errors.code_of(err) != memory.err_invalid_alignment {
					all_failed_cleanly = false
				}
				errors.destroy_error(err)
			}
			if mut x := ca.alloc(sz_ceil, 1) {
				x.close()
				all_failed_cleanly = false
			} else {
				if errors.code_of(err) != memory.err_limit_exceeded {
					all_failed_cleanly = false
				}
				errors.destroy_error(err)
			}
			harness.fail_alloc = true
			if mut x := ca.alloc(sz_fail, 1) {
				x.close()
				all_failed_cleanly = false
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			harness.fail_alloc = false
			if _ := other.release(mut b1) {
				all_failed_cleanly = false
			} else {
				if errors.code_of(err) != memory.err_owner_mismatch {
					all_failed_cleanly = false
				}
				errors.destroy_error(err)
			}
			if mut x := ba.alloc(64, 1) {
				x.close()
				all_failed_cleanly = false
			} else {
				if errors.code_of(err) != resources.err_limit_exceeded {
					all_failed_cleanly = false
				}
				errors.destroy_error(err)
			}

			after := ca.stats()
			other_after := other.stats()
			ba_after := ba.stats()

			int_out = i64(after.peak_live_bytes)
			int_sec = i64(after.total_backing_bytes_allocated)
			int_ter = i64(after.total_frees)
			bool_out = all_failed_cleanly && after == before && other_after == other_before
				&& ba_after == ba_before
			bool_sec = after.counters_overflowed
			items_out = []json2.Any{cap: 7}
			items_out << json2.Any(i64(after.total_allocations))
			items_out << json2.Any(i64(after.total_frees))
			items_out << json2.Any(i64(after.total_payload_bytes_allocated))
			items_out << json2.Any(i64(after.total_payload_bytes_freed))
			items_out << json2.Any(i64(after.total_backing_bytes_allocated))
			items_out << json2.Any(i64(after.total_backing_bytes_freed))
			items_out << json2.Any(i64(after.peak_live_bytes))
		}
		'allocator_stats_overflow_saturation' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz1 := u64(ctx.when_int(case_id, 'int_input')!)
			sz2 := u64(ctx.when_int(case_id, 'int_arg')!)
			backing1 := sz1 + 15
			mut a := memory.new_heap_allocator(memory.AllocatorConfig{
				max_bytes:       limit
				max_alignment:   32
				max_allocations: 4
			})!
			defer {
				a.destroy()
			}
			a.seed_stats_counters_for_test(max_u64 - 1, max_u64 - 1, max_u64 - sz1,
				max_u64 - sz1, max_u64 - backing1, max_u64 - backing1)

			// Exact max_u64 boundary must not latch counters_overflowed.
			mut exact_blk := a.alloc(sz1, 16)!
			st_exact := a.stats()
			exact_blk.close()
			st_exact_freed := a.stats()
			exact_hit_max := st_exact.total_allocations == max_u64
				&& st_exact.total_payload_bytes_allocated == max_u64
				&& st_exact.total_backing_bytes_allocated == max_u64
				&& st_exact_freed.total_frees == max_u64
				&& st_exact_freed.total_payload_bytes_freed == max_u64
				&& st_exact_freed.total_backing_bytes_freed == max_u64

			// Crossing max_u64 must succeed, saturate all cumulative counters, and keep live/peak exact.
			mut sat_blk := a.alloc(sz1, 16)!
			mut mv := sat_blk.as_mut_byte_view()!
			mv.set(0, 0xAB)!
			mv.set(int(sz1 - 1), 0xCD)!
			rw_ok := (mv.at(0)!) == 0xAB && (mv.at(int(sz1 - 1))!) == 0xCD
				&& (sat_blk.address()!) % 16 == 0
			mut sat_blk2 := a.alloc(sz2, 1)!
			st_sat2 := a.stats()
			sat_blk.close()
			sat_blk2.close()
			st_final := a.stats()

			mut saturated_count := i64(0)
			if st_final.total_allocations == max_u64 {
				saturated_count++
			}
			if st_final.total_frees == max_u64 {
				saturated_count++
			}
			if st_final.total_payload_bytes_allocated == max_u64 {
				saturated_count++
			}
			if st_final.total_payload_bytes_freed == max_u64 {
				saturated_count++
			}
			if st_final.total_backing_bytes_allocated == max_u64 {
				saturated_count++
			}
			if st_final.total_backing_bytes_freed == max_u64 {
				saturated_count++
			}

			int_out = i64(st_final.peak_live_bytes)
			int_sec = saturated_count
			int_ter = i64(st_final.live_bytes + st_final.reserved_bytes + st_final.live_allocations)
			bool_out = st_exact.counters_overflowed || st_exact_freed.counters_overflowed
			bool_sec = exact_hit_max && rw_ok && st_sat2.counters_overflowed
				&& st_final.counters_overflowed
			text_out = '${st_final.total_backing_bytes_freed}'
			items_out = []json2.Any{cap: 6}
			items_out << json2.Any(i64(st_exact.peak_live_bytes))
			items_out << json2.Any(i64(st_sat2.live_bytes))
			items_out << json2.Any(i64(st_sat2.live_allocations))
			items_out << json2.Any(i64(st_final.live_bytes))
			items_out << json2.Any(i64(st_final.reserved_bytes))
			items_out << json2.Any(i64(st_final.live_allocations))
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
	obs_map['text_output'] = json2.Any(text_out)
	obs_map['items'] = json2.Any(items_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			if items_out.cap > 0 {
				items_out.free()
			}
			obs.free()
			if err_code != '' {
				err_code.free()
			}
			if text_out != '' {
				text_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn test_memory_core_contract() ! {
	cases := [
		'align-up-and-padding',
		'non-power-of-two-alignment-rejected',
		'aligned-buffer-address-divisible',
		'view-out-of-bounds-rejected',
		'copy-into-forbid-overlap-atomic',
		'copy-into-allow-overlap-succeeds',
		'copy-into-reverse-overlap-and-empty',
		'allocator-ceiling-rejected',
		'allocator-cross-owner-rejected',
		'allocator-release-after-destroy',
		'buffer-budget-lifecycle-and-denial-rollback',
		'allocator-stats-identity-epoch-and-zero-value',
		'allocator-stats-cumulative-lifecycle-and-peak',
		'allocator-stats-failure-rollback-unchanged',
		'allocator-stats-overflow-saturates-at-max-u64',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'memory-core'
		test:     'tools.drift.tests.memory_core_drift_test#test_memory_core_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_core_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
