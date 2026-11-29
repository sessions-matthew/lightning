//! Standalone filesystem, POSIX directory traversal, iCloud placeholder, and workspace discovery
//! helpers extracted from `src/app/state.zig`.

const std = @import("std");
const ui = @import("ui");
const platform = @import("platform");

pub const getcwd = platform.fs_util.getcwd;
pub const getenv = platform.fs_util.getenv;
pub const posix_dir = platform.fs_util;
pub const isDatalessFileOnDisk = platform.fs_util.isDatalessFileOnDisk;
pub const triggerAsyncICloudDownload = platform.fs_util.triggerAsyncICloudDownload;

pub fn isSystemOrHomeDirectory(path: []const u8) bool {
    if (path.len == 0) return true;
    if (std.mem.eql(u8, path, "/")) return true;

    const system_dirs = [_][]const u8{
        "/System",
        "/Library",
        "/Applications",
        "/Volumes",
        "/private",
        "/var",
        "/tmp",
        "/dev",
        "/etc",
        "/bin",
        "/sbin",
        "/usr",
        "/Users",
        "/home",
    };
    for (system_dirs) |sys| {
        if (std.mem.eql(u8, path, sys)) return true;
    }

    if (getenv("HOME")) |home_z| {
        const home = std.mem.sliceTo(home_z, 0);
        if (std.mem.eql(u8, path, home)) return true;
    }

    if (std.mem.startsWith(u8, path, "/Users/")) {
        const rest = path[7..];
        if (rest.len > 0 and std.mem.indexOfScalar(u8, rest, '/') == null) return true;
    }
    if (std.mem.startsWith(u8, path, "/home/")) {
        const rest = path[6..];
        if (rest.len > 0 and std.mem.indexOfScalar(u8, rest, '/') == null) return true;
    }

    if (std.mem.indexOf(u8, path, ".app") != null) return true;

    return false;
}

pub fn detectLanguageForPath(rel_path: []const u8) ui.CodeLanguage {
    if (std.mem.endsWith(u8, rel_path, ".S") or
        std.mem.endsWith(u8, rel_path, ".s") or
        std.mem.endsWith(u8, rel_path, ".lds") or
        std.mem.endsWith(u8, rel_path, ".ld"))
    {
        return .cpp;
    }
    return ui.CodeLanguage.fromPath(rel_path);
}

pub const isBinaryContent = platform.fs_util.isBinaryContent;
pub const isAbsolutePath = platform.fs_util.isAbsolutePath;
pub const resolvePathInWorkspaceZ = platform.fs_util.resolvePathInDirZ;

pub fn isBinaryFileInWorkspace(workspace_root: []const u8, rel_path: []const u8) bool {
    var path_buf: [512:0]u8 = @splat(0);
    const path_z = (resolvePathInWorkspaceZ(workspace_root, rel_path, &path_buf) orelse return false).ptr;
    const fsize = regularFileSizeOnDisk(path_z) orelse return true;
    if (fsize > 1024 * 1024) return true;
    if (fsize == 0) return false;
    // Never synchronously open/read an iCloud `SF_DATALESS` file during directory scanning
    if (isDatalessFileOnDisk(path_z)) return false;
    if (std.c.fopen(path_z, "rb")) |fp| {
        defer _ = std.c.fclose(fp);
        var probe: [256]u8 = undefined;
        const n = std.c.fread(&probe, 1, probe.len, fp);
        return isBinaryContent(probe[0..n]);
    }
    return false;
}

pub fn isBinaryFileOnDisk(rel_path: []const u8) bool {
    return isBinaryFileInWorkspace(".", rel_path);
}

