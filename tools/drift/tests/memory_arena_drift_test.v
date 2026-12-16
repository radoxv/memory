module main

import drift_v
import memory
import memory.arena
import base.errors
import x.json2

struct RegionProbe {
mut:
	order         []int
	all_read_live bool = true
	total_calls   int
}

struct RegionItem {
mut:
	probe    &RegionProbe = unsafe { nil }
	view     memory.View[u8]
	id       int
	expected u8
}

fn region_cb(ud voidptr) {
	mut item := unsafe { &RegionItem(ud) }
	if item == unsafe { nil } || item.probe == unsafe { nil } {
		return
	}
	b := item.view.at(0) or {
		unsafe { err.free() }
		item.probe.all_read_live = false
		u8(0)
	}
	if b != item.expected {
		item.probe.all_read_live = false
	}
	item.probe.total_calls++
	item.probe.order << item.id
}

fn noop_cb(_ voidptr) {}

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

fn run_arena_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut int_ter := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut items_out := []json2.Any{}

	match op {
		'arena_oom' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz1 := u64(ctx.when_int(case_id, 'int_input')!)
			sz2 := u64(ctx.when_int(case_id, 'int_arg')!)
			align := u64(ctx.when_int(case_id, 'int_extra')!)
			mut a := arena.new(arena.ArenaConfig{
				capacity:       limit
				base_alignment: 16
				max_mark_depth: 4
				zero_on_reset:  false
			})!
			_ = a.alloc_bytes(sz1, align)!
			if _ := a.alloc_bytes(sz2, align) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(a.used_bytes())
			int_sec = i64(a.remaining_bytes())
			a.destroy()
		}
		'nested_marks_lifo' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz1 := u64(ctx.when_int(case_id, 'int_input')!)
			sz2 := u64(ctx.when_int(case_id, 'int_arg')!)
			mut a := arena.new(arena.ArenaConfig{
				capacity:       limit
				base_alignment: 16
				max_mark_depth: 4
				zero_on_reset:  false
			})!
			m1 := a.mark()!
			_ = a.alloc_bytes(sz1, 8)!
			m2 := a.mark()!
			_ = a.alloc_bytes(sz2, 8)!
			a.reset_to(m2)!
			int_out = i64(a.used_bytes())
			a.reset_to(m1)!
			int_sec = i64(a.used_bytes())
			a.destroy()
		}
		'rewound_branch_mark' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz1 := u64(ctx.when_int(case_id, 'int_input')!)
			sz2 := u64(ctx.when_int(case_id, 'int_arg')!)
			mut a := arena.new(arena.ArenaConfig{
				capacity:       limit
				base_alignment: 16
				max_mark_depth: 4
				zero_on_reset:  false
			})!
			m1 := a.mark()!
			_ = a.alloc_bytes(sz1, 8)!
			m2 := a.mark()!
			_ = a.alloc_bytes(sz2, 8)!
			a.reset_to(m1)!
			_ = a.alloc_bytes(sz2, 8)!
			if _ := a.reset_to(m2) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(a.used_bytes())
			a.destroy()
		}
		'cross_arena_mark' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			cfg := arena.ArenaConfig{
				capacity:       limit
				base_alignment: 16
				max_mark_depth: 4
				zero_on_reset:  false
			}
			mut a := arena.new(cfg)!
			mut b := arena.new(cfg)!
			m_b := b.mark()!
			bool_out = m_b.is_valid()
			if _ := a.reset_to(m_b) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			a.destroy()
			b.destroy()
		}
		'post_reset_mark' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			mut a := arena.new(arena.ArenaConfig{
				capacity:       limit
				base_alignment: 16
				max_mark_depth: 4
				zero_on_reset:  false
			})!
			_ = a.alloc_bytes(sz, 8)!
			m := a.mark()!
			a.reset()!
			int_out = i64(a.generation())
			if _ := a.reset_to(m) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			a.destroy()
		}
		'mark_depth_limit' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			max_depth := int(ctx.when_int(case_id, 'int_arg')!)
			mut a := arena.new(arena.ArenaConfig{
				capacity:       limit
				base_alignment: 16
				max_mark_depth: max_depth
				zero_on_reset:  false
			})!
			for _ in 0 .. max_depth {
				_ = a.mark()!
			}
			if _ := a.mark() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(a.mark_depth())
			a.destroy()
		}
		'scratch_clone_bytes' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			samples_any := ctx.when_any(case_id, 'samples')!
			vals := decode_u8_samples(samples_any)!
			defer {
				unsafe { vals.free() }
			}
			mut sc := arena.new_scratch(arena.ArenaConfig{
				capacity:       limit
				base_alignment: 16
				max_mark_depth: 2
				zero_on_reset:  true
			})!
			mut mv := sc.alloc_bytes(u64(vals.len), 1)!
			for i, b in vals {
				mv.set(i, b)!
			}
			v := mv.as_view()!
			mut cloned := sc.clone_bytes(v)!
			sc.reset()!
			int_out = i64(sc.used_bytes())
			int_sec = i64(sc.peak_bytes())
			items_out = []json2.Any{cap: cloned.len()}
			for i in 0 .. cloned.len() {
				items_out << json2.Any(i64(cloned.at(i)!))
			}
			cloned.destroy()
			sc.destroy()
		}
		'region_lifo_close' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			n := int(ctx.when_int(case_id, 'int_input')!)
			mut r := arena.new_region(arena.RegionConfig{
				arena:          arena.ArenaConfig{
					capacity:       limit
					base_alignment: 16
					max_mark_depth: 2
					zero_on_reset:  false
				}
				max_finalizers: n + 2
			})!
			mut probe := RegionProbe{
				order: []int{cap: n}
			}
			defer {
				unsafe { probe.order.free() }
			}
			mut reg_items := []RegionItem{cap: n}
			defer {
				unsafe { reg_items.free() }
			}
			for i in 0 .. n {
				id := i + 1
				expected := u8(10 + id)
				mut mv := r.alloc_bytes(1, 1)!
				mv.set(0, expected)!
				v := mv.as_view()!
				reg_items << RegionItem{
					probe:    &probe
					view:     v
					id:       id
					expected: expected
				}
			}
			for i in 0 .. n {
				r.defer_cleanup(region_cb, unsafe { voidptr(&reg_items[i]) })!
			}
			r.close()
			r.close()
			int_out = i64(probe.total_calls)
			bool_out = probe.all_read_live
			items_out = []json2.Any{cap: probe.order.len}
			for id in probe.order {
				items_out << json2.Any(i64(id))
			}
			r.destroy()
		}
		'region_finalizers_full' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			max_fin := int(ctx.when_int(case_id, 'int_arg')!)
			mut r := arena.new_region(arena.RegionConfig{
				arena:          arena.ArenaConfig{
					capacity:       limit
					base_alignment: 16
					max_mark_depth: 2
					zero_on_reset:  false
				}
				max_finalizers: max_fin
			})!
			for _ in 0 .. max_fin {
				r.defer_cleanup(noop_cb, unsafe { nil })!
			}
			if _ := r.defer_cleanup(noop_cb, unsafe { nil }) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(r.finalizer_count())
			r.destroy()
		}
		'double_arena_collision' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			f_sz := u64(ctx.when_int(case_id, 'int_input')!)
			b_sz := u64(ctx.when_int(case_id, 'int_arg')!)
			b_align := u64(ctx.when_int(case_id, 'int_extra')!)
			mut da := arena.new_double_arena(arena.ArenaConfig{
				capacity:       limit
				base_alignment: 64
				max_mark_depth: 4
				zero_on_reset:  false
			})!
			_ = da.alloc_front_bytes(f_sz, 16)!
			_ = da.alloc_back_bytes(b_sz, b_align)!
			if _ := da.alloc_back_bytes(16, b_align) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(da.front_used_bytes())
			int_sec = i64(da.back_used_bytes())
			int_ter = i64(da.remaining_bytes())
			da.destroy()
		}
		'double_arena_independent_marks' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			f_sz := u64(ctx.when_int(case_id, 'int_input')!)
			b_sz := u64(ctx.when_int(case_id, 'int_arg')!)
			mut da := arena.new_double_arena(arena.ArenaConfig{
				capacity:       limit
				base_alignment: 64
				max_mark_depth: 4
				zero_on_reset:  false
			})!
			fm1 := da.mark_front()!
			_ = da.alloc_front_bytes(f_sz, 16)!
			bm1 := da.mark_back()!
			_ = da.alloc_back_bytes(b_sz, 16)!
			bm2 := da.mark_back()!
			_ = da.alloc_back_bytes(b_sz, 16)!
			da.reset_back_to(bm2)!
			int_out = i64(da.front_used_bytes())
			int_sec = i64(da.back_used_bytes())
			da.reset_front_to(fm1)!
			da.reset_back_to(bm1)!
			int_ter = i64(da.used_bytes())
			da.destroy()
		}
		'double_arena_stale_marks' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			cfg := arena.ArenaConfig{
				capacity:       limit
				base_alignment: 64
				max_mark_depth: 4
				zero_on_reset:  false
			}
			mut a := arena.new_double_arena(cfg)!
			mut b := arena.new_double_arena(cfg)!
			// Give both arenas matching depth-0 marks so arena_id mismatch is strictly isolated,
			// and also exercise a consumed mark replaced at the same depth.
			bm_local := a.mark_back()!
			_ = a.alloc_back_bytes(sz, 16)!
			a.reset_back_to(bm_local)!
			_ = a.mark_back()!
			_ = a.alloc_back_bytes(sz, 16)!
			bm_other := b.mark_back()!
			bool_out = bm_other.is_valid() && a.back_mark_depth() == 1
			// First confirm consumed bm_local at same depth is rejected.
			if _ := a.reset_back_to(bm_local) {
				bool_out = false
			} else {
				errors.destroy_error(err)
			}
			// Now verify matching-depth foreign bm_other is rejected with err_invalid_mark.
			if _ := a.reset_back_to(bm_other) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(a.back_used_bytes())
			a.destroy()
			b.destroy()
		}
		'double_arena_zero_reset_back' {
			limit := u64(ctx.when_int(case_id, 'int_limit')!)
			f_sz := u64(ctx.when_int(case_id, 'int_input')!)
			b_sz := u64(ctx.when_int(case_id, 'int_arg')!)
			mut da := arena.new_double_arena(arena.ArenaConfig{
				capacity:       limit
				base_alignment: 64
				max_mark_depth: 4
				zero_on_reset:  true
			})!
			mut fv := da.alloc_front_bytes(f_sz, 16)!
			for i := 0; i < fv.len(); i++ {
				fv.set(i, 0xAA)!
			}
			mut bv := da.alloc_back_bytes(b_sz, 16)!
			for i := 0; i < bv.len(); i++ {
				bv.set(i, 0x55)!
			}
			da.reset_back()!
			int_out = i64(da.front_used_bytes())
			int_sec = i64(da.back_used_bytes())
			mut front_intact := true
			for i := 0; i < fv.len(); i++ {
				if fv.at(i)! != 0xAA {
					front_intact = false
					break
				}
			}
			bool_out = front_intact
			bv2 := da.alloc_back_bytes(b_sz, 16)!
			mut back_zero := true
			for i := 0; i < bv2.len(); i++ {
				if bv2.at(i)! != 0 {
					back_zero = false
					break
				}
			}
			bool_sec = back_zero
			da.destroy()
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

fn test_memory_arena_contract() ! {
	cases := [
		'arena-oom-leaves-offset-unchanged',
		'nested-marks-lifo-rollback',
		'rewound-branch-mark-invalidated',
		'cross-arena-mark-rejected',
		'post-reset-mark-rejected',
		'arena-mark-depth-exceeded',
		'scratch-clone-bytes-survives-reset',
		'region-lifo-finalizers-and-idempotent-close',
		'region-finalizers-full-atomic',
		'double-arena-front-back-collision-atomic',
		'double-arena-independent-marks-rollback',
		'double-arena-stale-and-cross-arena-marks-rejected',
		'double-arena-zero-on-reset-back-preserves-front',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'memory-arena'
		test:     'tools.drift.tests.memory_arena_drift_test#test_memory_arena_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_arena_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
