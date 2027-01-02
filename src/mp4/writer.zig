const std = @import("std");
const box = @import("box.zig");
const media = @import("media");

const Mp4Writer = @This();
const Io = std.Io;
const Allocator = std.mem.Allocator;
const SeekableWriter = media.io.SeekableWriter;

const default_timescale = 1000;
const default_chunk_size = 4 * 1024 * 1024;

// Default Ftyp box
var compatible_brands = [_][4]u8{ "isom".*, "mp42".* };
var ftyp: box.Ftyp = .{
    .major_brand = "isom".*,
    .minor_version = 0,
    .compatible_brands = .fromOwnedSlice(&compatible_brands),
};

pub const Error = error{
    UnsupportedMediaType,
    /// The stream with the given id was not found
    StreamNotFound,
    /// The packet timestamp is invalid (e.g. DTS < previous DTS)
    InvalidPacketTimestamp,
    /// The stream time base is invalid.
    ///
    /// Either the numerator or denominator is zero, or the numerator/denominator is too large to fit in a u32.
    InvalidTimeBase,
} || Allocator.Error || Io.Writer.Error;

allocator: Allocator,
writer: *SeekableWriter,
moov: box.Moov,
streams: std.ArrayList(Stream),
last_packet_stream_id: u32,
large_size_mdat: bool,

pub const InitConfig = struct {};

const Stream = struct {
    prev_dts: i64,
    prev_duration: u32,
    /// MP4 files only support timebases with a numerator of 1, so we store the numerator here to
    /// convert timestamps to the MP4 timescale.
    timebase_num: u32,
    current_stsc: struct {
        samples_per_chunk: u32,
        chunk_offset: u64,
    },

    fn init(timebase_num: u32) Stream {
        return Stream{
            .prev_dts = 0,
            .prev_duration = 0,
            .timebase_num = timebase_num,
            .current_stsc = .{ .samples_per_chunk = 0, .chunk_offset = 0 },
        };
    }

    fn addSampleToTrak(
        stream: *Stream,
        allocator: Allocator,
        trak: *box.Trak,
        packet: *const media.Packet,
        pos: u64,
        last_packet_stream_id: u32,
    ) !void {
        const dts = std.math.mul(i64, packet.dts, stream.timebase_num) catch return error.InvalidPacketTimestamp;
        const pts = std.math.mul(i64, packet.pts, stream.timebase_num) catch return error.InvalidPacketTimestamp;
        const offset = std.math.sub(i64, pts, dts) catch return error.InvalidPacketTimestamp;
        _ = std.math.cast(i32, offset) orelse return error.InvalidPacketTimestamp;

        var duration = std.math.cast(u32, packet.duration *| stream.timebase_num) orelse 0;

        var stbl = &trak.mdia.minf.stbl;
        // We reserve 2 to account for the flush at the end of the stream, which adds a sample and a chunk.
        try stbl.ensureUnusedCapacity(allocator, 2);

        if (stbl.stsz.sample_count != 0) {
            if (dts < stream.prev_dts) return error.InvalidPacketTimestamp;
            const delta = std.math.cast(u32, dts -| stream.prev_dts) orelse return error.InvalidPacketTimestamp;
            stbl.stts.addDeltaAssumeCapacity(delta);
            trak.mdia.mdhd.duration += delta;
            if (duration == 0) duration = delta;
        }

        stbl.addSampleAssumeCapacity(.{
            .dts = @bitCast(dts),
            .pts = @bitCast(pts),
            .size = @intCast(packet.data.len),
            .is_sync = packet.flags.keyframe,
            .duration = 0,
            .offset = 0,
        });

        if (stream.current_stsc.samples_per_chunk == 0) {
            stream.current_stsc.samples_per_chunk = 1;
            stream.current_stsc.chunk_offset = pos;
        } else {
            const chunk_size = pos - stream.current_stsc.chunk_offset;
            if (packet.stream_id == last_packet_stream_id and chunk_size < default_chunk_size) {
                stream.current_stsc.samples_per_chunk += 1;
            } else {
                stbl.addChunkAssumeCapacity(stream.current_stsc.samples_per_chunk, stream.current_stsc.chunk_offset);
                stream.current_stsc = .{ .chunk_offset = pos, .samples_per_chunk = 1 };
            }
        }

        stream.prev_dts = dts;
        stream.prev_duration = duration;
    }

    fn flush(stream: *Stream, trak: *box.Trak) void {
        var stbl = &trak.mdia.minf.stbl;
        if (stbl.stsz.sample_count != 0) {
            stbl.stts.addDeltaAssumeCapacity(stream.prev_duration);
            stbl.addChunkAssumeCapacity(stream.current_stsc.samples_per_chunk, stream.current_stsc.chunk_offset);
            trak.mdia.mdhd.duration += stream.prev_duration;
        }
    }
};

