const std = @import("std");
const box = @import("box.zig");
const media = @import("media");

const Io = std.Io;
const Mp4Reader = @This();
const AllocError = std.mem.Allocator.Error;
const SeekableReader = media.io.SeekableReader;

pub const Error = error{
    InvalidFile,
    UnsupportedFile,
    SeekFailed,
} || box.ReadError;

pub const FrameError = error{SeekFailed} || Io.Reader.Error || AllocError;

pub const StreamIterator = struct {
    traks: []box.Trak,

    pub fn init(moov: *const box.Moov) StreamIterator {
        return StreamIterator{ .traks = moov.traks.items };
    }

    pub fn next(self: *StreamIterator) ?media.Stream {
        if (self.traks.len == 0) {
            return null;
        }

        const trak = &self.traks[0];
        self.traks = self.traks[1..];
        return trakToStream(trak);
    }

    fn trakToStream(trak: *const box.Trak) media.Stream {
        const sample_entry = trak.mdia.minf.stbl.stsd.entries.items[0];

        const stream = media.Stream{
            .id = trak.tkhd.track_id,
            .time_base = .{ .num = 1, .den = trak.timescale() },
            .codec = trak.codec(),
            .duration = trak.mdia.mdhd.duration,
            .nb_frames = trak.sampleCount(),
            .config = switch (trak.mediaType()) {
                .video => .{
                    .video = media.VideoConfig{
                        .width = trak.width(),
                        .height = trak.height(),
                    },
                },
                .audio => .{
                    .audio = media.AudioConfig{
                        .channels = sample_entry.audio.channelcount,
                        .sample_rate = sample_entry.audio.samplerate,
                    },
                },
                else => .unknown,
            },
            .extra_data = blk: {
                const config: []u8 = switch (trak.mediaType()) {
                    .video => sample_entry.video.codec_config,
                    .audio => sample_entry.audio.codec_config,
                    else => &.{},
                };

                break :blk config;
            },
        };

        return stream;
    }
};

pub const FrameIterator = struct {
    streams: []Stream,
    reader: *SeekableReader,
    min_stream: ?*Stream = null,

    const Stream = struct {
        iterator: box.SampleIterator,
        timescale: u32,
        id: u32,

        fn sampleOffset(self: *Stream) u64 {
            if (self.iterator.peek()) |*sample| {
                return sample.offset;
            }

            return std.math.maxInt(u64);
        }

        fn sampleDts(self: *Stream) u64 {
            if (self.iterator.peek()) |*sample| {
                return sample.dts;
            }

            return std.math.maxInt(u64);
        }
    };

    pub fn init(allocator: std.mem.Allocator, seek_reader: *SeekableReader, moov: *const box.Moov) AllocError!FrameIterator {
        const streams = try allocator.alloc(Stream, moov.traks.items.len);
        for (moov.traks.items, streams) |*trak, *stream| {
            stream.* = .{
                .iterator = trak.sampleIterator(),
                .timescale = trak.timescale(),
                .id = trak.tkhd.track_id,
            };
        }

        var frame_iterator = FrameIterator{ .streams = streams, .reader = seek_reader };
        frame_iterator.min_stream = frame_iterator.getMinStream();
        return frame_iterator;
    }

    pub fn deinit(self: *FrameIterator, allocator: std.mem.Allocator) void {
        allocator.free(self.streams);
    }

    pub fn nextAlloc(self: *FrameIterator, media_allocator: std.mem.Allocator) FrameError!?media.Packet {
        const stream = self.min_stream orelse return null;
        const sample = stream.iterator.next().?;
        const packet = try readSampleAlloc(self.reader, media_allocator, &sample, stream.id);
        self.min_stream = self.getMinStream();
        return packet;
    }

    pub fn peekAlloc(self: *FrameIterator, media_allocator: std.mem.Allocator) FrameError!?media.Packet {
        const stream = self.min_stream orelse return null;
        const sample = stream.iterator.peek().?;
        return try readSampleAlloc(self.reader, media_allocator, &sample, stream.id);
    }

    pub fn skip(self: *FrameIterator) void {
        if (self.min_stream) |stream| {
            stream.iterator.skip(1);
            self.min_stream = self.getMinStream();
        }
    }

    fn getMinStream(self: *FrameIterator) ?*Stream {
        var min_idx: usize = 0;
        var min_dts = self.streams[0].sampleDts();

        for (self.streams[1..], 1..) |*stream, idx| {
            const stream_dts = stream.sampleDts();
            if (stream_dts < min_dts) {
                min_idx = idx;
                min_dts = stream_dts;
            }
        }

        return if (min_dts != std.math.maxInt(u64)) &self.streams[min_idx] else null;
    }
};