pub fn isBinaryExtension(rel_path: []const u8) bool {
    const binary_exts = [_][]const u8{
        ".dylib",    ".a",        ".o",      ".bin",  ".so",    ".dll",   ".exe",   ".out",
        ".icns",     ".ttf",      ".otf",    ".woff", ".woff2",
        ".zip",      ".tar",      ".gz",     ".tgz",  ".bz2",   ".xz",    ".zst",   ".7z",    ".rar",
        ".asif",     ".dmg",      ".iso",    ".img",  ".qcow2", ".vmdk",  ".elf",
        ".axf",      ".pyc",      ".class",  ".wasm", ".rlib",  ".rmeta", ".db",    ".sqlite", ".keystore",
        ".docx",     ".pptx",     ".xlsx",   ".pages", ".key",  ".numbers",
        ".mp3",      ".wav",      ".flac",   ".ogg",  ".m4a",   ".mp4",   ".mov",   ".mkv",   ".avi",   ".webm",
    };
    for (binary_exts) |ext| {
        if (std.ascii.endsWithIgnoreCase(rel_path, ext)) return true;
    }
    return false;
}

pub fn shouldIgnoreScannedPath(rel_path: []const u8) bool {
    if (rel_path.len == 0 or rel_path.len >= 254) return true;
    if (std.mem.startsWith(u8, rel_path, "vendor/") or
        std.mem.startsWith(u8, rel_path, ".git/") or
        std.mem.startsWith(u8, rel_path, ".zig-cache/") or
        std.mem.startsWith(u8, rel_path, "zig-out/") or
        std.mem.startsWith(u8, rel_path, "build/"))
    {
        return true;
    }
    const base = std.fs.path.basename(rel_path);
    if (std.mem.eql(u8, base, ".DS_Store") or
        std.mem.endsWith(u8, base, ".icloud") or
        std.mem.endsWith(u8, base, ".editor_tmp"))
    {
        return true;
    }
    return false;
}

pub fn isSupportedWorkspaceFile(rel_path: []const u8) bool {
    return !shouldIgnoreScannedPath(rel_path);
}

pub const unwrapICloudPlaceholder = platform.fs_util.unwrapICloudPlaceholder;
pub const getICloudPlaceholderPath = platform.fs_util.getICloudPlaceholderPath;
pub const writeSliceToDiskAtomic = platform.fs_util.writeSliceToDiskAtomic;

pub fn regularFileSizeOnDisk(path_z: [*:0]const u8) ?usize {
    if (platform.fs_util.regularFileSizeOnDisk(path_z)) |sz| return sz;
    // If direct stat failed, check if macOS iCloud placeholder (.<filename>.icloud) exists
    var ph_buf: [512:0]u8 = @splat(0);
    const path_slice = std.mem.sliceTo(path_z, 0);
    if (getICloudPlaceholderPath(path_slice, &ph_buf)) |ph_z| {
        return platform.fs_util.regularFileSizeOnDisk(ph_z);
    }
    return null;
}

pub fn fileMtimeSec(sub_path: [*:0]const u8) i64 {
    if (platform.fs_util.fileMtimeSec(sub_path)) |sec_f| {
        return @intFromFloat(sec_f);
    }
    return 0;
}

pub fn statMtimeHash(sub_path: [*:0]const u8) u64 {
    return platform.fs_util.statMtimeHash(sub_path);
}

pub fn findProjectRootForFile(abs_file_path: []const u8) ?[]const u8 {
    var cur_dir = std.fs.path.dirname(abs_file_path) orelse return null;
    const markers = [_][]const u8{
        ".git",
        "build.zig",
        ".vscode",
        "Cargo.toml",
        "package.json",
        "pyproject.toml",
        "CMakeLists.txt",
        "examples",
        "Testing",
    };
    var depth: usize = 0;
    while (depth < 5 and cur_dir.len > 1) : (depth += 1) {
        if (std.mem.endsWith(u8, cur_dir, "/Projects") or
            std.mem.endsWith(u8, cur_dir, "/Documents") or
            std.mem.endsWith(u8, cur_dir, "/Desktop") or
            std.mem.eql(u8, cur_dir, "/Users") or
            std.mem.eql(u8, cur_dir, "/Volumes"))
        {
            break;
        }
        for (markers) |m| {
            var probe_z: [512:0]u8 = @splat(0);
            const probe = std.fmt.bufPrint(probe_z[0..510], "{s}/{s}", .{ cur_dir, m }) catch continue;
            probe_z[probe.len] = 0;
            if (platform.fs_util.pathExistsOnDisk(&probe_z)) {
                return cur_dir;
            }
        }
        cur_dir = std.fs.path.dirname(cur_dir) orelse break;
    }
    return std.fs.path.dirname(abs_file_path);
}

