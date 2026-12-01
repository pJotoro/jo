package jo

// Unless otherwise noted:
// - Time is measured in seconds.
// - Size and distance is measured in meters.

// About hitboxes: I think we should change it so that instead of searching
// for the right hitbox when you need it, we generate all the hitboxes we need
// before running the game based on the same or similar rules, and then just
// access those from an array. It would be so much simpler, and obviously it
// would be better for performance.

// For now, let's not worry about physics or gameplay (what little there is now).
// Instead, we should focus on getting rendering working first, since that is the
// most complicated and hardest to get right. It also gives some ease of mind
// since we can ignore a lot of stuff for now. Obviously we can go back to those
// other things as soon as we get rendering done.

// At some point, we should really take a look at multithreading. I don't think
// we need a full on job system or anything, but just one helper thread during
// initialization. We could easily load all the images and decompress them and
// all that, and then do Vulkan on the other thread and start sending some of
// those sprites to the GPU as soon as possible? I'm not entirely sure how that
// would work, but it's something to think about.

// I think the way we were storing tiles before was better.
// The problem is, if we infer the position of a tile depending on where it is in the tile array, then we have to send a lot more data to the GPU than we would otherwise.
// Obviously we could just create a new array every frame where each tile stores its position in the level, but then, why not just have that in the first place?
// Then, just like we did in Legacy Fantasy, we could have a separate array for collisions, where the array is as big as the level. That way, we still get fast collision detection.
// I have no idea what I was thinking by switching over to this new way of doing things.

// I'm a little unsure about how much I should do to make sure I'm working in the correct coordinate system.
// I remember having a really hard time with that in Legacy Fantasy.
// At the same time, I feel like it's really easy to over-think things like that.

// Is Vulkan 1.0 too much of a hassle? I can't use vkBindImageMemory. I think I'll still use it, but it'll just be harder than I initially realized.

// When it comes to shaders, would it not be better to have a separate program build all the shaders, so that way the main program doesn't have to know anything about the shader files? The only thing is, it would be nice to have live shader editing. I'm not sure what to do here. I guess it'll become clear later on.

// I just came up with an idea: we could write a metaprogram that generates .odin files with the shader binaries and the sprites already loaded in their final form so they can just be used. This would have the benefit that anyone could go and compile and run the game from source themselves without having access to the original Aseprite files. I think this is a really good idea actually.

import "base:intrinsics"
import "base:runtime"
import "core:time"
import "core:strings"
import "core:math"
import "core:bytes"
import "core:io"
import "core:mem"
import "core:compress"
import "core:compress/deflate"
import "core:slice"
import "core:dynlib"
import "core:encoding/json"

import win32 "core:sys/windows"
L :: intrinsics.constant_utf16_cstring

import ase "aseprite"

import vk "vendor:vulkan"

JO_DEBUG :: #config(JO_DEBUG, ODIN_DEBUG)
JO_FULLSCREEN :: #config(JO_FULLSCREEN, !JO_DEBUG)
JO_TOPMOST :: #config(JO_TOPMOST, JO_FULLSCREEN)

VK_DEBUG :: #config(VK_DEBUG, ODIN_DEBUG)
VK_DISABLE_PIPELINE_OPTIMIZATION :: #config(VK_DISABLE_PIPELINE_OPTIMIZATION, VK_DEBUG)

VK_CHECK :: #force_inline proc(res: vk.Result, loc := #caller_location) {
    assert(res == .SUCCESS, loc=loc)
}

vk_destroy_shader_stage :: proc(device: vk.Device, shader_stage: vk.PipelineShaderStageCreateInfo) {
    vk.DestroyShaderModule(device, shader_stage.module, nil)
}

Vk_Frame :: struct {
    cb: vk.CommandBuffer,
    sem_image_available: vk.Semaphore,
    sem_render_finished: vk.Semaphore,
    fence_in_flight: vk.Fence,
}

PIPELINE_COUNT :: 2

Vk_Context :: struct {
    lib: dynlib.Library,

    instance: vk.Instance,

    physical_device: vk.PhysicalDevice,
    physical_device_properties: vk.PhysicalDeviceProperties,
    physical_device_features: vk.PhysicalDeviceFeatures,
    physical_device_memory_properties: vk.PhysicalDeviceMemoryProperties,

    surface: vk.SurfaceKHR,
    surface_capabilities: vk.SurfaceCapabilitiesKHR,
    surface_formats: []vk.SurfaceFormatKHR,

    queue_family_properties: []vk.QueueFamilyProperties,
    queues: []vk.Queue,
    graphics_queue: vk.Queue,
    present_queue: vk.Queue,

    device: vk.Device,

    swapchain: vk.SwapchainKHR,
    swapchain_images: []vk.Image,
    swapchain_image_views: []vk.ImageView,
    swapchain_format: vk.SurfaceFormatKHR,
    swapchain_extent: vk.Extent2D,
    swapchain_framebuffers: []vk.Framebuffer,
    image_idx: u32,

    descriptor_pool: vk.DescriptorPool,
    descriptor_set_layout_uniforms: vk.DescriptorSetLayout,
    descriptor_set_layout_sprites: vk.DescriptorSetLayout,
    descriptor_set_uniforms: vk.DescriptorSet,
    pipeline_cache: vk.PipelineCache,
    pipelines: [PIPELINE_COUNT]vk.Pipeline,
    pipeline_layout: vk.PipelineLayout,
    render_pass: vk.RenderPass,
    sampler: vk.Sampler,

    command_pool: vk.CommandPool,

    frames: []Vk_Frame,
    frame_idx: int,

    static_staging_buffer: Vk_Buffer,
    dynamic_staging_buffer: Vk_Buffer,
    vertex_buffer: Vk_Buffer,
    uniform_buffer: Vk_Buffer,

    image_memory: vk.DeviceMemory,
}

// TODO: Do we want to keep this whole Vk_Buffer wrapper sceme from Legacy Fantasy, or do we want to do something else? It was something I came up with on a whim to solve the problems I was having at the time. I'm not entirely sure if it will hold up for the things I'll be doing now.

Vk_Buffer_Mode :: enum {
	None,
	Write,
	Read,
}

_Vk_Buffer :: struct {
	handle: vk.Buffer,
	size, offset, start: vk.DeviceSize,
	device_memory: vk.DeviceMemory,
	mapped_memory: rawptr,
}

when ODIN_DISABLE_ASSERT {
	Vk_Buffer :: _Vk_Buffer
} else {
	Vk_Buffer :: struct {
		using _: _Vk_Buffer,
		mode: Vk_Buffer_Mode,
	}
}

Uniforms :: struct {
	viewport_size: [2]i32,
	tileset_size: [2]i32,
	tile_size: i32,
}

// Can be transmuted to win32.RECT
Rect :: struct {
	min: [2]i32,
	max: [2]i32,
}

width :: proc "contextless" (ctx: ^Context) -> int {
	when !JO_FULLSCREEN {
		return ctx.monitor.w/2
	} else {
		return ctx.monitor.w
	}
}

height :: proc "contextless" (ctx: ^Context) -> int {
	when !JO_FULLSCREEN {
		return ctx.monitor.h/2
	} else {
		return ctx.monitor.h
	}
}

Sprite_Cell :: struct {
	dst_buf: [dynamic]u8, // invalid after vk_create_static_staging_buffer.

	origin: [2]i32,
	size: [2]i32,
	z_idx: i32,
	layer_idx: u32,
}

Sprite_Frame :: struct {
	/**
	 * Why have multiple cells in each frame? The reason is because that's how Aseprite does 
	 * things. In Aseprite, a sprite is made up of an array of frames, and each frame is made up 
	 * of an array of cells. Each cell contains its own compressed image data, which is what 
	 * SpriteCell::dst_buf stores. When it comes time to actually render the sprite, we render 
	 * each cell as its own texture. This is actually plenty fast, because we don't store a 
	 * different texture for each cell; instead, we make each sprite have one texture array, 
	 * where each cell is one element of the texture array.
	 * 
	 * Now, you might ask: but why not merge the image data from each cell into one image before 
	 * uploading to the GPU? That way, you don't have to render each cell separately, every single 
	 * time; instead, you just do it all on the CPU beforehand. I'm sure this would be faster, but 
	 * it would also be more complicated and less flexible. What if I wanted to apply a shader to 
	 * just one cell? For example, a fire effect to just the player's sword. As it stands, this 
	 * would be pretty trivial.
	 */
	cells: [dynamic]Sprite_Cell,

	/**
	 * Not every frame necessarily has a hitbox. If it exists, it is literally drawn inside of
	 * Aseprite in a layer called "Hitbox". See EntityGetHitbox to find out how a hitbox is
	 * selected for an entity.
	 */
	hitbox: Rect,

	/**
	 * The duration of the frame. See AnimUpdate to find out how this is used.
	 */
	dur: f32,
}

Sprite_Desc :: struct {
	origin: [2]i32,
	size: [2]i32,
	frames: []Sprite_Frame,
	
	vk_image: vk.Image,
	vk_image_view: vk.ImageView,
	vk_image_array_layers: u32,
	vk_descriptor_set: vk.DescriptorSet,
}

Sprite :: distinct string

Anim :: struct {
	sprite: Sprite,
	dt_accumulator: f32,
	frame_idx: u32,
	ended: bool,
}

Entity_Type :: enum u8 {
	Player,
	Boar,
}

Entity_State :: enum u8 {
	Inactive,
	Die,
	Attack,
	Fall,
	Jump,
	Free,
	Hurt,	
}

Entity :: struct {
	anim: Anim,

	pos: [2]f32,
	start_pos: [2]f32,
	vel: [2]f32,

	// TODO: Do I want to pack these more?

	dir: i8,

	type: Entity_Type,
	state: Entity_State,
}

MAX_ENTITIES :: 128
MAX_TILE_LAYERS :: 8
TILE_SIZE :: 32

Tile :: struct {
	atlas_pos: [2]i32,
	level_pos: [2]i32,
}

Tile_Layer :: struct {
	tiles: []Tile,
}

TILE_LAYER_COLLISION_IDX :: 0
TILE_LAYER_TILES_IDX :: 1
TILE_LAYER_PROPS_IDX :: 2
TILE_LAYER_GRASS_IDX :: 3

Level :: struct {
	size: [2]i32,
	entities: [dynamic; MAX_ENTITIES]Entity,
	tile_layers: [4]Tile_Layer,
}

Context :: struct {
	running: bool,
	monitor: struct {
		w, h: int,
	},
	gamepad: Gamepad,
	sprites: map[Sprite]Sprite_Desc,
	arena: mem.Allocator,
	num_sprites: int,
	fixed_dt: f32,
	variable_dt: f32,
	level: Level, // TODO: We should have multiple levels!
	win32_window: win32.HWND,
	win32_instance: win32.HINSTANCE,
}

sprite_player_idle: Sprite
sprite_player_run: Sprite
sprite_player_jump_start: Sprite
sprite_player_jump_end: Sprite
sprite_player_attack: Sprite
sprite_player_die: Sprite

