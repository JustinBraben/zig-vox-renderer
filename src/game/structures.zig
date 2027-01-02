//! The ready-made buildings that can be planned at once (`Blueprint.planBuilding`), for
//! the player or a settlement's builders to build.
//!
//! Each is drawn in text: its layers from the floor up, a layer's rows from the back to
//! the front, and a character for each block (`Part`). The floor, the first layer, goes
//! into the ground, level with it. What walls, posts, floors and roofs are made of is up
//! to the `Material`. A drawing with a mistake in it doesn't compile.

const std = @import("std");
const ItemId = @import("item.zig").ItemId;
const Stack = @import("item.zig").Stack;

/// the longest side of a building
const max_side = 32;

pub const Group = enum {
    houses,
    work,
    centre,
    town,

    pub fn name(self: Group) []const u8 {
        return switch (self) {
            .houses => "Houses",
            .work => "Work",
            .centre => "Town centre",
            .town => "Town",
        };
    }
};

pub const Material = enum {
    timber,
    stone,
    sandstone,

    pub fn name(self: Material) []const u8 {
        return switch (self) {
            .timber => "Timber",
            .stone => "Stone",
            .sandstone => "Sandstone",
        };
    }

    pub fn next(self: Material) Material {
        return switch (self) {
            .timber => .stone,
            .stone => .sandstone,
            .sandstone => .timber,
        };
    }
};

/// What a character of a drawing stands for.
const Part = enum(u8) {
    /// whatever is there stays
    any = ' ',
    /// nothing may be there: rooms, doorways and the ground before them
    empty = '.',
    wall = '#',
    post = '+',
    floor = '=',
    roof = '^',
    /// cobblestone in every material: chimneys, and floors near a fire
    masonry = 'k',
    glass = 'o',
    lamp = '*',
    bed = 'b',
    chest = 'c',
    crafting_table = 't',
    furnace = 'f',
    /// for `flower` to grow on
    dirt = 'd',
    flower = 'p',

    fn of(char: u8) ?Part {
        return std.enums.fromInt(Part, char);
    }

    /// The block for it; null for `any` and `empty`.
    fn item(self: Part, material: Material) ?ItemId {
        return switch (self) {
            .any, .empty => null,
            .wall => switch (material) {
                .timber => .planks,
                .stone => .cobblestone,
                .sandstone => .sandstone,
            },
            .post => switch (material) {
                .timber => .log,
                .stone => .stone,
                .sandstone => .planks,
            },
            .floor => switch (material) {
                .timber => .planks,
                .stone => .stone,
                .sandstone => .sandstone,
            },
            .roof => switch (material) {
                .timber => .cobblestone,
                .stone, .sandstone => .planks,
            },
            .masonry => .cobblestone,
            .glass => .glass,
            .lamp => .lamp,
            .bed => .bed,
            .chest => .chest,
            .crafting_table => .crafting_table,
            .furnace => .furnace,
            .dirt => .dirt,
            .flower => .poppy,
        };
    }
};

pub const Structure = struct {
    name: []const u8,
    group: Group,
    /// from the floor up; each has its rows from the back to the front
    layers: []const []const []const u8,

    /// How many blocks it is long, high (its floor too) and deep, as it is drawn.
    pub fn size(self: Structure) [3]u8 {
        return .{
            @intCast(self.layers[0][0].len),
            @intCast(self.layers.len),
            @intCast(self.layers[0].len),
        };
    }

    /// How many villagers it has a bed for.
    pub fn beds(self: Structure) usize {
        var n: usize = 0;
        for (self.layers) |layer| for (layer) |row| {
            n += std.mem.countScalar(u8, row, @backingInt(Part.bed));
        };
        return n;
    }

    /// What is wrong with its drawing, if anything.
    fn mistake(self: Structure) ?[]const u8 {
        if (self.layers.len < 2) return "has no layers over its floor";
        const rows = self.layers[0].len;
        if (rows == 0 or self.layers[0][0].len == 0) return "has an empty floor";
        const width = self.layers[0][0].len;
        if (@max(self.layers.len, rows, width) > max_side) return "is too large";
        for (self.layers) |layer| {
            if (layer.len != rows) return "has layers with more or fewer rows than others";
            for (layer) |row| {
                if (row.len != width) return "has rows longer or shorter than others";
                for (row) |char| if (Part.of(char) == null) return "has a character that is no part";
            }
        }
        return null;
    }
};