/// Initializes an mp4 writer that writes to seekable `writer`.
pub fn init(allocator: Allocator, writer: *SeekableWriter, _: InitConfig) Mp4Writer {
    return .{
        .allocator = allocator,
        .writer = writer,
        .moov = .{ .mvhd = .{ .timescale = default_timescale }, .traks = .empty },
        .streams = .empty,
        .last_packet_stream_id = 0,
        .large_size_mdat = false,
    };
}

pub fn deinit(mp4_writer: *Mp4Writer) void {
    mp4_writer.moov.deinit(mp4_writer.allocator);
    mp4_writer.streams.deinit(mp4_writer.allocator);
}

/// Writes the mp4 header
pub fn writeHeader(mp4_writer: *Mp4Writer) Io.Writer.Error!void {
    try ftyp.write(mp4_writer.writer.writer);
    // Write a `free` box that can be replaced by large size `mdat` box later.
    try box.Header.new(.free, 8).write(mp4_writer.writer.writer);
    try box.Header.new(.mdat, 0).write(mp4_writer.writer.writer);
}

/// Adds a new stream to the file.
pub fn addStream(mp4_writer: *Mp4Writer, stream: *const media.Stream) Error!void {
    if (stream.time_base.num == 0 or stream.time_base.den == 0) return error.InvalidTimeBase;
    const timebase_num = std.math.cast(u32, stream.time_base.num) orelse return error.InvalidTimeBase;
    _ = std.math.cast(u32, stream.time_base.den) orelse return error.InvalidTimeBase;

    try mp4_writer.moov.traks.ensureUnusedCapacity(mp4_writer.allocator, 1);
    try mp4_writer.streams.ensureUnusedCapacity(mp4_writer.allocator, 1);
    var trak = try mp4_writer.streamToTrak(stream);
    trak.tkhd.track_id = stream.id;
    mp4_writer.moov.traks.appendAssumeCapacity(trak);
    mp4_writer.streams.appendAssumeCapacity(.init(timebase_num));
    mp4_writer.moov.mvhd.next_track_id += 1;
}

/// Writes a frame to the file.
///
/// The frame is written immediately to the file. Interleaving should be
/// implemented by the user.
///
/// The `packet` must have a valid `stream_id` that was previously added with `addStream`.
///
/// The `duration` of packets are calculated from `dts`, so it is not necessary to set it.
/// The packet duration is only used for the last packet of a stream if available.
///
/// `dts` must be monotonic for each stream.
pub fn writeFrame(mp4_writer: *Mp4Writer, packet: media.Packet) Error!void {
    for (mp4_writer.moov.traks.items, 0..) |*trak, idx| if (trak.tkhd.track_id == packet.stream_id) {
        const pos = mp4_writer.writer.getPos();
        if (!mp4_writer.large_size_mdat and pos + packet.data.len >= std.math.maxInt(u32)) {
            try migrateToCo64(mp4_writer.allocator, &mp4_writer.moov);
            mp4_writer.large_size_mdat = true;
        }

        try mp4_writer.streams.items[idx].addSampleToTrak(
            mp4_writer.allocator,
            trak,
            &packet,
            pos,
            mp4_writer.last_packet_stream_id,
        );
        try mp4_writer.writer.writer.writeAll(packet.data);
        mp4_writer.last_packet_stream_id = packet.stream_id;
        return;
    };

    return error.StreamNotFound;
}

