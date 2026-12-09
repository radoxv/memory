module main

import drift_v
import memory
import memory.layout
import base.errors
import x.json2

fn decode_u64_samples(any_val json2.Any) ![]u64 {
	arr := any_val as []json2.Any
	mut out := []u64{cap: arr.len}
	for item in arr {
		match item {
			i64 { out << u64(item) }
			int { out << u64(item) }
			f64 { out << u64(item) }
			else { return error('sample item is not an integer') }
		}
	}
	return out
}

fn run_layout_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
		'compute_layout' {
			samples_any := ctx.when_any(case_id, 'samples')!
			vals := decode_u64_samples(samples_any)!
			defer {
				unsafe { vals.free() }
			}
			if vals.len % 2 != 0 {
				return error('compute_layout samples must be pairs')
			}
			mut fields := []layout.FieldSpec{cap: vals.len / 2}
			defer {
				unsafe { fields.free() }
			}
			for i := 0; i < vals.len; i += 2 {
				fields << layout.FieldSpec{
					size:  vals[i]
					align: vals[i + 1]
				}
			}
			mut l := layout.compute_layout(fields)!
			int_out = i64(l.size_bytes())
			int_sec = i64(l.alignment())
			int_ter = i64(l.padding_bytes())
			l.destroy()
		}
		'padded_array_invalid' {
			count := int(ctx.when_int(case_id, 'int_input')!)
			invalid_line := u64(ctx.when_int(case_id, 'int_arg')!)
			mut valid_pa := layout.padded_array[u64](count, 64)!
			bool_out = valid_pa.is_valid()
			valid_pa.destroy()
			if mut inv := layout.padded_array[u64](count, invalid_line) {
				inv.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'padded_array' {
			count := int(ctx.when_int(case_id, 'int_input')!)
			line_size := u64(ctx.when_int(case_id, 'int_arg')!)
			mut pa := layout.padded_array[u64](count, line_size)!
			int_out = i64(pa.stride_bytes())
			mut addrs := []u64{cap: count}
			defer {
				unsafe { addrs.free() }
			}
			mut all_aligned := true
			for i in 0 .. count {
				addr := pa.slot_address(i)!
				if addr % line_size != 0 {
					all_aligned = false
				}
				addrs << addr
			}
			mut all_disjoint := true
			for i in 0 .. count {
				for j := i + 1; j < count; j++ {
					if addrs[i] / line_size == addrs[j] / line_size {
						all_disjoint = false
					}
				}
			}
			bool_out = all_aligned
			bool_sec = all_disjoint
			pa.destroy()
		}
		'blocks_roundtrip' {
			lanes := int(ctx.when_int(case_id, 'int_arg')!)
			samples_any := ctx.when_any(case_id, 'samples')!
			vals := decode_u64_samples(samples_any)!
			defer {
				unsafe { vals.free() }
			}
			mut blk := layout.block[u64](vals, lanes, 64)!
			int_out = i64(blk.block_count())
			int_sec = i64(blk.tail_len())
			last_idx := blk.block_count() - 1
			last_view := blk.block_view(last_idx)!
			mut tail_zeroed := true
			for k := blk.tail_len(); k < lanes; k++ {
				if last_view.at(k)! != 0 {
					tail_zeroed = false
				}
			}
			bool_out = tail_zeroed
			mut dst_buf := memory.buffer[u64](vals.len)!
			mut dst_mv := dst_buf.as_mut_view()!
			_ = blk.flatten_into(mut dst_mv)!
			items_out = []json2.Any{cap: vals.len}
			for i in 0 .. vals.len {
				items_out << json2.Any(i64(dst_buf.at(i)!))
			}
			dst_buf.destroy()
			blk.destroy()
		}
		'blocks_zero_lanes' {
			lanes := int(ctx.when_int(case_id, 'int_arg')!)
			samples_any := ctx.when_any(case_id, 'samples')!
			vals := decode_u64_samples(samples_any)!
			defer {
				unsafe { vals.free() }
			}
			mut valid_blk := layout.block[u64](vals, 4, 64)!
			bool_out = valid_blk.is_valid()
			valid_blk.destroy()
			if mut inv := layout.block[u64](vals, lanes, 64) {
				inv.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'soa_transpose' {
			cols := int(ctx.when_int(case_id, 'int_input')!)
			rows := int(ctx.when_int(case_id, 'int_arg')!)
			samples_any := ctx.when_any(case_id, 'samples')!
			vals := decode_u64_samples(samples_any)!
			defer {
				unsafe { vals.free() }
			}
			mut soa := layout.new_soa_columns[u64](cols, rows, 64)!
			mut src_buf := memory.buffer[u64](vals.len)!
			for i, v in vals {
				src_buf.set(i, v)!
			}
			src_v := src_buf.as_view()!
			soa.transpose_from_aos(src_v)!
			bool_out = soa.verify_equal_lengths()
			c0 := soa.column_view(0)!
			c1 := soa.column_view(1)!
			bool_sec = c0.len() == 2 && c0.at(0)! == 1 && c0.at(1)! == 4 && c1.len() == 2
				&& c1.at(0)! == 2 && c1.at(1)! == 5
			mut dst_buf := memory.buffer[u64](vals.len)!
			mut dst_mv := dst_buf.as_mut_view()!
			soa.transpose_into_aos(mut dst_mv)!
			items_out = []json2.Any{cap: vals.len}
			for i in 0 .. vals.len {
				items_out << json2.Any(i64(dst_buf.at(i)!))
			}
			dst_buf.destroy()
			src_buf.destroy()
			soa.destroy()
		}
		'soa_transpose_mismatch' {
			cols := int(ctx.when_int(case_id, 'int_input')!)
			rows := int(ctx.when_int(case_id, 'int_arg')!)
			samples_any := ctx.when_any(case_id, 'samples')!
			vals := decode_u64_samples(samples_any)!
			defer {
				unsafe { vals.free() }
			}
			mut soa := layout.new_soa_columns[u64](cols, rows, 64)!
			for c in 0 .. cols {
				for r in 0 .. rows {
					soa.set(c, r, 9)!
				}
			}
			mut src_buf := memory.buffer[u64](vals.len)!
			for i, v in vals {
				src_buf.set(i, v)!
			}
			src_v := src_buf.as_view()!
			if _ := soa.transpose_from_aos(src_v) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			total := cols * rows
			mut dst_buf := memory.buffer[u64](total)!
			mut dst_mv := dst_buf.as_mut_view()!
			soa.transpose_into_aos(mut dst_mv)!
			items_out = []json2.Any{cap: total}
			for i in 0 .. total {
				items_out << json2.Any(i64(dst_buf.at(i)!))
			}
			dst_buf.destroy()
			src_buf.destroy()
			soa.destroy()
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

fn test_memory_layout_contract() ! {
	cases := [
		'compute-layout-padding-conservation',
		'padded-array-invalid-line-size-rejected',
		'padded-array-128-byte-line-separation',
		'aosoa-blocks-tail-handling-and-roundtrip',
		'aosoa-zero-lanes-rejected',
		'soa-transpose-roundtrip-equal-lengths',
		'soa-transpose-length-mismatch-atomic',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'memory-layout'
		test:     'tools.drift.tests.memory_layout_drift_test#test_memory_layout_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_layout_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
