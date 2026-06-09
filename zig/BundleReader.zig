const std = @import("std");
const BitReader = @import("BitReader.zig").BitReader;

const FlowKind = enum(u8) { If, Repeat };

pub fn If(flag: anytype, equals: anytype) type {
    return struct {
        const kind: FlowKind = .If;
        const name = @tagName(flag);
        const value = equals;
    };
}

pub fn Repeat(flag: anytype) type {
    return struct {
        const kind: FlowKind = .Repeat;
        const name = if (@typeInfo(@TypeOf(flag)) == .enum_literal) @tagName(flag) else @compileError("Repeat(flag): flag must be an enum literal");
    };
}

/// Create an "iterator" for reading structs from a JPEG XL bit stream based on schemas,
/// storing values for different fields in target or scratch (for condition flags) structs.
pub fn BundleReader(Type: type, Scratch: type) type {
    return struct {
        br: *BitReader,
        allocator: ?std.mem.Allocator = null,
        target: Type = .{},
        scratch: ?*Scratch = null,

        pub fn init(br: *BitReader, allocator: ?std.mem.Allocator, scratch: ?*Scratch) @This() {
            return .{ .br = br, .allocator = allocator, .scratch = scratch };
        }

        // Parse a JPEG XL bundle according to given schema.
        pub fn get(self: *@This(), schema: anytype) !Type {
            inline for (schema) |entry| {
                comptime var arg = 0;
                comptime var entry_type = @typeInfo(@TypeOf(entry[arg]));
                var repeat: u32 = 1;

                // Entry starting with a type represents flow control.
                if (entry_type == .type) {
                    const target = if (@hasField(Type, entry[arg].name)) &self.target else self.scratch.?;

                    repeat = switch (entry[arg].kind) {
                        .If => block: {
                            const cond_val = @field(target, entry[arg].name);
                            const result = if (@typeInfo(@TypeOf(entry[arg].value)) == .@"fn") blk: {
                                // If condition is a function, call it passing the parsed struct so far.
                                // Only parse the entry if it returns true.
                                break :blk @intFromBool(@call(.always_inline, entry[arg].value, .{cond_val}));
                            } else blk: {
                                // Otherwise condition should be the name of a boolean field
                                // in target or scratch struct. Only parse the entry if it's true.
                                break :blk @intFromBool(cond_val == entry[arg].value);
                            };
                            break :block result;
                        },
                        // Repeat defines how many times entry should be stored in target slice.
                        // Don't use if target is a fixed size array (repeat count is known).
                        .Repeat => @field(target, entry[arg].name),
                    };

                    // Consume flow control directive and parse rest of entry.
                    arg += 1;
                    entry_type = @typeInfo(@TypeOf(entry[arg]));
                }

                // Entry starting with a struct represents a list of entries,
                // grouped into a block for flow control.
                if (entry_type == .@"struct") {
                    if (repeat == 1) _ = try self.get(entry[arg]);
                    continue;
                }

                // Entry starting with an enum tag represents storing a value to target or scratch struct.
                const key_name = @tagName(entry[arg]);

                const is_pub = @hasField(Type, key_name);
                if (!is_pub and !@hasField(Scratch, key_name)) @compileError("Unknown field name");

                // If enum tag matches a field name in target struct, store value there, otherwise matching field in scratch struct.
                const target = if (is_pub) &self.target else self.scratch.?;
                arg += 1;

                // Get type of field in target or scratch struct.
                comptime var FieldType = @FieldType(if (is_pub) Type else Scratch, key_name);
                comptime var field_info = @typeInfo(FieldType);
                // Type of field possibly still wrapped in an optional.
                const Wrapped = FieldType;

                if (field_info == .optional) {
                    // Unwrap optional type.
                    FieldType = field_info.optional.child;
                    field_info = @typeInfo(FieldType);
                }

                const is_slice = field_info == .pointer and field_info.pointer.size == .slice;

                var dst = switch (field_info) {
                    .array => block: {
                        // If target is an array, repeat entry to fill it.
                        FieldType = field_info.array.child;
                        field_info = @typeInfo(FieldType);
                        repeat = @field(target, key_name).len;
                        break :block @as([*]FieldType, @ptrCast(&@field(target, key_name)[0]));
                    },
                    .pointer => block: {
                        // If target is a slice, allocate memory to fit given number of repeated entries.
                        FieldType = field_info.pointer.child;
                        field_info = @typeInfo(FieldType);
                        const slice = try self.allocator.?.alloc(FieldType, repeat);
                        @field(target, key_name) = slice;
                        break :block @as([*]FieldType, @ptrCast(slice));
                    },
                    // Otherwise, store value directly in the field. If the field is optional,
                    // the pointer type we write to must reflect that for the field to be readable.
                    else => @as([*]Wrapped, @ptrCast(&@field(target, key_name))),
                };

                errdefer if (is_slice) {
                    // On error deallocate memory allocated for this entry.
                    // Any previous entries have already been written to the target or scratch struct,
                    // so the caller can deinit them.
                    if (field_info == .@"struct" and @hasDecl(FieldType, "deinit")) {
                        const slice = @field(target, key_name).?;
                        const deinit_args = @typeInfo(@TypeOf(FieldType.deinit)).@"fn".params;

                        // Deinit already inited items before deallocating slice.
                        for (0..dst - @as([*]FieldType, @ptrCast(slice))) |n| {
                            if (deinit_args.len == 2) slice[n].deinit(self.allocator.?) else slice[n].deinit();
                        }
                    }

                    self.allocator.?.free(@field(target, key_name).?);
                    // Clear field in target struct since now it points to deallocated memory.
                    @field(target, key_name) = null;
                };

                while (repeat > 0) {
                    const value = if (field_info == .@"struct" and @hasDecl(FieldType, "init")) block: {
                        // If field is a struct with an init function, call it.
                        const init_fn = FieldType.init;
                        const init_info = @typeInfo(@TypeOf(init_fn)).@"fn";
                        // Always pass bit reader as the first arg,
                        // then any other args given in the next item in entry.
                        const args = .{self.br} ++ (if (entry.len > arg) entry[arg] else .{});

                        // Call init handling possible error.
                        break :block if (@typeInfo(init_info.return_type.?) == .error_union) try @call(.auto, init_fn, args) else @call(.auto, init_fn, args);
                    } else if (entry.len <= arg)
                        // If field is a bool or integer and no other items in entry, fill it using bit reader.
                        // Read floats encoded using 16 bits.
                        if (FieldType == f32) self.br.getF16() else self.br.get(FieldType)
                    else switch (@typeInfo(@TypeOf(entry[arg]))) {
                        // If next item in entry is a number, treat it as number of bits to read.
                        // Following item, if present, is added to the value that was read.
                        .comptime_int => self.br.get32(entry[arg]) + if (entry.len > arg + 1) entry[arg + 1] else 0,
                        // If next item in entry is a literal, it signals some special field types.
                        .enum_literal => switch (entry[arg]) {
                            // Enums have special encoding supporting values 0-81.
                            .Enum => self.br.getEnum(),
                            // Variable-length 64-bit encoding.
                            .Var64 => self.br.getVar64(),
                            else => @compileError("Unsupported entry argument type"),
                        },
                        // If next item in entry is a struct, treat it as a list of 4 possible bit counts to read,
                        // after reading a 2-bit "distribution" selector. Following item, if present,
                        // is a list of 4 corresponding numbers to add to the value that was read.
                        .@"struct" => self.br.getVar32(entry[arg], if (entry.len > arg + 1) entry[arg + 1] else null),
                        else => @compileError("Unsupported entry argument type"),
                    };

                    switch (field_info) {
                        .@"enum" => dst[0] = if (@typeInfo(@TypeOf(value)) == .@"enum") value else @enumFromInt(value),
                        // TODO: Unpack signed as needed
                        .int => dst[0] = @intCast(value),
                        // TODO: Bitcast if packed struct backed by integer.
                        else => dst[0] = value,
                    }

                    dst += 1;
                    repeat -= 1;
                }
            }

            return self.target;
        }
    };
}

pub fn some(Type: type, mask: Type) fn (Type) bool {
    return struct {
        pub fn check(value: Type) bool {
            return value & mask != 0;
        }
    }.check;
}

pub fn neq(Type: type, not_equals: Type) fn (Type) bool {
    return struct {
        pub fn check(value: Type) bool {
            return value != not_equals;
        }
    }.check;
}
