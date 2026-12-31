module main

import drift_v
import memory.mapped
import os
import base.errors
import x.json2

#include <fcntl.h>
#include <unistd.h>

fn make_window_temp_path(seq int) string {
	pid := os.getpid()
	tmp := os.temp_dir()
	sep := $if windows { '\\' } $else { '/' }
	res := if tmp.ends_with('/') || tmp.ends_with('\\') {
		'${tmp}memory_mapped_window_drift_${pid}_${seq}.bin'
	} else {
		'${tmp}${sep}memory_mapped_window_drift_${pid}_${seq}.bin'
	}
	unsafe { tmp.free() }
	return res
}

fn cleanup_window_temp_file(path string) {
	if os.exists(path) {
		os.rm(path) or { unsafe { err.free() } }
	}
	unsafe { path.free() }
}

fn create_sparse_file(path string, total_size u64) ! {
	if os.exists(path) {
		os.rm(path) or { unsafe { err.free() } }
	}
	fd := C.open(&char(path.str), C.O_RDWR | C.O_CREAT | C.O_EXCL | C.O_CLOEXEC | C.O_NOFOLLOW,
		0o600)
	if fd < 0 {
		return error('failed to create sparse temp file')
	}
	rc := C.ftruncate(fd, total_size)
	_ = C.close(fd)
	if rc != 0 {
		return error('ftruncate failed')
	}
}

fn read_window_byte(m &mapped.Mapping, idx int) !int {
	v := m.view(0, m.len())!
	b := v.at(idx)!
	return int(b)
}

fn run_mapped_window_case(mut ctx drift_v.DriftContext, case_id string, seq int) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut writes := []string{}
	defer {
		unsafe {
			if writes.cap > 0 {
				writes.free()
			}
		}
	}

	match op {
		'window_invalid_options' {
			off := u64(ctx.when_int(case_id, 'int_input')!)
			span := u64(ctx.when_int(case_id, 'int_arg')!)
			if mut bad := mapped.open_window('unused_window_path', mapped.WindowOptions{
				access:   .read_only
				fallback: .fail_closed
				offset:   off
				byte_len: span
			})
			{
				bad.close()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			// Also confirm unset access fails closed with err_invalid_options.
			if mut bad_unset := mapped.open_window('unused_window_path', mapped.WindowOptions{
				access:   .unset
				fallback: .fail_closed
				offset:   0
				byte_len: span
			})
			{
				bad_unset.close()
				return error('unset window access unexpectedly succeeded')
			} else {
				if errors.code_of(err) != mapped.err_invalid_options {
					errors.destroy_error(err)
					return error('unset window access returned unexpected code')
				}
				errors.destroy_error(err)
			}
		}
		'window_offset_overflow' {
			if _ := mapped.align_window(u64(max_i64), 16) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'window_out_of_bounds' {
			writes << 'fs:temp'
			file_sz := u64(ctx.when_int(case_id, 'int_input')!)
			req_len := u64(ctx.when_int(case_id, 'int_arg')!)
			path := make_window_temp_path(seq)
			defer {
				cleanup_window_temp_file(path)
			}
			create_sparse_file(path, file_sz)!
			if mut bad := mapped.open_window(path, mapped.WindowOptions{
				access:   .read_only
				fallback: .fail_closed
				offset:   0
				byte_len: req_len
			})
			{
				bad.close()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'window_above_2gib_roundtrip' {
			writes << 'fs:temp'
			raw_off := u64(ctx.when_int(case_id, 'int_input')!)
			span := u64(ctx.when_int(case_id, 'int_arg')!)
			gran := mapped.allocation_granularity()
			aligned := mapped.align_window(raw_off, span)!
			win_off := aligned.offset
			win_len := if aligned.byte_len < gran { gran } else { aligned.byte_len }
			path := make_window_temp_path(seq)
			defer {
				cleanup_window_temp_file(path)
			}
			create_sparse_file(path, win_off + win_len)!

			mut os_win := mapped.open_window(path, mapped.WindowOptions{
				access:   .read_write
				fallback: .fail_closed
				offset:   win_off
				byte_len: win_len
			})!
			mut mv := os_win.mut_view(0, win_len)!
			mv.set(0, u8(90))!
			mv.set(int(win_len - 1), u8(195))!
			os_win.flush()!
			os_win.close()

			mut port_win := mapped.open_window_portable(path, .read_only, win_off, win_len)!
			defer {
				port_win.close()
			}
			b0 := read_window_byte(&port_win, 0)!
			b1 := read_window_byte(&port_win, int(win_len - 1))!
			int_out = i64(b0)
			int_sec = i64(b1)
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
	if writes.len == 0 {
		ctx.check_frame(case_id, '{"fs:temp": {"writes": 0}}')!
	}
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, writes)
	}
}

fn test_memory_mapped_window_contract() ! {
	cases := [
		'window-unset-or-unaligned-fails-closed',
		'window-offset-overflow-fails-closed',
		'window-beyond-eof-fails-closed',
		'window-above-2gib-os-and-portable-parity',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'memory-mapped-window'
		test:     'tools.drift.tests.memory_mapped_window_drift_test#test_memory_mapped_window_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for i, cid in ctx.cases {
			run_mapped_window_case(mut ctx, cid, i)!
		}
	})!
	assert outcome == 'passed'
}
