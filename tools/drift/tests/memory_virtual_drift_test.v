module main

import drift_v
import memory.mapped
import memory.virtual
import os
import base.errors
import x.json2

fn make_temp_path(seq int) string {
	pid := os.getpid()
	tmp := os.temp_dir()
	sep := $if windows { '\\' } $else { '/' }
	res := if tmp.ends_with('/') || tmp.ends_with('\\') {
		'${tmp}memory_virtual_drift_${pid}_${seq}.bin'
	} else {
		'${tmp}${sep}memory_virtual_drift_${pid}_${seq}.bin'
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

fn run_virtual_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut fs_writes := 0

	match op {
		'unset_reserve' {
			mut valid_reg := virtual.reserve(virtual.ReserveOptions{
				byte_len:   64
				page_class: .standard
				fallback:   .fail_closed
			})!
			bool_out = valid_reg.is_open()
			valid_reg.close()
			if mut inv := virtual.reserve(virtual.ReserveOptions{}) {
				inv.close()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'standard_reserve_rw' {
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			val := u8(ctx.when_int(case_id, 'int_arg')!)
			mut reg := virtual.reserve(virtual.ReserveOptions{
				byte_len:   sz
				page_class: .standard
				fallback:   .fail_closed
			})!
			mut mv := reg.mut_view(0, sz)!
			mv.set(0, val)!
			rv := reg.view(0, sz)!
			int_out = i64(rv.at(0)!)
			pg := reg.page_size()
			bool_out = reg.reserved_len() >= reg.requested_len() && (reg.reserved_len() % pg) == 0
			if _ := reg.view(sz, 1) {
				bool_sec = false
			} else {
				bool_sec = err.code() == virtual.err_out_of_bounds
				errors.destroy_error(err)
			}
			reg.close()
		}
		'region_advise' {
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			flag_any := ctx.when_any(case_id, 'flag')!
			allow_fb := flag_any as bool
			fb := if allow_fb {
				virtual.FallbackPolicy.allow_fallback
			} else {
				virtual.FallbackPolicy.fail_closed
			}
			mut reg := virtual.reserve(virtual.ReserveOptions{
				byte_len:   sz
				page_class: .standard
				fallback:   .fail_closed
			})!
			outcome := reg.advise(.sequential, fb)!
			bool_out = outcome.applied != outcome.fallback_used
			reg.close()
		}
		'region_discard' {
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			flag_any := ctx.when_any(case_id, 'flag')!
			allow_fb := flag_any as bool
			fb := if allow_fb {
				virtual.FallbackPolicy.allow_fallback
			} else {
				virtual.FallbackPolicy.fail_closed
			}
			mut reg := virtual.reserve(virtual.ReserveOptions{
				byte_len:   sz
				page_class: .standard
				fallback:   .fail_closed
			})!
			mut mv := reg.mut_view(0, sz)!
			mv.set(0, 0x55)!
			outcome := reg.discard(fb)!
			rv := reg.view(0, sz)!
			after_byte := rv.at(0)!
			bool_out = (outcome.applied != outcome.fallback_used) && (!outcome.applied || after_byte == 0)
			reg.close()
		}
		'advise_portable_mapping' {
			fs_writes = 1
			flag_any := ctx.when_any(case_id, 'flag')!
			allow_fb := flag_any as bool
			fb := if allow_fb {
				virtual.FallbackPolicy.allow_fallback
			} else {
				virtual.FallbackPolicy.fail_closed
			}
			path := make_temp_path(1)
			defer {
				cleanup_temp_file(path)
			}
			mut created := mapped.create(path, 64, mapped.OpenOptions{
				access:   .read_write
				fallback: .fail_closed
			})!
			created.close()

			mut m := mapped.open_portable(path, .read_only)!
			int_out = i64(m.len())
			if outcome := virtual.advise_mapping(&m, .sequential, fb) {
				bool_out = outcome.applied
				bool_sec = outcome.fallback_used
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			m.close()
		}
		'numa_negative_cpu' {
			cpu_id := int(ctx.when_int(case_id, 'int_input')!)
			n := virtual.node_of(cpu_id)
			bool_out = n != none
		}
		'numa_negative_node' {
			nid := int(ctx.when_int(case_id, 'int_input')!)
			n0 := virtual.new_numa_node(0)!
			bool_out = n0.is_valid()
			if _ := virtual.new_numa_node(nid) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'numa_bind_fallback' {
			sz := u64(ctx.when_int(case_id, 'int_input')!)
			flag_any := ctx.when_any(case_id, 'flag')!
			allow_fb := flag_any as bool
			fb := if allow_fb {
				virtual.FallbackPolicy.allow_fallback
			} else {
				virtual.FallbackPolicy.fail_closed
			}
			mut reg := virtual.reserve(virtual.ReserveOptions{
				byte_len:   sz
				page_class: .standard
				fallback:   .fail_closed
			})!
			node := virtual.new_numa_node(0)!
			outcome := reg.bind(node, fb)!
			bool_out = outcome.applied != outcome.fallback_used
			reg.close()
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
	if fs_writes == 0 {
		ctx.check_frame(case_id, '{"fs:temp":{"observed":true,"writes":0}}')!
	}
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		if fs_writes > 0 {
			ctx.record_observation_with_writes(case_id, payload, ['fs:temp'])
		} else {
			ctx.record_observation_with_writes(case_id, payload, []string{})
		}
	}
}

fn test_memory_virtual_contract() ! {
	cases := [
		'unset-reserve-options-fail-closed',
		'standard-reserve-page-rounded-and-rw',
		'region-advise-sequential-explicit',
		'region-discard-explicit',
		'advise-portable-mapping-fail-closed',
		'advise-portable-mapping-allow-fallback',
		'numa-negative-cpu-returns-none',
		'numa-negative-node-rejected',
		'numa-bind-honest-fallback',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'memory-virtual'
		test:     'tools.drift.tests.memory_virtual_drift_test#test_memory_virtual_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_virtual_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
