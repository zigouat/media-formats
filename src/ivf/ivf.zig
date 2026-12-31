//! IVF is a simple container format for VP8, VP9 and AV1 video streams.
//!
//! It consists of a header and a series of frames, each with a size and timestamp.
const std = @import("std");
const media = @import("media");

const Io = std.Io;

const header_size = 32;
const header_signature = "DKIF";
const max_frame_size = 10 * 1024 * 1024; // 10 MiB

const FourCC = enum(u32) {
    vp8 = 0x56503830,
    vp9 = 0x56503930,
    av1 = 0x41563130,
    _,
};

const Header = struct {
    version: u16,
    fourcc: FourCC,
    width: u16,
    height: u16,
    time_base: media.Rational,
    num_frames: u32,

    fn parse(reader: *Io.Reader) !Header {
        var header: Header = undefined;
        const signature = try reader.takeArray(4);
        if (!std.mem.eql(u8, signature, header_signature)) {
            return error.InvalidSignature;
        }

        header.version = try reader.takeInt(u16, .little);
        try reader.discardAll(2); // length
        header.fourcc = try reader.takeEnumNonexhaustive(FourCC, .big);
        header.width = try reader.takeInt(u16, .little);
        header.height = try reader.takeInt(u16, .little);
        header.time_base.den = try reader.takeInt(u32, .little);
        header.time_base.num = try reader.takeInt(u32, .little);
        header.num_frames = try reader.takeInt(u32, .little);
        try reader.discardAll(4); // unused
        return header;
    }

    fn write(header: *const Header, w: *Io.Writer) !void {
        try w.writeAll(header_signature);
        try w.writeInt(u16, header.version, .little);
        try w.writeInt(u16, header_size, .little);
        try w.writeInt(u32, @backingInt(header.fourcc), .big);
        try w.writeInt(u16, header.width, .little);
        try w.writeInt(u16, header.height, .little);
        try w.writeInt(u32, @intCast(header.time_base.den), .little);
        try w.writeInt(u32, @intCast(header.time_base.num), .little);
        try w.writeInt(u32, header.num_frames, .little);
        try w.writeInt(u32, 0, .little); // unused
    }

    fn toStream(header: *const Header) media.Stream {
        const codec: media.Codec = switch (header.fourcc) {
            .vp8 => .vp8,
            .vp9 => .vp9,
            .av1 => .av1,
            else => .unknown,
        };

        return .{
            .id = 1,
            .codec = codec,
            .config = .{ .video = .{ .width = header.width, .height = header.height } },
            .time_base = header.time_base,
            .nb_frames = header.num_frames,
        };
    }

    fn fromStream(stream: *const media.Stream) Header {
        return .{
            .version = 0,
            .fourcc = switch (stream.codec) {
                .vp8 => FourCC.vp8,
                .vp9 => FourCC.vp9,
                .av1 => FourCC.av1,
                else => @fromBackingInt(0),
            },
            .width = @intCast(stream.config.video.width),
            .height = @intCast(stream.config.video.height),
            .time_base = stream.time_base,
            .num_frames = @intCast(stream.nb_frames),
        };
    }
};

/// A reader for IVF streams.
pub const Reader = struct {
    reader: *Io.Reader,
    stream: media.Stream,

    pub const Error = error{
        /// The header signature doesn't match that of an IVF file.
        InvalidSignature,
    } || Io.Reader.Error;

    pub fn init(reader: *Io.Reader) Error!Reader {
        var ivf_reader: Reader = undefined;
        ivf_reader.stream = (try Header.parse(reader)).toStream();
        ivf_reader.reader = reader;
        return ivf_reader;
    }

    pub const NextError = error{
        /// The provided buffer is too small to hold the next frame.
        BufferTooSmall,
    } || Io.Reader.Error;

    /// Reads the next frame into the provided buffer.
    pub fn next(ivf_reader: *Reader, buffer: []u8) NextError!?media.Packet {
        const size = ivf_reader.reader.peekInt(u32, .little) catch |err| switch (err) {
            error.EndOfStream => return null,
            else => |e| return e,
        };
        if (size > buffer.len) return error.BufferTooSmall;
        ivf_reader.reader.toss(4);
        const timestamp = try ivf_reader.reader.takeInt(u64, .little);
        try ivf_reader.reader.readSliceAll(buffer[0..size]);
        var packet = media.Packet.fromSlice(buffer[0..size]);
        packet.dts = @bitCast(timestamp);
        packet.pts = @bitCast(timestamp);
        packet.stream_id = ivf_reader.stream.id;
        return packet;
    }

    pub const NextAllocError = error{
        /// The frame size is larger than the maximum allowed size.
        FrameTooLarge,
    } || Io.Reader.Error || std.mem.Allocator.Error;

    /// Gets the next frame from the stream.
    ///
    /// Note that the returned packet doesn't have a duration.
    pub fn nextAlloc(ivf_reader: *Reader, allocator: std.mem.Allocator) NextAllocError!?media.Packet {
        const size = ivf_reader.reader.takeInt(u32, .little) catch |err| switch (err) {
            error.EndOfStream => return null,
            else => |e| return e,
        };
        if (size > max_frame_size) return error.FrameTooLarge;

        const timestamp = try ivf_reader.reader.takeInt(u64, .little);

        var packet = try media.Packet.alloc(allocator, size);
        errdefer packet.deinit(allocator);
        const buffer = packet.mutableData().?;
        try ivf_reader.reader.readSliceAll(buffer);
        packet.dts = @bitCast(timestamp);
        packet.pts = @bitCast(timestamp);
        packet.stream_id = ivf_reader.stream.id;
        return packet;
    }
};