/// Writes the trailer (mp4 metadata).
///
/// After calling this function, there must be no other call to this
/// module except for `deinit`.
pub fn writeTrailer(mp4_writer: *Mp4Writer) !void {
    const curr_pos = mp4_writer.writer.getPos();

    for (mp4_writer.moov.traks.items, 0..) |*trak, idx| {
        mp4_writer.streams.items[idx].flush(trak);
    }

    // Write moov
    var moov = &mp4_writer.moov;
    for (moov.traks.items, 1..) |*trak, idx| {
        trak.tkhd.track_id = @intCast(idx);
        trak.tkhd.duration = trak.mdia.mdhd.duration * moov.mvhd.timescale / trak.timescale();
        if (moov.mvhd.duration < trak.tkhd.duration) {
            moov.mvhd.duration = trak.tkhd.duration;
        }

        // Delete stss and ctts if empty
        if (trak.mediaType() == .video) {
            var stbl = &trak.mdia.minf.stbl;
            if (stbl.stss.?.samples.items.len == 0) {
                stbl.stss.?.deinit(mp4_writer.allocator);
                stbl.stss = null;
            }

            if (stbl.ctts.?.isEmpty()) {
                stbl.ctts.?.deinit(mp4_writer.allocator);
                stbl.ctts = null;
            }
        }
    }
    try moov.write(mp4_writer.writer.writer);

    if (mp4_writer.large_size_mdat) {
        const mdat_size = curr_pos -| ftyp.size();
        try mp4_writer.writer.seekTo(ftyp.size());
        try box.Header.new(.mdat, mdat_size).write(mp4_writer.writer.writer);
    } else {
        const mdat_size = curr_pos -| ftyp.size() -| box.Header.box_header_size;
        try mp4_writer.writer.seekTo(ftyp.size() + box.Header.box_header_size);
        try mp4_writer.writer.writer.writeInt(u32, @intCast(mdat_size), .big);
    }
    try mp4_writer.writer.flush();
}

fn streamToTrak(mp4_writer: *Mp4Writer, stream: *const media.Stream) Error!box.Trak {
    const media_type = stream.mediaType();
    switch (stream.codec) {
        .aac, .h264, .h265 => {},
        else => return error.UnsupportedMediaType,
    }

    const sample_entry: box.SampleEntry = switch (media_type) {
        .video => .{
            .video = .{
                .data_reference_index = 1,
                .codec = stream.codec,
                .width = @intCast(stream.config.video.width),
                .height = @intCast(stream.config.video.height),
                .codec_config = stream.extra_data,
            },
        },
        .audio => .{
            .audio = .{
                .data_reference_index = 1,
                .codec = stream.codec,
                .samplerate = stream.config.audio.sample_rate,
                .channelcount = stream.config.audio.channels,
                .codec_config = stream.extra_data,
            },
        },
        else => return error.UnsupportedMediaType,
    };

    const hdlr_type: u32 = switch (media_type) {
        .video => 0x76696465, // "vide"
        .audio => 0x736F756E, // "soun"
        else => unreachable,
    };

    var dinf = try box.Dinf.init(mp4_writer.allocator);
    errdefer dinf.deinit(mp4_writer.allocator);

    var stbl = box.Stbl.empty;
    switch (media_type) {
        .audio => {
            stbl.ctts = null;
            stbl.stss = null;
        },
        else => {},
    }

    if (mp4_writer.large_size_mdat) {
        stbl.co64 = .{ .entries = .empty };
        stbl.stco = null;
    }

    try stbl.addSampleEntry(mp4_writer.allocator, sample_entry);
    errdefer stbl.deinit(mp4_writer.allocator);

    return .{
        .tkhd = .{
            .track_id = mp4_writer.moov.mvhd.next_track_id,
            .volume = if (media_type == .audio) 0x0100 else 0,
            .width = if (media_type == .video) sample_entry.video.width else 0,
            .height = if (media_type == .video) sample_entry.video.height else 0,
        },
        .mdia = .{
            .mdhd = .default(@intCast(stream.time_base.den)),
            .hdlr = .{
                .handler_type = hdlr_type,
                .name = &.{},
            },
            .minf = .{
                .dinf = dinf,
                .stbl = stbl,
                .handler = switch (media_type) {
                    .video => .{ .video = .{} },
                    .audio => .{ .audio = .{} },
                    else => unreachable,
                },
            },
        },
    };
}

fn migrateToCo64(allocator: std.mem.Allocator, moov: *box.Moov) !void {
    for (moov.traks.items) |*trak| {
        const stbl = &trak.mdia.minf.stbl;
        if (stbl.co64 != null) continue;
        // +1 for flush in case this is the last packet.
        stbl.co64 = .{ .entries = try .initCapacity(allocator, stbl.stco.?.entries.items.len + 1) };
    }

    for (moov.traks.items) |*trak| {
        const stbl = &trak.mdia.minf.stbl;
        if (stbl.stco == null) continue;
        for (stbl.stco.?.entries.items) |entry| stbl.co64.?.entries.appendAssumeCapacity(entry);
        stbl.stco.?.deinit(allocator);
        stbl.stco = null;
    }
}

const testing = std.testing;
const Mp4Reader = @import("reader.zig");