reader: *media.io.SeekableReader,
moov: box.Moov,

/// Creates a new mp4 reader and parses the movie metadata.
///
/// `seek_reader` must be positioned at the start of the file and is borrowed: it must outlive the
/// reader and its frame iterators, which all move its position. Its buffer must be able to hold the
/// largest codec configuration in the file.
///
/// On `error.ReadFailed` or `error.SeekFailed`, the cause is available in the underlying reader.
pub fn init(allocator: std.mem.Allocator, seek_reader: *SeekableReader) Error!Mp4Reader {
    var reader = Mp4Reader{ .reader = seek_reader, .moov = .empty };
    errdefer reader.deinit(allocator);
    try reader.readMoov(allocator);
    return reader;
}

pub fn deinit(self: *Mp4Reader, allocator: std.mem.Allocator) void {
    self.moov.deinit(allocator);
}

/// Gets an interator over all the streams in the file.
///
/// The stream data owned by the reader and should not be freeed or used after the reader is deinitialized.
pub fn streamIterator(self: *const Mp4Reader) StreamIterator {
    return .init(&self.moov);
}

/// Read a single frame from the specified stream and frame index. Returns null if the stream or frame is not found.
///
/// This is a slow operation that seeks to the frame's offset and reads it. For better performance, use `frameIterator` to read frames sequentially.
pub fn readFrameAlloc(mp4_reader: *Mp4Reader, media_allocator: std.mem.Allocator, stream_id: u32, frame_idx: usize) FrameError!?media.Packet {
    var maybe_trak: ?*const box.Trak = null;
    for (mp4_reader.moov.traks.items) |*in_trak| if (in_trak.tkhd.track_id == stream_id) {
        maybe_trak = in_trak;
        break;
    };

    if (maybe_trak) |trak| {
        var iterator = trak.sampleIterator();
        iterator.skip(@intCast(frame_idx));

        if (iterator.next()) |*sample| {
            return try readSampleAlloc(mp4_reader.reader, media_allocator, sample, stream_id);
        }
    }

    return null;
}

/// Creates an iterator that reads frames sequentially from all streams. Frames are sorted in decoding order (based on DTS).
///
/// The iterator reads through the same `SeekableReader` as the mp4 reader. It seeks before each frame,
/// so it can be interleaved with `readFrame` and other iterators.
pub fn frameIterator(mp4_reader: *Mp4Reader, allocator: std.mem.Allocator) std.mem.Allocator.Error!FrameIterator {
    return .init(allocator, mp4_reader.reader, &mp4_reader.moov);
}

fn readMoov(self: *Mp4Reader, allocator: std.mem.Allocator) !void {
    var moov_found: bool = false;
    const reader = self.reader.reader;

    while (true) {
        const header = try box.Header.parse(reader);
        switch (header.type) {
            .moov => {
                self.moov = try box.Moov.parse(allocator, header, reader);
                moov_found = true;
                break;
            },
            else => try self.reader.seekBy(@intCast(header.payloadSize())),
        }
    }

    if (!moov_found) return error.InvalidFile;
    if (self.moov.mvex != null) return error.UnsupportedFile;
}

fn readSampleAlloc(
    seek_reader: *SeekableReader,
    media_allocator: std.mem.Allocator,
    sample: *const box.SampleMetadata,
    stream_id: u32,
) FrameError!media.Packet {
    var packet = try media.Packet.alloc(media_allocator, sample.size);
    errdefer packet.deinit(media_allocator);

    try seek_reader.seekTo(sample.offset);
    try seek_reader.reader.readSliceAll(packet.mutableData().?);

    packet.dts = @intCast(sample.dts);
    packet.pts = @intCast(sample.pts);
    packet.duration = sample.duration;
    packet.flags.keyframe = sample.is_sync;
    packet.stream_id = stream_id;

    return packet;
}

const testing = std.testing;

fn openFixture(allocator: std.mem.Allocator, io: Io, name: []const u8) ![:0]u8 {
    return try Io.Dir.cwd().realPathFileAlloc(io, name, allocator);
}