/// A structure of some material, turned some way.
pub const Building = struct {
    structure: *const Structure,
    material: Material = .timber,
    /// quarters around, seen from above, as `Blueprint.Copy.turn` goes
    turns: u2 = 0,

    pub fn turn(self: *Building) void {
        self.turns +%= 1;
    }

    /// How many blocks it is long, high (its floor too) and deep, turned as it is.
    pub fn size(self: Building) [3]u8 {
        const x, const y, const z = self.structure.size();
        return if (self.turns % 2 == 0) .{ x, y, z } else .{ z, y, x };
    }

    /// Where its lowest corner goes when its middle is to stand on the ground at `cell`,
    /// the block over the ground: its floor is a block lower.
    pub fn cornerAt(self: Building, cell: [3]i32) [3]i32 {
        const all = self.size();
        return .{ cell[0] - all[0] / 2, cell[1] - 1, cell[2] - all[2] / 2 };
    }

    /// What it has a say in, with its lowest corner at `corner`.
    pub fn cells(self: Building, corner: [3]i32) Cells {
        return .{ .building = self, .corner = corner };
    }

    pub const Cell = struct {
        at: [3]i32,
        /// null for a cell to leave empty
        item: ?ItemId,
        /// part of the floor, with the ground under it
        floor: bool,
    };

    pub const Cells = struct {
        building: Building,
        corner: [3]i32,
        /// of the next cell in the drawing
        index: usize = 0,

        pub fn next(self: *Cells) ?Cell {
            const structure = self.building.structure;
            const width: usize, const height: usize, const depth: usize = structure.size();
            while (self.index < width * height * depth) {
                const x = self.index % width;
                const z = self.index / width % depth;
                const y = self.index / width / depth;
                self.index += 1;
                const part = Part.of(structure.layers[y][z][x]).?;
                if (part == .any) continue;
                const turned_x, const turned_z = switch (self.building.turns) {
                    0 => .{ x, z },
                    1 => .{ depth - 1 - z, x },
                    2 => .{ width - 1 - x, depth - 1 - z },
                    3 => .{ z, width - 1 - x },
                };
                return .{
                    .at = .{
                        self.corner[0] + @as(i32, @intCast(turned_x)),
                        self.corner[1] + @as(i32, @intCast(y)),
                        self.corner[2] + @as(i32, @intCast(turned_z)),
                    },
                    .item = part.item(self.building.material),
                    .floor = y == 0 and part != .empty,
                };
            }
            return null;
        }
    };
};

/// Every building there is, in the order they are shown in.
pub const catalog = [_]Structure{
    cottage,
    longhouse,
    townhouse,
    stilt_house,
    smithy,
    smelter,
    storehouse,
    farm_shed,
    square,
    well,
    market_stall,
    town_hall,
    tavern,
    chapel,
    watchtower,
    gate,
    town_wall,
};

comptime {
    @setEvalBranchQuota(1_000_000);
    for (catalog) |structure| if (structure.mistake()) |wrong| {
        @compileError("the drawing of the " ++ structure.name ++ " " ++ wrong);
    };
}

/// A room under a gable roof, for one.
const cottage: Structure = .{
    .name = "Cottage",
    .group = .houses,
    .layers = &.{
        &.{
            "       ",
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "       ",
        },
        &.{
            ".......",
            "+#####+",
            "#b..tc#",
            "#.....#",
            "#.....#",
            "+##.##+",
            ".......",
        },
        &.{
            ".......",
            "+#o#o#+",
            "#.....#",
            "o.....o",
            "#.....#",
            "+o#.#o+",
            ".......",
        },
        &.{
            "^^^^^^^",
            "+#####+",
            "#..*..#",
            "#.....#",
            "#.....#",
            "+#####+",
            "^^^^^^^",
        },
        &.{
            "       ",
            "^^^^^^^",
            "#.....#",
            "#.....#",
            "#.....#",
            "^^^^^^^",
            "       ",
        },
        &.{
            "       ",
            "       ",
            "^^^^^^^",
            "#.....#",
            "^^^^^^^",
            "       ",
            "       ",
        },
        &.{
            "       ",
            "       ",
            "       ",
            "^^^^^^^",
            "       ",
            "       ",
            "       ",
        },
    },
};

/// Two furnaces under a chimney, in a workshop open to the front.
const smithy: Structure = .{
    .name = "Smithy",
    .group = .work,
    .layers = &.{
        &.{
            "kkkkkkkkk",
            "kkkkkkkkk",
            "kkkkkkkkk",
            "kkkkkkkkk",
            "kkkkkkkkk",
            "kkkkkkkkk",
            "         ",
        },
        &.{
            "+#######+",
            "#kffk.tc#",
            "#.......#",
            "#.......#",
            "#.......#",
            "+...+...+",
            ".........",
        },
        &.{
            "+#####o#+",
            "#kkkk...#",
            "#.......#",
            "o.......o",
            "#.......#",
            "+...+...+",
            ".........",
        },
        &.{
            "+#######+",
            "#.kk...*#",
            "#.......#",
            "#.......#",
            "#.......#",
            "+#######+",
            "^^^^^^^^^",
        },
        &.{
            "^^^^^^^^^",
            "#.kk....#",
            "#.......#",
            "#.......#",
            "#.......#",
            "^^^^^^^^^",
            "         ",
        },
        &.{
            "         ",
            "^^kk^^^^^",
            "#.......#",
            "#.......#",
            "^^^^^^^^^",
            "         ",
            "         ",
        },
        &.{
            "         ",
            "  kk     ",
            "^^^^^^^^^",
            "^^^^^^^^^",
            "         ",
            "         ",
            "         ",
        },
        &.{
            "         ",
            "  kk     ",
            "         ",
            "         ",
            "         ",
            "         ",
            "         ",
        },
    },
};