fn addStreams(allocator: Allocator) !void {
    // Adding streams doesn't write anything.
    var seek_writer: SeekableWriter = undefined;
    var mp4_writer = Mp4Writer.init(allocator, &seek_writer, .{});
    defer mp4_writer.deinit();

    const streams = [_]media.Stream{
        .{
            .codec = .h264,
            .id = 3,
            .time_base = .ofDen(90000),
            .config = .{ .video = .{ .width = 16, .height = 16 } },
        },
        .{
            .codec = .aac,
            .id = 4,
            .time_base = .ofDen(44100),
            .config = .{ .audio = .{ .channels = 2, .sample_rate = 44100 } },
        },
    };

    for (&streams, 0..) |*stream, idx| {
        mp4_writer.addStream(stream) catch |err| {
            try testing.expectEqual(idx, mp4_writer.moov.traks.items.len);
            try testing.expectEqual(idx + 1, mp4_writer.moov.mvhd.next_track_id);
            return err;
        };
    }
}

test "Mp4Writer: init writer" {
    var mem_writer = media.io.SeekableMemoryWriter.init(testing.allocator);
    var seek_writer = media.io.SeekableWriter.fromMemoryWriter(&mem_writer);
    defer mem_writer.deinit();

    var mp4_writer = Mp4Writer.init(testing.allocator, &seek_writer, .{});
    defer mp4_writer.deinit();
}

test "Mp4Writer.addStream: a failed allocation leaves no track behind" {
    try testing.checkAllAllocationFailures(testing.allocator, addStreams, .{});
}

test "Mp4Writer.addStream: invalid time base" {
    var mem_writer = media.io.SeekableMemoryWriter.init(testing.allocator);
    var seek_writer = media.io.SeekableWriter.fromMemoryWriter(&mem_writer);
    defer mem_writer.deinit();

    var mp4_writer = Mp4Writer.init(testing.allocator, &seek_writer, .{});
    defer mp4_writer.deinit();

    const time_bases = [_]media.Rational{
        .{ .num = 0, .den = 90000 },
        .{ .num = 1, .den = 0 },
        .{ .num = 0, .den = 0 },
        .{ .num = 1, .den = std.math.maxInt(u32) + 1 },
    };

    for (time_bases) |time_base| {
        const stream = media.Stream{
            .codec = .h264,
            .id = 3,
            .time_base = time_base,
            .config = .{ .video = .{ .width = 1920, .height = 1080 } },
        };

        try testing.expectEqual(error.InvalidTimeBase, mp4_writer.addStream(&stream));
    }
}

test "Mp4Writer: write valid empty file" {
    var mem_writer = media.io.SeekableMemoryWriter.init(testing.allocator);
    var seek_writer = media.io.SeekableWriter.fromMemoryWriter(&mem_writer);
    defer mem_writer.deinit();

    var mp4_writer = Mp4Writer.init(testing.allocator, &seek_writer, .{});
    defer mp4_writer.deinit();

    try testing.expectEqual({}, try mp4_writer.writeHeader());
    try testing.expectEqual({}, try mp4_writer.writeTrailer());

    var reader = Io.Reader.fixed(mem_writer.written());
    var seek_reader = media.io.SeekableReader.fromFixedReader(&reader);

    var mp4_reader = try Mp4Reader.init(testing.allocator, &seek_reader);
    defer mp4_reader.deinit(testing.allocator);

    var iterator = mp4_reader.streamIterator();
    try testing.expectEqual(null, iterator.next());
}

test "Mp4Writer: write valid empty file with streams" {
    var mem_writer = media.io.SeekableMemoryWriter.init(testing.allocator);
    var seek_writer = media.io.SeekableWriter.fromMemoryWriter(&mem_writer);
    defer mem_writer.deinit();

    var mp4_writer = Mp4Writer.init(testing.allocator, &seek_writer, .{});
    defer mp4_writer.deinit();

    try testing.expectEqual({}, try mp4_writer.writeHeader());

    const expected_stream1 = media.Stream{
        .codec = .h264,
        .id = 3,
        .time_base = .{ .num = 1, .den = 90000 },
        .config = .{ .video = .{ .width = 1920, .height = 1080 } },
    };

    const expected_stream2 = media.Stream{
        .codec = .aac,
        .id = 4,
        .time_base = .{ .num = 1, .den = 44100 },
        .config = .{ .audio = .{ .channels = 2, .sample_rate = 44100 } },
    };

    try testing.expectEqual({}, try mp4_writer.addStream(&expected_stream1));
    try testing.expectEqual({}, try mp4_writer.addStream(&expected_stream2));
    try testing.expectEqual({}, try mp4_writer.writeTrailer());

    var reader = Io.Reader.fixed(mem_writer.written());
    var seek_reader = media.io.SeekableReader.fromFixedReader(&reader);

    var mp4_reader = try Mp4Reader.init(testing.allocator, &seek_reader);
    defer mp4_reader.deinit(testing.allocator);

    var iterator = mp4_reader.streamIterator();
    const stream1 = iterator.next().?;
    const stream2 = iterator.next().?;
    try testing.expectEqual(null, iterator.next());

    try testing.expectEqual(media.Codec.h264, stream1.codec);
    try testing.expectEqual(media.Codec.aac, stream2.codec);

    try testing.expectEqual(0, mp4_reader.moov.traks.items[0].tkhd.volume);
    try testing.expectEqual(0x0100, mp4_reader.moov.traks.items[1].tkhd.volume);
}

