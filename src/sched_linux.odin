#+build linux
package main

import "core:sys/linux"

// Lower the calling thread's scheduling priority on Linux (where pthread SCHED_OTHER ignores
// thread.Thread_Priority.Low) so background chunk/island builders never preempt the frame thread.
thread_set_background :: proc(nice_val: i32 = 10) {
	_ = linux.setpriority(.PROCESS, i32(linux.gettid()), nice_val)
}