/// A writer for IVF streams.
pub const Writer = struct {
    file_writer: Io.File.Writer,
    nb_frames: u32 = 0,

    pub fn init(io: Io, dir: ?Io.Dir, path: []const u8, buffer: []u8) !Writer {
        const base_dir = dir orelse Io.Dir.cwd();
        const file = try base_dir.createFile(io, path, .{ .truncate = true });
        return .{ .file_writer = file.writer(io, buffer) };
    }

    pub fn deinit(writer: *Writer) void {
        writer.file_writer.file.close(writer.file_writer.io);
    }

    pub fn writeHeader(writer: *Writer, stream: *const media.Stream) !void {
        try Header.fromStream(stream).write(&writer.file_writer.interface);
    }

    pub fn writeFrame(writer: *Writer, packet: *const media.Packet) !void {
        var out = &writer.file_writer.interface;

        try out.writeInt(u32, @intCast(packet.data.len), .little);
        try out.writeInt(u64, @bitCast(packet.dts), .little);
        try out.writeAll(packet.data);

        writer.nb_frames += 1;
    }

    pub fn flush(writer: *Writer) !void {
        try writer.file_writer.seekTo(24);
        try writer.file_writer.interface.writeInt(u32, writer.nb_frames, .little);
    }
};

const testing = std.testing;

test {
    testing.refAllDecls(@This());
}

test "Header: parse" {
    const header = [_]u8{
        0x44, 0x4b, 0x49, 0x46, 0x00, 0x00, 0x20, 0x00,
        0x56, 0x50, 0x38, 0x30, 0x80, 0x07, 0x30, 0x03,
        0x19, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0xf0, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    };

    var reader = Io.Reader.fixed(&header);
    const parsed_header = try Header.parse(&reader);

    try testing.expect(parsed_header.version == 0);
    try testing.expectEqual(.vp8, parsed_header.fourcc); //VP80
    try testing.expect(parsed_header.width == 1920);
    try testing.expect(parsed_header.height == 816);
    try testing.expectEqual(media.Rational.ofDen(25), parsed_header.time_base);
    try testing.expectEqual(1008, parsed_header.num_frames);
}

test "Header: wrong signature" {
    const header = [_]u8{ 0x44, 0x4f, 0x49, 0x46, 0x00, 0x00, 0x20, 0x00 };
    var reader = Io.Reader.fixed(&header);
    try testing.expectError(error.InvalidSignature, Header.parse(&reader));
}

test "Header: write" {
    const expected = [_]u8{
        0x44, 0x4b, 0x49, 0x46, 0x00, 0x00, 0x20, 0x00,
        0x56, 0x50, 0x38, 0x30, 0x80, 0x07, 0x30, 0x03,
        0x19, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0xf0, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    };

    const header: Header = .{
        .version = 0,
        .fourcc = .vp8,
        .width = 1920,
        .height = 816,
        .time_base = .ofDen(25),
        .num_frames = 1008,
    };

    var dest: [1024]u8 = undefined;
    var writer = Io.Writer.fixed(&dest);
    try header.write(&writer);
    try testing.expectEqualSlices(u8, &expected, writer.buffered());
}

test "Header: toStream" {
    const header = Header{
        .version = 0,
        .fourcc = .vp8,
        .width = 1920,
        .height = 1080,
        .time_base = .ofDen(25),
        .num_frames = 1008,
    };

    const stream = header.toStream();
    try testing.expect(stream.codec == .vp8);
    try testing.expect(stream.config.video.width == 1920);
    try testing.expect(stream.config.video.height == 1080);
    try testing.expect(stream.time_base.num == 1);
    try testing.expect(stream.time_base.den == 25);
    try testing.expect(stream.nb_frames == 1008);
}