pub fn fileExistsInWorkspace(workspace_root: []const u8, rel_path: []const u8) bool {
    var path_buf: [512:0]u8 = @splat(0);
    const path_z = (resolvePathInWorkspaceZ(workspace_root, rel_path, &path_buf) orelse return false).ptr;
    return regularFileSizeOnDisk(path_z) != null;
}

pub fn fileExistsOnDisk(rel_path: []const u8) bool {
    return fileExistsInWorkspace(".", rel_path);
}

pub fn shouldIgnoreDirectoryName(name: []const u8) bool {
    if (std.mem.eql(u8, name, ".vscode")) return false;
    if (name.len == 0 or name[0] == '.') return true;
    const ignored_dirs = [_][]const u8{
        "vendor",             "zig-out",           "node_modules",       "target",  "__pycache__",
        "build",              "cmake-build-debug", "cmake-build-release", "cmake-build-relwithdebinfo", "venv",
        "IAR",                "RVDS",              "Keil",               "CCS",
        "MPLAB",              "Renesas",           "Rowley",             "Softune", "Tasking",
        "WizC",               "CodeWarrior",       "oWatcom",            "SDCC",    "Paradigm",
        "BCC",                "MSP430X",
    };
    for (ignored_dirs) |ig| {
        if (std.mem.eql(u8, name, ig)) return true;
    }
    return false;
}

pub const shouldIgnoreDirName = shouldIgnoreDirectoryName;

pub const isDirectoryOnDisk = platform.fs_util.isDirectoryOnDisk;

pub fn asciiLessThanIgnoreCaseSlice(a: []const u8, b: []const u8) bool {
    const min_len = @min(a.len, b.len);
    for (0..min_len) |i| {
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[i]);
        if (ca != cb) return ca < cb;
    }
    if (a.len != b.len) return a.len < b.len;
    return std.mem.order(u8, a, b) == .lt;
}

pub fn isVcdCandidatePath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".vcd") or std.mem.endsWith(u8, path, ".VCD");
}

pub fn isWaveformCandidatePath(path: []const u8) bool {
    return isVcdCandidatePath(path) or
        std.mem.endsWith(u8, path, ".sv") or
        std.mem.endsWith(u8, path, ".svh") or
        std.mem.endsWith(u8, path, ".v") or
        std.mem.endsWith(u8, path, ".vh") or
        std.mem.endsWith(u8, path, ".vhd") or
        std.mem.endsWith(u8, path, ".vhdl");
}

pub fn isPdfCandidatePath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".pdf") or std.mem.endsWith(u8, path, ".PDF");
}

pub fn isImageCandidatePath(path: []const u8) bool {
    return ui.isImagePath(path);
}

pub fn isAudioCandidatePath(path: []const u8) bool {
    return ui.isAudioPath(path);
}

pub fn isVideoCandidatePath(path: []const u8) bool {
    return ui.isVideoPath(path);
}

pub fn isMediaCandidatePath(path: []const u8) bool {
    return isAudioCandidatePath(path) or isVideoCandidatePath(path);
}

pub fn folderPathHash(folder_path: []const u8) u64 {
    const h = std.hash.Wyhash.hash(0xF01D_E29A_C357_1101, folder_path);
    return if (h == 0) 1 else h;
}

pub const mkdirRecursiveInWorkspace = platform.fs_util.mkdirRecursiveInDir;

pub fn mkdirRecursive(rel_path: []const u8) bool {
    return mkdirRecursiveInWorkspace(".", rel_path);
}

pub const removeDirectoryRecursiveInWorkspace = platform.fs_util.removeDirectoryRecursiveInDir;

pub fn removeDirectoryRecursive(rel_dir: []const u8, depth: usize) bool {
    return removeDirectoryRecursiveInWorkspace(".", rel_dir, depth);
}

