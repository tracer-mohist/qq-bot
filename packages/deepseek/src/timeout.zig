//! `std.Io` wrapper that applies connect, request, and idle timeouts.
//!
//! Zig 0.17.1 `std.http.Client` connects with `Io.Timeout.none` and reads
//! without a deadline. This wrapper injects timeouts into `netConnectIp` and
//! `operate` so a stalled DeepSeek peer cannot block forever.
//!
//! Every other vtable entry is forwarded with the inner userdata. HostName
//! lookup uses `io.async`, so a partial wrap crashes.

const std = @import("std");
const Io = std.Io;

pub const ClockNs = struct {
    pub fn durationMs(ms: u64) Io.Duration {
        return Io.Duration.fromMilliseconds(@intCast(ms));
    }

    pub fn durationSeconds(seconds: u64) Io.Duration {
        return Io.Duration.fromSeconds(@intCast(seconds));
    }

    pub fn awakeFromNow(io: Io, duration: Io.Duration) Io.Clock.Timestamp {
        return Io.Clock.Timestamp.fromNow(io, .{
            .raw = duration,
            .clock = .awake,
        });
    }
};

pub const Timeouts = struct {
    connect: Io.Duration = ClockNs.durationSeconds(10),
    /// Overall deadline for a non-streaming call, and for receiving response
    /// headers on a streaming call.
    request: Io.Duration = ClockNs.durationSeconds(120),
    /// Maximum silence between successful reads while a stream is open.
    idle: Io.Duration = ClockNs.durationSeconds(60),
};

pub const TimeoutIo = struct {
    inner: Io,
    vtable: Io.VTable,
    connect_timeout: Io.Timeout = .none,
    deadline: ?Io.Clock.Timestamp = null,
    idle: ?Io.Duration = null,
    timed_out: bool = false,

    pub fn init(inner: Io) TimeoutIo {
        return .{
            .inner = inner,
            .vtable = forwarding_vtable,
        };
    }

    pub fn io(self: *TimeoutIo) Io {
        return .{
            .userdata = self,
            .vtable = &self.vtable,
        };
    }

    pub fn reset(self: *TimeoutIo) void {
        self.connect_timeout = .none;
        self.deadline = null;
        self.idle = null;
        self.timed_out = false;
    }

    pub fn armConnect(self: *TimeoutIo, timeout: Io.Duration) void {
        self.connect_timeout = .{ .duration = .{ .raw = timeout, .clock = .awake } };
    }

    pub fn armDeadline(self: *TimeoutIo, duration: Io.Duration) void {
        self.idle = null;
        self.deadline = ClockNs.awakeFromNow(self.inner, duration);
        self.timed_out = false;
    }

    pub fn armIdle(self: *TimeoutIo, idle: Io.Duration) void {
        self.idle = idle;
        self.deadline = ClockNs.awakeFromNow(self.inner, idle);
        self.timed_out = false;
    }

    fn currentTimeout(self: *TimeoutIo) Io.Timeout {
        const deadline = self.deadline orelse return .none;
        const remaining = deadline.durationFromNow(self.inner);
        if (remaining.raw.nanoseconds <= 0) {
            self.timed_out = true;
            return .{ .duration = .{ .raw = .zero, .clock = .awake } };
        }
        return .{ .deadline = deadline };
    }

    fn noteProgress(self: *TimeoutIo) void {
        if (self.idle) |idle| {
            self.deadline = ClockNs.awakeFromNow(self.inner, idle);
        }
    }
};

fn wrap(userdata: ?*anyopaque) *TimeoutIo {
    return @ptrCast(@alignCast(userdata.?));
}

fn fwd_crashHandler(arg1: ?*anyopaque) void {
    const self = wrap(arg1);
    self.inner.vtable.crashHandler(self.inner.userdata);
}

fn fwd_async(userdata: ?*anyopaque, result: []u8, result_alignment: std.mem.Alignment, context: []const u8, context_alignment: std.mem.Alignment, start: *const fn (context: *const anyopaque, result: *anyopaque) void) ?*Io.AnyFuture {
    const self = wrap(userdata);
    return self.inner.vtable.async(self.inner.userdata, result, result_alignment, context, context_alignment, start);
}