/// One long room, for three.
const longhouse: Structure = .{
    .name = "Longhouse",
    .group = .houses,
    .layers = &.{
        &.{
            "           ",
            "===========",
            "===========",
            "===========",
            "===========",
            "===========",
            "           ",
        },
        &.{
            "...........",
            "+#########+",
            "#b..b..b.c#",
            "#.........#",
            "#........t#",
            "+####.####+",
            "...........",
        },
        &.{
            "...........",
            "+#o##o##o#+",
            "#.........#",
            "o.........o",
            "#.........#",
            "+#o##.##o#+",
            "...........",
        },
        &.{
            "^^^^^^^^^^^",
            "+#########+",
            "#..*...*..#",
            "#.........#",
            "#.........#",
            "+#########+",
            "^^^^^^^^^^^",
        },
        &.{
            "           ",
            "^^^^^^^^^^^",
            "#.........#",
            "#.........#",
            "#.........#",
            "^^^^^^^^^^^",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "^^^^^^^^^^^",
            "#.........#",
            "^^^^^^^^^^^",
            "           ",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "           ",
            "^^^^^^^^^^^",
            "           ",
            "           ",
            "           ",
        },
    },
};

/// Two floors, with steps along the back wall up to the beds.
const townhouse: Structure = .{
    .name = "Townhouse",
    .group = .houses,
    .layers = &.{
        &.{
            "       ",
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "       ",
        },
        &.{
            ".......",
            "+#####+",
            "#=...c#",
            "#....t#",
            "#.....#",
            "#.....#",
            "#.....#",
            "+##.##+",
            ".......",
        },
        &.{
            ".......",
            "+#####+",
            "#.=...#",
            "#.....#",
            "o.....o",
            "#.....#",
            "#.....#",
            "+o#.#o+",
            ".......",
        },
        &.{
            ".......",
            "+#####+",
            "#..=..#",
            "#.....#",
            "#....*#",
            "#.....#",
            "#.....#",
            "+#####+",
            ".......",
        },
        &.{
            ".......",
            "+++++++",
            "+...==+",
            "+=====+",
            "+=====+",
            "+=====+",
            "+=====+",
            "+++++++",
            ".......",
        },
        &.{
            ".......",
            "+#####+",
            "#.....#",
            "#.....#",
            "#.....#",
            "#.....#",
            "#b...b#",
            "+#####+",
            ".......",
        },
        &.{
            ".......",
            "+#o#o#+",
            "#.....#",
            "#.....#",
            "o.....o",
            "#.....#",
            "#.....#",
            "+o#o#o+",
            ".......",
        },
        &.{
            "^^^^^^^",
            "+#####+",
            "#..*..#",
            "#.....#",
            "#.....#",
            "#.....#",
            "#.....#",
            "+#####+",
            "^^^^^^^",
        },
        &.{
            "       ",
            "^^^^^^^",
            "#.....#",
            "#.....#",
            "#.....#",
            "#.....#",
            "#.....#",
            "^^^^^^^",
            "       ",
        },
        &.{
            "       ",
            "       ",
            "^^^^^^^",
            "#.....#",
            "#.....#",
            "#.....#",
            "^^^^^^^",
            "       ",
            "       ",
        },
        &.{
            "       ",
            "       ",
            "       ",
            "^^^^^^^",
            "#.....#",
            "^^^^^^^",
            "       ",
            "       ",
            "       ",
        },
        &.{
            "       ",
            "       ",
            "       ",
            "       ",
            "^^^^^^^",
            "       ",
            "       ",
            "       ",
            "       ",
        },
    },
};

/// A room on posts, over wet or sloping ground, with steps up to it.
const stilt_house: Structure = .{
    .name = "Stilt house",
    .group = .houses,
    .layers = &.{
        &.{
            "+     +",
            "       ",
            "       ",
            "       ",
            "       ",
            "+     +",
            "   =   ",
            "   =   ",
        },
        &.{
            "+     +",
            "       ",
            "       ",
            "       ",
            "       ",
            "+     +",
            "   =   ",
            "   =   ",
        },
        &.{
            "+     +",
            "       ",
            "       ",
            "       ",
            "       ",
            "+     +",
            "   =   ",
            "   .   ",
        },
        &.{
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "   .   ",
            "   .   ",
        },
        &.{
            "+#####+",
            "#b...c#",
            "#.....#",
            "#....t#",
            "+##.##+",
            ".......",
            "   .   ",
            "   .   ",
        },
        &.{
            "+#o#o#+",
            "#.....#",
            "o.....o",
            "#.....#",
            "+o#.#o+",
            ".......",
            "   .   ",
            "   .   ",
        },
        &.{
            "+#####+",
            "#..*..#",
            "#.....#",
            "#.....#",
            "+#####+",
            "^^^^^^^",
            "   .   ",
            "       ",
        },
        &.{
            "^^^^^^^",
            "#.....#",
            "#.....#",
            "#.....#",
            "^^^^^^^",
            "       ",
            "       ",
            "       ",
        },
        &.{
            "       ",
            "^^^^^^^",
            "#.....#",
            "^^^^^^^",
            "       ",
            "       ",
            "       ",
            "       ",
        },
        &.{
            "       ",
            "       ",
            "^^^^^^^",
            "       ",
            "       ",
            "       ",
            "       ",
            "       ",
        },
    },
};

