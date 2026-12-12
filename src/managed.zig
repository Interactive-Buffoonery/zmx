const std = @import("std");
const cross = @import("cross");
const posix = @import("posix.zig");

pub const key_len = 32;
pub const watch_version = 2;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const WatchVerifier = struct {
    digest: [Sha256.digest_length]u8,

    pub fn load(path: []const u8) error{InvalidWatchKeyFile}!WatchVerifier {
        if (!std.fs.path.isAbsolute(path)) return error.InvalidWatchKeyFile;
        const fd = posix.open(path, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch
            return error.InvalidWatchKeyFile;
        defer posix.close(fd);

        var st: cross.struct_stat = undefined;
        if (cross.fstat(fd, &st) != 0 or st.st_uid != posix.getuid() or
            (st.st_mode & cross.S_IFMT) != cross.S_IFREG or (st.st_mode & 0o7777) != 0o600 or
            st.st_size != key_len) return error.InvalidWatchKeyFile;

        var bytes: [key_len + 1]u8 = undefined;
        defer std.crypto.secureZero(u8, &bytes);
        var len: usize = 0;
        while (len < bytes.len) {
            const n = posix.read(fd, bytes[len..]) catch return error.InvalidWatchKeyFile;
            if (n == 0) break;
            len += n;
        }
        if (len != key_len) return error.InvalidWatchKeyFile;

        var verifier: WatchVerifier = undefined;
        Sha256.hash(bytes[0..key_len], &verifier.digest, .{});
        return verifier;
    }

    pub fn matches(self: WatchVerifier, key: *const [key_len]u8) bool {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(key, &digest, .{});
        return std.crypto.timing_safe.eql(@TypeOf(digest), self.digest, digest);
    }
};