test "Mp4Writer: write file" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const file = try tmp_dir.dir.createFile(testing.io, "test.mp4", .{ .read = true });
    defer file.close(testing.io);

    var write_buffer: [1024]u8 = undefined;
    var file_writer = file.writer(testing.io, &write_buffer);
    var seek_writer = media.io.SeekableWriter.fromFileWriter(&file_writer);

    var mp4_writer = Mp4Writer.init(testing.allocator, &seek_writer, .{});
    defer mp4_writer.deinit();

    try mp4_writer.writeHeader();

    const stream1 = media.Stream{
        .codec = .h264,
        .id = 3,
        .time_base = .{ .num = 1, .den = 44100 },
        .config = .{ .video = .{ .width = 1920, .height = 1080 } },
    };

    const stream2 = media.Stream{
        .codec = .aac,
        .id = 4,
        .time_base = .{ .num = 1, .den = 44100 },
        .config = .{ .audio = .{ .channels = 2, .sample_rate = 44100 } },
    };

    try mp4_writer.addStream(&stream1);
    try mp4_writer.addStream(&stream2);

    const samples = [_][]const u8{
        &.{ 0x01, 0x02, 0x03, 0x04, 0x05 },
        &.{ 0x06, 0x07, 0x08, 0x08, 0x09 },
        &.{ 0x10, 0x11, 0x12, 0x13, 0x14 },
        &.{ 0x0a, 0x0b, 0x0c },
        &.{ 0x0d, 0x0e, 0x0f },
    };

    for (samples, 0..) |sample, idx| {
        var packet: media.Packet = .fromSlice(sample);
        packet.dts = @intCast(idx);
        packet.pts = @intCast(idx);
        packet.duration = 1;
        packet.stream_id = if (idx < 3) stream1.id else stream2.id;

        try mp4_writer.writeFrame(packet);
    }

    try mp4_writer.writeTrailer();

    var read_buffer: [1024]u8 = undefined;
    var file_reader = file.reader(testing.io, &read_buffer);
    var seek_reader = media.io.SeekableReader.fromFileReader(&file_reader);

    var mp4_reader = try Mp4Reader.init(testing.allocator, &seek_reader);
    defer mp4_reader.deinit(testing.allocator);

    var iterator = mp4_reader.streamIterator();
    try testing.expect(iterator.next() != null);
    try testing.expect(iterator.next() != null);
    try testing.expect(iterator.next() == null);

    var frame_it = try mp4_reader.frameIterator(testing.allocator);
    defer frame_it.deinit(testing.allocator);

    var idx: usize = 0;
    var video_idx: usize = 0;
    var audio_idx: usize = 0;
    while (idx < 5) : (idx += 1) {
        var packet = try frame_it.nextAlloc(testing.allocator);
        try testing.expect(packet != null);
        defer packet.?.deinit(testing.allocator);

        switch (idx) {
            0, 2, 4 => {
                try testing.expect(packet.?.dts == video_idx);
                try testing.expect(packet.?.pts == video_idx);
                try testing.expectEqualSlices(u8, samples[video_idx], packet.?.data);

                video_idx += 1;
            },
            else => {
                try testing.expect(packet.?.dts == audio_idx);
                try testing.expect(packet.?.pts == audio_idx);
                try testing.expectEqualSlices(u8, samples[audio_idx + 3], packet.?.data);

                audio_idx += 1;
            },
        }
        try testing.expectEqual(1, packet.?.duration);
    }

    try testing.expectEqual(null, try frame_it.nextAlloc(testing.allocator));
}

