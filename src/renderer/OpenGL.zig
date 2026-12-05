//! Graphics API wrapper for OpenGL.
pub const OpenGL = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const build_config = @import("../build_config.zig");
const gl = @import("opengl");
const shadertoy = @import("shadertoy.zig");
const apprt = @import("../apprt.zig");
const font = @import("../font/main.zig");
const configpkg = @import("../config.zig");
const rendererpkg = @import("../renderer.zig");
const Renderer = rendererpkg.GenericRenderer(OpenGL);

pub const GraphicsAPI = OpenGL;
pub const Target = @import("opengl/Target.zig");
pub const Frame = @import("opengl/Frame.zig");
pub const RenderPass = @import("opengl/RenderPass.zig");
pub const Pipeline = @import("opengl/Pipeline.zig");
const bufferpkg = @import("opengl/buffer.zig");
pub const Buffer = bufferpkg.Buffer;
pub const Sampler = @import("opengl/Sampler.zig");
pub const Texture = @import("opengl/Texture.zig");
pub const shaders = @import("opengl/shaders.zig");

pub const custom_shader_target: shadertoy.Target = .glsl;
// The fragCoord for OpenGL shaders is +Y = up.
pub const custom_shader_y_is_down = false;

/// Because OpenGL's frame completion is always
/// sync, we have no need for multi-buffering.
pub const swap_chain_count = 1;

const log = std.log.scoped(.opengl);

const is_embedded = build_config.artifact == .lib;
const GlProc = *const fn () callconv(.c) void;
const EmbeddedState = if (is_embedded) struct {
    surface: *apprt.Surface,
    platform: *const apprt.embedded.Platform.OpenGL,
} else void;
threadlocal var embedded_state: if (is_embedded) ?EmbeddedState else void =
    if (is_embedded) null else {};