test "workspace_fs: directory filtering, binary content checks, mtime, and candidate path helpers" {
    try std.testing.expect(isSystemOrHomeDirectory("/"));
    try std.testing.expect(isSystemOrHomeDirectory("/Users"));
    try std.testing.expect(isSystemOrHomeDirectory("/Users/someone"));
    try std.testing.expect(!isSystemOrHomeDirectory("/Users/someone/Projects/editor"));

    try std.testing.expect(shouldIgnoreDirName(".git"));
    try std.testing.expect(shouldIgnoreDirName("zig-out"));
    try std.testing.expect(shouldIgnoreDirName("node_modules"));
    try std.testing.expect(!shouldIgnoreDirName(".vscode"));
    try std.testing.expect(!shouldIgnoreDirName("src"));

    try std.testing.expect(isSupportedWorkspaceFile("src/app/state.zig"));
    try std.testing.expect(isSupportedWorkspaceFile("archive/tb_popcnt.do"));
    try std.testing.expect(isSupportedWorkspaceFile("scripts/synth.tcl"));
    try std.testing.expect(isSupportedWorkspaceFile("docs/report.docx"));
    try std.testing.expect(isSupportedWorkspaceFile("slides/lecture.pptx"));
    try std.testing.expect(isSupportedWorkspaceFile("hw3/submission.zip"));
    try std.testing.expect(isSupportedWorkspaceFile("fw/image.bin"));
    try std.testing.expect(isSupportedWorkspaceFile("fw/boot.elf"));
    try std.testing.expect(isSupportedWorkspaceFile("data/results.sqlite"));
    try std.testing.expect(!isSupportedWorkspaceFile("zig-out/lib/libeditor_app.dylib"));
    try std.testing.expect(!isSupportedWorkspaceFile(".git/HEAD"));
    try std.testing.expect(!isSupportedWorkspaceFile(".DS_Store"));

    try std.testing.expect(isBinaryContent(&.{ 0xCF, 0xFA, 0xED, 0xFE, 0x01 }));
    try std.testing.expect(isBinaryContent("hello\x00world"));
    try std.testing.expect(!isBinaryContent("const x: usize = 42;\n"));

    try std.testing.expect(isPdfCandidatePath("docs/spec.pdf"));
    try std.testing.expect(isPdfCandidatePath("docs/SPEC.PDF"));
    try std.testing.expect(!isPdfCandidatePath("docs/spec.md"));

    try std.testing.expect(isImageCandidatePath("plots/waveform.png"));
    try std.testing.expect(isImageCandidatePath("assets/logo.SVG"));
    try std.testing.expect(isImageCandidatePath("out/frame.ppm"));
    try std.testing.expect(isSupportedWorkspaceFile("plots/waveform.png"));
    try std.testing.expect(!isImageCandidatePath("src/main.zig"));

    try std.testing.expect(isAudioCandidatePath("audio/podcast.mp3"));
    try std.testing.expect(isAudioCandidatePath("sounds/effect.wav"));
    try std.testing.expect(isAudioCandidatePath("music/track.flac"));
    try std.testing.expect(!isAudioCandidatePath("src/main.zig"));

    try std.testing.expect(isVideoCandidatePath("videos/demo.mp4"));
    try std.testing.expect(isVideoCandidatePath("media/clip.mov"));
    try std.testing.expect(isVideoCandidatePath("streams/output.webm"));
    try std.testing.expect(!isVideoCandidatePath("src/main.zig"));
    try std.testing.expect(isMediaCandidatePath("videos/demo.mp4"));
    try std.testing.expect(isMediaCandidatePath("audio/podcast.mp3"));

    try std.testing.expect(isWaveformCandidatePath("sim/trace.vcd"));
    try std.testing.expect(isWaveformCandidatePath("rtl/top.sv"));
    try std.testing.expect(!isWaveformCandidatePath("src/main.zig"));

    try std.testing.expect(isDirectoryOnDisk("src"));
    try std.testing.expect(!isDirectoryOnDisk("build.zig"));
    try std.testing.expect(fileMtimeSec("build.zig") > 0);
}