test "Mp4Writer: write file with many streams" {
    var mem_writer = media.io.SeekableMemoryWriter.init(testing.allocator);
    var seek_writer = media.io.SeekableWriter.fromMemoryWriter(&mem_writer);
    defer mem_writer.deinit();

    var mp4_writer = Mp4Writer.init(testing.allocator, &seek_writer, .{});
    defer mp4_writer.deinit();

    const stream_count = 10;
    const first_stream_id = 5;

    try mp4_writer.writeHeader();
    for (0..stream_count) |idx| {
        try mp4_writer.addStream(&.{
            .codec = .h264,
            .id = @intCast(first_stream_id + idx),
            .time_base = .ofDen(90000),
            .config = .{ .video = .{ .width = 16, .height = 16 } },
        });
    }

    for (0..stream_count) |idx| {
        const payload = [_]u8{@intCast(idx)};
        var packet: media.Packet = .fromSlice(&payload);
        packet.dts = 0;
        packet.pts = 0;
        packet.duration = 1;
        packet.stream_id = @intCast(first_stream_id + idx);
        try mp4_writer.writeFrame(packet);
    }
    try mp4_writer.writeTrailer();

    var reader = Io.Reader.fixed(mem_writer.written());
    var seek_reader = media.io.SeekableReader.fromFixedReader(&reader);

    var mp4_reader = try Mp4Reader.init(testing.allocator, &seek_reader);
    defer mp4_reader.deinit(testing.allocator);

    try testing.expectEqual(stream_count, mp4_reader.moov.traks.items.len);
    try testing.expectEqual(stream_count + 1, mp4_reader.moov.mvhd.next_track_id);

    for (mp4_reader.moov.traks.items, 0..) |*trak, idx| {
        // Track ids are renumbered from 1, 0 is not a valid id.
        const track_id: u32 = @intCast(idx + 1);
        try testing.expectEqual(track_id, trak.tkhd.track_id);

        var packet = (try mp4_reader.readFrameAlloc(testing.allocator, track_id, 0)).?;
        defer packet.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, &.{@intCast(idx)}, packet.data);
    }
}

test "Mp4Writer: alternating streams" {
    const video_stream = media.Stream{
        .codec = .h264,
        .id = 1,
        .time_base = .ofDen(90000),
        .config = .{ .video = .{ .width = 16, .height = 16 } },
    };

    const audio_stream = media.Stream{
        .codec = .aac,
        .id = 2,
        .time_base = .ofDen(44100),
        .config = .{ .audio = .{ .channels = 2, .sample_rate = 44100 } },
    };

    // Each frame ends the chunk of the other stream. The trailer adds the last chunks without
    // allocating, so every count is tested to hit the ones where the tables are full.
    for (2..101) |frame_count| {
        var mem_writer = media.io.SeekableMemoryWriter.init(testing.allocator);
        var seek_writer = media.io.SeekableWriter.fromMemoryWriter(&mem_writer);
        defer mem_writer.deinit();

        var mp4_writer = Mp4Writer.init(testing.allocator, &seek_writer, .{});
        defer mp4_writer.deinit();

        try mp4_writer.writeHeader();
        try mp4_writer.addStream(&video_stream);
        try mp4_writer.addStream(&audio_stream);

        for (0..frame_count) |idx| {
            const payload = [_]u8{@intCast(idx)};
            var packet: media.Packet = .fromSlice(&payload);
            packet.dts = @intCast(idx / 2);
            packet.pts = packet.dts;
            packet.duration = 1;
            packet.stream_id = @intCast(idx % 2 + 1);
            try mp4_writer.writeFrame(packet);
        }
        try mp4_writer.writeTrailer();

        var reader = Io.Reader.fixed(mem_writer.written());
        var seek_reader = media.io.SeekableReader.fromFixedReader(&reader);

        var mp4_reader = try Mp4Reader.init(testing.allocator, &seek_reader);
        defer mp4_reader.deinit(testing.allocator);

        for (0..frame_count) |idx| {
            var packet = (try mp4_reader.readFrameAlloc(testing.allocator, @intCast(idx % 2 + 1), idx / 2)).?;
            defer packet.deinit(testing.allocator);
            try testing.expectEqualSlices(u8, &.{@intCast(idx)}, packet.data);
        }
    }
}