sprite_boar_idle: Sprite
sprite_boar_walk: Sprite
sprite_boar_run: Sprite
sprite_boar_hit: Sprite

sprite_tiles: Sprite

IO_CHECK :: #force_inline proc(#any_int n: int, err: io.Error, loc := #caller_location) {
	assert(err == .None, loc=loc)
}

// Sprite should just be the name of the sprite, without the rest of the path (folders, file extension).
sprite_load :: proc(ctx: ^Context, $path: string) -> Sprite {
	buf := #load(path)
	return _sprite_load(ctx, path, buf)

	_sprite_load :: proc(ctx: ^Context, path: string, buf: []byte) -> Sprite {
		sd: Sprite_Desc

		bytes_reader: bytes.Reader
		rd := bytes.reader_init(&bytes_reader, buf)

		header: ase.Header
		IO_CHECK(io.read_ptr(rd, &header, size_of(header)))
		assert(header.magic_number == 0xA5E0)

		assert(header.color_depth == 32)
		assert((header.pixel_w == 0 || header.pixel_w == 1) && (header.pixel_h == 0 || header.pixel_h == 1))
		assert(header.grid_x == 0)
		assert(header.grid_y == 0)
		assert(header.grid_w == 0 || header.grid_w == 16)
		assert(header.grid_h == 0 || header.grid_h == 16)

		sd.size.x = i32(header.w)
		sd.size.y = i32(header.h)

		sd.frames = make([]Sprite_Frame, header.num_frames, ctx.arena)

		// The hitbox layer and origin layer are specialized layers whose image data is not to be used for rendering.
		// We must search for them so that we can extract information out of them.
		hitbox_layer_idx := max(u16)
		origin_layer_idx := max(u16)

		for &frame, frame_idx in sd.frames {
			ase_frame: ase.Frame
			IO_CHECK(io.read_ptr(rd, &ase_frame, size_of(ase_frame)))
			assert(ase_frame.magic_number == 0xF1FA)

			// Would mean this aseprite file is very old.
			assert(ase_frame.num_chunks != 0)

			frame.dur = f32(ase_frame.frame_dur) / f32(time.Millisecond)

			rd_pos, err := io.seek(rd, 0, .Current)
			assert(err == .None)

			// NOTE: According to the Aseprite spec, all layer chunks are found in the first frame, but not necessarily before everything else in that frame.
			// https://github.com/aseprite/aseprite/blob/main/docs/ase-file-specs.md#layer-chunk-0x2004
			if frame_idx == 0 {
				for chunk_idx, layer_idx := u32(0), u16(0); chunk_idx < ase_frame.num_chunks; chunk_idx += 1 {
					raw_chunk, chunk_type := ase_read_chunk(rd)
					defer delete(raw_chunk)
					if (chunk_type == .Layer) 
					{
						chunk := (^ase.Layer_Chunk)(raw_data(raw_chunk))
						assert(chunk.layer_name.len > 0)

						layer_name := ase_string(&chunk.layer_name)
						if layer_name == "Hitbox" {
							hitbox_layer_is_unique := hitbox_layer_idx == max(u16)
							assert(hitbox_layer_is_unique)
							hitbox_layer_idx = layer_idx
						} else if layer_name == "Origin" {
							origin_layer_is_unique := origin_layer_idx == max(u16)
							assert(origin_layer_is_unique)
							origin_layer_idx = layer_idx;					
						}
						layer_idx += 1;
					}
				}

				IO_CHECK(io.seek(rd, rd_pos, .Start))
			}

			num_cells := 0

			for chunk_idx := u32(0); chunk_idx < ase_frame.num_chunks; chunk_idx += 1 {
				raw_chunk, chunk_type := ase_read_chunk(rd)
				defer delete(raw_chunk)

				if chunk_type == .Cell {
					chunk := (^ase.Cell_Chunk)(raw_data(raw_chunk))
					if chunk.layer_idx == hitbox_layer_idx {
						sd.frames[frame_idx].hitbox = Rect{
							min = {i32(chunk.x), i32(chunk.y)},
							max = {i32(chunk.x) + i32(chunk.w), i32(chunk.y) + i32(chunk.h)},
						}
					} else if chunk.layer_idx == origin_layer_idx {
						if frame_idx == 0 {
							sd.origin = {i32(chunk.x), i32(chunk.y)}
						}
					} else if chunk_type == .Cell {
						assert(chunk.type == .Compressed_Image)

						cell := Sprite_Cell{
							origin = {i32(chunk.x), i32(chunk.y)},
							z_idx = i32(chunk.z_idx),
							layer_idx = u32(chunk.layer_idx),
							size = {i32(chunk.w), i32(chunk.h)},
						}
						assert(cell.size.x != 0 && cell.size.y != 0)

						// It's the zero-sized array at the end of ASE_CellChunk.
						src_buf_size := len(raw_chunk) - size_of(ase.Cell_Chunk)
						src_buf_ptr := rawptr(uintptr(&chunk.h) + size_of(chunk.h))
						src_buf := slice.from_ptr((^u8)(src_buf_ptr), src_buf_size)

						// Decompress the image data.
						res := deflate.decompress_zlib_from_bytes(&cell.dst_buf, src_buf, int(cell.size.x*cell.size.y) * size_of(u32))
						assert(res == nil)

						append(&sd.frames[frame_idx].cells, cell)
					}
				}
			}

			if len(sd.frames[frame_idx].cells) > 0 {
				// Makes the cells draw in the correct order.
				slice.sort_by(sd.frames[frame_idx].cells[:], compare_sprite_cells)
			}
		}

		ctx.num_sprites += 1


		sprite := sprite_from_path(path)
		ctx.sprites[sprite] = sd
		return sprite
	}
}

// assets/legacy_fantasy_high_forest/Folder1/Folder2/Folder2.aseprite => Folder1/Folder2
// assets/legacy_fantasy_high_forest/Assets/SpriteName.aseprite => SpriteName
sprite_from_path :: proc(path: string) -> Sprite {
	lo := len("assets/legacy_fantasy_high_forest/")
	hi := len(path) - len(".aseprite")
	// HACK: Shouldn't we just do this based on whether there are multiple sprites in the same folder?
	// But then we would no longer be able to do this all in one procedure isolated from everything else.
	if (len(path) > lo + len("Assets/") && path[lo:len("Assets/")] != "Assets") || (len(path) <= lo + len("Assets/")) {
		for path[hi] != '/' {
			hi -= 1
		}
	}
	return Sprite(path[lo:hi])
}