fn fwd_concurrent(userdata: ?*anyopaque, result_len: usize, result_alignment: std.mem.Alignment, context: []const u8, context_alignment: std.mem.Alignment, start: *const fn (context: *const anyopaque, result: *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
    const self = wrap(userdata);
    return self.inner.vtable.concurrent(self.inner.userdata, result_len, result_alignment, context, context_alignment, start);
}

fn fwd_await(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment) void {
    const self = wrap(userdata);
    self.inner.vtable.await(self.inner.userdata, any_future, result, result_alignment);
}

fn fwd_cancel(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment) void {
    const self = wrap(userdata);
    self.inner.vtable.cancel(self.inner.userdata, any_future, result, result_alignment);
}

fn fwd_groupAsync(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, context_alignment: std.mem.Alignment, start: *const fn (context: *const anyopaque) void) void {
    const self = wrap(userdata);
    self.inner.vtable.groupAsync(self.inner.userdata, group, context, context_alignment, start);
}

fn fwd_groupConcurrent(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, context_alignment: std.mem.Alignment, start: *const fn (context: *const anyopaque) void) Io.ConcurrentError!void {
    const self = wrap(userdata);
    return self.inner.vtable.groupConcurrent(self.inner.userdata, group, context, context_alignment, start);
}

fn fwd_groupAwait(arg1: ?*anyopaque, arg2: *Io.Group, token: *anyopaque) Io.Cancelable!void {
    const self = wrap(arg1);
    return self.inner.vtable.groupAwait(self.inner.userdata, arg2, token);
}

fn fwd_groupCancel(arg1: ?*anyopaque, arg2: *Io.Group, token: *anyopaque) void {
    const self = wrap(arg1);
    self.inner.vtable.groupCancel(self.inner.userdata, arg2, token);
}

fn fwd_recancel(arg1: ?*anyopaque) void {
    const self = wrap(arg1);
    self.inner.vtable.recancel(self.inner.userdata);
}

fn fwd_swapCancelProtection(arg1: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
    const self = wrap(arg1);
    return self.inner.vtable.swapCancelProtection(self.inner.userdata, new);
}

fn fwd_checkCancel(arg1: ?*anyopaque) Io.Cancelable!void {
    const self = wrap(arg1);
    return self.inner.vtable.checkCancel(self.inner.userdata);
}

fn fwd_futexWait(arg1: ?*anyopaque, ptr: *const u32, expected: u32, arg2: Io.Timeout) Io.Cancelable!void {
    const self = wrap(arg1);
    return self.inner.vtable.futexWait(self.inner.userdata, ptr, expected, arg2);
}

fn fwd_futexWaitUncancelable(arg1: ?*anyopaque, ptr: *const u32, expected: u32) void {
    const self = wrap(arg1);
    self.inner.vtable.futexWaitUncancelable(self.inner.userdata, ptr, expected);
}

fn fwd_futexWake(arg1: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
    const self = wrap(arg1);
    self.inner.vtable.futexWake(self.inner.userdata, ptr, max_waiters);
}

fn fwd_batchAwaitAsync(arg1: ?*anyopaque, arg2: *Io.Batch) Io.Cancelable!void {
    const self = wrap(arg1);
    return self.inner.vtable.batchAwaitAsync(self.inner.userdata, arg2);
}

fn fwd_batchAwaitConcurrent(arg1: ?*anyopaque, arg2: *Io.Batch, arg3: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
    const self = wrap(arg1);
    return self.inner.vtable.batchAwaitConcurrent(self.inner.userdata, arg2, arg3);
}

fn fwd_batchCancel(arg1: ?*anyopaque, arg2: *Io.Batch) void {
    const self = wrap(arg1);
    self.inner.vtable.batchCancel(self.inner.userdata, arg2);
}

fn fwd_dirCreateDir(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: Io.Dir.Permissions) Io.Dir.CreateDirError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirCreateDir(self.inner.userdata, arg2, arg3, arg4);
}

fn fwd_dirCreateDirPath(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: Io.Dir.Permissions) Io.Dir.CreateDirPathError!Io.Dir.CreatePathStatus {
    const self = wrap(arg1);
    return self.inner.vtable.dirCreateDirPath(self.inner.userdata, arg2, arg3, arg4);
}

fn fwd_dirCreateDirPathOpen(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: Io.Dir.Permissions, arg5: Io.Dir.OpenOptions) Io.Dir.CreateDirPathOpenError!Io.Dir {
    const self = wrap(arg1);
    return self.inner.vtable.dirCreateDirPathOpen(self.inner.userdata, arg2, arg3, arg4, arg5);
}

fn fwd_dirOpenDir(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
    const self = wrap(arg1);
    return self.inner.vtable.dirOpenDir(self.inner.userdata, arg2, arg3, arg4);
}

fn fwd_dirStat(arg1: ?*anyopaque, arg2: Io.Dir) Io.Dir.StatError!Io.Dir.Stat {
    const self = wrap(arg1);
    return self.inner.vtable.dirStat(self.inner.userdata, arg2);
}

fn fwd_dirStatFile(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
    const self = wrap(arg1);
    return self.inner.vtable.dirStatFile(self.inner.userdata, arg2, arg3, arg4);
}

fn fwd_dirAccess(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: Io.Dir.AccessOptions) Io.Dir.AccessError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirAccess(self.inner.userdata, arg2, arg3, arg4);
}

fn fwd_dirCreateFile(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
    const self = wrap(arg1);
    return self.inner.vtable.dirCreateFile(self.inner.userdata, arg2, arg3, arg4);
}

fn fwd_dirCreateFileAtomic(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: Io.Dir.CreateFileAtomicOptions) Io.Dir.CreateFileAtomicError!Io.File.Atomic {
    const self = wrap(arg1);
    return self.inner.vtable.dirCreateFileAtomic(self.inner.userdata, arg2, arg3, arg4);
}

fn fwd_dirOpenFile(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
    const self = wrap(arg1);
    return self.inner.vtable.dirOpenFile(self.inner.userdata, arg2, arg3, arg4);
}