test "Mp4Writer: variable frame durations" {
    const last_duration = 1000;

    for (1..101) |frame_count| {
        var mem_writer = media.io.SeekableMemoryWriter.init(testing.allocator);
        var seek_writer = media.io.SeekableWriter.fromMemoryWriter(&mem_writer);
        defer mem_writer.deinit();

        var mp4_writer = Mp4Writer.init(testing.allocator, &seek_writer, .{});
        defer mp4_writer.deinit();

        try mp4_writer.writeHeader();
        try mp4_writer.addStream(&.{
            .codec = .h264,
            .id = 1,
            .time_base = .ofDen(90000),
            .config = .{ .video = .{ .width = 16, .height = 16 } },
        });

        var dts: i64 = 0;
        for (0..frame_count) |idx| {
            const payload = [_]u8{@intCast(idx)};
            var packet: media.Packet = .fromSlice(&payload);
            packet.dts = dts;
            packet.pts = dts;
            packet.duration = last_duration;
            packet.stream_id = 1;
            try mp4_writer.writeFrame(packet);
            dts += @intCast(idx + 1);
        }
        try mp4_writer.writeTrailer();

        var reader = Io.Reader.fixed(mem_writer.written());
        var seek_reader = media.io.SeekableReader.fromFixedReader(&reader);

        var mp4_reader = try Mp4Reader.init(testing.allocator, &seek_reader);
        defer mp4_reader.deinit(testing.allocator);

        var frame_it = try mp4_reader.frameIterator(testing.allocator);
        defer frame_it.deinit(testing.allocator);

        for (0..frame_count) |idx| {
            var packet = (try frame_it.nextAlloc(testing.allocator)).?;
            defer packet.deinit(testing.allocator);
            try testing.expectEqualSlices(u8, &.{@intCast(idx)}, packet.data);
            try testing.expectEqual(if (idx + 1 == frame_count) last_duration else idx + 1, packet.duration);
        }
        try testing.expectEqual(null, try frame_it.nextAlloc(testing.allocator));
    }
}

test "Mp4Writer: a chunk is ended when it reaches the maximum size" {
    var mem_writer = media.io.SeekableMemoryWriter.init(testing.allocator);
    var seek_writer = media.io.SeekableWriter.fromMemoryWriter(&mem_writer);
    defer mem_writer.deinit();

    var mp4_writer = Mp4Writer.init(testing.allocator, &seek_writer, .{});
    defer mp4_writer.deinit();

    try mp4_writer.writeHeader();
    try mp4_writer.addStream(&.{
        .codec = .h264,
        .id = 1,
        .time_base = .ofDen(90000),
        .config = .{ .video = .{ .width = 16, .height = 16 } },
    });

    const frame_count = 10;
    const payload = try testing.allocator.alloc(u8, default_chunk_size / 4);
    defer testing.allocator.free(payload);

    for (0..frame_count) |idx| {
        @memset(payload, @intCast(idx));
        var packet: media.Packet = .fromSlice(payload);
        packet.dts = @intCast(idx);
        packet.pts = packet.dts;
        packet.duration = 1;
        packet.stream_id = 1;
        try mp4_writer.writeFrame(packet);
    }
    try mp4_writer.writeTrailer();

    var reader = Io.Reader.fixed(mem_writer.written());
    var seek_reader = media.io.SeekableReader.fromFixedReader(&reader);

    var mp4_reader = try Mp4Reader.init(testing.allocator, &seek_reader);
    defer mp4_reader.deinit(testing.allocator);

    // Chunks of 4, 4 and 2 frames.
    const stbl = &mp4_reader.moov.traks.items[0].mdia.minf.stbl;
    try testing.expectEqual(3, stbl.stco.?.entries.items.len);
    try testing.expectEqualSlices(box.SampleToChunkEntry, &.{
        .{ .first_chunk = 1, .samples_per_chunk = 4, .sample_description_index = 1 },
        .{ .first_chunk = 3, .samples_per_chunk = 2, .sample_description_index = 1 },
    }, stbl.stsc.entries.items);

    for (0..frame_count) |idx| {
        var packet = (try mp4_reader.readFrameAlloc(testing.allocator, 1, idx)).?;
        defer packet.deinit(testing.allocator);
        try testing.expectEqual(payload.len, packet.data.len);
        try testing.expect(std.mem.allEqual(u8, packet.data, @intCast(idx)));
    }
}

const four_gib = 1 << 32;
const large_file_frame_size = 100;