main :: proc() {
	ctx: Context
	arena := mem.Arena{data = make([]u8, mem.Gigabyte)}
	ctx.arena = mem.arena_allocator(&arena)

	win32_cursor := win32.GetCursor()

	dpi_aware := false
	if win32.SetProcessDpiAwarenessContext(win32.DPI_AWARENESS_CONTEXT_SYSTEM_AWARE) {
		dpi_aware = true
	}
	dpi := win32.GetDpiForSystem()

	ctx.win32_instance = win32.HINSTANCE(win32.GetModuleHandleW(nil))
	ensure(ctx.win32_instance != nil, win32_last_error_message())

	window_class := win32.WNDCLASSEXW{
	   cbSize = size_of(win32.WNDCLASSEXW),
	   lpfnWndProc = _win32_event_proc,
	   hInstance = win32.HANDLE(ctx.win32_instance),
	   lpszClassName = L("jo_class"),
	}
	{
	   res := win32.RegisterClassExW(&window_class)
	   ensure(res != 0, win32_last_error_message())
	}

	// screen dimensions
	{
	   monitor := win32.MonitorFromPoint({0, 0}, .MONITOR_DEFAULTTOPRIMARY)
	   monitor_info := win32.MONITORINFO{cbSize = size_of(win32.MONITORINFO)}
	   res := win32.GetMonitorInfoW(monitor, &monitor_info)
	   ensure(res == true, win32_last_error_message())
	   ctx.monitor.w = int(monitor_info.rcMonitor.right - monitor_info.rcMonitor.left)
	   ctx.monitor.h = int(monitor_info.rcMonitor.bottom - monitor_info.rcMonitor.top)
	}

	// window
	title := "jo"
	{
	   window_style, window_ex_style: u32
	   window_rect: Rect
	   when !JO_FULLSCREEN {
		   window_style = win32.WS_CAPTION | win32.WS_SYSMENU
		   window_ex_style = 0

		   win32_rect := win32.RECT{i32(ctx.monitor.w/4), i32(ctx.monitor.h/4), i32(ctx.monitor.w/4*3), i32(ctx.monitor.h/4*3)}

		   res := win32.AdjustWindowRectExForDpi(&win32_rect, window_style, false, window_ex_style, u32(dpi))
		   ensure(res == true, win32_last_error_message())

		   window_rect = transmute(Rect)win32_rect
	   } else {
		   window_rect.max.x = ctx.monitor.w
		   window_rect.max.y = ctx.monitor.h
		   window_style = win32.WS_POPUP
		   window_ex_style = 0
	   }
	   when JO_TOPMOST {
		   window_ex_style |= win32.WS_EX_TOPMOST
	   }

	   ctx.win32_window = win32.CreateWindowExW(
		   window_ex_style, 
		   window_class.lpszClassName, 
		   win32.utf8_to_wstring(title),
		   window_style, 
		   window_rect.min.x, 
		   window_rect.min.y, 
		   window_rect.max.x - window_rect.min.x, 
		   window_rect.max.y - window_rect.min.y, 
		   nil, 
		   nil,
		   win32.HANDLE(ctx.win32_instance), 
		   nil)
	   ensure(ctx.win32_window != nil, win32_last_error_message())
	}

	// set event callback user data
	{
		win32.SetLastError(0)
		win32.SetWindowLongPtrW(ctx.win32_window, win32.GWLP_USERDATA, transmute(win32.LONG_PTR)&ctx)
		ensure(win32.GetLastError() == 0, win32_last_error_message())
	}

	{
	   dev_mode := win32.DEVMODEW{dmSize = size_of(win32.DEVMODEW)}
	   res := win32.EnumDisplaySettingsW(nil, win32.ENUM_CURRENT_SETTINGS, &dev_mode)
	   ensure(res == true, "Failed to enumerate display settings.")
	   refresh_rate := dev_mode.dmDisplayFrequency
	   ctx.fixed_dt = 1.0/f32(refresh_rate)
	}

	when JO_FULLSCREEN {
	   win32.SetCursor(nil)
	}

	try_connect_gamepad(&ctx)

	sprite_player_idle = sprite_load(&ctx, "assets/legacy_fantasy_high_forest/Character/Idle/Idle.aseprite")
	sprite_player_run = sprite_load(&ctx, "assets/legacy_fantasy_high_forest/Character/Run/Run.aseprite")
	sprite_player_jump_start = sprite_load(&ctx, "assets/legacy_fantasy_high_forest/Character/Jump-Start/Jump-Start.aseprite")
	sprite_player_jump_end = sprite_load(&ctx, "assets/legacy_fantasy_high_forest/Character/Jump-End/Jump-End.aseprite")
	sprite_player_attack = sprite_load(&ctx, "assets/legacy_fantasy_high_forest/Character/Attack-01/Attack-01.aseprite")
	sprite_player_die = sprite_load(&ctx, "assets/legacy_fantasy_high_forest/Character/Dead/Dead.aseprite")

	sprite_boar_idle = sprite_load(&ctx, "assets/legacy_fantasy_high_forest/Mob/Boar/Idle/Idle.aseprite")
	sprite_boar_walk = sprite_load(&ctx, "assets/legacy_fantasy_high_forest/Mob/Boar/Walk/Walk-Base.aseprite")
	sprite_boar_run = sprite_load(&ctx, "assets/legacy_fantasy_high_forest/Mob/Boar/Run/Run.aseprite")
	sprite_boar_hit = sprite_load(&ctx, "assets/legacy_fantasy_high_forest/Mob/Boar/Hit-Vanish/Hit.aseprite")

	sprite_tiles = sprite_load(&ctx, "assets/legacy_fantasy_high_forest/Assets/Tiles.aseprite")

	vk_ctx: Vk_Context
	vk_init(&ctx, &vk_ctx)

	last_tick := time.tick_now()

	ctx.running = true
	for ctx.running {
		if ctx.gamepad.connected {
		   try_connect_gamepad(&ctx)
		}

		@static window_ready := -1
		if window_ready == -1 {
			window_ready += 1
		} else if window_ready == 0 {
			window_ready += 1
			win32.ShowWindow(ctx.win32_window, win32.SW_SHOW)
		}

		for {
			message: win32.MSG
			if win32.PeekMessageW(&message, ctx.win32_window, 0, 0, win32.PM_REMOVE) {
			   win32.TranslateMessage(&message)
			   win32.DispatchMessageW(&message)
			   continue
			}
			break
		}

		tick := time.tick_now()
		dt_dur := time.tick_diff(last_tick, tick)
		last_tick = tick
		ctx.variable_dt = f32(dt_dur)/f32(time.Second)

		VK_CHECK(vk.WaitForFences(vk_ctx.device, 1, &vk_ctx.frames[vk_ctx.frame_idx].fence_in_flight, true, max(u64)))
		VK_CHECK(vk.ResetFences(vk_ctx.device, 1, &vk_ctx.frames[vk_ctx.frame_idx].fence_in_flight))

		VK_CHECK(vk.AcquireNextImageKHR(vk_ctx.device, vk_ctx.swapchain, max(u64), vk_ctx.frames[vk_ctx.frame_idx].sem_image_available, vk.Fence{}, &vk_ctx.image_idx))

		cb := vk_ctx.frames[vk_ctx.frame_idx].cb
		VK_CHECK(vk.BeginCommandBuffer(cb, &{
		    sType = .COMMAND_BUFFER_BEGIN_INFO,
		    flags = {.ONE_TIME_SUBMIT},
		}))

		vk.CmdBeginRenderPass(cb, &{
		    sType = .RENDER_PASS_BEGIN_INFO,
		    renderPass = vk_ctx.render_pass,
		    framebuffer = vk_ctx.swapchain_framebuffers[int(vk_ctx.image_idx)],
		    renderArea = { extent = vk_ctx.swapchain_extent },
		    clearValueCount = 1,
		    pClearValues = &vk.ClearValue {
		        color = {
		            float32 = {0.0, 0.0, 0.0, 0.0},
		        },
		    },
		}, .INLINE)

		vk.CmdEndRenderPass(cb)

		VK_CHECK(vk.EndCommandBuffer(cb))

		wait_stage := vk.PipelineStageFlags{.COLOR_ATTACHMENT_OUTPUT}
		submit_info := vk.SubmitInfo {
		    sType = .SUBMIT_INFO,
		    waitSemaphoreCount = 1,
		    pWaitSemaphores = &vk_ctx.frames[vk_ctx.frame_idx].sem_image_available,
		    pWaitDstStageMask = &wait_stage,
		    commandBufferCount = 1,
		    pCommandBuffers = &cb,
		    signalSemaphoreCount = 1,
		    pSignalSemaphores = &vk_ctx.frames[vk_ctx.frame_idx].sem_render_finished,
		}
		VK_CHECK(vk.QueueSubmit(vk_ctx.graphics_queue, 1, &submit_info, vk_ctx.frames[vk_ctx.frame_idx].fence_in_flight))

		present_info := vk.PresentInfoKHR {
		    sType = .PRESENT_INFO_KHR,
		    waitSemaphoreCount = 1,
		    pWaitSemaphores = &vk_ctx.frames[vk_ctx.frame_idx].sem_render_finished,
		    swapchainCount = 1,
		    pSwapchains = &vk_ctx.swapchain,
		    pImageIndices = &vk_ctx.image_idx,
		}
		VK_CHECK(vk.QueuePresentKHR(vk_ctx.graphics_queue, &present_info))

		vk_ctx.frame_idx = (vk_ctx.frame_idx + 1) % len(vk_ctx.frames)

		free_all(context.temp_allocator)
	}

}


_win32_event_proc :: proc "system" (window: win32.HWND, message: win32.UINT, w_param: win32.WPARAM, l_param: win32.LPARAM) -> win32.LRESULT {
	context = runtime.default_context()

	// It is possible that the window pointer has not been set yet, because Windows already pushed events before that.
	ctx := transmute(^Context)win32.GetWindowLongPtrW(window, win32.GWLP_USERDATA)
	if ctx == nil {
		return win32.DefWindowProcW(window, message, w_param, l_param)
	}

	result := win32.LRESULT(0)

	switch message {
		case win32.WM_CLOSE, win32.WM_DESTROY, win32.WM_QUIT:
			ctx.running = false

/*
		case win32.WM_KEYDOWN:

		case win32.WM_KEYUP:
*/  

		case:
			result = win32.DefWindowProcW(window, message, w_param, l_param)
			
	}

	return result
}

win32_last_error_message :: proc() -> (string, mem.Allocator_Error) #optional_allocator_error {
	error := win32.GetLastError()
	buf: [512]u16 = ---
	win32.FormatMessageW(win32.FORMAT_MESSAGE_FROM_SYSTEM, nil, error, 0, raw_data(buf[:]), win32.DWORD(len(buf)), nil)
	res, err := win32.wstring_to_utf8(cstring16(raw_data(buf[:])), -1)
	return strings.trim_suffix(res, "\n"), err
}

win32_hresult_message :: proc(hr: win32.HRESULT) -> (string, mem.Allocator_Error) #optional_allocator_error {
	buf: [512]u16 = ---
	win32.FormatMessageW(win32.FORMAT_MESSAGE_FROM_SYSTEM, nil, u32(hr), 0, raw_data(buf[:]), win32.DWORD(len(buf)), nil)
	res, err := win32.wstring_to_utf8(cstring16(raw_data(buf[:])), -1)
	return strings.trim_suffix(res, "\n"), err
}

Gamepad_Button :: enum u16 {
	Dpad_Up,
	Dpad_Down,
	Dpad_Left,
	Dpad_Right,
	Menu_Left,
	Menu_Right,
	Left_Stick,
	Right_Stick,
	Left_Bumper,
	Right_Bumper,
	A = 12,
	B,
	X,
	Y,
}

Gamepad_Buttons :: distinct bit_set[Gamepad_Button; u16]

Gamepad :: struct {
	connected: bool,

	buttons: Gamepad_Buttons,

	left_trigger: f32,
	right_trigger: f32,
	left_stick: [2]f32,
	right_stick: [2]f32,

	trigger_deadzone: f32,
	left_stick_deadzone: f32,
	right_stick_deadzone: f32,
}

try_connect_gamepad :: proc "contextless" (ctx: ^Context) {
	state: win32.XINPUT_STATE = ---
	
	result := win32.XInputGetState(win32.XUSER(0), &state)
	if result != .SUCCESS {
		ctx.gamepad = {}
		return
	}
	xinput_gamepad := state.Gamepad

	g := &ctx.gamepad
	g.connected = true

	g.buttons = transmute(Gamepad_Buttons)xinput_gamepad.wButtons
	
	g.left_trigger = f32(xinput_gamepad.bLeftTrigger)/f32(max(win32.BYTE))
	g.right_trigger = f32(xinput_gamepad.bRightTrigger)/f32(max(win32.BYTE))
	g.left_stick.x = f32(xinput_gamepad.sThumbLX)/f32(max(win32.SHORT))
	g.left_stick.y = f32(xinput_gamepad.sThumbLY)/f32(max(win32.SHORT))
	g.right_stick.x = f32(xinput_gamepad.sThumbRX)/f32(max(win32.SHORT))
	g.right_stick.y = f32(xinput_gamepad.sThumbRY)/f32(max(win32.SHORT))

	g.trigger_deadzone = f32(win32.XINPUT_GAMEPAD_TRIGGER_THRESHOLD)/f32(max(win32.BYTE))
	g.left_stick_deadzone = f32(win32.XINPUT_GAMEPAD_LEFT_THUMB_DEADZONE)/f32(max(win32.SHORT))
	g.right_stick_deadzone = f32(win32.XINPUT_GAMEPAD_RIGHT_THUMB_DEADZONE)/f32(max(win32.SHORT))

	g.left_trigger = remove_deadzone(g.left_trigger, g.trigger_deadzone)
	g.right_trigger = remove_deadzone(g.right_trigger, g.trigger_deadzone)
	g.left_stick.x = remove_deadzone(g.left_stick.x, g.left_stick_deadzone)
	g.left_stick.y = remove_deadzone(g.left_stick.y, g.left_stick_deadzone)
	g.right_stick.x = remove_deadzone(g.right_stick.x, g.right_stick_deadzone)
	g.right_stick.y = remove_deadzone(g.right_stick.y, g.right_stick_deadzone)

	g.left_stick.x, g.left_stick.y = clamp_magnitude(g.left_stick.x, g.left_stick.y)
	g.right_stick.x, g.right_stick.y = clamp_magnitude(g.right_stick.x, g.right_stick.y)

	remove_deadzone :: proc "contextless" (v, d: f32) -> f32 {
		s := math.sign(v)
		v := abs(v)
		minv := max(v-d, 0)
		maxv := 1-d
		return s*v*minv/maxv
	}

	clamp_magnitude :: proc "contextless" (x0, y0: f32) -> (x1, y1: f32) {
		squared_magnitude := x0*x0 + y0*y0
		if squared_magnitude > 1 {
			scale := 1.0 / math.sqrt(squared_magnitude)
			x1 = x0 * scale
			y1 = y0 * scale
		} else {
			x1 = x0
			y1 = y0 
		}
		return
	}
}