fn fwd_dirClose(arg1: ?*anyopaque, arg2: []const Io.Dir) void {
    const self = wrap(arg1);
    self.inner.vtable.dirClose(self.inner.userdata, arg2);
}

fn fwd_dirRead(arg1: ?*anyopaque, arg2: *Io.Dir.Reader, arg3: []Io.Dir.Entry) Io.Dir.Reader.Error!usize {
    const self = wrap(arg1);
    return self.inner.vtable.dirRead(self.inner.userdata, arg2, arg3);
}

fn fwd_dirRealPath(arg1: ?*anyopaque, arg2: Io.Dir, out_buffer: []u8) Io.Dir.RealPathError!usize {
    const self = wrap(arg1);
    return self.inner.vtable.dirRealPath(self.inner.userdata, arg2, out_buffer);
}

fn fwd_dirRealPathFile(arg1: ?*anyopaque, arg2: Io.Dir, path_name: []const u8, out_buffer: []u8) Io.Dir.RealPathFileError!usize {
    const self = wrap(arg1);
    return self.inner.vtable.dirRealPathFile(self.inner.userdata, arg2, path_name, out_buffer);
}

fn fwd_dirDeleteFile(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8) Io.Dir.DeleteFileError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirDeleteFile(self.inner.userdata, arg2, arg3);
}

fn fwd_dirDeleteDir(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8) Io.Dir.DeleteDirError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirDeleteDir(self.inner.userdata, arg2, arg3);
}

fn fwd_dirRename(arg1: ?*anyopaque, old_dir: Io.Dir, old_sub_path: []const u8, new_dir: Io.Dir, new_sub_path: []const u8) Io.Dir.RenameError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirRename(self.inner.userdata, old_dir, old_sub_path, new_dir, new_sub_path);
}

fn fwd_dirRenamePreserve(arg1: ?*anyopaque, old_dir: Io.Dir, old_sub_path: []const u8, new_dir: Io.Dir, new_sub_path: []const u8) Io.Dir.RenamePreserveError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirRenamePreserve(self.inner.userdata, old_dir, old_sub_path, new_dir, new_sub_path);
}

fn fwd_dirSymLink(arg1: ?*anyopaque, arg2: Io.Dir, target_path: []const u8, sym_link_path: []const u8, arg3: Io.Dir.SymLinkFlags) Io.Dir.SymLinkError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirSymLink(self.inner.userdata, arg2, target_path, sym_link_path, arg3);
}

fn fwd_dirReadLink(arg1: ?*anyopaque, arg2: Io.Dir, sub_path: []const u8, buffer: []u8) Io.Dir.ReadLinkError!usize {
    const self = wrap(arg1);
    return self.inner.vtable.dirReadLink(self.inner.userdata, arg2, sub_path, buffer);
}

fn fwd_dirSetOwner(arg1: ?*anyopaque, arg2: Io.Dir, arg3: ?Io.File.Uid, arg4: ?Io.File.Gid) Io.Dir.SetOwnerError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirSetOwner(self.inner.userdata, arg2, arg3, arg4);
}

fn fwd_dirSetFileOwner(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: ?Io.File.Uid, arg5: ?Io.File.Gid, arg6: Io.Dir.SetFileOwnerOptions) Io.Dir.SetFileOwnerError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirSetFileOwner(self.inner.userdata, arg2, arg3, arg4, arg5, arg6);
}

fn fwd_dirSetPermissions(arg1: ?*anyopaque, arg2: Io.Dir, arg3: Io.Dir.Permissions) Io.Dir.SetPermissionsError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirSetPermissions(self.inner.userdata, arg2, arg3);
}

fn fwd_dirSetFilePermissions(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: Io.File.Permissions, arg5: Io.Dir.SetFilePermissionsOptions) Io.Dir.SetFilePermissionsError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirSetFilePermissions(self.inner.userdata, arg2, arg3, arg4, arg5);
}

fn fwd_dirSetTimestamps(arg1: ?*anyopaque, arg2: Io.Dir, arg3: []const u8, arg4: Io.Dir.SetTimestampsOptions) Io.Dir.SetTimestampsError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirSetTimestamps(self.inner.userdata, arg2, arg3, arg4);
}

fn fwd_dirHardLink(arg1: ?*anyopaque, old_dir: Io.Dir, old_sub_path: []const u8, new_dir: Io.Dir, new_sub_path: []const u8, arg2: Io.Dir.HardLinkOptions) Io.Dir.HardLinkError!void {
    const self = wrap(arg1);
    return self.inner.vtable.dirHardLink(self.inner.userdata, old_dir, old_sub_path, new_dir, new_sub_path, arg2);
}

fn fwd_fileStat(arg1: ?*anyopaque, arg2: Io.File) Io.File.StatError!Io.File.Stat {
    const self = wrap(arg1);
    return self.inner.vtable.fileStat(self.inner.userdata, arg2);
}

fn fwd_fileLength(arg1: ?*anyopaque, arg2: Io.File) Io.File.LengthError!u64 {
    const self = wrap(arg1);
    return self.inner.vtable.fileLength(self.inner.userdata, arg2);
}

fn fwd_fileClose(arg1: ?*anyopaque, arg2: []const Io.File) void {
    const self = wrap(arg1);
    self.inner.vtable.fileClose(self.inner.userdata, arg2);
}