const FileReader = struct {
    reader: Io.File.Reader,
    seek_reader: media.io.SeekableReader,
    mp4_reader: Mp4Reader,

    fn init(file_reader: *FileReader, io: Io, allocator: std.mem.Allocator, path: []const u8, buffer: []u8) !void {
        var file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
        errdefer file.close(io);
        file_reader.reader = file.reader(io, buffer);
        file_reader.seek_reader = media.io.SeekableReader.fromFile(&file_reader.reader);
        file_reader.mp4_reader = try .init(allocator, &file_reader.seek_reader);
    }

    fn deinit(file_reader: *FileReader, io: Io, allocator: std.mem.Allocator) void {
        file_reader.mp4_reader.deinit(allocator);
        file_reader.reader.file.close(io);
    }
};

test "Mp4Reader: init parses moov and deinit releases memory" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer: [1024]u8 = undefined;
    var file_reader: FileReader = undefined;
    try file_reader.init(io, allocator, "fixtures/sample.mp4", &buffer);
    defer file_reader.deinit(io, allocator);

    try testing.expectEqual(1000, file_reader.mp4_reader.moov.mvhd.timescale);
    try testing.expectEqual(2, file_reader.mp4_reader.moov.traks.items.len);
}

test "Mp4Reader: init skips a box with a 64-bit size before moov" {
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const sample = try Io.Dir.cwd().readFileAlloc(io, "fixtures/sample.mp4", allocator, .unlimited);
    defer allocator.free(sample);

    const file = try tmp_dir.dir.createFile(io, "large.mp4", .{ .read = true });
    defer file.close(io);

    const ftyp_size = 32;
    var file_writer = file.writer(io, &.{});
    const writer = &file_writer.interface;
    try writer.writeAll(sample[0..ftyp_size]);
    try (box.Header{ .type = .mdat, .size = 32, .uuid = null, .large_size = true }).write(writer);
    try writer.splatByteAll(0, 16);
    try writer.writeAll(sample[ftyp_size..]);
    try writer.flush();

    var buffer: [1024]u8 = undefined;
    var file_reader = file.reader(io, &buffer);
    var seek_reader = SeekableReader.fromFile(&file_reader);

    var mp4_reader = try Mp4Reader.init(allocator, &seek_reader);
    defer mp4_reader.deinit(allocator);

    try testing.expectEqual(2, mp4_reader.moov.traks.items.len);
}

test "Mp4Reader: streamIterator yields video then audio then null" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer: [1024]u8 = undefined;
    var file_reader: FileReader = undefined;
    try file_reader.init(io, allocator, "fixtures/sample.mp4", &buffer);
    defer file_reader.deinit(io, allocator);

    var it = file_reader.mp4_reader.streamIterator();

    const video = it.next().?;
    try testing.expectEqual(media.MediaType.video, video.mediaType());
    try testing.expectEqual(1, video.id);
    try testing.expectEqual(media.Codec.h264, video.codec);
    try testing.expectEqual(1, video.time_base.num);
    try testing.expectEqual(10_240, video.time_base.den);
    try testing.expectEqual(160, video.config.video.width);
    try testing.expectEqual(120, video.config.video.height);

    const audio = it.next().?;
    try testing.expectEqual(media.MediaType.audio, audio.mediaType());
    try testing.expectEqual(2, audio.id);
    try testing.expectEqual(media.Codec.aac, audio.codec);
    try testing.expectEqual(22_050, audio.time_base.den);
    try testing.expectEqual(22_050, audio.config.audio.sample_rate);
    try testing.expect(audio.config.audio.channels >= 1);

    try testing.expect(it.next() == null);
}

test "Mp4Reader: readFrame returns first video keyframe" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer: [1024]u8 = undefined;
    var file_reader: FileReader = undefined;
    try file_reader.init(io, allocator, "fixtures/sample.mp4", &buffer);
    defer file_reader.deinit(io, allocator);

    var packet = (try file_reader.mp4_reader.readFrameAlloc(allocator, 1, 0)).?;
    defer packet.deinit(allocator);

    try testing.expectEqual(4454, packet.data.len);
    try testing.expectEqual(0, packet.dts);
    try testing.expectEqual(0, packet.pts);
    try testing.expectEqual(1024, packet.duration.?);
    try testing.expect(packet.flags.keyframe);
    try testing.expect(packet.ownsData());
}

test "Mp4Reader: readFrame reads middle video frame at correct offset" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer: [1024]u8 = undefined;
    var file_reader: FileReader = undefined;
    try file_reader.init(io, allocator, "fixtures/sample.mp4", &buffer);
    defer file_reader.deinit(io, allocator);

    var packet = (try file_reader.mp4_reader.readFrameAlloc(allocator, 1, 1)).?;
    defer packet.deinit(allocator);

    try testing.expectEqual(400, packet.data.len);
    try testing.expectEqual(1024, packet.dts);
    try testing.expect(!packet.flags.keyframe);
}