gamepad_set_vibration :: proc(ctx: ^Context, left_motor, right_motor: f32, loc := #caller_location) {
	left_motor := left_motor
	right_motor := right_motor
	assert(left_motor >= 0 && left_motor <= 1 && right_motor >= 0 && right_motor <= 1, "Motors must be in range [0.0, 1.0].", loc)
	if !ctx.gamepad.connected {
		return
	}

	xinput_vibration: win32.XINPUT_VIBRATION
	xinput_vibration.wLeftMotorSpeed = win32.WORD(left_motor * f32(max(u16)))
	xinput_vibration.wRightMotorSpeed = win32.WORD(right_motor * f32(max(u16)))
	res := win32.XInputSetState(win32.XUSER(0), &xinput_vibration) == .SUCCESS

	assert(res, "Failed to set vibration.", loc)
}

sprite_get_origin :: proc "contextless" (sd: Sprite_Desc, dir: i8) -> [2]i32 {
	origin := sd.origin
	if (dir == -1) 
	{
		origin.x = sd.size.x - origin.x;
	}
	return origin;
}

entity_get_origin :: proc "contextless" (ctx: ^Context, entity: ^Entity) -> [2]i32 {
	return sprite_get_origin(ctx.sprites[entity.anim.sprite], entity.dir)
}

get_origin :: proc {
	sprite_get_origin,
	entity_get_origin,
}

anim_reset :: proc(anim: ^Anim) {
	anim.frame_idx = 0
	anim.dt_accumulator = 0.0
	anim.ended = false
}

anim_set_sprite :: proc(anim: ^Anim, sprite: Sprite) -> bool {
    sprite_changed := false
    if (anim.sprite != sprite) 
    {
        sprite_changed = true;
        anim_reset(anim)
        anim.sprite = sprite
    }
    return sprite_changed
}

anim_update :: proc "contextless" (ctx: ^Context, anim: ^Anim, loop: bool) {
	sd := ctx.sprites[anim.sprite]
	dur := sd.frames[anim.frame_idx].dur
	dt := ctx.fixed_dt
	num_frames := len(sd.frames)

    if (loop || !anim.ended) 
    {
        anim.dt_accumulator += dt
        if (anim.dt_accumulator >= dur) 
        {
            anim.dt_accumulator = 0.0
            anim.frame_idx += 1
            if (int(anim.frame_idx) >= num_frames) 
            {
                if loop {
                	anim.frame_idx = 0
                } else {
                    anim.frame_idx -= 1
                    anim.ended = true
                }
            }
        }
    }
}

reset_game :: proc(ctx: ^Context) {
	player := &ctx.level.entities[0]
	
	anim_reset(&player.anim)
	anim_set_sprite(&player.anim, sprite_player_idle)
	player.pos = player.start_pos
	player.state = .Free
	player.vel = {}
	player.dir = 1

	for entity_idx := 1; entity_idx < len(ctx.level.entities); entity_idx += 1 {
		enemy := &ctx.level.entities[entity_idx]

		anim_reset(&enemy.anim)
		if (enemy.type == .Boar) {
			anim_set_sprite(&enemy.anim, sprite_boar_idle)
		} 
		// else if (entity.type == .Whatever) {}
		enemy.pos = enemy.start_pos
		enemy.state = .Free
		enemy.vel = {}
		enemy.dir = 1
	}	
}

blah := 0

ase_read_chunk :: proc(rd: io.Reader) -> (chunk: []byte, chunk_type: ase.Chunk_Type) {
	chunk_header: ase.Chunk_Header
	IO_CHECK(io.read_ptr(rd, &chunk_header, size_of(chunk_header)))

	if chunk_header.size != size_of(ase.Chunk_Header) {
		chunk = make_aligned([]byte, chunk_header.size - size_of(ase.Chunk_Header), align_of(int))
		IO_CHECK(io.read(rd, chunk))
		blah += 1
	}

	chunk_type = chunk_header.type

	return
}

compare_sprite_cells :: proc(a, b: Sprite_Cell) -> bool {
	a_order := i32(a.layer_idx) + a.z_idx
	b_order := i32(b.layer_idx) + b.z_idx
	if (a_order < b_order) || ((a_order == b_order) && (a.z_idx < b.z_idx)) {
	    return true
	} else if (b_order < a_order) || ((b_order == a_order) && (b.z_idx < a.z_idx)) {
	    return false
	}
	return true
}

ase_string :: proc(s: ^ase.String) -> string {
	p := uintptr(s)
	p += size_of(ase.String)
	l := int(s.len)
	return string(slice.bytes_from_ptr(rawptr(p), l))
}

Instance :: struct {
	rect: Rect,
	anim_frame_idx: i32,
}