fn fwd_fileWritePositional(arg1: ?*anyopaque, arg2: Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) Io.File.WritePositionalError!usize {
    const self = wrap(arg1);
    return self.inner.vtable.fileWritePositional(self.inner.userdata, arg2, header, data, splat, offset);
}

fn fwd_fileWriteFileStreaming(arg1: ?*anyopaque, arg2: Io.File, header: []const u8, arg3: *Io.File.Reader, arg4: Io.Limit) Io.File.Writer.WriteFileError!usize {
    const self = wrap(arg1);
    return self.inner.vtable.fileWriteFileStreaming(self.inner.userdata, arg2, header, arg3, arg4);
}

fn fwd_fileWriteFilePositional(arg1: ?*anyopaque, arg2: Io.File, header: []const u8, arg3: *Io.File.Reader, arg4: Io.Limit, offset: u64) Io.File.WriteFilePositionalError!usize {
    const self = wrap(arg1);
    return self.inner.vtable.fileWriteFilePositional(self.inner.userdata, arg2, header, arg3, arg4, offset);
}

fn fwd_fileReadPositional(arg1: ?*anyopaque, arg2: Io.File, data: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
    const self = wrap(arg1);
    return self.inner.vtable.fileReadPositional(self.inner.userdata, arg2, data, offset);
}

fn fwd_fileSeekBy(arg1: ?*anyopaque, arg2: Io.File, relative_offset: i64) Io.File.SeekError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileSeekBy(self.inner.userdata, arg2, relative_offset);
}

fn fwd_fileSeekTo(arg1: ?*anyopaque, arg2: Io.File, absolute_offset: u64) Io.File.SeekError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileSeekTo(self.inner.userdata, arg2, absolute_offset);
}

fn fwd_fileSync(arg1: ?*anyopaque, arg2: Io.File) Io.File.SyncError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileSync(self.inner.userdata, arg2);
}

fn fwd_fileIsTty(arg1: ?*anyopaque, arg2: Io.File) Io.Cancelable!bool {
    const self = wrap(arg1);
    return self.inner.vtable.fileIsTty(self.inner.userdata, arg2);
}

fn fwd_fileEnableAnsiEscapeCodes(arg1: ?*anyopaque, arg2: Io.File) Io.File.EnableAnsiEscapeCodesError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileEnableAnsiEscapeCodes(self.inner.userdata, arg2);
}

fn fwd_fileSupportsAnsiEscapeCodes(arg1: ?*anyopaque, arg2: Io.File) Io.Cancelable!bool {
    const self = wrap(arg1);
    return self.inner.vtable.fileSupportsAnsiEscapeCodes(self.inner.userdata, arg2);
}

fn fwd_fileSetLength(arg1: ?*anyopaque, arg2: Io.File, arg3: u64) Io.File.SetLengthError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileSetLength(self.inner.userdata, arg2, arg3);
}

fn fwd_fileSetOwner(arg1: ?*anyopaque, arg2: Io.File, arg3: ?Io.File.Uid, arg4: ?Io.File.Gid) Io.File.SetOwnerError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileSetOwner(self.inner.userdata, arg2, arg3, arg4);
}

fn fwd_fileSetPermissions(arg1: ?*anyopaque, arg2: Io.File, arg3: Io.File.Permissions) Io.File.SetPermissionsError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileSetPermissions(self.inner.userdata, arg2, arg3);
}

fn fwd_fileSetTimestamps(arg1: ?*anyopaque, arg2: Io.File, arg3: Io.File.SetTimestampsOptions) Io.File.SetTimestampsError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileSetTimestamps(self.inner.userdata, arg2, arg3);
}

fn fwd_fileLock(arg1: ?*anyopaque, arg2: Io.File, arg3: Io.File.Lock) Io.File.LockError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileLock(self.inner.userdata, arg2, arg3);
}

fn fwd_fileTryLock(arg1: ?*anyopaque, arg2: Io.File, arg3: Io.File.Lock) Io.File.LockError!bool {
    const self = wrap(arg1);
    return self.inner.vtable.fileTryLock(self.inner.userdata, arg2, arg3);
}

fn fwd_fileUnlock(arg1: ?*anyopaque, arg2: Io.File) void {
    const self = wrap(arg1);
    self.inner.vtable.fileUnlock(self.inner.userdata, arg2);
}

fn fwd_fileDowngradeLock(arg1: ?*anyopaque, arg2: Io.File) Io.File.DowngradeLockError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileDowngradeLock(self.inner.userdata, arg2);
}

fn fwd_fileRealPath(arg1: ?*anyopaque, arg2: Io.File, out_buffer: []u8) Io.File.RealPathError!usize {
    const self = wrap(arg1);
    return self.inner.vtable.fileRealPath(self.inner.userdata, arg2, out_buffer);
}

fn fwd_fileHardLink(arg1: ?*anyopaque, arg2: Io.File, arg3: Io.Dir, arg4: []const u8, arg5: Io.File.HardLinkOptions) Io.File.HardLinkError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileHardLink(self.inner.userdata, arg2, arg3, arg4, arg5);
}