/// Four furnaces under two chimneys, with a chest for the ore and one for the coal.
const smelter: Structure = .{
    .name = "Smelter",
    .group = .work,
    .layers = &.{
        &.{
            "kkkkkkkkkkk",
            "kkkkkkkkkkk",
            "kkkkkkkkkkk",
            "kkkkkkkkkkk",
            "kkkkkkkkkkk",
            "kkkkkkkkkkk",
            "kkkkkkkkkkk",
            "           ",
        },
        &.{
            "+#########+",
            "#kffktkffk#",
            "#.........#",
            "#.........#",
            "#c.......c#",
            "#.........#",
            "+....+....+",
            "...........",
        },
        &.{
            "+#########+",
            "#kkkk.kkkk#",
            "#.........#",
            "o.........o",
            "#.........#",
            "#.........#",
            "+....+....+",
            "...........",
        },
        &.{
            "+#########+",
            "#.kk.*.kk.#",
            "#.........#",
            "#.........#",
            "#.........#",
            "#.........#",
            "+#########+",
            "^^^^^^^^^^^",
        },
        &.{
            "^^^^^^^^^^^",
            "#.kk...kk.#",
            "#.........#",
            "#.........#",
            "#.........#",
            "#.........#",
            "^^^^^^^^^^^",
            "           ",
        },
        &.{
            "           ",
            "^^kk^^^kk^^",
            "#.........#",
            "#.........#",
            "#.........#",
            "^^^^^^^^^^^",
            "           ",
            "           ",
        },
        &.{
            "           ",
            "  kk   kk  ",
            "^^^^^^^^^^^",
            "#.........#",
            "^^^^^^^^^^^",
            "           ",
            "           ",
            "           ",
        },
        &.{
            "           ",
            "  kk   kk  ",
            "           ",
            "^^^^^^^^^^^",
            "           ",
            "           ",
            "           ",
            "           ",
        },
        &.{
            "           ",
            "  kk   kk  ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
        },
    },
};

/// Six chests, and a wide door.
const storehouse: Structure = .{
    .name = "Storehouse",
    .group = .work,
    .layers = &.{
        &.{
            "         ",
            "kkkkkkkkk",
            "kkkkkkkkk",
            "kkkkkkkkk",
            "kkkkkkkkk",
            "kkkkkkkkk",
            "         ",
        },
        &.{
            ".........",
            "+#######+",
            "#c.c.c.c#",
            "#.......#",
            "#c.....c#",
            "+#+...+#+",
            ".........",
        },
        &.{
            ".........",
            "+#######+",
            "#.......#",
            "#.......#",
            "#.......#",
            "+#+...+#+",
            ".........",
        },
        &.{
            "^^^^^^^^^",
            "+#######+",
            "#...*...#",
            "#.......#",
            "#.......#",
            "+#+###+#+",
            "^^^^^^^^^",
        },
        &.{
            "         ",
            "^^^^^^^^^",
            "#.......#",
            "#.......#",
            "#.......#",
            "^^^^^^^^^",
            "         ",
        },
        &.{
            "         ",
            "         ",
            "^^^^^^^^^",
            "o.......o",
            "^^^^^^^^^",
            "         ",
            "         ",
        },
        &.{
            "         ",
            "         ",
            "         ",
            "^^^^^^^^^",
            "         ",
            "         ",
            "         ",
        },
    },
};

/// Open to the fields, for seeds and tools.
const farm_shed: Structure = .{
    .name = "Farm shed",
    .group = .work,
    .layers = &.{
        &.{
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "       ",
        },
        &.{
            "+#####+",
            "#cc.t.#",
            "#.....#",
            "#.....#",
            "+.....+",
            ".......",
        },
        &.{
            "+#####+",
            "#.....#",
            "o.....o",
            "#.....#",
            "+.....+",
            ".......",
        },
        &.{
            "+#####+",
            "#..*..#",
            "#.....#",
            "#.....#",
            "+.....+",
            ".......",
        },
        &.{
            "#######",
            "#.....#",
            "^^^^^^^",
            "^^^^^^^",
            "^^^^^^^",
            "^^^^^^^",
        },
        &.{
            "^^^^^^^",
            "^^^^^^^",
            "^^^^^^^",
            "       ",
            "       ",
            "       ",
        },
    },
};

/// Paved around its middle, which is left free: that is where the hearth goes.
const square: Structure = .{
    .name = "Town square",
    .group = .centre,
    .layers = &.{
        &.{
            "kkkkkk=kkkkkk",
            "kkkkkk=kkkkkk",
            "kkkkkk=kkkkkk",
            "kkk=======kkk",
            "kkk=kk=kk=kkk",
            "kkk=kk=kk=kkk",
            "====== ======",
            "kkk=kk=kk=kkk",
            "kkk=kk=kk=kkk",
            "kkk=======kkk",
            "kkkkkk=kkkkkk",
            "kkkkkk=kkkkkk",
            "kkkkkk=kkkkkk",
        },
        &.{
            ".............",
            ".+..d...d..+.",
            ".............",
            ".............",
            ".d.........d.",
            ".............",
            "...... ......",
            ".............",
            ".d.........d.",
            ".............",
            ".............",
            ".+..d...d..+.",
            ".............",
        },
        &.{
            ".............",
            ".+..p...p..+.",
            ".............",
            ".............",
            ".p.........p.",
            ".............",
            "...... ......",
            ".............",
            ".p.........p.",
            ".............",
            ".............",
            ".+..p...p..+.",
            ".............",
        },
        &.{
            ".............",
            ".*.........*.",
            ".............",
            ".............",
            ".............",
            ".............",
            "...... ......",
            ".............",
            ".............",
            ".............",
            ".............",
            ".*.........*.",
            ".............",
        },
    },
};

