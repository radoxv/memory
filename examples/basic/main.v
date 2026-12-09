module main

import memory
import memory.arena
import memory.layout
import memory.pool
import base.errors

fn check_aligned_buffer(mut buf memory.AlignedBuffer[u8]) ! {
	buf.set(0, 42)!
	v := buf.as_view()!
	first := v.at(0)!
	assert first == 42
}

fn run_example() ! {
	mut buf := memory.aligned[u8](64, 64)!
	defer {
		buf.destroy()
	}
	check_aligned_buffer(mut buf)!

	mut a := arena.new(arena.ArenaConfig{
		capacity:       1024
		base_alignment: 64
		max_mark_depth: 8
		zero_on_reset:  true
	})!
	defer {
		a.destroy()
	}
	m := a.mark()!
	mut tmp := a.alloc_bytes(32, 16)!
	tmp.set(0, 7)!
	a.reset_to(m)!

	mut p := pool.new_pool[u64](pool.PoolConfig{
		capacity:        4
		zero_on_release: true
	})!
	defer {
		p.destroy()
	}
	mut lease := p.acquire()!
	defer {
		lease.close()
	}
	lease.set(99)!

	mut padded := layout.padded[u64](123, 64)!
	defer {
		padded.destroy()
	}
	println('memory ok')
}

fn main() {
	run_example() or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		eprintln('memory example failed')
		exit(if code > 0 { 1 } else { 2 })
	}
}