fn fwd_fileMemoryMapCreate(arg1: ?*anyopaque, arg2: Io.File, arg3: Io.File.MemoryMap.CreateOptions) Io.File.MemoryMap.CreateError!Io.File.MemoryMap {
    const self = wrap(arg1);
    return self.inner.vtable.fileMemoryMapCreate(self.inner.userdata, arg2, arg3);
}

fn fwd_fileMemoryMapDestroy(arg1: ?*anyopaque, arg2: *Io.File.MemoryMap) void {
    const self = wrap(arg1);
    self.inner.vtable.fileMemoryMapDestroy(self.inner.userdata, arg2);
}

fn fwd_fileMemoryMapSetLength(arg1: ?*anyopaque, arg2: *Io.File.MemoryMap, arg3: usize) Io.File.MemoryMap.SetLengthError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileMemoryMapSetLength(self.inner.userdata, arg2, arg3);
}

fn fwd_fileMemoryMapRead(arg1: ?*anyopaque, arg2: *Io.File.MemoryMap) Io.File.ReadPositionalError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileMemoryMapRead(self.inner.userdata, arg2);
}

fn fwd_fileMemoryMapWrite(arg1: ?*anyopaque, arg2: *Io.File.MemoryMap) Io.File.WritePositionalError!void {
    const self = wrap(arg1);
    return self.inner.vtable.fileMemoryMapWrite(self.inner.userdata, arg2);
}

fn fwd_processExecutableOpen(arg1: ?*anyopaque, arg2: Io.Dir.OpenFileOptions) std.process.OpenExecutableError!Io.File {
    const self = wrap(arg1);
    return self.inner.vtable.processExecutableOpen(self.inner.userdata, arg2);
}

fn fwd_processExecutablePath(arg1: ?*anyopaque, buffer: []u8) std.process.ExecutablePathError!usize {
    const self = wrap(arg1);
    return self.inner.vtable.processExecutablePath(self.inner.userdata, buffer);
}

fn fwd_lockStderr(arg1: ?*anyopaque, arg2: ?Io.Terminal.Mode) Io.Cancelable!Io.LockedStderr {
    const self = wrap(arg1);
    return self.inner.vtable.lockStderr(self.inner.userdata, arg2);
}

fn fwd_tryLockStderr(arg1: ?*anyopaque, arg2: ?Io.Terminal.Mode) Io.Cancelable!?Io.LockedStderr {
    const self = wrap(arg1);
    return self.inner.vtable.tryLockStderr(self.inner.userdata, arg2);
}

fn fwd_unlockStderr(arg1: ?*anyopaque) void {
    const self = wrap(arg1);
    self.inner.vtable.unlockStderr(self.inner.userdata);
}

fn fwd_processCurrentPath(arg1: ?*anyopaque, buffer: []u8) std.process.CurrentPathError!usize {
    const self = wrap(arg1);
    return self.inner.vtable.processCurrentPath(self.inner.userdata, buffer);
}

fn fwd_processSetCurrentDir(arg1: ?*anyopaque, arg2: Io.Dir) std.process.SetCurrentDirError!void {
    const self = wrap(arg1);
    return self.inner.vtable.processSetCurrentDir(self.inner.userdata, arg2);
}

fn fwd_processSetCurrentPath(arg1: ?*anyopaque, arg2: []const u8) std.process.SetCurrentPathError!void {
    const self = wrap(arg1);
    return self.inner.vtable.processSetCurrentPath(self.inner.userdata, arg2);
}

fn fwd_processReplace(arg1: ?*anyopaque, arg2: std.process.ReplaceOptions) std.process.ReplaceError {
    const self = wrap(arg1);
    return self.inner.vtable.processReplace(self.inner.userdata, arg2);
}

fn fwd_processSpawn(arg1: ?*anyopaque, arg2: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    const self = wrap(arg1);
    return self.inner.vtable.processSpawn(self.inner.userdata, arg2);
}

fn fwd_childWait(arg1: ?*anyopaque, arg2: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
    const self = wrap(arg1);
    return self.inner.vtable.childWait(self.inner.userdata, arg2);
}

fn fwd_childKill(arg1: ?*anyopaque, arg2: *std.process.Child) void {
    const self = wrap(arg1);
    self.inner.vtable.childKill(self.inner.userdata, arg2);
}

fn fwd_progressParentFile(arg1: ?*anyopaque) std.Progress.ParentFileError!Io.File {
    const self = wrap(arg1);
    return self.inner.vtable.progressParentFile(self.inner.userdata);
}

fn fwd_inheritParentDir(arg1: ?*anyopaque, handle: Io.Dir.Handle) Io.InheritParentHandleError!Io.Dir {
    const self = wrap(arg1);
    return self.inner.vtable.inheritParentDir(self.inner.userdata, handle);
}

fn fwd_inheritParentFile(arg1: ?*anyopaque, handle: Io.File.Handle, flags: Io.File.Flags) Io.InheritParentHandleError!Io.File {
    const self = wrap(arg1);
    return self.inner.vtable.inheritParentFile(self.inner.userdata, handle, flags);
}

fn fwd_now(arg1: ?*anyopaque, arg2: Io.Clock) Io.Timestamp {
    const self = wrap(arg1);
    return self.inner.vtable.now(self.inner.userdata, arg2);
}

