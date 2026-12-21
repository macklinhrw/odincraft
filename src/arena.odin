package main

import "core:mem"
import sdl "vendor:sdl3"

// Persistent page-allocated GPU arenas and unified single-pass upload batching.
// Eliminates per-chunk GPUBuffer / GPUTransferBuffer allocation churn and lets every
// geometry pass issue a single DrawGPUPrimitivesIndirect with page-indexed integer world origins.

QUAD_PAGE_SHIFT  :: 6   // 64 quads per page (1,280 bytes)
QUAD_PAGE        :: u32(1) << QUAD_PAGE_SHIFT

RETIRE_FRAMES :: 3

Page_Span :: struct {
	start: u32,   // first page index
	count: u32,   // number of contiguous pages (0 = empty)
}

Gpu_Arena :: struct {
	buf:        ^sdl.GPUBuffer,   // vertex buffer: capacity * page_items * elem_size
	origins:    ^sdl.GPUBuffer,   // storage buffer: capacity * size_of([4]i32)
	capacity:   u32,              // total pages
	page_items: u32,              // elements per page (power of 2)
	elem_size:  u32,              // bytes per element
	free_spans: [dynamic]Page_Span,
	retire:     [RETIRE_FRAMES][dynamic]Page_Span,
	old_bufs:   [RETIRE_FRAMES][dynamic]^sdl.GPUBuffer,
	slot:       int,
}

Copy_Kind :: enum u8 {
	Upload_Buf,
	Upload_Buf_Cycle,
	Upload_Tex,
	Copy_Buf,
}

Copy_Op :: struct {
	kind:     Copy_Kind,
	stage:    ^sdl.GPUTransferBuffer,
	src_off:  u32,
	dst_buf:  ^sdl.GPUBuffer,
	src_buf:  ^sdl.GPUBuffer,
	dst_off:  u32,
	size:     u32,
	dst_tex:  ^sdl.GPUTexture,
	w, h:     u32,
}

Upload_Batch :: struct {
	dev:        ^sdl.GPUDevice,
	staging:    ^sdl.GPUTransferBuffer,
	mapped:     [^]u8,
	used:       u32,
	stage_cap:  u32,
	ops:        [dynamic]Copy_Op,
	old_stage:  [RETIRE_FRAMES][dynamic]^sdl.GPUTransferBuffer,
	slot:       int,
}

upload_init :: proc(u: ^Upload_Batch, dev: ^sdl.GPUDevice, init_bytes: u32 = 4 << 20) {
	u.dev = dev
	u.stage_cap = init_bytes
	u.staging = sdl.CreateGPUTransferBuffer(dev, {usage = .UPLOAD, size = init_bytes})
	reserve(&u.ops, 256)
}

upload_tick :: proc(u: ^Upload_Batch, dev: ^sdl.GPUDevice) {
	u.slot = (u.slot + 1) % RETIRE_FRAMES
	for t in u.old_stage[u.slot] do sdl.ReleaseGPUTransferBuffer(dev, t)
	clear(&u.old_stage[u.slot])
}

upload_stage :: proc(u: ^Upload_Batch, data: rawptr, size: u32, align: u32 = 16) -> (stage: ^sdl.GPUTransferBuffer, off: u32) {
	off = (u.used + align - 1) &~ (align - 1)
	need := off + size
	if u.mapped == nil {
		if need > u.stage_cap {
			if u.staging != nil do append(&u.old_stage[u.slot], u.staging)
			for u.stage_cap < need do u.stage_cap *= 2
			u.staging = sdl.CreateGPUTransferBuffer(u.dev, {usage = .UPLOAD, size = u.stage_cap})
		}
		u.mapped = cast([^]u8)sdl.MapGPUTransferBuffer(u.dev, u.staging, true)
	} else if need > u.stage_cap {
		// Retire the full staging buffer without reading back from write-combined GPU memory;
		// earlier Copy_Ops keep their pointer to old_stage and stay valid for RETIRE_FRAMES.
		sdl.UnmapGPUTransferBuffer(u.dev, u.staging)
		append(&u.old_stage[u.slot], u.staging)
		for u.stage_cap < size do u.stage_cap *= 2
		u.staging = sdl.CreateGPUTransferBuffer(u.dev, {usage = .UPLOAD, size = u.stage_cap})
		u.mapped = cast([^]u8)sdl.MapGPUTransferBuffer(u.dev, u.staging, true)
		u.used = 0
		off = 0
		need = size
	}
	u.used = need
	if size > 0 && data != nil do mem.copy(u.mapped[off:], data, int(size))
	return u.staging, off
}

upload_buf :: proc(u: ^Upload_Batch, dst: ^sdl.GPUBuffer, dst_off: u32, data: rawptr, size: u32, cycle := false) {
	if size == 0 || dst == nil do return
	stage, src_off := upload_stage(u, data, size)
	append(&u.ops, Copy_Op{
		kind = .Upload_Buf_Cycle if cycle else .Upload_Buf,
		stage = stage, src_off = src_off, dst_buf = dst, dst_off = dst_off, size = size,
	})
}

