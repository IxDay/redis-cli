const std = @import("std");

const Linkage = enum { static, dynamic };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const is_musl = target.result.abi.isMusl();

    const linkage = b.option(Linkage, "linkage", "Linkage mode for musl targets (static or dynamic)") orelse .static;
    const tls = b.option(bool, "tls", "Enable TLS support via OpenSSL (default: true)") orelse true;

    const exe_name = if (is_musl)
        if (linkage == .static) "redis-cli-static" else "redis-cli-musl"
    else
        "redis-cli";

    const openssl = if (tls) buildOpenssl(b, target, optimize, linkage) else null;
    const redis_cli = buildRedisCli(b, target, optimize, exe_name, linkage, openssl, tls);
    b.installArtifact(redis_cli);
}

fn buildOpenssl(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    linkage: Linkage,
) *std.Build.Step.Compile {
    const openssl_dep = b.dependency("openssl", .{
        .target = target,
        .optimize = optimize,
        .linkage = linkage,
    });

    return openssl_dep.artifact("openssl");
}

const flags_base = [_][]const u8{
    "-std=gnu11",
    "-DREDIS_STATIC=",
    "-D_GNU_SOURCE",
};

const flags_tls = flags_base ++ [_][]const u8{"-DUSE_OPENSSL=1"};

fn getFlags(tls: bool) []const []const u8 {
    return if (tls) &flags_tls else &flags_base;
}

// hdr_histogram uses Redis's custom allocator header
const hdr_flags_base = flags_base ++ [_][]const u8{
    "-DHDR_MALLOC_INCLUDE=\"hdr_redis_malloc.h\"",
};

const hdr_flags_tls = hdr_flags_base ++ [_][]const u8{"-DUSE_OPENSSL=1"};

fn getHdrFlags(tls: bool) []const []const u8 {
    return if (tls) &hdr_flags_tls else &hdr_flags_base;
}

fn buildRedisCli(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    exe_name: []const u8,
    linkage: Linkage,
    openssl: ?*std.Build.Step.Compile,
    tls: bool,
) *std.Build.Step.Compile {
    const redis_dep = b.dependency("redis", .{});

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = if (linkage == .dynamic) true else null,
    });

    // Include paths — hiredis must come before src/ so that
    // <sds.h> resolves to deps/hiredis/sds.h (not src/sds.h)
    mod.addIncludePath(b.path("redis_config"));
    mod.addIncludePath(redis_dep.path("deps/hiredis"));
    mod.addIncludePath(redis_dep.path("src"));
    mod.addIncludePath(redis_dep.path("deps/linenoise"));
    mod.addIncludePath(redis_dep.path("deps/hdr_histogram"));
    // Lua headers needed because some src/ files include server.h which includes lua.h
    mod.addIncludePath(redis_dep.path("deps/lua/src"));

    if (openssl) |ssl| {
        mod.linkLibrary(ssl);
    }

    const is_darwin = target.result.os.tag.isDarwin();
    const flags = getFlags(tls);

    // Redis src/ files needed for redis-cli
    mod.addCSourceFiles(.{
        .root = redis_dep.path("src"),
        .files = &.{
            "redis-cli.c",
            "anet.c",
            "adlist.c",
            "dict.c",
            "zmalloc.c",
            "release.c",
            "ae.c",
            "redisassert.c",
            "crcspeed.c",
            "crc64.c",
            "siphash.c",
            "crc16.c",
            "monotonic.c",
            "cli_common.c",
            "mt19937-64.c",
            "strl.c",
            "cli_commands.c",
        },
        .flags = flags,
    });

    // hiredis
    mod.addCSourceFiles(.{
        .root = redis_dep.path("deps/hiredis"),
        .files = &.{
            "alloc.c",
            "async.c",
            "hiredis.c",
            "net.c",
            "read.c",
            "sds.c",
            "sockcompat.c",
        },
        .flags = flags,
    });

    if (tls) {
        mod.addCSourceFiles(.{
            .root = redis_dep.path("deps/hiredis"),
            .files = &.{"ssl.c"},
            .flags = flags,
        });
    }

    // linenoise
    mod.addCSourceFiles(.{
        .root = redis_dep.path("deps/linenoise"),
        .files = &.{"linenoise.c"},
        .flags = flags,
    });

    // hdr_histogram
    mod.addCSourceFiles(.{
        .root = redis_dep.path("deps/hdr_histogram"),
        .files = &.{"hdr_histogram.c"},
        .flags = getHdrFlags(tls),
    });

    // Platform-specific linking
    if (!is_darwin) {
        mod.linkSystemLibrary("m", .{});
        mod.linkSystemLibrary("dl", .{});
        mod.linkSystemLibrary("pthread", .{});
    }

    const exe = b.addExecutable(.{
        .name = exe_name,
        .root_module = mod,
        .linkage = if (linkage == .dynamic) .dynamic else null,
    });

    return exe;
}
