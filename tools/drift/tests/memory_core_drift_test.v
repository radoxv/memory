module main

import drift_v
import memory
import base.errors
import base.resources
import x.json2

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