upload_tex :: proc(u: ^Upload_Batch, dst: ^sdl.GPUTexture, w, h: u32, data: rawptr, size: u32) {
	if size == 0 || dst == nil do return
	stage, src_off := upload_stage(u, data, size)
	append(&u.ops, Copy_Op{
		kind = .Upload_Tex,
		stage = stage, src_off = src_off, dst_tex = dst, w = w, h = h, size = size,
	})
}

upload_copy_buf :: proc(u: ^Upload_Batch, src, dst: ^sdl.GPUBuffer, size: u32) {
	if size == 0 do return
	append(&u.ops, Copy_Op{
		kind = .Copy_Buf,
		src_buf = src, dst_buf = dst, size = size,
	})
}

upload_flush :: proc(u: ^Upload_Batch, dev: ^sdl.GPUDevice, cmd: ^sdl.GPUCommandBuffer) {
	if len(u.ops) == 0 && u.mapped == nil do return
	pass := sdl.BeginGPUCopyPass(cmd)
	upload_encode(u, dev, pass)
	sdl.EndGPUCopyPass(pass)
}

upload_encode :: proc(u: ^Upload_Batch, dev: ^sdl.GPUDevice, pass: ^sdl.GPUCopyPass) {
	if u.mapped != nil {
		sdl.UnmapGPUTransferBuffer(dev, u.staging)
		u.mapped = nil
	}
	u.used = 0
	for op in u.ops {
		switch op.kind {
		case .Upload_Buf:
			sdl.UploadToGPUBuffer(pass, {op.stage, op.src_off}, {op.dst_buf, op.dst_off, op.size}, false)
		case .Upload_Buf_Cycle:
			sdl.UploadToGPUBuffer(pass, {op.stage, op.src_off}, {op.dst_buf, op.dst_off, op.size}, true)
		case .Upload_Tex:
			sdl.UploadToGPUTexture(pass,
				{transfer_buffer = op.stage, offset = op.src_off, pixels_per_row = op.w, rows_per_layer = op.h},
				{texture = op.dst_tex, w = op.w, h = op.h, d = 1}, true)
		case .Copy_Buf:
			sdl.CopyGPUBufferToBuffer(pass, {op.src_buf, 0}, {op.dst_buf, 0}, op.size, false)
		}
	}
	clear(&u.ops)
}

// ---- page-allocated GPU arena ---------------------------------------------------------------

arena_init :: proc(a: ^Gpu_Arena, dev: ^sdl.GPUDevice, init_pages, page_items, elem_size: u32) {
	a.capacity = init_pages
	a.page_items = page_items
	a.elem_size = elem_size
	a.buf = sdl.CreateGPUBuffer(dev, {usage = {.VERTEX, .GRAPHICS_STORAGE_READ}, size = init_pages*page_items*elem_size})
	a.origins = sdl.CreateGPUBuffer(dev, {usage = {.GRAPHICS_STORAGE_READ}, size = init_pages*size_of([4]i32)})
	append(&a.free_spans, Page_Span{0, init_pages})
}

arena_insert_free :: proc(a: ^Gpu_Arena, span: Page_Span) {
	if span.count == 0 do return
	// Keep free_spans sorted by start and coalesce neighbours.
	pos := 0
	for pos < len(a.free_spans) && a.free_spans[pos].start < span.start do pos += 1
	inject_at(&a.free_spans, pos, span)
	if pos + 1 < len(a.free_spans) && a.free_spans[pos].start + a.free_spans[pos].count == a.free_spans[pos + 1].start {
		a.free_spans[pos].count += a.free_spans[pos + 1].count
		ordered_remove(&a.free_spans, pos + 1)
	}
	if pos > 0 && a.free_spans[pos - 1].start + a.free_spans[pos - 1].count == a.free_spans[pos].start {
		a.free_spans[pos - 1].count += a.free_spans[pos].count
		ordered_remove(&a.free_spans, pos)
	}
}

arena_tick :: proc(a: ^Gpu_Arena, dev: ^sdl.GPUDevice) {
	a.slot = (a.slot + 1) % RETIRE_FRAMES
	for s in a.retire[a.slot] do arena_insert_free(a, s)
	clear(&a.retire[a.slot])
	for b in a.old_bufs[a.slot] do sdl.ReleaseGPUBuffer(dev, b)
	clear(&a.old_bufs[a.slot])
}

arena_free :: proc(a: ^Gpu_Arena, span: Page_Span) {
	if span.count == 0 do return
	append(&a.retire[a.slot], span)
}