vk_init :: proc(ctx: ^Context, vk_ctx: ^Vk_Context) {
	// vk_load_library
	{
	    did_load: bool
	    vk_ctx.lib, did_load = dynlib.load_library("Vulkan-1.dll")
	    ensure(did_load, "Your system does not support Vulkan.")
	}

	// vk_load_proc_addresses_global
    {
        vkGetInstanceProcAddr := dynlib.symbol_address(vk_ctx.lib, "vkGetInstanceProcAddr")
        vk.load_proc_addresses_global(vkGetInstanceProcAddr)
    }

    instance_extensions := [?]cstring{
    	"VK_KHR_surface",
    	"VK_KHR_win32_surface",
    }

    // vk_create_instance
    {
        app_info := vk.ApplicationInfo {
            sType = .APPLICATION_INFO,
            pApplicationName = "jo",
            applicationVersion = vk.API_VERSION_1_0,
            pEngineName = "jo",
            engineVersion = vk.API_VERSION_1_0,
            apiVersion = vk.API_VERSION_1_0,
        }

        when VK_DEBUG {
        	// GPU Shader Instrumentation requires Vulkan 1.1 or later.
        	app_info.apiVersion = vk.API_VERSION_1_1
        }

        create_info := vk.InstanceCreateInfo {
            sType = .INSTANCE_CREATE_INFO,
            pApplicationInfo = &app_info,
            enabledExtensionCount = u32(len(instance_extensions)),
            ppEnabledExtensionNames = raw_data(instance_extensions[:])
        }

        ensure(vk.CreateInstance(&create_info, nil, &vk_ctx.instance) == .SUCCESS, "Your system does not support Vulkan.")
        vk.load_proc_addresses_instance(vk_ctx.instance)
    }

    // vk_get_physical_device
    {
    	count: u32 = ---
    	VK_CHECK(vk.EnumeratePhysicalDevices(vk_ctx.instance, &count, nil))
    	physical_devices: [16]vk.PhysicalDevice
    	VK_CHECK(vk.EnumeratePhysicalDevices(vk_ctx.instance, &count, raw_data(physical_devices[:])))

    	for p in physical_devices {
    		vk.GetPhysicalDeviceProperties(p, &vk_ctx.physical_device_properties)
    		if vk_ctx.physical_device_properties.deviceType == .DISCRETE_GPU {
    			vk_ctx.physical_device = p
    			break
    		}
    	}

    	if vk_ctx.physical_device == nil {
    		vk_ctx.physical_device = physical_devices[int(count)-1]
    	}

    	vk.GetPhysicalDeviceFeatures(vk_ctx.physical_device, &vk_ctx.physical_device_features)
    	{
	    	vk_ctx.physical_device_features.robustBufferAccess = false
			vk_ctx.physical_device_features.fullDrawIndexUint32 = false
			vk_ctx.physical_device_features.imageCubeArray = false
			vk_ctx.physical_device_features.independentBlend = false
			vk_ctx.physical_device_features.geometryShader = false
			vk_ctx.physical_device_features.tessellationShader = false
			vk_ctx.physical_device_features.sampleRateShading = false
			vk_ctx.physical_device_features.dualSrcBlend = false
			vk_ctx.physical_device_features.logicOp = false
			vk_ctx.physical_device_features.multiDrawIndirect = false
			vk_ctx.physical_device_features.drawIndirectFirstInstance = false
			vk_ctx.physical_device_features.depthClamp = false
			vk_ctx.physical_device_features.depthBiasClamp = false
			vk_ctx.physical_device_features.fillModeNonSolid = false
			vk_ctx.physical_device_features.depthBounds = false
			vk_ctx.physical_device_features.wideLines = false
			vk_ctx.physical_device_features.largePoints = false
			vk_ctx.physical_device_features.alphaToOne = false
			vk_ctx.physical_device_features.multiViewport = false
			vk_ctx.physical_device_features.samplerAnisotropy = false
			vk_ctx.physical_device_features.textureCompressionETC2 = false
			vk_ctx.physical_device_features.textureCompressionASTC_LDR = false
			vk_ctx.physical_device_features.textureCompressionBC = false
			vk_ctx.physical_device_features.occlusionQueryPrecise = false
			vk_ctx.physical_device_features.pipelineStatisticsQuery = false
			vk_ctx.physical_device_features.vertexPipelineStoresAndAtomics = false
			vk_ctx.physical_device_features.fragmentStoresAndAtomics = false
			vk_ctx.physical_device_features.shaderTessellationAndGeometryPointSize = false
			vk_ctx.physical_device_features.shaderImageGatherExtended = false
			vk_ctx.physical_device_features.shaderStorageImageExtendedFormats = false
			vk_ctx.physical_device_features.shaderStorageImageMultisample = false
			vk_ctx.physical_device_features.shaderStorageImageReadWithoutFormat = false
			vk_ctx.physical_device_features.shaderStorageImageWriteWithoutFormat = false
			vk_ctx.physical_device_features.shaderUniformBufferArrayDynamicIndexing = false
			vk_ctx.physical_device_features.shaderSampledImageArrayDynamicIndexing = false
			vk_ctx.physical_device_features.shaderStorageBufferArrayDynamicIndexing = false
			vk_ctx.physical_device_features.shaderStorageImageArrayDynamicIndexing = false
			vk_ctx.physical_device_features.shaderClipDistance = false
			vk_ctx.physical_device_features.shaderCullDistance = false
			vk_ctx.physical_device_features.shaderFloat64 = false
			vk_ctx.physical_device_features.shaderInt64 = false
			vk_ctx.physical_device_features.shaderInt16 = false
			vk_ctx.physical_device_features.shaderResourceResidency = false
			vk_ctx.physical_device_features.shaderResourceMinLod = false
			vk_ctx.physical_device_features.sparseBinding = false
			vk_ctx.physical_device_features.sparseResidencyBuffer = false
			vk_ctx.physical_device_features.sparseResidencyImage2D = false
			vk_ctx.physical_device_features.sparseResidencyImage3D = false
			vk_ctx.physical_device_features.sparseResidency2Samples = false
			vk_ctx.physical_device_features.sparseResidency4Samples = false
			vk_ctx.physical_device_features.sparseResidency8Samples = false
			vk_ctx.physical_device_features.sparseResidency16Samples = false
			vk_ctx.physical_device_features.sparseResidencyAliased = false
			vk_ctx.physical_device_features.variableMultisampleRate = false
			vk_ctx.physical_device_features.inheritedQueries = false
    	}

    	vk.GetPhysicalDeviceMemoryProperties(vk_ctx.physical_device, &vk_ctx.physical_device_memory_properties)
    }

    // vk_create_surface
    {
		VK_CHECK(vk.CreateWin32SurfaceKHR(
	        vk_ctx.instance,
	        &vk.Win32SurfaceCreateInfoKHR{
	            sType = .WIN32_SURFACE_CREATE_INFO_KHR,
	            hinstance = ctx.win32_instance,
	            hwnd = ctx.win32_window,
	        }, 
	        nil,
	        &vk_ctx.surface))

		VK_CHECK(vk.GetPhysicalDeviceSurfaceCapabilitiesKHR(vk_ctx.physical_device, vk_ctx.surface, &vk_ctx.surface_capabilities))

	    count: u32
	    VK_CHECK(vk.GetPhysicalDeviceSurfaceFormatsKHR(vk_ctx.physical_device, vk_ctx.surface, &count, nil))
	    vk_ctx.surface_formats = make([]vk.SurfaceFormatKHR, count, ctx.arena)
	    VK_CHECK(vk.GetPhysicalDeviceSurfaceFormatsKHR(vk_ctx.physical_device, vk_ctx.surface, &count, raw_data(vk_ctx.surface_formats)))
    }

	{
	    count: u32
	    vk.GetPhysicalDeviceQueueFamilyProperties(vk_ctx.physical_device, &count, nil)
	    vk_ctx.queue_family_properties = make([]vk.QueueFamilyProperties, count, ctx.arena)
	    vk.GetPhysicalDeviceQueueFamilyProperties(vk_ctx.physical_device, &count, raw_data(vk_ctx.queue_family_properties))
	}

	// TODO: Find out if there have been any papers written about queue family properties.
	queue_priorities := [128]f32 {
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	    1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0,
	}

	device_extensions := [?]cstring{
		"VK_KHR_swapchain",
	}

	// vk_create_device_and_get_device_queues
	{
		queue_infos := make([dynamic]vk.DeviceQueueCreateInfo, 0, len(vk_ctx.queue_family_properties))
		defer delete(queue_infos)
		queue_count := 0
		for props, queue_family_idx in vk_ctx.queue_family_properties {
		    if props.queueCount > 0 {
		        append(&queue_infos, vk.DeviceQueueCreateInfo{
		            sType = .DEVICE_QUEUE_CREATE_INFO,
		            queueFamilyIndex = u32(queue_family_idx),
		            queueCount = props.queueCount,
		            pQueuePriorities = raw_data(queue_priorities[:]),
		        })
		        queue_count += int(props.queueCount)
		    }
		}

		device_info := vk.DeviceCreateInfo{
		    sType = .DEVICE_CREATE_INFO,
		    queueCreateInfoCount = u32(len(queue_infos)),
		    pQueueCreateInfos = raw_data(queue_infos),
		    enabledExtensionCount = u32(len(device_extensions)),
		    ppEnabledExtensionNames = raw_data(device_extensions[:]),
		    pEnabledFeatures = &vk_ctx.physical_device_features,
		}
		VK_CHECK(vk.CreateDevice(vk_ctx.physical_device, &device_info, nil, &vk_ctx.device))
		vk.load_proc_addresses_device(vk_ctx.device)

		vk_ctx.queues = make([]vk.Queue, queue_count, ctx.arena)
	    queue_array_idx := 0
	    for props, queue_family_idx in vk_ctx.queue_family_properties {
	        for queue_idx in 0..<int(props.queueCount) {
	            vk.GetDeviceQueue(vk_ctx.device, u32(queue_family_idx), u32(queue_idx), &vk_ctx.queues[queue_array_idx])
	            queue_array_idx += 1
	        }
	    }

	    vk_ctx.graphics_queue = vk_ctx.queues[0] // TODO
	    vk_ctx.present_queue = vk_ctx.queues[0] // TODO
	}

    // TODO: Figure out how to select surface based on whether it supports presentation.
    // supported: b32
    // res := vk.GetPhysicalDeviceSurfaceSupportKHR(vk_ctx.physical_device, 0, vk_ctx.surface, &supported)

    // vk_create_swapchain
    {
    	vk_ctx.swapchain_format = vk_ctx.surface_formats[0] // TODO
    	vk_ctx.swapchain_extent = vk_ctx.surface_capabilities.currentExtent

        info := vk.SwapchainCreateInfoKHR {
            sType = .SWAPCHAIN_CREATE_INFO_KHR,
            surface = vk_ctx.surface,
            minImageCount = vk_ctx.surface_capabilities.minImageCount, // TODO
            imageFormat = vk_ctx.swapchain_format.format,
            imageColorSpace = vk_ctx.swapchain_format.colorSpace,
            imageExtent = vk_ctx.swapchain_extent,
            imageArrayLayers = 1,
            imageUsage = {.COLOR_ATTACHMENT},
            preTransform = vk_ctx.surface_capabilities.currentTransform,
            compositeAlpha = {.OPAQUE},
            presentMode = .FIFO,
            clipped = true,
        }

        VK_CHECK(vk.CreateSwapchainKHR(vk_ctx.device, &info, nil, &vk_ctx.swapchain))
    }

    // vk_get_swapchain_images
    {
        count: u32
        VK_CHECK(vk.GetSwapchainImagesKHR(vk_ctx.device, vk_ctx.swapchain, &count, nil))
        vk_ctx.swapchain_images = make([]vk.Image, count, ctx.arena)
        VK_CHECK(vk.GetSwapchainImagesKHR(vk_ctx.device, vk_ctx.swapchain, &count, raw_data(vk_ctx.swapchain_images)))

        vk_ctx.frames = make([]Vk_Frame, len(vk_ctx.swapchain_images), ctx.arena)
    }

    // vk_get_swapchain_image_views
    {
    	vk_ctx.swapchain_image_views = make([]vk.ImageView, len(vk_ctx.swapchain_images), ctx.arena)
    	for &swapchain_image_view, idx in vk_ctx.swapchain_image_views {
    	    VK_CHECK(vk.CreateImageView(vk_ctx.device, &{
    	        sType = .IMAGE_VIEW_CREATE_INFO,
    	        image = vk_ctx.swapchain_images[idx],
    	        viewType = .D2,
    	        format = vk_ctx.swapchain_format.format,
    	        subresourceRange = {
    	            aspectMask = {.COLOR}, 
    	            levelCount = 1, 
    	            layerCount = 1
    	        },
    	    }, nil, &swapchain_image_view))
    	}
    }

    // vk_create_command_pool
    {
    	VK_CHECK(vk.CreateCommandPool(vk_ctx.device, &{
    	    sType = .COMMAND_POOL_CREATE_INFO,
    	    flags = {.TRANSIENT, .RESET_COMMAND_BUFFER},

    	    // TODO:
    	    // queueFamilyIndex = 0,
    	}, nil, &vk_ctx.command_pool))
    }

    // vk_allocate_command_buffers
    {
    	command_buffers: [16]vk.CommandBuffer
    	VK_CHECK(vk.AllocateCommandBuffers(
    	    vk_ctx.device, 
    	    &{ sType = .COMMAND_BUFFER_ALLOCATE_INFO, commandPool = vk_ctx.command_pool, commandBufferCount = u32(len(vk_ctx.frames))}, 
    	    raw_data(command_buffers[:])))
    	for &frame, idx in vk_ctx.frames {
    	    frame.cb = command_buffers[idx]
    	}
    }

    // vk_create_fences
    {
    	for &frame in vk_ctx.frames {
    	    VK_CHECK(vk.CreateFence(vk_ctx.device, &{sType = .FENCE_CREATE_INFO, flags = {.SIGNALED} }, nil, &frame.fence_in_flight))
    	}
    }

    // vk_create_semaphores
    {
    	for &frame in vk_ctx.frames {
    	    VK_CHECK(vk.CreateSemaphore(vk_ctx.device, &{sType = .SEMAPHORE_CREATE_INFO}, nil, &frame.sem_image_available))
    	    VK_CHECK(vk.CreateSemaphore(vk_ctx.device, &{sType = .SEMAPHORE_CREATE_INFO}, nil, &frame.sem_render_finished))
    	}
    }

    // vk_create_sampler
    {
    	info := vk.SamplerCreateInfo{
    		sType = .SAMPLER_CREATE_INFO,
    		magFilter = .NEAREST,
    		minFilter = .NEAREST,
    		mipmapMode = .NEAREST,
    		addressModeU = .REPEAT,
    		addressModeV = .REPEAT,
    		addressModeW = .REPEAT,
    		compareOp = .ALWAYS,
    		borderColor = .INT_OPAQUE_BLACK,
    	};
    	VK_CHECK(vk.CreateSampler(vk_ctx.device, &info, nil, &vk_ctx.sampler))
    }

    // vk_create_descriptor_set_layouts
    {
    	bindings := [?]vk.DescriptorSetLayoutBinding{
    		{
    			binding = 0,
    			descriptorType = .UNIFORM_BUFFER,
    			descriptorCount = 1,
    			stageFlags = {.VERTEX},
    		},
    	}

    	info := vk.DescriptorSetLayoutCreateInfo{
    		sType = .DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
    		bindingCount = u32(len(bindings)),
    		pBindings = raw_data(bindings[:]),
    	}

    	VK_CHECK(vk.CreateDescriptorSetLayout(vk_ctx.device, &info, nil, &vk_ctx.descriptor_set_layout_uniforms))
    	
    }
    {
    	bindings := [?]vk.DescriptorSetLayoutBinding{
    		{
    			binding = 0,
    			descriptorType = .COMBINED_IMAGE_SAMPLER,
    			descriptorCount = 1,
    			stageFlags = {.FRAGMENT},
    		}
    	}

    	info := vk.DescriptorSetLayoutCreateInfo{
    		sType = .DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
    		bindingCount = u32(len(bindings)),
    		pBindings = raw_data(bindings[:]),
    	}

    	VK_CHECK(vk.CreateDescriptorSetLayout(vk_ctx.device, &info, nil, &vk_ctx.descriptor_set_layout_sprites))
    }

    // vk_create_pipeline_layout
    {
    	layouts := [?]vk.DescriptorSetLayout{
    		vk_ctx.descriptor_set_layout_uniforms, 
    		vk_ctx.descriptor_set_layout_sprites,
    	}

    	pipeline_layout_info := vk.PipelineLayoutCreateInfo{
    		sType = .PIPELINE_LAYOUT_CREATE_INFO,
    		setLayoutCount = u32(len(layouts)),
    		pSetLayouts = raw_data(layouts[:]),
    	};

    	VK_CHECK(vk.CreatePipelineLayout(vk_ctx.device, &pipeline_layout_info, nil, &vk_ctx.pipeline_layout))
    }

    // vk_create_render_pass
    {
        color_attachment := vk.AttachmentDescription {
            format = vk_ctx.swapchain_format.format,
            samples = {._1},
            loadOp = .CLEAR,
            storeOp = .STORE,
            stencilLoadOp = .DONT_CARE,
            stencilStoreOp = .DONT_CARE,
            initialLayout = .UNDEFINED,
            finalLayout = .PRESENT_SRC_KHR,
        }

        color_attachment_ref := vk.AttachmentReference {
            attachment = 0,
            layout = .COLOR_ATTACHMENT_OPTIMAL,
        }

        subpass := vk.SubpassDescription {
            pipelineBindPoint = .GRAPHICS,
            colorAttachmentCount = 1,
            pColorAttachments = &color_attachment_ref,
        }

        subpass_dependency := vk.SubpassDependency {
            srcSubpass = vk.SUBPASS_EXTERNAL,
            dstSubpass = 0,
            srcStageMask = {.COLOR_ATTACHMENT_OUTPUT},
            dstStageMask = {.COLOR_ATTACHMENT_OUTPUT},
            srcAccessMask = {},
            dstAccessMask = {.COLOR_ATTACHMENT_WRITE},
        }

        attachments := [?]vk.AttachmentDescription { 
            color_attachment,
        }

        info := vk.RenderPassCreateInfo {
            sType = .RENDER_PASS_CREATE_INFO,
            attachmentCount = u32(len(attachments)),
            pAttachments = raw_data(attachments[:]),
            subpassCount = 1,
            pSubpasses = &subpass,
            dependencyCount = 1,
            pDependencies = &subpass_dependency,
        }

        VK_CHECK(vk.CreateRenderPass(vk_ctx.device, &info, nil, &vk_ctx.render_pass))
    }

    // vk_create_framebuffers
    {
    	vk_ctx.swapchain_framebuffers = make([]vk.Framebuffer, len(vk_ctx.swapchain_images), ctx.arena)
    	for idx in 0..<len(vk_ctx.swapchain_images) {
    	    attachments := [?]vk.ImageView {
    	        vk_ctx.swapchain_image_views[idx],
    	    }

    	    info := vk.FramebufferCreateInfo {
    	        sType = .FRAMEBUFFER_CREATE_INFO,
    	        renderPass = vk_ctx.render_pass,
    	        attachmentCount = u32(len(attachments)),
    	        pAttachments = raw_data(attachments[:]),
    	        width = vk_ctx.swapchain_extent.width,
    	        height = vk_ctx.swapchain_extent.height,
    	        layers = 1,
    	    }
    	    VK_CHECK(vk.CreateFramebuffer(vk_ctx.device, &info, nil, &vk_ctx.swapchain_framebuffers[idx]))
    	}
    }

    // vk_create_pipeline_cache
    {
    	VK_CHECK(vk.CreatePipelineCache(vk_ctx.device, &{sType = .PIPELINE_CACHE_CREATE_INFO}, nil, &vk_ctx.pipeline_cache))
    }

	// vk_create_graphics_pipelines
	{
		dynamic_state_info := vk.PipelineDynamicStateCreateInfo{
			sType = .PIPELINE_DYNAMIC_STATE_CREATE_INFO,
		};
		input_assembly_info := vk.PipelineInputAssemblyStateCreateInfo{
			sType = .PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
			topology = .TRIANGLE_LIST,
		}
		viewport := vk.Viewport{
			width = f32(vk_ctx.swapchain_extent.width),
			height = f32(vk_ctx.swapchain_extent.height),
			maxDepth = 1.0,
		};
		scissor := vk.Rect2D{
			extent = vk_ctx.swapchain_extent,
		}
		viewport_info := vk.PipelineViewportStateCreateInfo{
			sType = .PIPELINE_VIEWPORT_STATE_CREATE_INFO,
			viewportCount = 1,
			pViewports = &viewport,
			scissorCount = 1,
			pScissors = &scissor,
		}
		rasterization_info := vk.PipelineRasterizationStateCreateInfo{
			sType = .PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
			cullMode = {.BACK},
			frontFace = .COUNTER_CLOCKWISE,
			lineWidth = 1.0,
		}
		multisample_info := vk.PipelineMultisampleStateCreateInfo{
			sType = .PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
			rasterizationSamples = {._1},
		}
		blend_attachment_info := vk.PipelineColorBlendAttachmentState{
			blendEnable = true,
			srcColorBlendFactor = .SRC_ALPHA,
			dstColorBlendFactor = .ONE_MINUS_SRC_ALPHA,
			colorBlendOp = .ADD,
			srcAlphaBlendFactor = .ZERO,
			dstAlphaBlendFactor = .ZERO,
			alphaBlendOp = .ADD,
			colorWriteMask = {.R, .G, .B, .A},
		}
		blend_info := vk.PipelineColorBlendStateCreateInfo{
			sType = .PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
			attachmentCount = 1,
			pAttachments = &blend_attachment_info,
		}

		graphics_pipeline_info := vk.GraphicsPipelineCreateInfo{
			sType = .GRAPHICS_PIPELINE_CREATE_INFO,
			pInputAssemblyState = &input_assembly_info,
			pViewportState = &viewport_info,
			pRasterizationState = &rasterization_info,
			pMultisampleState = &multisample_info,
			pColorBlendState = &blend_info,
			pDynamicState = &dynamic_state_info,
			layout = vk_ctx.pipeline_layout, // TODO
			renderPass = vk_ctx.render_pass,
		};
		when VK_DISABLE_PIPELINE_OPTIMIZATION {
			graphics_pipeline_info.flags += vk.PipelineCreateFlags{.DISABLE_OPTIMIZATION}
		}

		// VulkanCreateGraphicsPipelineTile
		tile_vert := vk_create_shader_stage(vk_ctx.device, {.VERTEX}, "build/shaders/tile_vert.spv")
		defer vk.DestroyShaderModule(vk_ctx.device, tile_vert.module, nil)
		tile_frag := vk_create_shader_stage(vk_ctx.device, {.FRAGMENT}, "build/shaders/tile_frag.spv")
		defer vk.DestroyShaderModule(vk_ctx.device, tile_frag.module, nil)
		tile_shader_stages := [?]vk.PipelineShaderStageCreateInfo{
			tile_vert,
			tile_frag,
		}
		tile_vertex_input_bindings := [?]vk.VertexInputBindingDescription{
			{
				binding = 0,
				stride = size_of(Tile),
				inputRate = .INSTANCE,
			},
		}
		tile_vertex_attributes := [?]vk.VertexInputAttributeDescription{
			{
				location = 0,
				binding = 0,
				format = .R32G32_SINT,
				offset = 0, // offset = offsetof(Tile, src),
			},

			// TODO: How are we going to do this?
			// The way we're doing things now is,
			// we no longer store dst in each tile.
			// Instead, it is inferred by the position
			// in the level. Do we calculate it and then
			// put it here? But then at that point, why
			// not just include it in the tile? Alternatively,
			// we could pass the index of the tile, along with
			// the width and height of the level. That way,
			// we could calculate the position in the shader,
			// which we have to do anyway of course because
			// of normalized device coordinates.

			// {
			// 	location = 1,
			// 	binding = 0,
			// 	format = VK_FORMAT_R32G32_SINT,
			// 	offset = offsetof(Tile, dst),
			// },
		}
		tile_vertex_input_info := vk.PipelineVertexInputStateCreateInfo{
			sType = .PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
			vertexBindingDescriptionCount = u32(len(tile_vertex_input_bindings)),
			pVertexBindingDescriptions = raw_data(tile_vertex_input_bindings[:]),
			vertexAttributeDescriptionCount = u32(len(tile_vertex_attributes)),
			pVertexAttributeDescriptions = raw_data(tile_vertex_attributes[:]),
		}
		tile_graphics_pipeline_info := graphics_pipeline_info
		tile_graphics_pipeline_info.stageCount = u32(len(tile_shader_stages))
		tile_graphics_pipeline_info.pStages = raw_data(tile_shader_stages[:])
		tile_graphics_pipeline_info.pVertexInputState = &tile_vertex_input_info

		// VulkanCreateGraphicsPipelineEntity
		entity_vert := vk_create_shader_stage(vk_ctx.device, {.VERTEX}, "build/shaders/entity_vert.spv")
		defer vk.DestroyShaderModule(vk_ctx.device, entity_vert.module, nil)
		entity_frag := vk_create_shader_stage(vk_ctx.device, {.FRAGMENT}, "build/shaders/entity_frag.spv")
		defer vk.DestroyShaderModule(vk_ctx.device, entity_frag.module, nil)
		entity_shader_stages := [?]vk.PipelineShaderStageCreateInfo{
			entity_vert,
			entity_frag,
		}
		entity_vertex_input_bindings := [?]vk.VertexInputBindingDescription{
			{
				binding = 0,
				stride = size_of(Instance),
				inputRate = .INSTANCE,
			},
		}
		entity_vertex_attributes := [?]vk.VertexInputAttributeDescription{
			{
				location = 0,
				binding = 0,
				format = .R32G32B32A32_SINT,
				offset = u32(offset_of(Instance, rect)),
			},
			{
				location = 1,
				binding = 0,
				format = .R32_SINT,
				offset = u32(offset_of(Instance, anim_frame_idx)),
			},
		}
		entity_vertex_input_info := vk.PipelineVertexInputStateCreateInfo{
			sType = .PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
			vertexBindingDescriptionCount = u32(len(entity_vertex_input_bindings)),
			pVertexBindingDescriptions = raw_data(entity_vertex_input_bindings[:]),
			vertexAttributeDescriptionCount = u32(len(entity_vertex_attributes)),
			pVertexAttributeDescriptions = raw_data(entity_vertex_attributes[:]),
		}
		entity_graphics_pipeline_info := graphics_pipeline_info
		entity_graphics_pipeline_info.stageCount = u32(len(entity_shader_stages))
		entity_graphics_pipeline_info.pStages = raw_data(entity_shader_stages[:])
		entity_graphics_pipeline_info.pVertexInputState = &entity_vertex_input_info

		infos := [PIPELINE_COUNT]vk.GraphicsPipelineCreateInfo{
			tile_graphics_pipeline_info,
			entity_graphics_pipeline_info,
		}

		VK_CHECK(vk.CreateGraphicsPipelines(vk_ctx.device, vk_ctx.pipeline_cache, u32(len(infos)), raw_data(infos[:]), nil, raw_data(vk_ctx.pipelines[:])))

	}

	load_level(ctx)

	// vk_create_static_staging_buffer
	{
		for sprite, sd in ctx.sprites {
			for frame in sd.frames {
				for cell in frame.cells {
					vk_ctx.static_staging_buffer.size += vk.DeviceSize(cell.size.x*cell.size.y * size_of(u32))
				}
			}
		}
		vk_ctx.static_staging_buffer.size += size_of(Uniforms)
		for tile_layer in ctx.level.tile_layers {
			vk_ctx.static_staging_buffer.size += vk.DeviceSize(len(tile_layer.tiles)*size_of(Tile))
		}

		vk_ctx.static_staging_buffer = vk_create_buffer(vk_ctx, vk_ctx.static_staging_buffer.size, {.TRANSFER_SRC}, {.HOST_VISIBLE, .HOST_COHERENT})

		vk_map_buffer_memory(vk_ctx, &vk_ctx.static_staging_buffer)

		for sprite, sd in ctx.sprites {
			for frame in sd.frames {
				for &cell in frame.cells {
					vk_copy_buffer(cell.dst_buf[:], &vk_ctx.static_staging_buffer)
					delete(cell.dst_buf)
				}
			}
		}
		tileset_dimensions: [2]i32 = ---
		{
			tileset := ctx.sprites["Tiles"]
			tileset_dimensions = tileset.size
		}
		uniforms := Uniforms{
			viewport_size = {i32(width(ctx)), i32(height(ctx))},
			tileset_size = tileset_dimensions,
			tile_size = TILE_SIZE,
		}
		vk_copy_buffer(size_of(uniforms), &uniforms, &vk_ctx.static_staging_buffer)
		for tile_layer in ctx.level.tile_layers {
			vk_copy_buffer(tile_layer.tiles, &vk_ctx.static_staging_buffer)
		}

		assert(vk_ctx.static_staging_buffer.offset == vk_ctx.static_staging_buffer.size)
		vk_unmap_buffer_memory(vk_ctx, &vk_ctx.static_staging_buffer)
	}

	// vk_create_images
	{
		mem_req := make([]vk.MemoryRequirements, len(ctx.sprites))
		defer delete(mem_req)
		memory_offset := uint(0)
		i := 0
		for sprite, &sd in ctx.sprites {
			info := vk.ImageCreateInfo{
				sType = .IMAGE_CREATE_INFO,
				imageType = .D2,
				format = .R8G8B8A8_SRGB,
				extent = vk.Extent3D{u32(sd.size.x), u32(sd.size.y), 1},
				mipLevels = 1,
				samples = {._1},
				usage = {.TRANSFER_DST, .SAMPLED},
			}

			// Different frames might have different amounts of cells.
			for frame in sd.frames {
				info.arrayLayers += u32(len(frame.cells))
			}
			sd.vk_image_array_layers = info.arrayLayers

			VK_CHECK(vk.CreateImage(vk_ctx.device, &info, nil, &sd.vk_image))

			vk.GetImageMemoryRequirements(vk_ctx.device, sd.vk_image, &mem_req[i])
			memory_offset = mem.align_forward_uint(memory_offset, uint(mem_req[i].alignment))
			memory_offset += uint(mem_req[i].size)
			i += 1
		}

		allocate_info := vk.MemoryAllocateInfo{
			sType = .MEMORY_ALLOCATE_INFO,
			allocationSize = vk.DeviceSize(memory_offset),

			// NOTE: It's ok to just use &mem_req[0] here because all of these images are just
			// 2D sRGB images. It would be really pathological for an implementation to not
			// support the same memory types for all of them. That is to say, it would break
			// a lot more renderers than just this one.
			memoryTypeIndex = vk_get_memory_type_idx(vk_ctx, mem_req[0], {.DEVICE_LOCAL}),
		}
		VK_CHECK(vk.AllocateMemory(vk_ctx.device, &allocate_info, nil, &vk_ctx.image_memory))

		memory_offset = 0
		for sprite, &sd in ctx.sprites {
			memory_offset = mem.align_forward_uint(memory_offset, uint(mem_req[i].alignment))
			vk.BindImageMemory(vk_ctx.device, sd.vk_image, vk_ctx.image_memory, vk.DeviceSize(memory_offset))
			memory_offset += uint(mem_req[i].size)
			i += 1

			if (sprite == "Tiles") {
				assert(sd.vk_image_array_layers == 1)
				info := vk.ImageViewCreateInfo{
					sType = .IMAGE_VIEW_CREATE_INFO,
					image = sd.vk_image,
					viewType = .D2,
					format = .R8G8B8A8_SRGB,
					subresourceRange = {
						aspectMask = {.COLOR},
						baseMipLevel = 0,
						levelCount = 1,
						baseArrayLayer = 0,
						layerCount = 1,
					},
				}
				VK_CHECK(vk.CreateImageView(vk_ctx.device, &info, nil, &sd.vk_image_view))
			} else {
				info := vk.ImageViewCreateInfo{
					sType = .IMAGE_VIEW_CREATE_INFO,
					image = sd.vk_image,
					viewType = .D2_ARRAY,
					format = .R8G8B8A8_SRGB,
					subresourceRange = {
						aspectMask = {.COLOR},
						baseMipLevel = 0,
						levelCount = 1,
						baseArrayLayer = 0,
						layerCount = sd.vk_image_array_layers,
					},
				}
				VK_CHECK(vk.CreateImageView(vk_ctx.device, &info, nil, &sd.vk_image_view))
			}
		}
	}

	// vk_create_descriptor_pool
	{
		sizes := [?]vk.DescriptorPoolSize{
			{
				.UNIFORM_BUFFER,
				1,
			},
			{
				.COMBINED_IMAGE_SAMPLER,
				u32(len(ctx.sprites)),
			},
		};

		info := vk.DescriptorPoolCreateInfo{
			sType = .DESCRIPTOR_POOL_CREATE_INFO,
			maxSets = u32(len(ctx.sprites))+1,
			poolSizeCount = u32(len(sizes)),
			pPoolSizes = raw_data(sizes[:]),
		};

		VK_CHECK(vk.CreateDescriptorPool(vk_ctx.device, &info, nil, &vk_ctx.descriptor_pool))
	}

	// vk_create_uniform_buffer
	{
		vk_ctx.uniform_buffer = vk_create_buffer(vk_ctx, size_of(Uniforms), {.UNIFORM_BUFFER, .TRANSFER_DST}, {.DEVICE_LOCAL})
	}

	// vk_alloc_and_write_descriptor_sets
	{
		descriptor_set_count := len(ctx.sprites) + 1

		descriptor_set_layouts := make([]vk.DescriptorSetLayout, descriptor_set_count)
		defer delete(descriptor_set_layouts)
		descriptor_set_layouts[0] = vk_ctx.descriptor_set_layout_uniforms
		for i in 1..<descriptor_set_count {
			descriptor_set_layouts[i] = vk_ctx.descriptor_set_layout_sprites
		}

		info := vk.DescriptorSetAllocateInfo{
			sType = .DESCRIPTOR_SET_ALLOCATE_INFO,
			descriptorPool = vk_ctx.descriptor_pool,
			descriptorSetCount = u32(descriptor_set_count),
			pSetLayouts = raw_data(descriptor_set_layouts),
		};

		descriptor_sets := make([]vk.DescriptorSet, descriptor_set_count)
		defer delete(descriptor_sets)
		vk.AllocateDescriptorSets(vk_ctx.device, &info, raw_data(descriptor_sets))

		image_infos := make([]vk.DescriptorImageInfo, descriptor_set_count - 1)
		defer delete(image_infos)

		writes := make([]vk.WriteDescriptorSet, descriptor_set_count) 
		defer delete(writes)

		vk_ctx.descriptor_set_uniforms = descriptor_sets[0]
		writes[0] = vk.WriteDescriptorSet{
		    sType = .WRITE_DESCRIPTOR_SET,
		    dstSet = vk_ctx.descriptor_set_uniforms,
		    dstBinding = 0,
		    descriptorCount = 1,
		    descriptorType = .UNIFORM_BUFFER,
		    pBufferInfo = &{
		    	buffer = vk_ctx.uniform_buffer.handle,
		    	offset = 0,
		    	range = vk_ctx.uniform_buffer.size,
		    },
		}

		i := 1
		for sprite, &sd in ctx.sprites {
			sd.vk_descriptor_set = descriptor_sets[i]

			image_infos[i-1] = vk.DescriptorImageInfo{
				sampler = vk_ctx.sampler,
				imageView = sd.vk_image_view,
				imageLayout = .SHADER_READ_ONLY_OPTIMAL,
			}

			writes[i] = vk.WriteDescriptorSet{
			    sType = .WRITE_DESCRIPTOR_SET,
			    dstSet = sd.vk_descriptor_set,
			    dstBinding = 0,
			    descriptorCount = 1,
			    descriptorType = .COMBINED_IMAGE_SAMPLER,
			    pImageInfo = &image_infos[i-1],
			}

			i += 1
		}
		assert(i == descriptor_set_count)

		vk.UpdateDescriptorSets(vk_ctx.device, u32(descriptor_set_count), raw_data(writes), 0, nil)
	}

	// vk_create_dynamic_staging_buffer
	{
		size := vk.DeviceSize(len(ctx.level.entities)*size_of(Instance)*2)
		vk_ctx.dynamic_staging_buffer = vk_create_buffer(vk_ctx, size, {.TRANSFER_SRC}, {.HOST_VISIBLE, .HOST_COHERENT})
		vk_map_buffer_memory(vk_ctx, &vk_ctx.dynamic_staging_buffer)
	}

	// vk_create_vertex_buffer
	{
		size := len(ctx.level.entities)*size_of(Instance)*2
		for tile_layer in ctx.level.tile_layers {
			size += len(tile_layer.tiles)*size_of(Tile)
		}
		vk_ctx.vertex_buffer = vk_create_buffer(vk_ctx, vk.DeviceSize(size), {.VERTEX_BUFFER, .TRANSFER_DST}, {.DEVICE_LOCAL})
	}


}