// Writes two frames for each of the streams 1 and 2, then one frame at `offset` for each item of
// `stream_ids`, and checks that all the frames can be read back.
//
// The bytes skipped before `offset` are a hole in the file, they don't use any disk space.
fn testLargeFile(offset: u64, stream_ids: []const u32) !void {
    // Files are not sparse by default on Windows.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const file = try tmp_dir.dir.createFile(testing.io, "test.mp4", .{ .read = true });
    defer file.close(testing.io);

    var write_buffer: [1024]u8 = undefined;
    var file_writer = file.writer(testing.io, &write_buffer);
    var seek_writer = media.io.SeekableWriter.fromFileWriter(&file_writer);

    var mp4_writer = Mp4Writer.init(testing.allocator, &seek_writer, .{});
    defer mp4_writer.deinit();

    try mp4_writer.writeHeader();
    for (1..3) |id| {
        try mp4_writer.addStream(&.{
            .codec = .h264,
            .id = @intCast(id),
            .time_base = .ofDen(90000),
            .config = .{ .video = .{ .width = 16, .height = 16 } },
        });
    }

    const first_stream_ids = [_]u32{ 1, 2, 1, 2 };
    const frame_count = first_stream_ids.len + stream_ids.len;
    for (0..frame_count) |idx| {
        if (idx == first_stream_ids.len) try seek_writer.seekTo(offset);

        const payload: [large_file_frame_size]u8 = @splat(@intCast(idx));
        var packet: media.Packet = .fromSlice(&payload);
        packet.dts = @intCast(idx);
        packet.pts = packet.dts;
        packet.duration = 1;
        packet.stream_id = if (idx < first_stream_ids.len) first_stream_ids[idx] else stream_ids[idx - first_stream_ids.len];
        try mp4_writer.writeFrame(packet);
    }
    try mp4_writer.writeTrailer();

    var read_buffer: [1024]u8 = undefined;
    var file_reader = file.reader(testing.io, &read_buffer);
    var seek_reader = media.io.SeekableReader.fromFileReader(&file_reader);

    var mp4_reader = try Mp4Reader.init(testing.allocator, &seek_reader);
    defer mp4_reader.deinit(testing.allocator);

    for (mp4_reader.moov.traks.items) |*trak| {
        try testing.expect(trak.mdia.minf.stbl.stco == null);
        try testing.expect(trak.mdia.minf.stbl.co64 != null);
    }

    // `dts` of stream 2 starts at 0 when read back, so the frames are read by stream.
    var frames_read = [_]usize{ 0, 0 };
    for (0..frame_count) |idx| {
        const stream_id = if (idx < first_stream_ids.len) first_stream_ids[idx] else stream_ids[idx - first_stream_ids.len];
        const frame_idx = &frames_read[stream_id - 1];
        var packet = (try mp4_reader.readFrameAlloc(testing.allocator, stream_id, frame_idx.*)).?;
        defer packet.deinit(testing.allocator);
        frame_idx.* += 1;

        const payload: [large_file_frame_size]u8 = @splat(@intCast(idx));
        try testing.expectEqualSlices(u8, &payload, packet.data);
    }
}

test "Mp4Writer: large file, both streams continue after 4 GiB" {
    try testLargeFile(four_gib + 100, &.{ 1, 2, 1, 2 });
}

test "Mp4Writer: large file, a stream ends before 4 GiB" {
    try testLargeFile(four_gib + 100, &.{ 1, 1 });
}

test "Mp4Writer: large file, the last frame crosses 4 GiB" {
    try testLargeFile(four_gib - 10, &.{1});
}

test "Mp4Writer: large file, the size of mdat still fits in 32 bits" {
    try testLargeFile(four_gib + 5 - large_file_frame_size, &.{1});
}

test "Mp4Writer.writeFrame: pts too far from dts" {
    var mem_writer = media.io.SeekableMemoryWriter.init(testing.allocator);
    var seek_writer = media.io.SeekableWriter.fromMemoryWriter(&mem_writer);
    defer mem_writer.deinit();

    var mp4_writer = Mp4Writer.init(testing.allocator, &seek_writer, .{});
    defer mp4_writer.deinit();

    const stream = media.Stream{
        .codec = .h264,
        .id = 3,
        .time_base = .ofDen(90_000),
        .config = .{ .video = .{ .width = 1920, .height = 1080 } },
    };
    try mp4_writer.addStream(&stream);

    const timestamps = [_]struct { dts: i64, pts: i64 }{
        .{ .dts = 0, .pts = std.math.maxInt(i32) + 1 },
        .{ .dts = 0, .pts = std.math.minInt(i32) - 1 },
        // The difference doesn't fit in an i64.
        .{ .dts = std.math.minInt(i64), .pts = std.math.maxInt(i64) },
    };

    for (timestamps) |timestamp| {
        var packet = media.Packet.fromSlice(&.{ 0x01, 0x02, 0x03 });
        packet.dts = timestamp.dts;
        packet.pts = timestamp.pts;
        packet.stream_id = stream.id;
        try testing.expectError(error.InvalidPacketTimestamp, mp4_writer.writeFrame(packet));
    }

    try testing.expectEqual(0, mp4_writer.moov.traks.items[0].mdia.minf.stbl.stsz.sample_count);
    try testing.expectEqual(0, mem_writer.written().len);
}