fn fwd_clockResolution(arg1: ?*anyopaque, arg2: Io.Clock) Io.Clock.ResolutionError!Io.Duration {
    const self = wrap(arg1);
    return self.inner.vtable.clockResolution(self.inner.userdata, arg2);
}

fn fwd_sleep(arg1: ?*anyopaque, arg2: Io.Timeout) Io.Cancelable!void {
    const self = wrap(arg1);
    return self.inner.vtable.sleep(self.inner.userdata, arg2);
}

fn fwd_random(arg1: ?*anyopaque, buffer: []u8) void {
    const self = wrap(arg1);
    self.inner.vtable.random(self.inner.userdata, buffer);
}

fn fwd_randomSecure(arg1: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
    const self = wrap(arg1);
    return self.inner.vtable.randomSecure(self.inner.userdata, buffer);
}

fn fwd_netListenIp(arg1: ?*anyopaque, address: *const Io.net.IpAddress, arg2: Io.net.IpAddress.ListenOptions) Io.net.IpAddress.ListenError!Io.net.Socket {
    const self = wrap(arg1);
    return self.inner.vtable.netListenIp(self.inner.userdata, address, arg2);
}

fn fwd_netAccept(arg1: ?*anyopaque, server: Io.net.Socket.Handle, options: Io.net.Server.AcceptOptions) Io.net.Server.AcceptError!Io.net.Socket {
    const self = wrap(arg1);
    return self.inner.vtable.netAccept(self.inner.userdata, server, options);
}

fn fwd_netBindIp(arg1: ?*anyopaque, address: *const Io.net.IpAddress, options: Io.net.IpAddress.BindOptions) Io.net.IpAddress.BindError!Io.net.Socket {
    const self = wrap(arg1);
    return self.inner.vtable.netBindIp(self.inner.userdata, address, options);
}

fn fwd_netListenUnix(arg1: ?*anyopaque, arg2: *const Io.net.UnixAddress, arg3: Io.net.UnixAddress.ListenOptions) Io.net.UnixAddress.ListenError!Io.net.Socket.Handle {
    const self = wrap(arg1);
    return self.inner.vtable.netListenUnix(self.inner.userdata, arg2, arg3);
}

fn fwd_netConnectUnix(arg1: ?*anyopaque, arg2: *const Io.net.UnixAddress) Io.net.UnixAddress.ConnectError!Io.net.Socket.Handle {
    const self = wrap(arg1);
    return self.inner.vtable.netConnectUnix(self.inner.userdata, arg2);
}

fn fwd_netSocketCreatePair(arg1: ?*anyopaque, arg2: Io.net.Socket.CreatePairOptions) Io.net.Socket.CreatePairError![2]Io.net.Socket {
    const self = wrap(arg1);
    return self.inner.vtable.netSocketCreatePair(self.inner.userdata, arg2);
}

fn fwd_netWriteFile(arg1: ?*anyopaque, arg2: Io.net.Socket.Handle, header: []const u8, arg3: *Io.File.Reader, arg4: Io.Limit) Io.net.Stream.Writer.WriteFileError!usize {
    const self = wrap(arg1);
    return self.inner.vtable.netWriteFile(self.inner.userdata, arg2, header, arg3, arg4);
}

fn fwd_netClose(arg1: ?*anyopaque, sockets: []const Io.net.Socket) void {
    const self = wrap(arg1);
    self.inner.vtable.netClose(self.inner.userdata, sockets);
}

fn fwd_netShutdown(arg1: ?*anyopaque, handle: Io.net.Socket.Handle, how: Io.net.ShutdownHow) Io.net.ShutdownError!void {
    const self = wrap(arg1);
    return self.inner.vtable.netShutdown(self.inner.userdata, handle, how);
}

fn fwd_netInterfaceNameResolve(arg1: ?*anyopaque, arg2: *const Io.net.Interface.Name) Io.net.Interface.Name.ResolveError!Io.net.Interface {
    const self = wrap(arg1);
    return self.inner.vtable.netInterfaceNameResolve(self.inner.userdata, arg2);
}

fn fwd_netInterfaceName(arg1: ?*anyopaque, arg2: Io.net.Interface) Io.net.Interface.NameError!Io.net.Interface.Name {
    const self = wrap(arg1);
    return self.inner.vtable.netInterfaceName(self.inner.userdata, arg2);
}

fn fwd_netLookup(arg1: ?*anyopaque, arg2: Io.net.HostName, arg3: *Io.Queue(Io.net.HostName.LookupResult), arg4: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
    const self = wrap(arg1);
    return self.inner.vtable.netLookup(self.inner.userdata, arg2, arg3, arg4);
}

const ConnectRace = union(enum) {
    connected: Io.net.IpAddress.ConnectError!Io.net.Socket,
    timed_out: void,
};