load_level :: proc(ctx: ^Context) {
	json_data: json.Value
	{
		file_data := #load("assets/levels/test.ldtk")
		err: json.Error
		json_data, err = json.parse(file_data)
		assert(err == .None)
	}
	defer json.destroy_value(json_data)

	root := json_data.(json.Object)

	levels := root["levels"].(json.Array)
	level := levels[0].(json.Object)

	// get_level_dimensions
	{
		w := level["pxWid"].(f64)
		h := level["pxHei"].(f64)
		ctx.level.size.x = i32(w)/TILE_SIZE
		ctx.level.size.y = i32(h)/TILE_SIZE
	}

	for &tile_layer in ctx.level.tile_layers {
		tile_layer.tiles = make([]Tile, ctx.level.size.x*ctx.level.size.y, ctx.arena)
	}

	// Names of the layers in LDtk.
	// That way, I can easily change them later.
	LAYER_COLLISIONS :: "IntGrid"
	LAYER_TILES :: "Tiles"
	LAYER_PROPS :: "Props"
	LAYER_GRASS :: "Grass"
	LAYER_PLAYER :: "Player"
	LAYER_ENEMIES :: "Enemies"

	append_nothing(&ctx.level.entities) // the player

	layer_instances := level["layerInstances"].(json.Array)
	for layer_instance in layer_instances {
		layer_instance := layer_instance.(json.Object)
		type := layer_instance["__type"].(string)
		ident := layer_instance["__identifier"].(string)

		// TODO: Should we be using math.floor before casting from f64 to i32?

		if type == "Tiles" {
			tile_layer: ^Tile_Layer
			if ident == LAYER_TILES {
				tile_layer = &ctx.level.tile_layers[0]
			} else if ident == LAYER_PROPS {
				tile_layer = &ctx.level.tile_layers[1]
			} else if ident == LAYER_GRASS {
				tile_layer = &ctx.level.tile_layers[2]
			}

			grid_tiles := layer_instance["gridTiles"].(json.Array)
			for grid_tile in grid_tiles {
				grid_tile := grid_tile.(json.Object)

				src := grid_tile["src"].(json.Array)
				src_x := i32(src[0].(f64)/TILE_SIZE)
				src_y := i32(src[1].(f64)/TILE_SIZE)

				dst := grid_tile["px"].(json.Array)
				dst_x := i32(dst[0].(f64)/TILE_SIZE)
				dst_y := i32(dst[1].(f64)/TILE_SIZE)
				
				i := int(dst_y*ctx.level.size.x + dst_x)
				runtime.bounds_check_error_loc(index = i, count = int(ctx.level.size.x*ctx.level.size.y))
				tile_layer.tiles[i] = {src_x, src_y}
			}
		} else if type == "Entities" {
			entity_instances := layer_instance["entityInstances"].(json.Array)
			if ident == LAYER_PLAYER {
				entity_instance := entity_instances[0].(json.Object)
				world_x := entity_instance["__worldX"].(f64)
				world_y := entity_instance["__worldY"].(f64)
				ctx.level.entities[0].start_pos = {f32(world_x), f32(world_y)}
			} else if ident == LAYER_ENEMIES {
				for entity_instance in entity_instances {
					entity_instance := entity_instance.(json.Object)
					ident := entity_instance["__identifier"].(json.
						String)
					world_x := entity_instance["__worldX"].(f64)
					world_y := entity_instance["__worldY"].(f64)
					enemy := Entity{
						start_pos = {f32(world_x), f32(world_y)}
					}
					if ident == "Boar" {
						enemy.type = .Boar
					}
					append(&ctx.level.entities, enemy)
				}
			}
		}
	}
}