fn embeddedGetProcAddress(name: [*:0]const u8) callconv(.c) ?GlProc {
    const state = embedded_state orelse return null;
    const ptr = state.platform.get_proc_address(
        state.platform.userdata,
        name,
    ) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn enterEmbedded(surface: *apprt.Surface) !void {
    const platform = switch (surface.platform) {
        .opengl => |*value| value,
        else => return error.OpenGLPlatformRequired,
    };
    if (!platform.make_current(platform.userdata))
        return error.OpenGLMakeCurrentFailed;
    embedded_state = .{ .surface = surface, .platform = platform };
}

fn leaveEmbedded() void {
    const state = embedded_state orelse return;
    gl.glad.unload();
    state.platform.clear_current(state.platform.userdata);
    embedded_state = null;
}

/// cmux fork: the embedded `offscreen` platform (`-Dembedded-offscreen`).
/// Ghostty owns a surfaceless EGL context and offscreen surfaces draw on the
/// app thread (see apprt.embedded.Platform.Offscreen). None of this is
/// analyzed when the option is off.
const offscreen_enabled = is_embedded and build_config.embedded_offscreen;
const egl = if (offscreen_enabled) @import("opengl/EglContext.zig") else struct {};

/// The EGL context of the thread that draws offscreen surfaces (the app
/// thread). Every offscreen surface drawn on that thread shares it: GL object
/// names belong to a context, so a context per surface left only the newest
/// one current and older surfaces drew with foreign object names (blank or
/// partly transparent frames). It lives for the rest of the process.
threadlocal var egl_offscreen: if (offscreen_enabled) ?egl.EglContext else void =
    if (offscreen_enabled) null else {};

/// Make the thread's offscreen context current, creating it and loading GL
/// on first use. Another EGL/GL context current on this thread is replaced.
fn offscreenMakeCurrent() !void {
    if (egl_offscreen) |*ctx| return ctx.makeCurrent();
    var ctx = try egl.EglContext.init();
    errdefer ctx.deinit();
    try ctx.makeCurrent();
    errdefer ctx.clearCurrent();
    try prepareContext(&egl.eglGetProcAddress);
    egl_offscreen = ctx;
}

fn isOffscreenSurface(surface: *const apprt.Surface) bool {
    if (comptime !offscreen_enabled) return false;
    return surface.isOffscreen();
}

/// Per-renderer offscreen presentation state.
const Offscreen = struct {
    alloc: Allocator,
    surface: *apprt.Surface,

    /// Reusable CPU readback buffer (RGBA8). Grows on demand.
    readback: []u8 = &.{},

    /// Exportable texture + FBO for dmabuf presentation. The renderer draws
    /// into a renderbuffer target, which is blitted here so it can be
    /// exported as an EGLImage. Recreated when the size changes.
    dmabuf_tex: ?gl.Texture = null,
    dmabuf_fbo: ?gl.Framebuffer = null,
    dmabuf_width: usize = 0,
    dmabuf_height: usize = 0,

    /// The EGL context this renderer's GL objects were created in (the one
    /// current on the thread that ran surfaceInit). Drawing on any other
    /// thread would use a different context and foreign object names.
    context: if (offscreen_enabled) egl.EGLContext else void,

    /// Set by drawFrameStart. False when the offscreen context could not be
    /// made current on this thread, so surfaceSize fails and the frame is
    /// skipped instead of issuing GL calls without the right context.
    ready: bool = false,

    /// Log only the first dmabuf export failure; drivers without the
    /// extension fail on every frame.
    dmabuf_failure_logged: bool = false,

    /// Deliver a rendered target to the embedder: as a dmabuf when a dmabuf
    /// callback is registered and export works, otherwise as a CPU readback.
    fn present(self: *Offscreen, target: Target) !void {
        if (target.width == 0 or target.height == 0) return;
        if (self.surface.offscreen_dmabuf_callback != null) {
            if (self.presentDmabuf(target)) |_| return else |err| {
                // Drivers without EGL_MESA_image_dma_buf_export (llvmpipe)
                // still get frames through the CPU path.
                if (!self.dmabuf_failure_logged) {
                    self.dmabuf_failure_logged = true;
                    log.warn("dmabuf export failed, using CPU readback err={}", .{err});
                }
            }
        }
        try self.presentCpu(target);
    }

    /// Read the target back as RGBA8 (bottom-up, GL order) and hand it to
    /// the frame callback. Works without a GPU.
    fn presentCpu(self: *Offscreen, target: Target) !void {
        const callback = self.surface.offscreen_frame_callback orelse return;
        const stride = target.width * 4;
        const len = stride * target.height;
        if (self.readback.len < len) {
            if (self.readback.len > 0) self.alloc.free(self.readback);
            self.readback = &.{};
            self.readback = try self.alloc.alloc(u8, len);
        }

        {
            const binding = try target.framebuffer.bind(.read);
            defer binding.unbind();
            gl.glad.context.ReadPixels.?(
                0,
                0,
                @intCast(target.width),
                @intCast(target.height),
                gl.c.GL_RGBA,
                gl.c.GL_UNSIGNED_BYTE,
                self.readback.ptr,
            );
        }

        const frame: apprt.embedded.OffscreenFrame = .{
            .width = @intCast(target.width),
            .height = @intCast(target.height),
            .stride = @intCast(stride),
            .data = self.readback.ptr,
        };
        callback(self.surface.offscreen_frame_userdata, @ptrCast(&frame));
    }

    /// Ensure the exportable texture-backed FBO matches the target size.
    fn ensureDmabufTarget(self: *Offscreen, width: usize, height: usize) !void {
        if (self.dmabuf_tex != null and
            self.dmabuf_width == width and
            self.dmabuf_height == height) return;
        if (self.dmabuf_fbo) |f| f.destroy();
        if (self.dmabuf_tex) |t| t.destroy();
        self.dmabuf_fbo = null;
        self.dmabuf_tex = null;

        const tex = try gl.Texture.create();
        errdefer tex.destroy();
        {
            const binding = try tex.bind(.@"2D");
            defer binding.unbind();
            // Plain RGBA8, not sRGB: the blit runs with GL_FRAMEBUFFER_SRGB
            // off so the encoded bytes copy verbatim, and linear RGBA8 maps
            // to a widely importable DRM fourcc.
            try binding.image2D(0, .rgba, @intCast(width), @intCast(height), .rgba, .UnsignedByte, null);
            try binding.parameter(.MinFilter, @as(gl.c.GLint, gl.c.GL_NEAREST));
            try binding.parameter(.MagFilter, @as(gl.c.GLint, gl.c.GL_NEAREST));
            try binding.parameter(.MaxLevel, @as(gl.c.GLint, 0));
            try binding.parameter(.WrapS, @as(gl.c.GLint, gl.c.GL_CLAMP_TO_EDGE));
            try binding.parameter(.WrapT, @as(gl.c.GLint, gl.c.GL_CLAMP_TO_EDGE));
        }

        const fbo = try gl.Framebuffer.create();
        errdefer fbo.destroy();
        {
            const binding = try fbo.bind(.framebuffer);
            defer binding.unbind();
            try binding.texture2D(.color0, .@"2D", tex, 0);
        }

        self.dmabuf_tex = tex;
        self.dmabuf_fbo = fbo;
        self.dmabuf_width = width;
        self.dmabuf_height = height;
    }

    /// Blit the target into the exportable texture and hand it to the dmabuf
    /// callback (Linux, needs EGL_MESA_image_dma_buf_export).
    fn presentDmabuf(self: *Offscreen, target: Target) !void {
        if (comptime builtin.os.tag != .linux) return error.DmabufUnsupported;
        const callback = self.surface.offscreen_dmabuf_callback orelse
            return error.DmabufUnsupported;
        try self.ensureDmabufTarget(target.width, target.height);

        {
            try gl.disable(gl.c.GL_FRAMEBUFFER_SRGB);
            defer gl.enable(gl.c.GL_FRAMEBUFFER_SRGB) catch |err| {
                log.err("error re-enabling GL_FRAMEBUFFER_SRGB err={}", .{err});
            };
            const read = try target.framebuffer.bind(.read);
            defer read.unbind();
            const draw = try self.dmabuf_fbo.?.bind(.draw);
            defer draw.unbind();
            // Straight copy: the export keeps GL bottom-up order, the same
            // orientation as the CPU readback.
            gl.glad.context.BlitFramebuffer.?(
                0,
                0,
                @intCast(target.width),
                @intCast(target.height),
                0,
                0,
                @intCast(target.width),
                @intCast(target.height),
                gl.c.GL_COLOR_BUFFER_BIT,
                gl.c.GL_NEAREST,
            );
        }
        // The importer may read the buffer as soon as it has the fd.
        gl.finish();

        const ctx = &(egl_offscreen orelse return error.OpenGLContextNotCurrent);
        const exported = try ctx.exportTexture(
            self.dmabuf_tex.?.id,
            @intCast(target.width),
            @intCast(target.height),
        );
        const frame: apprt.embedded.OffscreenDmabufFrame = .{
            .fd = exported.fd,
            .fourcc = exported.fourcc,
            .num_planes = exported.num_planes,
            .stride = exported.stride,
            .offset = exported.offset,
            .modifier_hi = exported.modifier_hi,
            .modifier_lo = exported.modifier_lo,
            .width = exported.width,
            .height = exported.height,
        };
        // The callback owns frame.fd from here on.
        callback(self.surface.offscreen_dmabuf_userdata, @ptrCast(&frame));
    }

    /// Make this renderer's context current on the calling thread. Fails
    /// when the calling thread's offscreen context is not the one that owns
    /// this renderer's GL objects (the surface was created on another thread).
    fn makeCurrent(self: *const Offscreen) !void {
        try offscreenMakeCurrent();
        if (egl_offscreen.?.ctx != self.context) {
            log.err("offscreen surface drawn or freed on a thread other than the one that created it", .{});
            return error.OffscreenWrongThread;
        }
    }

    fn deinit(self: *Offscreen) void {
        // prepareDeinit made the shared context current before the generic
        // renderer released its GL objects.
        if (self.dmabuf_fbo) |f| f.destroy();
        if (self.dmabuf_tex) |t| t.destroy();
        if (self.readback.len > 0) self.alloc.free(self.readback);
        self.* = undefined;
    }
};

/// We require at least OpenGL 4.3
pub const MIN_VERSION_MAJOR = 4;
pub const MIN_VERSION_MINOR = 3;

alloc: std.mem.Allocator,

/// Alpha blending mode
blending: configpkg.Config.AlphaBlending,

/// The most recently presented target, in case we need to present it again.
last_target: ?Target = null,

/// Linux hosts supply the current GLArea context directly, without callbacks.
linux_host: bool = false,
linux_context: if (is_embedded) gl.glad.Context else void =
    if (is_embedded) undefined else {},

/// cmux fork: set when this renderer draws an offscreen-platform surface.
offscreen: if (offscreen_enabled) ?Offscreen else void =
    if (offscreen_enabled) null else {},

/// NOTE: This is an error{}!OpenGL instead of just OpenGL for parity with
///       Metal, since it needs to be fallible so does this, even though it
///       can't actually fail.
pub fn init(alloc: Allocator, opts: rendererpkg.Options) error{}!OpenGL {
    var result: OpenGL = .{
        .alloc = alloc,
        .blending = opts.config.blending,
    };
    if (comptime is_embedded) {
        result.linux_host = opts.rt_surface.platform == .linux;
        if (result.linux_host) result.linux_context = gl.glad.context;
    }
    if (comptime offscreen_enabled) {
        if (isOffscreenSurface(opts.rt_surface)) {
            // surfaceInit made this thread's offscreen context current just
            // before the renderer is created, on the same thread.
            const ctx = egl_offscreen orelse unreachable;
            result.offscreen = .{
                .alloc = alloc,
                .surface = opts.rt_surface,
                .context = ctx.ctx,
            };
        }
    }
    return result;
}

/// Called before the generic renderer releases its GL objects. Offscreen GL
/// objects belong to the shared offscreen context, which the host may have
/// replaced on this thread since the last draw.
pub fn prepareDeinit(self: *OpenGL) void {
    self.restoreLinuxContext();
    if (comptime offscreen_enabled) {
        if (self.offscreen) |*o| o.makeCurrent() catch |err| {
            log.warn("offscreen context unavailable during teardown err={}", .{err});
        };
    }
}

pub fn deinit(self: *OpenGL) void {
    if (comptime offscreen_enabled) {
        if (self.offscreen) |*o| o.deinit();
    }
    if (comptime is_embedded) {
        if (!self.linux_host) leaveEmbedded();
    }
    self.* = undefined;
}

/// 32-bit windows cross-compilation breaks with `.c` for some reason, so...
const gl_debug_proc_callconv =
    @typeInfo(
        @typeInfo(
            @typeInfo(
                gl.c.GLDEBUGPROC,
            ).optional.child,
        ).pointer.child,
    ).@"fn".calling_convention;

fn glDebugMessageCallback(
    src: gl.c.GLenum,
    typ: gl.c.GLenum,
    id: gl.c.GLuint,
    severity: gl.c.GLenum,
    len: gl.c.GLsizei,
    msg: [*c]const gl.c.GLchar,
    user_param: ?*const anyopaque,
) callconv(gl_debug_proc_callconv) void {
    _ = user_param;

    const src_str: []const u8 = switch (src) {
        gl.c.GL_DEBUG_SOURCE_API => "OpenGL API",
        gl.c.GL_DEBUG_SOURCE_WINDOW_SYSTEM => "Window System",
        gl.c.GL_DEBUG_SOURCE_SHADER_COMPILER => "Shader Compiler",
        gl.c.GL_DEBUG_SOURCE_THIRD_PARTY => "Third Party",
        gl.c.GL_DEBUG_SOURCE_APPLICATION => "User",
        gl.c.GL_DEBUG_SOURCE_OTHER => "Other",
        else => "Unknown",
    };

    const typ_str: []const u8 = switch (typ) {
        gl.c.GL_DEBUG_TYPE_ERROR => "Error",
        gl.c.GL_DEBUG_TYPE_DEPRECATED_BEHAVIOR => "Deprecated Behavior",
        gl.c.GL_DEBUG_TYPE_UNDEFINED_BEHAVIOR => "Undefined Behavior",
        gl.c.GL_DEBUG_TYPE_PORTABILITY => "Portability Issue",
        gl.c.GL_DEBUG_TYPE_PERFORMANCE => "Performance Issue",
        gl.c.GL_DEBUG_TYPE_MARKER => "Marker",
        gl.c.GL_DEBUG_TYPE_PUSH_GROUP => "Group Push",
        gl.c.GL_DEBUG_TYPE_POP_GROUP => "Group Pop",
        gl.c.GL_DEBUG_TYPE_OTHER => "Other",
        else => "Unknown",
    };

    const msg_str = msg[0..@intCast(len)];

    (switch (severity) {
        gl.c.GL_DEBUG_SEVERITY_HIGH => log.err(
            "[{d}] ({s}: {s}) {s}",
            .{ id, src_str, typ_str, msg_str },
        ),
        gl.c.GL_DEBUG_SEVERITY_MEDIUM => log.warn(
            "[{d}] ({s}: {s}) {s}",
            .{ id, src_str, typ_str, msg_str },
        ),
        gl.c.GL_DEBUG_SEVERITY_LOW => log.info(
            "[{d}] ({s}: {s}) {s}",
            .{ id, src_str, typ_str, msg_str },
        ),
        gl.c.GL_DEBUG_SEVERITY_NOTIFICATION => log.debug(
            "[{d}] ({s}: {s}) {s}",
            .{ id, src_str, typ_str, msg_str },
        ),
        else => log.warn(
            "UNKNOWN SEVERITY [{d}] ({s}: {s}) {s}",
            .{ id, src_str, typ_str, msg_str },
        ),
    });
}

/// Prepares the provided GL context, loading it with glad.
fn prepareContext(getProcAddress: anytype) !void {
    const version = try gl.glad.load(getProcAddress);
    const major = gl.glad.versionMajor(@intCast(version));
    const minor = gl.glad.versionMinor(@intCast(version));
    errdefer gl.glad.unload();
    log.info("loaded OpenGL {}.{}", .{ major, minor });

    // Need to check version before trying to enable it
    if (major < MIN_VERSION_MAJOR or
        (major == MIN_VERSION_MAJOR and minor < MIN_VERSION_MINOR))
    {
        log.warn(
            "OpenGL version is too old. Ghostty requires OpenGL {d}.{d}",
            .{ MIN_VERSION_MAJOR, MIN_VERSION_MINOR },
        );
        return error.OpenGLOutdated;
    }

    // Enable debug output for the context.
    try gl.enable(gl.c.GL_DEBUG_OUTPUT);

    // Register our debug message callback with the OpenGL context.
    gl.glad.context.DebugMessageCallback.?(glDebugMessageCallback, null);

    // Enable SRGB framebuffer for linear blending support.
    try gl.enable(gl.c.GL_FRAMEBUFFER_SRGB);
}

/// This is called early right after surface creation.
pub fn surfaceInit(surface: *apprt.Surface) !void {
    switch (apprt.runtime) {
        else => @compileError("unsupported app runtime for OpenGL"),

        // GTK uses global OpenGL context so we load from null.
        apprt.gtk,
        => try prepareContext(null),

        apprt.embedded => {
            // Ghostty owns the offscreen context on the app thread.
            if (comptime offscreen_enabled) {
                if (isOffscreenSurface(surface)) return offscreenMakeCurrent();
            }
            switch (surface.platform) {
                .linux => try prepareContext(null),
                .opengl => {
                    try enterEmbedded(surface);
                    errdefer leaveEmbedded();
                    try prepareContext(&embeddedGetProcAddress);
                },
                else => return error.OpenGLPlatformRequired,
            }
        },
    }

    // These are very noisy so this is commented, but easy to uncomment
    // whenever we need to check the OpenGL extension list
    // if (builtin.mode == .Debug) {
    //     var ext_iter = try gl.ext.iterator();
    //     while (try ext_iter.next()) |ext| {
    //         log.debug("OpenGL extension available name={s}", .{ext});
    //     }
    // }
}

/// This is called just prior to spinning up the renderer
/// thread for final main thread setup requirements.
pub fn finalizeSurfaceInit(self: *const OpenGL, surface: *apprt.Surface) !void {
    // Offscreen keeps its context current on the app thread, which draws.
    if (isOffscreenSurface(surface)) return;
    if (comptime is_embedded) {
        if (!self.linux_host) leaveEmbedded();
    }
}

/// Callback called by renderer.Thread when it begins.
pub fn threadEnter(self: *const OpenGL, surface: *apprt.Surface) !void {
    _ = self;

    switch (apprt.runtime) {
        else => @compileError("unsupported app runtime for OpenGL"),

        apprt.gtk => {
            // GTK doesn't support threaded OpenGL operations as far as I can
            // tell, so we use the renderer thread to setup all the state
            // but then do the actual draws and texture syncs and all that
            // on the main thread. As such, we don't do anything here.
        },

        apprt.embedded => {
            if (isOffscreenSurface(surface)) return;
            switch (surface.platform) {
                // The renderer thread only prepares CPU frame data. Teardown
                // re-enters on the host thread with its context current.
                .linux => {},
                .opengl => {
                    try enterEmbedded(surface);
                    errdefer leaveEmbedded();
                    try prepareContext(&embeddedGetProcAddress);
                },
                else => return error.OpenGLPlatformRequired,
            }
        },
    }
}

/// Callback called by renderer.Thread when it exits.
pub fn threadExit(self: *const OpenGL) void {
    switch (apprt.runtime) {
        else => @compileError("unsupported app runtime for OpenGL"),

        apprt.gtk => {
            // We don't need to do any unloading for GTK because we may
            // be sharing the global bindings with other windows.
        },

        apprt.embedded => {
            if (!self.linux_host) leaveEmbedded();
        },
    }
}

pub fn displayRealized(self: *OpenGL) !void {
    switch (apprt.runtime) {
        apprt.gtk => try prepareContext(null),

        // Generic OpenGL contexts are prepared by surfaceInit and threadEnter.
        // Linux GTK embedders explicitly call this while their recreated
        // GLArea context is current.
        apprt.embedded => if (self.linux_host) try prepareContext(null),

        else => @compileError("unsupported app runtime for OpenGL"),
    }
    if (comptime is_embedded) {
        if (self.linux_host) self.linux_context = gl.glad.context;
    }
}

pub fn displayUnrealized(self: *const OpenGL) void {
    self.restoreLinuxContext();
}

fn restoreLinuxContext(self: *const OpenGL) void {
    if (comptime is_embedded) {
        if (self.linux_host) gl.glad.context = self.linux_context;
    }
}

/// Actions taken before doing anything in `drawFrame`.
///
/// Embedded hosts own the default framebuffer and can resize it independently
/// of the long-lived renderer context. OpenGL does not update the viewport
/// when a drawable changes size, so synchronize it before every frame.
pub fn drawFrameStart(self: *OpenGL) void {
    if (comptime offscreen_enabled) {
        if (self.offscreen) |*o| {
            // Another context may have been made current on this thread since
            // the last frame (e.g. by the host). A surfaceless context also
            // starts with a 0x0 viewport. On failure surfaceSize reports the
            // error, so drawFrame stops before any GL call.
            o.ready = false;
            o.makeCurrent() catch |err| {
                log.err("error making offscreen context current err={}", .{err});
                return;
            };
            o.ready = true;
            const size = o.surface.getSize() catch return;
            gl.glad.context.Viewport.?(
                0,
                0,
                @intCast(size.width),
                @intCast(size.height),
            );
            return;
        }
    }
    if (comptime is_embedded) {
        if (self.linux_host) {
            self.restoreLinuxContext();
            return;
        }
        const state = embedded_state orelse return;
        const size = state.surface.getSize() catch |err| {
            log.err("error querying embedded OpenGL surface size err={}", .{err});
            return;
        };
        gl.glad.context.Viewport.?(
            0,
            0,
            @intCast(size.width),
            @intCast(size.height),
        );
    }
}

/// Actions taken after `drawFrame` is done.
///
/// Right now there's nothing we need to do for OpenGL.
pub fn drawFrameEnd(self: *OpenGL) void {
    _ = self;
}

pub fn initShaders(
    self: *const OpenGL,
    alloc: Allocator,
    custom_shaders: []const [:0]const u8,
) !shaders.Shaders {
    _ = alloc;
    return try shaders.Shaders.init(
        self.alloc,
        custom_shaders,
    );
}

/// Get the current size of the runtime surface.
pub fn surfaceSize(self: *const OpenGL) !struct { width: u32, height: u32 } {
    if (comptime offscreen_enabled) {
        // No drawable to query; the embedder sets the size.
        if (self.offscreen) |o| {
            if (!o.ready) return error.OpenGLContextNotCurrent;
            const size = try o.surface.getSize();
            return .{ .width = size.width, .height = size.height };
        }
    }
    if (comptime is_embedded) {
        // Callback-backed embedders report their drawable size through the
        // surface. Linux GTK embedders draw into the current GLArea FBO, so
        // its viewport is authoritative instead.
        if (!self.linux_host) {
            const state = embedded_state orelse return error.OpenGLContextNotCurrent;
            const size = try state.surface.getSize();
            return .{ .width = size.width, .height = size.height };
        }
    }
    var viewport: [4]gl.c.GLint = undefined;
    gl.glad.context.GetIntegerv.?(gl.c.GL_VIEWPORT, &viewport);
    return .{
        .width = @intCast(viewport[2]),
        .height = @intCast(viewport[3]),
    };
}

/// Initialize a new render target which can be presented by this API.
pub fn initTarget(self: *const OpenGL, width: usize, height: usize) !Target {
    return Target.init(.{
        .internal_format = if (self.blending.isLinear()) .srgba else .rgba,
        .width = width,
        .height = height,
    });
}

/// Present the provided target.
pub fn present(self: *OpenGL, target: Target) !void {
    if (comptime offscreen_enabled) {
        // Offscreen has no default framebuffer; deliver the target instead.
        if (self.offscreen) |*o| {
            try o.present(target);
            self.last_target = target;
            return;
        }
    }
    var ops: PresentationOps = .{};
    return presentWithOps(self, target, &ops);
}

const PresentationOps = struct {
    fn disableSRGB(_: *@This()) !void {
        return gl.disable(gl.c.GL_FRAMEBUFFER_SRGB);
    }

    fn bindRead(_: *@This(), target: Target) !gl.Framebuffer.Binding {
        return target.framebuffer.bind(.read);
    }

    fn blit(_: *@This(), target: Target) void {
        gl.glad.context.BlitFramebuffer.?(
            0,
            0,
            @intCast(target.width),
            @intCast(target.height),
            0,
            0,
            @intCast(target.width),
            @intCast(target.height),
            gl.c.GL_COLOR_BUFFER_BIT,
            gl.c.GL_NEAREST,
        );
    }

    fn captureBlitResult(_: *@This()) gl.errors.Error!void {
        return gl.errors.getError();
    }

    fn unbindRead(_: *@This(), binding: gl.Framebuffer.Binding) void {
        binding.unbind();
    }

    fn restoreSRGB(_: *@This()) !void {
        return gl.enable(gl.c.GL_FRAMEBUFFER_SRGB);
    }

    fn restoreSRGBUnchecked(_: *@This()) void {
        gl.glad.context.Enable.?(gl.c.GL_FRAMEBUFFER_SRGB);
    }
};

/// Blit a target while preserving both the presentation result and the state
/// restoration result. This is generic so the error-ordering contract can be
/// tested without a live OpenGL context.
fn presentWithOps(
    self: anytype,
    target: anytype,
    ops: anytype,
) !void {
    // We disable GL_FRAMEBUFFER_SRGB while doing this blit, otherwise the
    // values may be linearized as they're copied, but even though the draw
    // framebuffer has a linear internal format, the values in it should be
    // sRGB, not linear.
    ops.disableSRGB() catch |err| {
        // Do not run a checked cleanup here because it could drain an error
        // that belongs to the failed operation we are returning.
        ops.restoreSRGBUnchecked();
        return err;
    };

    // Bind the target for reading. A setup failure still restores the default
    // framebuffer's sRGB state without consuming the original error.
    const binding = ops.bindRead(target) catch |err| {
        ops.restoreSRGBUnchecked();
        return err;
    };

    // Capture the blit result before either cleanup operation can call
    // glGetError and consume it.
    ops.blit(target);
    const blit_result = ops.captureBlitResult();

    // Always restore the read framebuffer binding and sRGB state. The checked
    // sRGB restore also reports any error raised by the unchecked unbind.
    ops.unbindRead(binding);
    const restore_result = ops.restoreSRGB();

    // Both cleanup operations have run before either stored result propagates.
    try blit_result;
    try restore_result;

    // Repeat only a fully validated, state-restored presentation.
    self.last_target = target;

    if (comptime is_embedded) {
        // GTK presents its GLArea FBO after the render callback returns.
        // Only callback-backed OpenGL platforms own a swap operation.
        if (!self.linux_host) {
            const state = embedded_state orelse return error.OpenGLContextNotCurrent;
            state.platform.swap_buffers(state.platform.userdata);
        }
    }
}

/// Block until every command for the presented frame has completed.
pub fn finishFrame(_: *OpenGL) void {
    gl.finish();
}

/// Inspect the GL error state only after the presentation fence completes.
pub fn frameHealth(_: *OpenGL) rendererpkg.Health {
    return if (gl.errors.getError()) .healthy else |_| .unhealthy;
}

/// Present the last presented target again.
pub fn presentLastTarget(self: *OpenGL) !void {
    if (self.last_target) |target| try self.present(target);
}

test "Linux OpenGL restores dispatch after a callback surface unload" {
    if (comptime !is_embedded) return error.SkipZigTest;
    const Mock = struct {
        fn getViewport(name: gl.c.GLenum, values: [*c]gl.c.GLint) callconv(.c) void {
            std.debug.assert(name == gl.c.GL_VIEWPORT);
            values[0] = 0;
            values[1] = 0;
            values[2] = 640;
            values[3] = 480;
        }
    };
    var host: OpenGL = undefined;
    host.linux_host = true;
    host.linux_context = std.mem.zeroes(gl.glad.Context);
    host.linux_context.GetIntegerv = Mock.getViewport;
    if (comptime offscreen_enabled) host.offscreen = null;

    for (0..3) |phase| {
        // Callback-backed finalize/free clears the thread-local dispatch even
        // when the host restores the Linux surface's actual native context.
        gl.glad.context = std.mem.zeroes(gl.glad.Context);
        gl.glad.unload();
        switch (phase) {
            0 => host.drawFrameStart(),
            1 => host.displayUnrealized(),
            else => host.prepareDeinit(),
        }
        const size = try host.surfaceSize();
        try std.testing.expectEqual(@as(u32, 640), size.width);
        try std.testing.expectEqual(@as(u32, 480), size.height);
    }

    // A callback-backed OpenGL surface without a current embedded context must
    // still fail cleanly instead of reading the Linux host's GL viewport.
    var callback_host: OpenGL = undefined;
    callback_host.linux_host = false;
    if (comptime offscreen_enabled) callback_host.offscreen = null;
    embedded_state = null;
    try std.testing.expectError(error.OpenGLContextNotCurrent, callback_host.surfaceSize());
}

test "OpenGL presentation preserves blit errors through state restoration" {
    const testing = std.testing;
    const Failure = error{
        BlitFailed,
        BindFailed,
        RestoreFailed,
    };
    const Event = enum {
        disable_srgb,
        bind_read,
        blit,
        capture_blit,
        unbind_read,
        restore_srgb,
        restore_srgb_unchecked,
    };
    const MockTarget = struct { id: u8 };
    const State = struct {
        events: [8]Event = undefined,
        len: usize = 0,
        fail_bind: bool = false,
        fail_blit: bool = false,
        fail_restore: bool = false,
        pending_error: ?Failure = null,

        fn append(self: *@This(), event: Event) void {
            self.events[self.len] = event;
            self.len += 1;
        }
    };
    const MockRenderer = struct {
        last_target: ?MockTarget = null,
    };
    const MockOps = struct {
        state: *State,

        fn disableSRGB(self: *@This()) Failure!void {
            self.state.append(.disable_srgb);
        }

        fn bindRead(self: *@This(), target: MockTarget) Failure!u8 {
            self.state.append(.bind_read);
            if (self.state.fail_bind) return error.BindFailed;
            return target.id;
        }

        fn blit(self: *@This(), _: MockTarget) void {
            self.state.append(.blit);
            if (self.state.fail_blit) {
                self.state.pending_error = error.BlitFailed;
            }
        }

        fn captureBlitResult(self: *@This()) Failure!void {
            self.state.append(.capture_blit);
            if (self.state.pending_error) |err| {
                self.state.pending_error = null;
                return err;
            }
        }

        fn unbindRead(self: *@This(), _: u8) void {
            self.state.append(.unbind_read);
        }

        fn restoreSRGB(self: *@This()) Failure!void {
            self.state.append(.restore_srgb);
            // The pre-fix checked restore consumes a pending blit error.
            if (self.state.pending_error) |err| {
                self.state.pending_error = null;
                return err;
            }
            if (self.state.fail_restore) return error.RestoreFailed;
        }

        fn restoreSRGBUnchecked(self: *@This()) void {
            self.state.append(.restore_srgb_unchecked);
        }
    };
    const Harness = struct {
        fn present(
            renderer: *MockRenderer,
            target: MockTarget,
            ops: *MockOps,
        ) Failure!void {
            if (@hasDecl(OpenGL, "presentWithOps")) {
                return OpenGL.presentWithOps(renderer, target, ops);
            }

            // Exercise the pre-fix defer order: last_target is committed,
            // then unbind runs, then checked restore drains and logs the blit
            // error while the caller incorrectly observes success.
            try ops.disableSRGB();
            const binding = ops.bindRead(target) catch |err| {
                ops.restoreSRGBUnchecked();
                return err;
            };
            ops.blit(target);
            renderer.last_target = target;
            ops.unbindRead(binding);
            ops.restoreSRGB() catch {};
        }
    };

    const target: MockTarget = .{ .id = 7 };
    var state: State = .{ .fail_blit = true };
    var renderer: MockRenderer = .{};
    var ops: MockOps = .{ .state = &state };
    const blit_result = Harness.present(&renderer, target, &ops);
    const blit_token: ?u64 = if (blit_result) |_| 42 else |_| null;
    try testing.expectEqual(null, blit_token);
    try testing.expectError(error.BlitFailed, blit_result);
    try testing.expectEqual(null, renderer.last_target);
    try testing.expectEqualSlices(Event, &.{
        .disable_srgb,
        .bind_read,
        .blit,
        .capture_blit,
        .unbind_read,
        .restore_srgb,
    }, state.events[0..state.len]);

    state = .{ .fail_restore = true };
    renderer = .{};
    ops = .{ .state = &state };
    const restore_result = Harness.present(&renderer, target, &ops);
    const restore_token: ?u64 = if (restore_result) |_| 42 else |_| null;
    try testing.expectEqual(null, restore_token);
    try testing.expectError(error.RestoreFailed, restore_result);
    try testing.expectEqual(null, renderer.last_target);

    state = .{ .fail_bind = true };
    renderer = .{};
    ops = .{ .state = &state };
    try testing.expectError(
        error.BindFailed,
        Harness.present(&renderer, target, &ops),
    );
    try testing.expectEqualSlices(Event, &.{
        .disable_srgb,
        .bind_read,
        .restore_srgb_unchecked,
    }, state.events[0..state.len]);
    try testing.expectEqual(null, renderer.last_target);
}

/// Returns the options to use when constructing buffers.
pub inline fn bufferOptions(self: OpenGL) bufferpkg.Options {
    _ = self;
    return .{
        .target = .array,
        .usage = .dynamic_draw,
    };
}

pub const instanceBufferOptions = bufferOptions;
pub const uniformBufferOptions = bufferOptions;
pub const fgBufferOptions = bufferOptions;
pub const bgBufferOptions = bufferOptions;
pub const imageBufferOptions = bufferOptions;
pub const bgImageBufferOptions = bufferOptions;

/// Returns the options to use when constructing textures.
pub inline fn textureOptions(self: OpenGL) Texture.Options {
    _ = self;
    return .{
        .format = .rgba,
        .internal_format = .srgba,
        .target = .@"2D",
        .min_filter = .linear,
        .mag_filter = .linear,
        .wrap_s = .clamp_to_edge,
        .wrap_t = .clamp_to_edge,
    };
}

/// Returns the options to use when constructing samplers.
pub inline fn samplerOptions(self: OpenGL) Sampler.Options {
    _ = self;
    return .{
        .min_filter = .linear,
        .mag_filter = .linear,
        .wrap_s = .clamp_to_edge,
        .wrap_t = .clamp_to_edge,
    };
}

/// Pixel format for image texture options.
pub const ImageTextureFormat = enum {
    /// 1 byte per pixel grayscale.
    gray,
    /// 4 bytes per pixel RGBA.
    rgba,
    /// 4 bytes per pixel BGRA.
    bgra,

    fn toPixelFormat(self: ImageTextureFormat) gl.Texture.Format {
        return switch (self) {
            .gray => .red,
            .rgba => .rgba,
            .bgra => .bgra,
        };
    }
};

/// Returns the options to use when constructing textures for images.
pub inline fn imageTextureOptions(
    self: OpenGL,
    format: ImageTextureFormat,
    srgb: bool,
) Texture.Options {
    _ = self;
    return .{
        .format = format.toPixelFormat(),
        .internal_format = if (srgb) .srgba else .rgba,
        .target = .@"2D",
        // TODO: Generate mipmaps for image textures and use
        //       linear_mipmap_linear filtering so that they
        //       look good even when scaled way down.
        .min_filter = .linear,
        .mag_filter = .linear,
        // TODO: Separate out background image options, use
        //       repeating coordinate modes so we don't have
        //       to do the modulus in the shader.
        .wrap_s = .clamp_to_edge,
        .wrap_t = .clamp_to_edge,
    };
}

/// Initializes a Texture suitable for the provided font atlas.
pub fn initAtlasTexture(
    self: *const OpenGL,
    atlas: *const font.Atlas,
) Texture.Error!Texture {
    _ = self;
    const format: gl.Texture.Format, const internal_format: gl.Texture.InternalFormat =
        switch (atlas.format) {
            .grayscale => .{ .red, .red },
            .bgra => .{ .bgra, .srgba },
            else => @panic("unsupported atlas format for OpenGL texture"),
        };

    return try Texture.init(
        .{
            .format = format,
            .internal_format = internal_format,
            .target = .Rectangle,
            .min_filter = .nearest,
            .mag_filter = .nearest,
            .wrap_s = .clamp_to_edge,
            .wrap_t = .clamp_to_edge,
        },
        atlas.size,
        atlas.size,
        null,
    );
}

/// Begin a frame.
pub inline fn beginFrame(
    self: *const OpenGL,
    /// Once the frame has been completed, the `frameCompleted` method
    /// on the renderer is called with the health status of the frame.
    renderer: *Renderer,
    /// The target is presented via the provided renderer's API when completed.
    target: *Target,
    frame_token: rendererpkg.frame_lease.Token,
    external_context: u64,
    presentation: ?rendererpkg.FramePresentation,
) !Frame {
    _ = self;
    _ = external_context;
    return try Frame.begin(
        .{},
        renderer,
        target,
        frame_token,
        presentation,
    );
}