fn timedConnect(
    userdata: ?*anyopaque,
    address: *const Io.net.IpAddress,
    options: Io.net.IpAddress.ConnectOptions,
) Io.net.IpAddress.ConnectError!Io.net.Socket {
    const self = wrap(userdata);
    var untimed = options;
    untimed.timeout = .none;
    if (self.connect_timeout == .none) {
        return self.inner.vtable.netConnectIp(self.inner.userdata, address, untimed);
    }

    const Job = struct {
        inner: Io,
        address: *const Io.net.IpAddress,
        options: Io.net.IpAddress.ConnectOptions,

        fn connect(job: @This()) Io.net.IpAddress.ConnectError!Io.net.Socket {
            return job.inner.vtable.netConnectIp(job.inner.userdata, job.address, job.options);
        }

        fn timer(job: @This(), timeout: Io.Timeout) void {
            timeout.sleep(job.inner) catch {};
        }
    };
    var buffer: [2]ConnectRace = undefined;
    var select = Io.Select(ConnectRace).init(self.inner, &buffer);
    const job: Job = .{
        .inner = self.inner,
        .address = address,
        .options = untimed,
    };
    select.concurrent(.connected, Job.connect, .{job}) catch {
        return self.inner.vtable.netConnectIp(self.inner.userdata, address, untimed);
    };
    select.concurrent(.timed_out, Job.timer, .{ job, self.connect_timeout }) catch {
        const result = try select.await();
        select.cancelDiscard();
        return switch (result) {
            .connected => |connected| connected,
            .timed_out => error.Timeout,
        };
    };

    const winner = select.await() catch |err| {
        drainConnectSelect(&select, self.inner);
        return err;
    };
    switch (winner) {
        .connected => |result| {
            select.cancelDiscard();
            return result;
        },
        .timed_out => {
            self.timed_out = true;
            drainConnectSelect(&select, self.inner);
            return error.Timeout;
        },
    }
}

fn drainConnectSelect(select: *Io.Select(ConnectRace), io: Io) void {
    while (select.cancel()) |item| {
        switch (item) {
            .connected => |result| if (result) |socket| socket.close(io) else |_| {},
            .timed_out => {},
        }
    }
}

fn timedOperate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    const self = wrap(userdata);
    if (!isNetworkOperation(operation)) {
        return self.inner.vtable.operate(self.inner.userdata, operation);
    }

    const timeout = self.currentTimeout();
    if (timeout == .none) {
        const result = try self.inner.vtable.operate(self.inner.userdata, operation);
        self.noteProgress();
        return result;
    }

    const result = self.inner.operateTimeout(operation, timeout) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Timeout => {
            self.timed_out = true;
            return timeoutResult(operation);
        },
        error.ConcurrencyUnavailable => try self.inner.vtable.operate(self.inner.userdata, operation),
    };
    self.noteProgress();
    return result;
}

fn isNetworkOperation(operation: Io.Operation) bool {
    return switch (operation) {
        .net_receive, .net_send, .net_read, .net_write => true,
        else => false,
    };
}

fn timeoutResult(operation: Io.Operation) Io.Operation.Result {
    return switch (operation) {
        .net_read => .{ .net_read = error.ConnectionTimedOut },
        .net_write => .{ .net_write = error.ConnectionTimedOut },
        .net_send => .{ .net_send = .{ error.ConnectionTimedOut, 0 } },
        .net_receive => .{ .net_receive = .{ error.ConnectionTimedOut, 0 } },
        else => unreachable,
    };
}