test "Mp4Reader: readFrame reads first audio frame" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer: [1024]u8 = undefined;
    var file_reader: FileReader = undefined;
    try file_reader.init(io, allocator, "fixtures/sample.mp4", &buffer);
    defer file_reader.deinit(io, allocator);

    var packet = (try file_reader.mp4_reader.readFrameAlloc(allocator, 2, 0)).?;
    defer packet.deinit(allocator);

    try testing.expectEqual(192, packet.data.len);
    try testing.expectEqual(0, packet.dts);
}

test "Mp4Reader: readFrame returns null for unknown stream id" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer: [1024]u8 = undefined;
    var file_reader: FileReader = undefined;
    try file_reader.init(io, allocator, "fixtures/sample.mp4", &buffer);
    defer file_reader.deinit(io, allocator);

    try testing.expectEqual(null, try file_reader.mp4_reader.readFrameAlloc(allocator, 999, 0));
}

test "Mp4Reader: readFrame returns null for out-of-range frame index" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer: [1024]u8 = undefined;
    var file_reader: FileReader = undefined;
    try file_reader.init(io, allocator, "fixtures/sample.mp4", &buffer);
    defer file_reader.deinit(io, allocator);

    try testing.expectEqual(null, try file_reader.mp4_reader.readFrameAlloc(allocator, 1, 999));
}

test "Mp4Reader: frameIterator yields all frames across streams" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer: [1024]u8 = undefined;
    var file_reader: FileReader = undefined;
    try file_reader.init(io, allocator, "fixtures/sample.mp4", &buffer);
    defer file_reader.deinit(io, allocator);

    var it = try file_reader.mp4_reader.frameIterator(allocator);
    defer it.deinit(allocator);

    var video_count: usize = 0;
    var audio_count: usize = 0;
    var keyframes: usize = 0;
    var first_packet_size: usize = 0;
    var first_seen = false;

    while (try it.nextAlloc(allocator)) |p| {
        var packet = p;
        defer packet.deinit(allocator);

        if (!first_seen) {
            first_packet_size = packet.data.len;
            first_seen = true;
        }
        if (packet.flags.keyframe) keyframes += 1;
        if (packet.data.len >= 300) video_count += 1 else audio_count += 1;
    }

    try testing.expectEqual(5, video_count);
    try testing.expectEqual(12, audio_count);
    try testing.expectEqual(4454, first_packet_size);
    try testing.expect(keyframes >= 1);
}

test "Mp4Reader: frameIterator exhausted returns null" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer: [1024]u8 = undefined;
    var file_reader: FileReader = undefined;
    try file_reader.init(io, allocator, "fixtures/sample.mp4", &buffer);
    defer file_reader.deinit(io, allocator);

    var it = try file_reader.mp4_reader.frameIterator(allocator);
    defer it.deinit(allocator);

    var drained: usize = 0;
    while (try it.nextAlloc(allocator)) |p| {
        var packet = p;
        defer packet.deinit(allocator);
        drained += 1;
    }

    try testing.expectEqual(17, drained);
    try testing.expectEqual(null, try it.nextAlloc(allocator));
    try testing.expectEqual(null, try it.nextAlloc(allocator));
}

test "Mp4Reader: frameIterator peek and interleaved readFrame do not disturb iteration" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer: [1024]u8 = undefined;
    var file_reader: FileReader = undefined;
    try file_reader.init(io, allocator, "fixtures/sample.mp4", &buffer);
    defer file_reader.deinit(io, allocator);

    var it = try file_reader.mp4_reader.frameIterator(allocator);
    defer it.deinit(allocator);

    var count: usize = 0;
    while (try it.peekAlloc(allocator)) |p| : (count += 1) {
        var peeked = p;
        defer peeked.deinit(allocator);

        var other = (try file_reader.mp4_reader.readFrameAlloc(allocator, 1, 4)).?;
        defer other.deinit(allocator);

        var packet = (try it.nextAlloc(allocator)).?;
        defer packet.deinit(allocator);

        try testing.expectEqual(peeked.stream_id, packet.stream_id);
        try testing.expectEqual(peeked.dts, packet.dts);
        try testing.expectEqualSlices(u8, peeked.data, packet.data);
    }

    try testing.expectEqual(17, count);
}