vk_get_memory_type_idx :: proc(vk_ctx: ^Vk_Context, mem_req: vk.MemoryRequirements, properties: vk.MemoryPropertyFlags, loc := #caller_location) -> (memory_type_idx: u32) {
    found := false
    for memory_type_idx = 0; memory_type_idx < vk_ctx.physical_device_memory_properties.memoryTypeCount; memory_type_idx += 1 {
    	memory_type_supported := mem_req.memoryTypeBits & (1 << memory_type_idx) != 0
    	memory_property_supported := vk_ctx.physical_device_memory_properties.memoryTypes[int(memory_type_idx)].propertyFlags & properties != {}
        if memory_type_supported && memory_property_supported {
            found = true
            break
        }
    }
    assert(found, loc=loc)
    return
}

vk_create_shader_stage_from_path :: #force_inline proc(device: vk.Device, stage: vk.ShaderStageFlags, $path: string) -> vk.PipelineShaderStageCreateInfo {
	data := #load(path)
	return vk_create_shader_stage_from_data(device, stage, data)
}

vk_create_shader_stage_from_data :: proc(device: vk.Device, stage: vk.ShaderStageFlags, data: []byte) -> (res: vk.PipelineShaderStageCreateInfo) {
	res = {
	    sType = .PIPELINE_SHADER_STAGE_CREATE_INFO,
	    stage = stage,
	    pName = "main",
	}

	info := vk.ShaderModuleCreateInfo{
	    sType = .SHADER_MODULE_CREATE_INFO,
	    codeSize = len(data),
	    pCode = (^u32)(raw_data(data)),
	}
	VK_CHECK(vk.CreateShaderModule(device, &info, nil, &res.module))

	return
}

