module main

import drift_v
import memory.mapped
import os
import base.errors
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

fn make_temp_path(seq int) string {
	pid := os.getpid()
	tmp := os.temp_dir()
	sep := $if windows { '\\' } $else { '/' }
	res := if tmp.ends_with('/') || tmp.ends_with('\\') {
		'${tmp}memory_mapped_drift_${pid}_${seq}.bin'
	} else {
		'${tmp}${sep}memory_mapped_drift_${pid}_${seq}.bin'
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

fn write_zero_file(path string, byte_len u64) ! {
	mut m := mapped.create(path, byte_len, mapped.OpenOptions{
		access:   .read_write
		fallback: .fail_closed
	})!
	m.close()
}

fn write_bytes_file(path string, data []u8) ! {
	os.write_file_array(path, data)!
}

fn run_mapped_case(mut ctx drift_v.DriftContext, case_id string, seq int) ! {
	op := ctx.when_str(case_id, 'operation')!
	path := make_temp_path(seq)
	defer {
		cleanup_temp_file(path)
	}

	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut bool_out := false
	mut items_out := []json2.Any{}

	match op {
		'unset_access' {
			size := u64(ctx.when_int(case_id, 'int_input')!)
			write_zero_file(path, size)!
			mut ro := mapped.open(path, .read_only)!
			bool_out = ro.is_open()
			ro.close()
			if mut bad := mapped.open(path, .unset) {
				bad.close()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'read_only_mut_view' {
			size := u64(ctx.when_int(case_id, 'int_input')!)
			write_zero_file(path, size)!
			mut ro := mapped.open(path, .read_only)!
			int_out = i64(ro.len())
			if _ := ro.mut_view(0, 8) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			ro.close()
		}
		'read_only_flush' {
			size := u64(ctx.when_int(case_id, 'int_input')!)
			write_zero_file(path, size)!
			mut ro := mapped.open(path, .read_only)!
			int_out = i64(ro.len())
			if _ := ro.flush() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			ro.close()
		}
		'read_write_flush' {
			samples_any := ctx.when_any(case_id, 'samples')!
			samples := decode_u8_samples(samples_any)!
			defer {
				unsafe { samples.free() }
			}
			mut rw := mapped.create(path, u64(samples.len), mapped.OpenOptions{
				access:   .read_write
				fallback: .fail_closed
			})!
			mut mv := rw.mut_view(0, u64(samples.len))!
			for i, b in samples {
				mv.set(i, b)!
			}
			rw.flush()!
			rw.close()

			mut ro := mapped.open(path, .read_only)!
			rv := ro.view(0, u64(samples.len))!
			items_out = []json2.Any{cap: rv.len()}
			for i in 0 .. rv.len() {
				items_out << json2.Any(i64(rv.at(i)!))
			}
			ro.close()
		}
		'copy_on_write_isolation' {
			samples_any := ctx.when_any(case_id, 'samples')!
			samples := decode_u8_samples(samples_any)!
			defer {
				unsafe { samples.free() }
			}
			new_byte := u8(ctx.when_int(case_id, 'int_arg')!)
			write_bytes_file(path, samples)!

			mut cow := mapped.open(path, .copy_on_write)!
			mut mv := cow.mut_view(0, u64(samples.len))!
			mv.set(0, new_byte)!
			cv := cow.view(0, 1)!
			int_out = i64(cv.at(0)!)

			mut ro := mapped.open(path, .read_only)!
			rv := ro.view(0, 1)!
			int_sec = i64(rv.at(0)!)
			ro.close()
			cow.close()
		}
		'multipage_partition' {
			extra := u64(ctx.when_int(case_id, 'int_input')!)
			pg := mapped.page_size()
			total := pg + extra
			mut rw := mapped.create(path, total, mapped.OpenOptions{
				access:   .read_write
				fallback: .fail_closed
			})!
			mut mv := rw.mut_view(0, total)!
			for i in 0 .. int(total) {
				mv.set(i, u8((i * 13 + 7) & 0xff))!
			}
			rw.flush()!
			rw.close()

			mut ro := mapped.open(path, .read_only)!
			int_out = i64(ro.page_count())
			p0 := ro.page_view(0)!
			p1 := ro.page_view(1)!
			int_sec = i64(p1.len())

			mut matched := p0.len() == int(pg) && p1.len() == int(extra)
			if matched {
				for i in 0 .. p0.len() {
					if p0.at(i)! != u8((i * 13 + 7) & 0xff) {
						matched = false
						break
					}
				}
			}
			if matched {
				for j in 0 .. p1.len() {
					idx := int(pg) + j
					if p1.at(j)! != u8((idx * 13 + 7) & 0xff) {
						matched = false
						break
					}
				}
			}
			bool_out = matched
			ro.close()
		}
		'portable_unflushed_close' {
			samples_any := ctx.when_any(case_id, 'samples')!
			samples := decode_u8_samples(samples_any)!
			defer {
				unsafe { samples.free() }
			}
			new_byte := u8(ctx.when_int(case_id, 'int_arg')!)
			write_bytes_file(path, samples)!

			mut pm := mapped.open_portable(path, .read_write)!
			mut mv := pm.mut_view(0, u64(samples.len))!
			mv.set(0, new_byte)!
			pv := pm.view(0, 1)!
			int_out = i64(pv.at(0)!)
			pm.close()

			mut ro := mapped.open(path, .read_only)!
			rv := ro.view(0, 1)!
			int_sec = i64(rv.at(0)!)
			ro.close()
		}
		'detect_truncate_portable' {
			size := u64(ctx.when_int(case_id, 'int_input')!)
			trunc_len := int(ctx.when_int(case_id, 'int_arg')!)
			write_zero_file(path, size)!

			mut pm := mapped.open_portable(path, .read_only)!
			int_out = i64(pm.len())

			mut trunc_buf := []u8{len: trunc_len, init: u8(0)}
			os.write_file_array(path, trunc_buf)!
			unsafe { trunc_buf.free() }

			if _ := pm.verify_file_size() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			pm.close()
		}
		'portable_and_close' {
			samples_any := ctx.when_any(case_id, 'samples')!
			samples := decode_u8_samples(samples_any)!
			defer {
				unsafe { samples.free() }
			}
			write_bytes_file(path, samples)!

			mut pm := mapped.open_portable(path, .read_only)!
			bool_out = pm.is_os_mapped()
			pv := pm.view(0, u64(samples.len))!
			items_out = []json2.Any{cap: pv.len()}
			for i in 0 .. pv.len() {
				items_out << json2.Any(i64(pv.at(i)!))
			}
			pm.close()

			if _ := pm.view(0, 1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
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
		ctx.record_observation_with_writes(case_id, payload, ['fs:temp'])
	}
}

fn test_memory_mapped_contract() ! {
	cases := [
		'unset-access-fails-closed',
		'read-only-rejects-mut-view',
		'read-only-rejects-flush',
		'read-write-flush-persists-bytes',
		'copy-on-write-preserves-backing-file',
		'multipage-pageview-partition',
		'portable-close-without-flush-discards-writes',
		'concurrent-truncate-detected',
		'portable-backend-and-post-close-rejected',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'memory-mapped'
		test:     'tools.drift.tests.memory_mapped_drift_test#test_memory_mapped_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for i, cid in ctx.cases {
			run_mapped_case(mut ctx, cid, i)!
		}
	})!
	assert outcome == 'passed'
}