test "Reader: read all frames" {
    var fs = try std.Io.Dir.cwd().openFile(testing.io, "fixtures/ivf/test_vp8_10.ivf", .{
        .mode = .read_only,
    });
    defer fs.close(testing.io);

    const expected = [_]struct { i64, u64 }{
        .{ 0, 4756 },
        .{ 1, 999 },
        .{ 2, 877 },
        .{ 3, 703 },
        .{ 4, 917 },
        .{ 5, 864 },
        .{ 6, 955 },
        .{ 7, 1331 },
        .{ 8, 1208 },
        .{ 9, 910 },
    };

    var buffer: [1024]u8 = @splat(0);
    {
        var reader = fs.reader(testing.io, &buffer);
        var ivf_reader = try Reader.init(&reader.interface);

        try testing.expectEqual(320, ivf_reader.stream.config.video.width);
        try testing.expectEqual(240, ivf_reader.stream.config.video.height);
        try testing.expectEqual(10, ivf_reader.stream.nb_frames);

        for (expected) |exp| {
            var packet = (try ivf_reader.nextAlloc(testing.allocator)).?;
            defer packet.deinit(testing.allocator);

            try testing.expectEqual(exp.@"0", packet.pts);
            try testing.expectEqual(exp.@"1", packet.data.len);
        }

        try testing.expect(try ivf_reader.nextAlloc(testing.allocator) == null);
    }

    {
        var reader = fs.reader(testing.io, &buffer);
        var ivf_reader = try Reader.init(&reader.interface);

        try testing.expectEqual(320, ivf_reader.stream.config.video.width);
        try testing.expectEqual(240, ivf_reader.stream.config.video.height);
        try testing.expectEqual(10, ivf_reader.stream.nb_frames);

        var packet_buffer: [64 * 1024]u8 = undefined;
        for (expected) |exp| {
            const packet = (try ivf_reader.next(&packet_buffer)).?;
            try testing.expectEqual(exp.@"0", packet.pts);
            try testing.expectEqual(exp.@"1", packet.data.len);
        }

        try testing.expect(try ivf_reader.next(&packet_buffer) == null);
    }
}

test "Reader: next returns error if buffer is small" {
    var fs = try std.Io.Dir.cwd().openFile(testing.io, "fixtures/ivf/test_vp8_10.ivf", .{
        .mode = .read_only,
    });
    defer fs.close(testing.io);

    const expected = [_]struct { i64, u64 }{.{ 0, 4756 }};

    var buffer: [1024]u8 = @splat(0);
    var reader = fs.reader(testing.io, &buffer);
    var ivf_reader = try Reader.init(&reader.interface);

    try testing.expectEqual(320, ivf_reader.stream.config.video.width);
    try testing.expectEqual(240, ivf_reader.stream.config.video.height);
    try testing.expectEqual(10, ivf_reader.stream.nb_frames);

    var packet_buffer: [64 * 1024]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, ivf_reader.next(packet_buffer[0..100]));
    const packet = (try ivf_reader.next(&packet_buffer)).?;
    try testing.expectEqual(expected[0].@"0", packet.pts);
    try testing.expectEqual(expected[0].@"1", packet.data.len);
}

test "Writer: write and read back" {
    var fs = try Io.Dir.cwd().openFile(testing.io, "fixtures/ivf/test_vp8_10.ivf", .{ .mode = .read_only });
    defer fs.close(testing.io);

    var buffer: [1024]u8 = @splat(0);
    var reader = fs.readerStreaming(testing.io, &buffer);
    var ivf_reader = try Reader.init(&reader.interface);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var out_buffer: [1024]u8 = @splat(0);
    var writer = try Writer.init(testing.io, tmp.dir, "test_output.ivf", &out_buffer);
    defer writer.deinit();

    try writer.writeHeader(&ivf_reader.stream);

    while (true) {
        var packet = try ivf_reader.nextAlloc(testing.allocator);
        if (packet == null) break;
        defer packet.?.deinit(testing.allocator);

        try writer.writeFrame(&packet.?);
    }
    try writer.flush();

    const content_in = try Io.Dir.cwd().readFileAlloc(testing.io, "fixtures/ivf/test_vp8_10.ivf", testing.allocator, .unlimited);
    defer testing.allocator.free(content_in);
    const content_out = try tmp.dir.readFileAlloc(testing.io, "test_output.ivf", testing.allocator, .unlimited);
    defer testing.allocator.free(content_out);
    try testing.expectEqualSlices(u8, content_in, content_out);
}