/// Under a roof of its own. Glass stands in for the water, which no one can carry.
const well: Structure = .{
    .name = "Well",
    .group = .centre,
    .layers = &.{
        &.{
            "kkkkk",
            "kkkkk",
            "kkkkk",
            "kkkkk",
            "kkkkk",
        },
        &.{
            ".....",
            ".kkk.",
            ".kok.",
            ".kkk.",
            ".....",
        },
        &.{
            ".....",
            ".+.+.",
            ".....",
            ".+.+.",
            ".....",
        },
        &.{
            ".....",
            ".+.+.",
            "..*..",
            ".+.+.",
            ".....",
        },
        &.{
            "^^^^^",
            "^^^^^",
            "^^^^^",
            "^^^^^",
            "^^^^^",
        },
        &.{
            "     ",
            " ^^^ ",
            " ^^^ ",
            " ^^^ ",
            "     ",
        },
    },
};

/// A counter under a striped awning, open at the back.
const market_stall: Structure = .{
    .name = "Market stall",
    .group = .centre,
    .layers = &.{
        &.{
            "=====",
            "=====",
            "=====",
            "=====",
            "     ",
        },
        &.{
            "+...+",
            ".c...",
            ".....",
            "+###+",
            ".....",
        },
        &.{
            "+...+",
            ".....",
            ".....",
            "+...+",
            ".....",
        },
        &.{
            "^#^#^",
            "^#^#^",
            "^#^#^",
            "^#^#^",
            "^#^#^",
        },
    },
};

/// A hall behind a bell tower, whose bell is a lamp.
const town_hall: Structure = .{
    .name = "Town hall",
    .group = .centre,
    .layers = &.{
        &.{
            "===========",
            "===========",
            "===========",
            "===========",
            "===========",
            "===========",
            "===========",
            "   =====   ",
            "   =====   ",
            "   =====   ",
            "   =====   ",
            "           ",
        },
        &.{
            "+#########+",
            "#c.......c#",
            "#...ttt...#",
            "#.........#",
            "#.........#",
            "#.........#",
            "+##+...+##+",
            "   #...#   ",
            "   #...#   ",
            "   #...#   ",
            "   +#.#+   ",
            "    ...    ",
        },
        &.{
            "+#o#o#o#o#+",
            "#.........#",
            "#.........#",
            "o.........o",
            "#.........#",
            "#.........#",
            "+o#+...+#o+",
            "   #...#   ",
            "   o...o   ",
            "   #...#   ",
            "   +#.#+   ",
            "    ...    ",
        },
        &.{
            "+#o#o#o#o#+",
            "#.........#",
            "#.........#",
            "o.........o",
            "#.........#",
            "#.........#",
            "+o#+...+#o+",
            "   #...#   ",
            "   o...o   ",
            "   #...#   ",
            "   +#.#+   ",
            "    ...    ",
        },
        &.{
            "+#########+",
            "#....*....#",
            "#.........#",
            "#*.......*#",
            "#.........#",
            "#.........#",
            "+##+###+##+",
            "   #...#   ",
            "   #...#   ",
            "   #...#   ",
            "   +###+   ",
            "           ",
        },
        &.{
            "^^^^^^^^^^^",
            "#.........#",
            "#.........#",
            "#.........#",
            "#.........#",
            "#.........#",
            "^^^+###+^^^",
            "   #...#   ",
            "   #...#   ",
            "   #...#   ",
            "   +#o#+   ",
            "           ",
        },
        &.{
            "           ",
            "^^^^^^^^^^^",
            "#.........#",
            "#.........#",
            "#.........#",
            "^^^^^^^^^^^",
            "   +###+   ",
            "   #...#   ",
            "   #...#   ",
            "   #...#   ",
            "   +###+   ",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "^^^^^^^^^^^",
            "#.........#",
            "^^^^^^^^^^^",
            "           ",
            "   +###+   ",
            "   #===#   ",
            "   #===#   ",
            "   #===#   ",
            "   +###+   ",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "           ",
            "^^^^^^^^^^^",
            "           ",
            "           ",
            "   +...+   ",
            "   .....   ",
            "   .....   ",
            "   .....   ",
            "   +...+   ",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "   +...+   ",
            "   .....   ",
            "   ..*..   ",
            "   .....   ",
            "   +...+   ",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "   ^^^^^   ",
            "   ^^^^^   ",
            "   ^^^^^   ",
            "   ^^^^^   ",
            "   ^^^^^   ",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "    ^^^    ",
            "    ^^^    ",
            "    ^^^    ",
            "           ",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "     ^     ",
            "           ",
            "           ",
            "           ",
        },
    },
};