vk_create_shader_stage :: proc {
	vk_create_shader_stage_from_path,
	vk_create_shader_stage_from_data,
}

vk_create_buffer :: proc(vk_ctx: ^Vk_Context, size: vk.DeviceSize, usage: vk.BufferUsageFlags, memory_properties: vk.MemoryPropertyFlags) -> (res: Vk_Buffer)
{
	res = Vk_Buffer{size = size}
	{
		queue_family_idx := u32(0) // Because I already know I will only ever use the graphics queue family, which is always the first one.
		buffer_info := vk.BufferCreateInfo{
			sType = .BUFFER_CREATE_INFO,
			size = size,
			usage = usage,

			queueFamilyIndexCount = 1,
			pQueueFamilyIndices = &queue_family_idx,
		};
		VK_CHECK(vk.CreateBuffer(vk_ctx.device, &buffer_info, nil, &res.handle));
	}
	{
		mem_req: vk.MemoryRequirements
		vk.GetBufferMemoryRequirements(vk_ctx.device, res.handle, &mem_req)
		memory_type_idx := vk_get_memory_type_idx(vk_ctx, mem_req, memory_properties)
		mem_info := vk.MemoryAllocateInfo{
			sType = .MEMORY_ALLOCATE_INFO,
			allocationSize = mem_req.size,
			memoryTypeIndex = memory_type_idx,
		}
		VK_CHECK(vk.AllocateMemory(vk_ctx.device, &mem_info, nil, &res.device_memory))
	}
	{
		memory_offset := vk.DeviceSize(0)
		VK_CHECK(vk.BindBufferMemory(vk_ctx.device, res.handle, res.device_memory, memory_offset))
	}
	return
}

vk_destroy_buffer :: proc(vk_ctx: ^Vk_Context, buffer: ^Vk_Buffer) 
{
	assert(buffer.mapped_memory == nil)
	assert(buffer.handle != vk.Buffer{})
	assert(buffer.device_memory != vk.DeviceMemory{})

	vk.DestroyBuffer(vk_ctx.device, buffer.handle, nil)
	vk.FreeMemory(vk_ctx.device, buffer.device_memory, nil)

	buffer^ = {}
}

/**
 * If the functions below seem a little strange, that's because they are.
 * Normally, you wouldn't mess with buffer or image memory directly in this way.
 * Instead, you would use what's called a "render graph" which handles memory management for you, as well as synchronization.
 * But in my view, doing things that way defeats the purpose of using Vulkan. Please read postmortem.md if you want to learn more.

 * The basic idea is that it is never the case that you want to read from or write to a buffer at the same time.
 * For example, let's say I want to transfer some vertices to the GPU.
 * In order to do that in Vulkan, you can't *just* say glBufferData or something like you can in OpenGL (Direct3D11 has a similar thing). Instead, you have to do the following:
	
	1. Create and allocate a vertex buffer and a staging buffer, where the staging buffer has at least as much memory as the vertex buffer.
	2. Map the vertices to the staging buffer.
	3. Transfer both buffers to the GPU.
	4. Copy vertices from the staging buffer to the vertex buffer.
 
 * The above list glosses over many details, but whatever, you get the general idea.
 * To start off, in (2) it is clearly the case that there is absolutely no reason why I would want to read vertices from the staging buffer, as nothing has been written yet!
 * Furthermore, once the vertices have been written to the staging buffer, there is no reason why I'd want to write to it anymore. Writing again before first reading from it would cause the vertices I'd just written to become invalid.
 * In the same way, until I have transferred the vertices from the staging buffer to the vertex buffer, there is no reason why I'd want to read vertices from the vertex buffer.

 * Given the above, it would seem like a good idea to assign each buffer a mode.
 * What this mode is doesn't actually matter, as Vulkan will do whatever you tell it to, regardless of whether it makes sense.
 * However, for debugging purposes, we can assert that a buffer only be used for particular purposes based on which mode it is in.
 * 
 * Furthermore, we also give each buffer an 'offset' that automatically advances with each read or write, and also that determines where the next read or write will happen.
 * 'start' works the same way, except it doesn't get automatically advanced.
 * 
 * If the above explanation isn't clear, I would strongly recommend reading the code below. Having already read the above explanation, you should be able to understand it just fine.
*/

vk_map_buffer_memory :: proc(vk_ctx: ^Vk_Context, buffer: ^Vk_Buffer) {
	when !ODIN_DISABLE_ASSERT {
		assert(buffer.mapped_memory != nil)
		assert(buffer.mode == .None)
		buffer.mode = .Write
	}
	VK_CHECK(vk.MapMemory(vk_ctx.device, buffer.device_memory, buffer.start + buffer.offset, buffer.size - buffer.start, vk.MemoryMapFlags{}, &buffer.mapped_memory))
}

vk_unmap_buffer_memory :: proc(vk_ctx: ^Vk_Context, buffer: ^Vk_Buffer) {
	when !ODIN_DISABLE_ASSERT {
		assert(buffer.mapped_memory != nil)
		assert(buffer.mode == .Write)
		buffer.mode = .None
	}
	vk.UnmapMemory(vk_ctx.device, buffer.device_memory)
	buffer.mapped_memory = nil
	buffer.offset = 0
}

vk_copy_buffer_ptr :: proc(src_size: vk.DeviceSize, src: rawptr, dst: ^Vk_Buffer) {
	when !ODIN_DISABLE_ASSERT {
		assert(src_size > 0)
		assert(dst.mapped_memory != nil)
		assert(dst.offset + src_size <= dst.size - dst.start)
		assert(dst.mode == .Write)
	}

	mapped_memory := dst.mapped_memory
	mem.copy(rawptr(uintptr(mapped_memory) + uintptr(dst.start) + uintptr(dst.offset)), src, int(src_size))
	dst.offset += src_size
}

vk_copy_buffer_slice :: #force_inline proc(src: []$T, dst: ^Vk_Buffer) {
	src_size := vk.DeviceSize(len(src)*size_of(src))
	src := rawptr(raw_data(src))
	vk_copy_buffer_ptr(src_size, src, dst)
}

// vk_copy_buffer_bytes_buffer :: #force_inline proc(src: bytes.Buffer, dst: ^Vk_Buffer) {
// 	assert(src.off == 0)
// 	src_size := vk.DeviceSize(len(src.buf))
// 	src := rawptr(raw_data(src.buf[:]))
// 	vk_copy_buffer_ptr(src_size, src, dst)
// }

vk_copy_buffer :: proc {
	vk_copy_buffer_ptr,
	vk_copy_buffer_slice,
}

vk_cmd_copy_buffer :: proc(cb: vk.CommandBuffer, src, dst: ^Vk_Buffer, size: vk.DeviceSize) {
	when !ODIN_DISABLE_ASSERT {
		assert(src.mode == .None || src.mode == .Read)
		src.mode = .Read
		assert(dst.mode == .None || dst.mode == .Write)
		dst.mode = .Write		
	}
	region := vk.BufferCopy{
		srcOffset = src.start + src.offset,
		dstOffset = dst.start + dst.offset,
		size = min(size, min(src.size - (src.start + src.offset), dst.size - (dst.start + dst.offset))),
	}
	assert(region.size != 0)
	vk.CmdCopyBuffer(cb, src.handle, dst.handle, 1, &region)
	src.offset += region.size
	dst.offset += region.size
}

vk_reset_buffer :: proc(buffer: ^Vk_Buffer) {
	when !ODIN_DISABLE_ASSERT {
		assert(buffer.mode != .None)
		if (buffer.mapped_memory != nil)
		{
			buffer.mode = (buffer.mode == .Write) ? .Read : .Write
		}
		else
		{
			buffer.mode = .None
		}
	}
	buffer.offset = 0
}