const forwarding_vtable: Io.VTable = .{
    .crashHandler = fwd_crashHandler,
    .async = fwd_async,
    .concurrent = fwd_concurrent,
    .await = fwd_await,
    .cancel = fwd_cancel,
    .groupAsync = fwd_groupAsync,
    .groupConcurrent = fwd_groupConcurrent,
    .groupAwait = fwd_groupAwait,
    .groupCancel = fwd_groupCancel,
    .recancel = fwd_recancel,
    .swapCancelProtection = fwd_swapCancelProtection,
    .checkCancel = fwd_checkCancel,
    .futexWait = fwd_futexWait,
    .futexWaitUncancelable = fwd_futexWaitUncancelable,
    .futexWake = fwd_futexWake,
    .operate = timedOperate,
    .batchAwaitAsync = fwd_batchAwaitAsync,
    .batchAwaitConcurrent = fwd_batchAwaitConcurrent,
    .batchCancel = fwd_batchCancel,
    .dirCreateDir = fwd_dirCreateDir,
    .dirCreateDirPath = fwd_dirCreateDirPath,
    .dirCreateDirPathOpen = fwd_dirCreateDirPathOpen,
    .dirOpenDir = fwd_dirOpenDir,
    .dirStat = fwd_dirStat,
    .dirStatFile = fwd_dirStatFile,
    .dirAccess = fwd_dirAccess,
    .dirCreateFile = fwd_dirCreateFile,
    .dirCreateFileAtomic = fwd_dirCreateFileAtomic,
    .dirOpenFile = fwd_dirOpenFile,
    .dirClose = fwd_dirClose,
    .dirRead = fwd_dirRead,
    .dirRealPath = fwd_dirRealPath,
    .dirRealPathFile = fwd_dirRealPathFile,
    .dirDeleteFile = fwd_dirDeleteFile,
    .dirDeleteDir = fwd_dirDeleteDir,
    .dirRename = fwd_dirRename,
    .dirRenamePreserve = fwd_dirRenamePreserve,
    .dirSymLink = fwd_dirSymLink,
    .dirReadLink = fwd_dirReadLink,
    .dirSetOwner = fwd_dirSetOwner,
    .dirSetFileOwner = fwd_dirSetFileOwner,
    .dirSetPermissions = fwd_dirSetPermissions,
    .dirSetFilePermissions = fwd_dirSetFilePermissions,
    .dirSetTimestamps = fwd_dirSetTimestamps,
    .dirHardLink = fwd_dirHardLink,
    .fileStat = fwd_fileStat,
    .fileLength = fwd_fileLength,
    .fileClose = fwd_fileClose,
    .fileWritePositional = fwd_fileWritePositional,
    .fileWriteFileStreaming = fwd_fileWriteFileStreaming,
    .fileWriteFilePositional = fwd_fileWriteFilePositional,
    .fileReadPositional = fwd_fileReadPositional,
    .fileSeekBy = fwd_fileSeekBy,
    .fileSeekTo = fwd_fileSeekTo,
    .fileSync = fwd_fileSync,
    .fileIsTty = fwd_fileIsTty,
    .fileEnableAnsiEscapeCodes = fwd_fileEnableAnsiEscapeCodes,
    .fileSupportsAnsiEscapeCodes = fwd_fileSupportsAnsiEscapeCodes,
    .fileSetLength = fwd_fileSetLength,
    .fileSetOwner = fwd_fileSetOwner,
    .fileSetPermissions = fwd_fileSetPermissions,
    .fileSetTimestamps = fwd_fileSetTimestamps,
    .fileLock = fwd_fileLock,
    .fileTryLock = fwd_fileTryLock,
    .fileUnlock = fwd_fileUnlock,
    .fileDowngradeLock = fwd_fileDowngradeLock,
    .fileRealPath = fwd_fileRealPath,
    .fileHardLink = fwd_fileHardLink,
    .fileMemoryMapCreate = fwd_fileMemoryMapCreate,
    .fileMemoryMapDestroy = fwd_fileMemoryMapDestroy,
    .fileMemoryMapSetLength = fwd_fileMemoryMapSetLength,
    .fileMemoryMapRead = fwd_fileMemoryMapRead,
    .fileMemoryMapWrite = fwd_fileMemoryMapWrite,
    .processExecutableOpen = fwd_processExecutableOpen,
    .processExecutablePath = fwd_processExecutablePath,
    .lockStderr = fwd_lockStderr,
    .tryLockStderr = fwd_tryLockStderr,
    .unlockStderr = fwd_unlockStderr,
    .processCurrentPath = fwd_processCurrentPath,
    .processSetCurrentDir = fwd_processSetCurrentDir,
    .processSetCurrentPath = fwd_processSetCurrentPath,
    .processReplace = fwd_processReplace,
    .processSpawn = fwd_processSpawn,
    .childWait = fwd_childWait,
    .childKill = fwd_childKill,
    .progressParentFile = fwd_progressParentFile,
    .inheritParentDir = fwd_inheritParentDir,
    .inheritParentFile = fwd_inheritParentFile,
    .now = fwd_now,
    .clockResolution = fwd_clockResolution,
    .sleep = fwd_sleep,
    .random = fwd_random,
    .randomSecure = fwd_randomSecure,
    .netListenIp = fwd_netListenIp,
    .netAccept = fwd_netAccept,
    .netBindIp = fwd_netBindIp,
    .netConnectIp = timedConnect,
    .netListenUnix = fwd_netListenUnix,
    .netConnectUnix = fwd_netConnectUnix,
    .netSocketCreatePair = fwd_netSocketCreatePair,
    .netWriteFile = fwd_netWriteFile,
    .netClose = fwd_netClose,
    .netShutdown = fwd_netShutdown,
    .netInterfaceNameResolve = fwd_netInterfaceNameResolve,
    .netInterfaceName = fwd_netInterfaceName,
    .netLookup = fwd_netLookup,
};

test "TimeoutIo forwards clock reads to the inner implementation" {
    var wrapper = TimeoutIo.init(std.testing.io);
    const wrapped = wrapper.io();
    const inner_now = Io.Clock.awake.now(std.testing.io);
    const wrapped_now = Io.Clock.awake.now(wrapped);
    try std.testing.expect(wrapped_now.nanoseconds >= inner_now.nanoseconds);
}

test "armed deadline expires immediately when duration is zero" {
    var wrapper = TimeoutIo.init(std.testing.io);
    wrapper.armDeadline(.zero);
    const timeout = wrapper.currentTimeout();
    try std.testing.expect(wrapper.timed_out);
    switch (timeout) {
        .duration => |duration| try std.testing.expectEqual(@as(i96, 0), duration.raw.nanoseconds),
        else => return error.TestUnexpectedTimeoutKind,
    }
}

test "idle timeout refreshes the deadline after progress" {
    var wrapper = TimeoutIo.init(std.testing.io);
    wrapper.armIdle(ClockNs.durationMs(5_000));
    const first = wrapper.deadline.?;
    wrapper.noteProgress();
    const second = wrapper.deadline.?;
    try std.testing.expect(second.raw.nanoseconds >= first.raw.nanoseconds);
}