/// Tables, a counter, and a kitchen with a chimney behind it.
const tavern: Structure = .{
    .name = "Tavern",
    .group = .town,
    .layers = &.{
        &.{
            "           ",
            "===========",
            "===========",
            "===========",
            "===========",
            "===========",
            "===========",
            "===========",
            "===========",
            "===========",
            "           ",
        },
        &.{
            "...........",
            "+#########+",
            "#....tckfk#",
            "#.........#",
            "#.+...###.#",
            "#.........#",
            "#.........#",
            "#.+.....+.#",
            "#.........#",
            "+####.####+",
            "...........",
        },
        &.{
            "...........",
            "+#o#o#####+",
            "#......kkk#",
            "#.........#",
            "o.........o",
            "#.........#",
            "o.........o",
            "#.........#",
            "#.........#",
            "+o#o#.#o#o+",
            "...........",
        },
        &.{
            "^^^^^^^^^^^",
            "+#########+",
            "#....*..k.#",
            "#.........#",
            "#.........#",
            "#*.......*#",
            "#.........#",
            "#.........#",
            "#.........#",
            "+#########+",
            "^^^^^^^^^^^",
        },
        &.{
            "           ",
            "^^^^^^^^^^^",
            "#.......k.#",
            "#.........#",
            "#.........#",
            "#.........#",
            "#.........#",
            "#.........#",
            "#.........#",
            "^^^^^^^^^^^",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "^^^^^^^^k^^",
            "#.........#",
            "#.........#",
            "o.........o",
            "#.........#",
            "#.........#",
            "^^^^^^^^^^^",
            "           ",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "        k  ",
            "^^^^^^^^^^^",
            "#.........#",
            "#.........#",
            "#.........#",
            "^^^^^^^^^^^",
            "           ",
            "           ",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "        k  ",
            "           ",
            "^^^^^^^^^^^",
            "#.........#",
            "^^^^^^^^^^^",
            "           ",
            "           ",
            "           ",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "        k  ",
            "           ",
            "           ",
            "^^^^^^^^^^^",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
        },
        &.{
            "           ",
            "           ",
            "        k  ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
            "           ",
        },
    },
};

/// Pews, tall windows, and a steeple with a light in it.
const chapel: Structure = .{
    .name = "Chapel",
    .group = .town,
    .layers = &.{
        &.{
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "=======",
            "       ",
        },
        &.{
            "+#####+",
            "#..k..#",
            "#.....#",
            "#.....#",
            "#++.++#",
            "#.....#",
            "#++.++#",
            "#.....#",
            "#.....#",
            "+##.##+",
            "  ...  ",
        },
        &.{
            "+#####+",
            "#..*..#",
            "o.....o",
            "#.....#",
            "o.....o",
            "#.....#",
            "o.....o",
            "#.....#",
            "#.....#",
            "+##.##+",
            "  ...  ",
        },
        &.{
            "+##o##+",
            "#.....#",
            "o.....o",
            "#.....#",
            "o.....o",
            "#.....#",
            "o.....o",
            "#.....#",
            "#.....#",
            "+##.##+",
            "  ...  ",
        },
        &.{
            "+##o##+",
            "#.....#",
            "#.....#",
            "#.....#",
            "#.....#",
            "#.....#",
            "#.....#",
            "#.....#",
            "#*...*#",
            "+#####+",
            "       ",
        },
        &.{
            "^##o##^",
            "^.....^",
            "^.....^",
            "^.....^",
            "^.....^",
            "^.....^",
            "^.....^",
            "^.....^",
            "^.....^",
            "^##o##^",
            "       ",
        },
        &.{
            " ^###^ ",
            " ^...^ ",
            " ^...^ ",
            " ^...^ ",
            " ^...^ ",
            " ^...^ ",
            " ^...^ ",
            " ^...^ ",
            " ^...^ ",
            " ^###^ ",
            "       ",
        },
        &.{
            "  ^#^  ",
            "  ^.^  ",
            "  ^.^  ",
            "  ^.^  ",
            "  ^.^  ",
            "  ^.^  ",
            "  ^.^  ",
            "  ###  ",
            "  #.#  ",
            "  ###  ",
            "       ",
        },
        &.{
            "   ^   ",
            "   ^   ",
            "   ^   ",
            "   ^   ",
            "   ^   ",
            "   ^   ",
            "   ^   ",
            "  ###  ",
            "  #=#  ",
            "  ###  ",
            "       ",
        },
        &.{
            "       ",
            "       ",
            "       ",
            "       ",
            "       ",
            "       ",
            "       ",
            "  +.+  ",
            "  .*.  ",
            "  +.+  ",
            "       ",
        },
        &.{
            "       ",
            "       ",
            "       ",
            "       ",
            "       ",
            "       ",
            "       ",
            "  ^^^  ",
            "  ^^^  ",
            "  ^^^  ",
            "       ",
        },
        &.{
            "       ",
            "       ",
            "       ",
            "       ",
            "       ",
            "       ",
            "       ",
            "       ",
            "   ^   ",
            "       ",
            "       ",
        },
    },
};