arena_grow :: proc(a: ^Gpu_Arena, dev: ^sdl.GPUDevice, u: ^Upload_Batch, min_extra: u32) {
	old_cap := a.capacity
	grow := max(old_cap / 2, min_extra)
	new_cap := ((old_cap + grow + 63) / 64) * 64
	new_buf := sdl.CreateGPUBuffer(dev, {usage = {.VERTEX, .GRAPHICS_STORAGE_READ}, size = new_cap*a.page_items*a.elem_size})
	new_org := sdl.CreateGPUBuffer(dev, {usage = {.GRAPHICS_STORAGE_READ}, size = new_cap*size_of([4]i32)})
	upload_copy_buf(u, a.buf, new_buf, old_cap*a.page_items*a.elem_size)
	upload_copy_buf(u, a.origins, new_org, old_cap*size_of([4]i32))
	append(&a.old_bufs[a.slot], a.buf, a.origins)
	a.buf, a.origins, a.capacity = new_buf, new_org, new_cap
	arena_insert_free(a, Page_Span{old_cap, new_cap - old_cap})
}

arena_alloc :: proc(a: ^Gpu_Arena, dev: ^sdl.GPUDevice, u: ^Upload_Batch, elem_count: u32) -> Page_Span {
	if elem_count == 0 do return {}
	pages := (elem_count + a.page_items - 1) / a.page_items
	for &s, i in a.free_spans {
		if s.count >= pages {
			out := Page_Span{s.start, pages}
			s.start += pages
			s.count -= pages
			if s.count == 0 do ordered_remove(&a.free_spans, i)
			return out
		}
	}
	arena_grow(a, dev, u, pages)
	for &s, i in a.free_spans {
		if s.count >= pages {
			out := Page_Span{s.start, pages}
			s.start += pages
			s.count -= pages
			if s.count == 0 do ordered_remove(&a.free_spans, i)
			return out
		}
	}
	unreachable()
}

// Allocate pages in `a`, upload `elem_count` elements from `data`, and stamp `origin` across every page.
arena_upload :: proc(a: ^Gpu_Arena, dev: ^sdl.GPUDevice, u: ^Upload_Batch, data: rawptr, elem_count: u32, origin: [4]i32) -> Page_Span {
	if elem_count == 0 do return {}
	span := arena_alloc(a, dev, u, elem_count)
	upload_buf(u, a.buf, span.start*a.page_items*a.elem_size, data, elem_count*a.elem_size)
	// Fill origin entries directly in the mapped staging transfer buffer (zero extra copy).
	org_bytes := span.count * size_of([4]i32)
	stage, src_off := upload_stage(u, nil, org_bytes)
	dst := (cast([^][4]i32)u.mapped[src_off:])[:span.count]
	for &o in dst do o = origin
	append(&u.ops, Copy_Op{
		kind = .Upload_Buf,
		stage = stage, src_off = src_off, dst_buf = a.origins, dst_off = span.start*size_of([4]i32), size = org_bytes,
	})
	return span
}

Arena_Item :: struct {
	data:       rawptr,
	elem_count: u32,
	origin:     [4]i32,
	span:       Page_Span,
}

// Allocate and upload a batch of items, coalescing consecutive contiguous page runs (up to 2 MiB
// per run so the 4 MiB staging buffer never doubles) into one UploadToGPUBuffer per buffer.
arena_upload_batch :: proc(a: ^Gpu_Arena, dev: ^sdl.GPUDevice, u: ^Upload_Batch, items: []Arena_Item) {
	for &it in items {
		if it.elem_count > 0 do it.span = arena_alloc(a, dev, u, it.elem_count)
	}
	page_bytes := a.page_items * a.elem_size
	max_run_pages := max(u32(2 << 20) / page_bytes, 1)
	for i := 0; i < len(items); {
		if items[i].span.count == 0 { i += 1; continue }
		j := i + 1
		total_pages := items[i].span.count
		for j < len(items) && items[j].span.count > 0 &&
		    items[j].span.start == items[i].span.start + total_pages &&
		    total_pages + items[j].span.count <= max_run_pages {
			total_pages += items[j].span.count
			j += 1
		}
		if j == i + 1 {
			it := items[i]
			upload_buf(u, a.buf, it.span.start*page_bytes, it.data, it.elem_count*a.elem_size)
		} else {
			run_bytes := total_pages * page_bytes
			stage, off := upload_stage(u, nil, run_bytes)
			dst := u.mapped[off:]
			p_off := u32(0)
			for k in i..<j {
				it := items[k]
				mem.copy(dst[p_off*page_bytes:], it.data, int(it.elem_count*a.elem_size))
				p_off += it.span.count
			}
			append(&u.ops, Copy_Op{kind = .Upload_Buf, stage = stage, src_off = off, dst_buf = a.buf, dst_off = items[i].span.start*page_bytes, size = run_bytes})
		}
		org_bytes := total_pages * size_of([4]i32)
		ostage, ooff := upload_stage(u, nil, org_bytes)
		odst := (cast([^][4]i32)u.mapped[ooff:])[:total_pages]
		p_off := u32(0)
		for k in i..<j {
			it := items[k]
			for p in 0..<it.span.count do odst[p_off + p] = it.origin
			p_off += it.span.count
		}
		append(&u.ops, Copy_Op{kind = .Upload_Buf, stage = ostage, src_off = ooff, dst_buf = a.origins, dst_off = items[i].span.start*size_of([4]i32), size = org_bytes})
		i = j
	}
}
