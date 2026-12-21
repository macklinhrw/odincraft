#+build !linux
package main

thread_set_background :: proc(nice_val: i32 = 10) {
	_ = nice_val
}