/// Steps wind up inside to a platform with a parapet.
const watchtower: Structure = .{
    .name = "Watchtower",
    .group = .town,
    .layers = &.{
        &.{
            "       ",
            " kkkkk ",
            " kkkkk ",
            " kkkkk ",
            " kkkkk ",
            " kkkkk ",
            "       ",
            "       ",
        },
        &.{
            "       ",
            " +###+ ",
            " #...# ",
            " #.+.# ",
            " #=..# ",
            " +#.#+ ",
            "   .   ",
            "   .   ",
        },
        &.{
            "       ",
            " +###+ ",
            " #...# ",
            " #=+.# ",
            " #...# ",
            " +#.#+ ",
            "   .   ",
            "   .   ",
        },
        &.{
            "       ",
            " +###+ ",
            " #=..# ",
            " #.+.# ",
            " #...# ",
            " +###+ ",
            "       ",
            "       ",
        },
        &.{
            "       ",
            " +###+ ",
            " #.=.# ",
            " #.+.# ",
            " #...# ",
            " +###+ ",
            "       ",
            "       ",
        },
        &.{
            "       ",
            " +###+ ",
            " #..=# ",
            " o.+.o ",
            " #...# ",
            " +#o#+ ",
            "       ",
            "       ",
        },
        &.{
            "       ",
            " +#o#+ ",
            " #...# ",
            " #.+=# ",
            " #...# ",
            " +###+ ",
            "       ",
            "       ",
        },
        &.{
            "       ",
            " +###+ ",
            " #...# ",
            " #.+.# ",
            " #..=# ",
            " +###+ ",
            "       ",
            "       ",
        },
        &.{
            "       ",
            " +###+ ",
            " #...# ",
            " #.+.# ",
            " #.=.# ",
            " +###+ ",
            "       ",
            "       ",
        },
        &.{
            "=======",
            "=======",
            "=======",
            "====.==",
            "===..==",
            "=======",
            "=======",
            "       ",
        },
        &.{
            "#######",
            "#c....#",
            "#.....#",
            "#..+..#",
            "#.....#",
            "#.....#",
            "#######",
            "       ",
        },
        &.{
            "# # # #",
            " ..... ",
            "#.....#",
            " ..*.. ",
            "#.....#",
            " ..... ",
            "# # # #",
            "       ",
        },
    },
};

/// A way through a wall. It is as deep and, beside the arch, as high as the wall, so the
/// two line up.
const gate: Structure = .{
    .name = "Gate",
    .group = .town,
    .layers = &.{
        &.{
            "kkkkkkkkk",
            "kkkkkkkkk",
            "kkkkkkkkk",
        },
        &.{
            "##+...+##",
            "###...###",
            "##+...+##",
        },
        &.{
            "##+...+##",
            "###...###",
            "##+...+##",
        },
        &.{
            "##+...+##",
            "###...###",
            "##+...+##",
        },
        &.{
            "..=====..",
            "..=====..",
            "##=====##",
        },
        &.{
            "..+...+..",
            ".........",
            "#.#####.#",
        },
        &.{
            "..*...*..",
            ".........",
            "..#.#.#..",
        },
    },
};

/// A wall with a walk behind its battlements, and steps up to it. Side by side they go on
/// as one.
const town_wall: Structure = .{
    .name = "Town wall",
    .group = .town,
    .layers = &.{
        &.{
            "kkkkkkkk",
            "kkkkkkkk",
            "kkkkkkkk",
        },
        &.{
            ".==+...+",
            "........",
            "########",
        },
        &.{
            "..=+...+",
            "........",
            "########",
        },
        &.{
            "...=====",
            "========",
            "########",
        },
        &.{
            "........",
            "........",
            "########",
        },
        &.{
            "........",
            "........",
            "#.#.#.#.",
        },
    },
};

const testing = std.testing;
const Game = @import("Game.zig");
const TestWorld = Game.TestWorld;
const Blueprint = @import("Blueprint.zig");
const Settlements = @import("Settlements.zig");
const Villagers = @import("Villagers.zig");
const Builder = @import("Builder.zig");
const pathfind = @import("pathfind.zig");

const test_corner = [3]i32{ 8, -1, 8 };

/// Puts all of `building` into `world`.
fn testBuild(world: *TestWorld, building: Building, corner: [3]i32) !void {
    var it = building.cells(corner);
    while (it.next()) |cell| {
        const id = if (cell.item) |item| item.block().? else .air;
        try world.setBlock(cell.at[0], cell.at[1], cell.at[2], id);
    }
}

test "every building holds together, and what is in it can be walked to, whichever way it's turned" {
    for (&catalog) |*structure| {
        var counts: [4]usize = @splat(0);
        for (&counts, 0..) |*count, turns| {
            errdefer std.debug.print("{s}, turned {d} times\n", .{ structure.name, turns });
            const building: Building = .{ .structure = structure, .turns = @intCast(turns) };
            var world: TestWorld = .{};
            defer world.deinit();
            try testBuild(&world, building, test_corner);

            // what touches the floor, or something that does
            var held: std.AutoHashMapUnmanaged([3]i32, void) = .empty;
            defer held.deinit(testing.allocator);
            var grew = true;
            while (grew) {
                grew = false;
                var it = building.cells(test_corner);
                while (it.next()) |cell| {
                    if (cell.item == null or held.contains(cell.at)) continue;
                    const holds = cell.floor or for ([_]@Vector(3, i32){
                        .{ 0, -1, 0 },
                        .{ 0, 1, 0 },
                        .{ 1, 0, 0 },
                        .{ -1, 0, 0 },
                        .{ 0, 0, 1 },
                        .{ 0, 0, -1 },
                    }) |d| {
                        if (held.contains(@as(@Vector(3, i32), cell.at) + d)) break true;
                    } else false;
                    if (!holds) continue;
                    try held.put(testing.allocator, cell.at, {});
                    grew = true;
                }
            }

            var finder: pathfind.Finder = .{};
            defer finder.deinit(testing.allocator);
            const size = building.size();
            var it = building.cells(test_corner);
            while (it.next()) |cell| {
                for (cell.at, test_corner, size) |v, low, side| try testing.expect(v >= low and v < low + side);
                const item = cell.item orelse continue;
                count.* += 1;
                try testing.expect(held.contains(cell.at));
                switch (item) {
                    .bed, .chest, .crafting_table, .furnace => {},
                    else => continue,
                }
                const end = try finder.find(testing.allocator, &world, .walk, .{ 0, 0, 0 }, .{ .reach = .{
                    .cell = cell.at,
                    .distance = 2,
                    .sight = true,
                } }, pathfind.default_limit);
                try testing.expectEqual(.found, end);
            }
        }
        for (counts) |count| try testing.expectEqual(counts[0], count);
    }
}

test "the town square goes around a hearth, whichever way it's turned" {
    for (0..4) |turns| {
        var world: TestWorld = .{};
        defer world.deinit();
        var game = try Builder.testSettlement(&world, &.{});
        defer game.deinit();
        const building: Building = .{ .structure = &square, .turns = @intCast(turns) };
        const corner = building.cornerAt(.{ 0, 0, 0 });
        try testing.expectEqual(.planned, try game.blueprint.planBuilding(&game.registry, &world, building, corner));
        // the hearth, and what it stands on
        for ([_]i32{ 0, -1 }) |y| try testing.expectEqual(null, game.blueprint.get(.{ 0, y, 0 }));
        for ([_][3]i32{ .{ 1, -1, 0 }, .{ -6, -1, -6 }, .{ 6, -1, 6 } }) |cell| {
            try testing.expect(game.blueprint.itemAt(&game.registry, cell) != null);
        }
    }
}

test "a building turns as a copy does" {
    var building: Building = .{ .structure = &smithy };
    var copy: Blueprint.Copy = .{ .size = building.size() };
    defer copy.parts.deinit(testing.allocator);
    var it = building.cells(.{ 0, 0, 0 });
    while (it.next()) |cell| if (cell.item) |item| {
        try copy.parts.append(testing.allocator, .{
            .at = @as(@Vector(3, u8), @intCast(@as(@Vector(3, i32), cell.at))),
            .item = item,
        });
    };
    for (0..4) |_| {
        building.turn();
        copy.turn();
        try testing.expectEqual(copy.size, building.size());
        it = building.cells(.{ 0, 0, 0 });
        for (copy.parts.items) |part| {
            const cell = while (it.next()) |cell| {
                if (cell.item != null) break cell;
            } else return error.TestUnexpectedResult;
            try testing.expectEqual(part.item, cell.item.?);
            try testing.expectEqual(Blueprint.partCell(.{ 0, 0, 0 }, part), cell.at);
        }
    }
}

test "builders finish every building from the settlement's chests, and bring the scaffolds back" {
    for (&catalog, 0..) |*structure, i| {
        errdefer std.debug.print("{s}\n", .{structure.name});
        var world: TestWorld = .{};
        defer world.deinit();
        const building: Building = .{ .structure = structure, .turns = @intCast(i % 4) };
        // just what it takes, and scaffolds
        var stock_buf: [27]Stack = undefined;
        var stock: std.ArrayList(Stack) = .initBuffer(&stock_buf);
        var needs_buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
        for (Blueprint.buildingNeeds(building, &needs_buf)) |need| {
            var left = need.count;
            while (left > 0) {
                const n: u8 = @intCast(@min(left, need.item.maxStack()));
                try stock.appendBounded(.of(need.item, n));
                left -= n;
            }
        }
        try stock.appendBounded(.of(.scaffold, 40));
        var game = try Builder.testSettlement(&world, stock.items);
        defer game.deinit();
        for (0..3) |n| {
            _ = try Builder.testVillager(&game, .{ 1.5, 0, 3.5 + 2 * @as(f64, @floatFromInt(n)) }, .builder);
        }
        // softer than stone, to be done sooner
        var ground = building.cells(test_corner);
        while (ground.next()) |cell| {
            if (cell.floor) try world.setBlock(cell.at[0], cell.at[1], cell.at[2], .dirt);
        }
        try testing.expectEqual(.planned, try game.blueprint.planBuilding(&game.registry, &world, building, test_corner));
        for (0..1800) |_| {
            for (0..60) |_| {
                try Villagers.step(&game, &world, 1.0 / 60.0);
                game.stepEntities(&world, 1.0 / 60.0);
            }
            if (game.blueprint.count() == 0 and Builder.stockOf(&game, .scaffold) == 40) break;
        }
        try testing.expectEqual(0, game.blueprint.count());
        try testing.expectEqual(40, Builder.stockOf(&game, .scaffold));
        var beds: usize = 0;
        var it = building.cells(test_corner);
        while (it.next()) |cell| {
            const want = if (cell.item) |item| item.block().? else .air;
            try testing.expectEqual(want, world.getBlock(cell.at[0], cell.at[1], cell.at[2]).?);
            beds += @intFromBool(want == .bed);
        }
        const settlement = game.settlements.at(&game.registry, .{ 0, 0, 0 }).?;
        try testing.expectEqual(beds, Settlements.about(&game.registry, settlement).beds);
    }
}
