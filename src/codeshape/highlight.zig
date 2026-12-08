const std = @import("std");

pub const subordinating_words = [_][]const u8{
    "after", "although", "because", "before",  "if",
    "once",  "since",    "though",  "unless",  "until",
    "when",  "whenever", "where",   "whereas", "which",
    "while", "who",      "whom",    "whose",
};

pub const coordinating_words = [_][]const u8{
    "and", "but", "nor", "or", "so", "yet",
};

pub const adverbial_words = [_][]const u8{
    "also",    "anyway",    "besides",  "furthermore", "however",
    "instead", "meanwhile", "moreover", "otherwise",   "still",
    "then",    "therefore", "thus",
};

pub const negation_words = [_][]const u8{
    "aren't",   "can't",     "cannot", "couldn't", "didn't",  "doesn't",
    "don't",    "hadn't",    "hasn't", "haven't",  "isn't",   "never",
    "no",       "nobody",    "none",   "nor",      "not",     "nothing",
    "nowhere",  "shouldn't", "wasn't", "weren't",  "without", "won't",
    "wouldn't",
};

pub const soft_break_words = [_][]const u8{
    "about", "as", "by", "for",  "from", "in", "into",
    "like",  "of", "on", "than", "that", "to", "with",
};

pub const palette = struct {
    pub const keyword = "\x1b[38;2;196;114;251m";
    pub const negation = "\x1b[38;2;255;77;141m";
    pub const string = "\x1b[38;2;98;192;115m";
    pub const number = "\x1b[38;2;255;178;36m";
    pub const entity = "\x1b[38;2;82;168;255m";
    pub const muted = "\x1b[38;2;111;111;111m";
    pub const guide = "\x1b[38;2;58;58;58m";
    pub const inline_code = "\x1b[38;2;140;210;235m";
    pub const inline_code_bg = "\x1b[48;2;34;40;50m";
    pub const default_fg = "\x1b[39m";
    pub const default_bg = "\x1b[49m";
    pub const bold = "\x1b[1m";
    pub const normal_weight = "\x1b[22m";
    pub const italic = "\x1b[3m";
    pub const no_italic = "\x1b[23m";
    pub const underline = "\x1b[4m";
    pub const no_underline = "\x1b[24m";
    pub const strikethrough = "\x1b[9m";
    pub const no_strikethrough = "\x1b[29m";
};

pub const RowKind = enum {
    prose,
    heading,
    list,
    parenthetical,
    fence,
    code,
    diff,
    table_header,
    table_row,
    rule,
    literal,
    blank,
};

pub const ShapedRow = struct {
    text: []u8,
    kind: RowKind,
    sentence_start: bool = false,
    quote_depth: usize = 0,
};

pub fn utf8SequenceLen(first_byte: u8) usize {
    return std.unicode.utf8ByteSequenceLength(first_byte) catch 1;
}

pub const Grapheme = struct {
    len: usize,
    width: usize,
};

const CodepointRange = struct {
    start: u21,
    end: u21,
};

const combining_mark_ranges = [_]CodepointRange{
    .{ .start = 0x0300, .end = 0x036F },
    .{ .start = 0x0483, .end = 0x0489 },
    .{ .start = 0x0591, .end = 0x05BD },
    .{ .start = 0x05BF, .end = 0x05BF },
    .{ .start = 0x05C1, .end = 0x05C2 },
    .{ .start = 0x05C4, .end = 0x05C5 },
    .{ .start = 0x05C7, .end = 0x05C7 },
    .{ .start = 0x0610, .end = 0x061A },
    .{ .start = 0x064B, .end = 0x065F },
    .{ .start = 0x0670, .end = 0x0670 },
    .{ .start = 0x06D6, .end = 0x06DC },
    .{ .start = 0x06DF, .end = 0x06E4 },
    .{ .start = 0x06E7, .end = 0x06E8 },
    .{ .start = 0x06EA, .end = 0x06ED },
    .{ .start = 0x0711, .end = 0x0711 },
    .{ .start = 0x0730, .end = 0x074A },
    .{ .start = 0x07A6, .end = 0x07B0 },
    .{ .start = 0x07EB, .end = 0x07F3 },
    .{ .start = 0x07FD, .end = 0x07FD },
    .{ .start = 0x0816, .end = 0x0819 },
    .{ .start = 0x081B, .end = 0x0823 },
    .{ .start = 0x0825, .end = 0x0827 },
    .{ .start = 0x0829, .end = 0x082D },
    .{ .start = 0x0859, .end = 0x085B },
    .{ .start = 0x0897, .end = 0x089F },
    .{ .start = 0x08CA, .end = 0x08E1 },
    .{ .start = 0x08E3, .end = 0x0902 },
    .{ .start = 0x093A, .end = 0x093A },
    .{ .start = 0x093C, .end = 0x093C },
    .{ .start = 0x0941, .end = 0x0948 },
    .{ .start = 0x094D, .end = 0x094D },
    .{ .start = 0x0951, .end = 0x0957 },
    .{ .start = 0x0962, .end = 0x0963 },
    .{ .start = 0x0981, .end = 0x0981 },
    .{ .start = 0x09BC, .end = 0x09BC },
    .{ .start = 0x09C1, .end = 0x09C4 },
    .{ .start = 0x09CD, .end = 0x09CD },
    .{ .start = 0x09E2, .end = 0x09E3 },
    .{ .start = 0x09FE, .end = 0x09FE },
    .{ .start = 0x0A01, .end = 0x0A02 },
    .{ .start = 0x0A3C, .end = 0x0A3C },
    .{ .start = 0x0A41, .end = 0x0A42 },
    .{ .start = 0x0A47, .end = 0x0A48 },
    .{ .start = 0x0A4B, .end = 0x0A4D },
    .{ .start = 0x0A51, .end = 0x0A51 },
    .{ .start = 0x0A70, .end = 0x0A71 },
    .{ .start = 0x0A75, .end = 0x0A75 },
    .{ .start = 0x0A81, .end = 0x0A82 },
    .{ .start = 0x0ABC, .end = 0x0ABC },
    .{ .start = 0x0AC1, .end = 0x0AC5 },
    .{ .start = 0x0AC7, .end = 0x0AC8 },
    .{ .start = 0x0ACD, .end = 0x0ACD },
    .{ .start = 0x0AE2, .end = 0x0AE3 },
    .{ .start = 0x0AFA, .end = 0x0AFF },
    .{ .start = 0x0B01, .end = 0x0B01 },
    .{ .start = 0x0B3C, .end = 0x0B3C },
    .{ .start = 0x0B3F, .end = 0x0B3F },
    .{ .start = 0x0B41, .end = 0x0B44 },
    .{ .start = 0x0B4D, .end = 0x0B4D },
    .{ .start = 0x0B55, .end = 0x0B56 },
    .{ .start = 0x0B62, .end = 0x0B63 },
    .{ .start = 0x0B82, .end = 0x0B82 },
    .{ .start = 0x0BC0, .end = 0x0BC0 },
    .{ .start = 0x0BCD, .end = 0x0BCD },
    .{ .start = 0x0C00, .end = 0x0C00 },
    .{ .start = 0x0C04, .end = 0x0C04 },
    .{ .start = 0x0C3C, .end = 0x0C3C },
    .{ .start = 0x0C3E, .end = 0x0C40 },
    .{ .start = 0x0C46, .end = 0x0C48 },
    .{ .start = 0x0C4A, .end = 0x0C4D },
    .{ .start = 0x0C55, .end = 0x0C56 },
    .{ .start = 0x0C62, .end = 0x0C63 },
    .{ .start = 0x0C81, .end = 0x0C81 },
    .{ .start = 0x0CBC, .end = 0x0CBC },
    .{ .start = 0x0CBF, .end = 0x0CBF },
    .{ .start = 0x0CC6, .end = 0x0CC6 },
    .{ .start = 0x0CCC, .end = 0x0CCD },
    .{ .start = 0x0CE2, .end = 0x0CE3 },
    .{ .start = 0x0D00, .end = 0x0D01 },
    .{ .start = 0x0D3B, .end = 0x0D3C },
    .{ .start = 0x0D41, .end = 0x0D44 },
    .{ .start = 0x0D4D, .end = 0x0D4D },
    .{ .start = 0x0D62, .end = 0x0D63 },
    .{ .start = 0x0D81, .end = 0x0D81 },
    .{ .start = 0x0DCA, .end = 0x0DCA },
    .{ .start = 0x0DD2, .end = 0x0DD4 },
    .{ .start = 0x0DD6, .end = 0x0DD6 },
    .{ .start = 0x0E31, .end = 0x0E31 },
    .{ .start = 0x0E34, .end = 0x0E3A },
    .{ .start = 0x0E47, .end = 0x0E4E },
    .{ .start = 0x0EB1, .end = 0x0EB1 },
    .{ .start = 0x0EB4, .end = 0x0EBC },
    .{ .start = 0x0EC8, .end = 0x0ECE },
    .{ .start = 0x0F18, .end = 0x0F19 },
    .{ .start = 0x0F35, .end = 0x0F35 },
    .{ .start = 0x0F37, .end = 0x0F37 },
    .{ .start = 0x0F39, .end = 0x0F39 },
    .{ .start = 0x0F71, .end = 0x0F7E },
    .{ .start = 0x0F80, .end = 0x0F84 },
    .{ .start = 0x0F86, .end = 0x0F87 },
    .{ .start = 0x0F8D, .end = 0x0F97 },
    .{ .start = 0x0F99, .end = 0x0FBC },
    .{ .start = 0x0FC6, .end = 0x0FC6 },
    .{ .start = 0x102D, .end = 0x1030 },
    .{ .start = 0x1032, .end = 0x1037 },
    .{ .start = 0x1039, .end = 0x103A },
    .{ .start = 0x103D, .end = 0x103E },
    .{ .start = 0x1058, .end = 0x1059 },
    .{ .start = 0x105E, .end = 0x1060 },
    .{ .start = 0x1071, .end = 0x1074 },
    .{ .start = 0x1082, .end = 0x1082 },
    .{ .start = 0x1085, .end = 0x1086 },
    .{ .start = 0x108D, .end = 0x108D },
    .{ .start = 0x109D, .end = 0x109D },
    .{ .start = 0x135D, .end = 0x135F },
    .{ .start = 0x1712, .end = 0x1714 },
    .{ .start = 0x1732, .end = 0x1733 },
    .{ .start = 0x1752, .end = 0x1753 },
    .{ .start = 0x1772, .end = 0x1773 },
    .{ .start = 0x17B4, .end = 0x17B5 },
    .{ .start = 0x17B7, .end = 0x17BD },
    .{ .start = 0x17C6, .end = 0x17C6 },
    .{ .start = 0x17C9, .end = 0x17D3 },
    .{ .start = 0x17DD, .end = 0x17DD },
    .{ .start = 0x180B, .end = 0x180D },
    .{ .start = 0x180F, .end = 0x180F },
    .{ .start = 0x1885, .end = 0x1886 },
    .{ .start = 0x18A9, .end = 0x18A9 },
    .{ .start = 0x1920, .end = 0x1922 },
    .{ .start = 0x1927, .end = 0x1928 },
    .{ .start = 0x1932, .end = 0x1932 },
    .{ .start = 0x1939, .end = 0x193B },
    .{ .start = 0x1A17, .end = 0x1A18 },
    .{ .start = 0x1A1B, .end = 0x1A1B },
    .{ .start = 0x1A56, .end = 0x1A56 },
    .{ .start = 0x1A58, .end = 0x1A5E },
    .{ .start = 0x1A60, .end = 0x1A60 },
    .{ .start = 0x1A62, .end = 0x1A62 },
    .{ .start = 0x1A65, .end = 0x1A6C },
    .{ .start = 0x1A73, .end = 0x1A7C },
    .{ .start = 0x1A7F, .end = 0x1A7F },
    .{ .start = 0x1AB0, .end = 0x1ADD },
    .{ .start = 0x1AE0, .end = 0x1AEB },
    .{ .start = 0x1B00, .end = 0x1B03 },
    .{ .start = 0x1B34, .end = 0x1B34 },
    .{ .start = 0x1B36, .end = 0x1B3A },
    .{ .start = 0x1B3C, .end = 0x1B3C },
    .{ .start = 0x1B42, .end = 0x1B42 },
    .{ .start = 0x1B6B, .end = 0x1B73 },
    .{ .start = 0x1B80, .end = 0x1B81 },
    .{ .start = 0x1BA2, .end = 0x1BA5 },
    .{ .start = 0x1BA8, .end = 0x1BA9 },
    .{ .start = 0x1BAB, .end = 0x1BAD },
    .{ .start = 0x1BE6, .end = 0x1BE6 },
    .{ .start = 0x1BE8, .end = 0x1BE9 },
    .{ .start = 0x1BED, .end = 0x1BED },
    .{ .start = 0x1BEF, .end = 0x1BF1 },
    .{ .start = 0x1C2C, .end = 0x1C33 },
    .{ .start = 0x1C36, .end = 0x1C37 },
    .{ .start = 0x1CD0, .end = 0x1CD2 },
    .{ .start = 0x1CD4, .end = 0x1CE0 },
    .{ .start = 0x1CE2, .end = 0x1CE8 },
    .{ .start = 0x1CED, .end = 0x1CED },
    .{ .start = 0x1CF4, .end = 0x1CF4 },
    .{ .start = 0x1CF8, .end = 0x1CF9 },
    .{ .start = 0x1DC0, .end = 0x1DFF },
    .{ .start = 0x20D0, .end = 0x20F0 },
    .{ .start = 0x2CEF, .end = 0x2CF1 },
    .{ .start = 0x2D7F, .end = 0x2D7F },
    .{ .start = 0x2DE0, .end = 0x2DFF },
    .{ .start = 0x302A, .end = 0x302D },
    .{ .start = 0x3099, .end = 0x309A },
    .{ .start = 0xA66F, .end = 0xA672 },
    .{ .start = 0xA674, .end = 0xA67D },
    .{ .start = 0xA69E, .end = 0xA69F },
    .{ .start = 0xA6F0, .end = 0xA6F1 },
    .{ .start = 0xA802, .end = 0xA802 },
    .{ .start = 0xA806, .end = 0xA806 },
    .{ .start = 0xA80B, .end = 0xA80B },
    .{ .start = 0xA825, .end = 0xA826 },
    .{ .start = 0xA82C, .end = 0xA82C },
    .{ .start = 0xA8C4, .end = 0xA8C5 },
    .{ .start = 0xA8E0, .end = 0xA8F1 },
    .{ .start = 0xA8FF, .end = 0xA8FF },
    .{ .start = 0xA926, .end = 0xA92D },
    .{ .start = 0xA947, .end = 0xA951 },
    .{ .start = 0xA980, .end = 0xA982 },
    .{ .start = 0xA9B3, .end = 0xA9B3 },
    .{ .start = 0xA9B6, .end = 0xA9B9 },
    .{ .start = 0xA9BC, .end = 0xA9BD },
    .{ .start = 0xA9E5, .end = 0xA9E5 },
    .{ .start = 0xAA29, .end = 0xAA2E },
    .{ .start = 0xAA31, .end = 0xAA32 },
    .{ .start = 0xAA35, .end = 0xAA36 },
    .{ .start = 0xAA43, .end = 0xAA43 },
    .{ .start = 0xAA4C, .end = 0xAA4C },
    .{ .start = 0xAA7C, .end = 0xAA7C },
    .{ .start = 0xAAB0, .end = 0xAAB0 },
    .{ .start = 0xAAB2, .end = 0xAAB4 },
    .{ .start = 0xAAB7, .end = 0xAAB8 },
    .{ .start = 0xAABE, .end = 0xAABF },
    .{ .start = 0xAAC1, .end = 0xAAC1 },
    .{ .start = 0xAAEC, .end = 0xAAED },
    .{ .start = 0xAAF6, .end = 0xAAF6 },
    .{ .start = 0xABE5, .end = 0xABE5 },
    .{ .start = 0xABE8, .end = 0xABE8 },
    .{ .start = 0xABED, .end = 0xABED },
    .{ .start = 0xFB1E, .end = 0xFB1E },
    .{ .start = 0xFE00, .end = 0xFE0F },
    .{ .start = 0xFE20, .end = 0xFE2F },
    .{ .start = 0x101FD, .end = 0x101FD },
    .{ .start = 0x102E0, .end = 0x102E0 },
    .{ .start = 0x10376, .end = 0x1037A },
    .{ .start = 0x10A01, .end = 0x10A03 },
    .{ .start = 0x10A05, .end = 0x10A06 },
    .{ .start = 0x10A0C, .end = 0x10A0F },
    .{ .start = 0x10A38, .end = 0x10A3A },
    .{ .start = 0x10A3F, .end = 0x10A3F },
    .{ .start = 0x10AE5, .end = 0x10AE6 },
    .{ .start = 0x10D24, .end = 0x10D27 },
    .{ .start = 0x10D69, .end = 0x10D6D },
    .{ .start = 0x10EAB, .end = 0x10EAC },
    .{ .start = 0x10EFA, .end = 0x10EFF },
    .{ .start = 0x10F46, .end = 0x10F50 },
    .{ .start = 0x10F82, .end = 0x10F85 },
    .{ .start = 0x11001, .end = 0x11001 },
    .{ .start = 0x11038, .end = 0x11046 },
    .{ .start = 0x11070, .end = 0x11070 },
    .{ .start = 0x11073, .end = 0x11074 },
    .{ .start = 0x1107F, .end = 0x11081 },
    .{ .start = 0x110B3, .end = 0x110B6 },
    .{ .start = 0x110B9, .end = 0x110BA },
    .{ .start = 0x110C2, .end = 0x110C2 },
    .{ .start = 0x11100, .end = 0x11102 },
    .{ .start = 0x11127, .end = 0x1112B },
    .{ .start = 0x1112D, .end = 0x11134 },
    .{ .start = 0x11173, .end = 0x11173 },
    .{ .start = 0x11180, .end = 0x11181 },
    .{ .start = 0x111B6, .end = 0x111BE },
    .{ .start = 0x111C9, .end = 0x111CC },
    .{ .start = 0x111CF, .end = 0x111CF },
    .{ .start = 0x1122F, .end = 0x11231 },
    .{ .start = 0x11234, .end = 0x11234 },
    .{ .start = 0x11236, .end = 0x11237 },
    .{ .start = 0x1123E, .end = 0x1123E },
    .{ .start = 0x11241, .end = 0x11241 },
    .{ .start = 0x112DF, .end = 0x112DF },
    .{ .start = 0x112E3, .end = 0x112EA },
    .{ .start = 0x11300, .end = 0x11301 },
    .{ .start = 0x1133B, .end = 0x1133C },
    .{ .start = 0x11340, .end = 0x11340 },
    .{ .start = 0x11366, .end = 0x1136C },
    .{ .start = 0x11370, .end = 0x11374 },
    .{ .start = 0x113BB, .end = 0x113C0 },
    .{ .start = 0x113CE, .end = 0x113CE },
    .{ .start = 0x113D0, .end = 0x113D0 },
    .{ .start = 0x113D2, .end = 0x113D2 },
    .{ .start = 0x113E1, .end = 0x113E2 },
    .{ .start = 0x11438, .end = 0x1143F },
    .{ .start = 0x11442, .end = 0x11444 },
    .{ .start = 0x11446, .end = 0x11446 },
    .{ .start = 0x1145E, .end = 0x1145E },
    .{ .start = 0x114B3, .end = 0x114B8 },
    .{ .start = 0x114BA, .end = 0x114BA },
    .{ .start = 0x114BF, .end = 0x114C0 },
    .{ .start = 0x114C2, .end = 0x114C3 },
    .{ .start = 0x115B2, .end = 0x115B5 },
    .{ .start = 0x115BC, .end = 0x115BD },
    .{ .start = 0x115BF, .end = 0x115C0 },
    .{ .start = 0x115DC, .end = 0x115DD },
    .{ .start = 0x11633, .end = 0x1163A },
    .{ .start = 0x1163D, .end = 0x1163D },
    .{ .start = 0x1163F, .end = 0x11640 },
    .{ .start = 0x116AB, .end = 0x116AB },
    .{ .start = 0x116AD, .end = 0x116AD },
    .{ .start = 0x116B0, .end = 0x116B5 },
    .{ .start = 0x116B7, .end = 0x116B7 },
    .{ .start = 0x1171D, .end = 0x1171D },
    .{ .start = 0x1171F, .end = 0x1171F },
    .{ .start = 0x11722, .end = 0x11725 },
    .{ .start = 0x11727, .end = 0x1172B },
    .{ .start = 0x1182F, .end = 0x11837 },
    .{ .start = 0x11839, .end = 0x1183A },
    .{ .start = 0x1193B, .end = 0x1193C },
    .{ .start = 0x1193E, .end = 0x1193E },
    .{ .start = 0x11943, .end = 0x11943 },
    .{ .start = 0x119D4, .end = 0x119D7 },
    .{ .start = 0x119DA, .end = 0x119DB },
    .{ .start = 0x119E0, .end = 0x119E0 },
    .{ .start = 0x11A01, .end = 0x11A0A },
    .{ .start = 0x11A33, .end = 0x11A38 },
    .{ .start = 0x11A3B, .end = 0x11A3E },
    .{ .start = 0x11A47, .end = 0x11A47 },
    .{ .start = 0x11A51, .end = 0x11A56 },
    .{ .start = 0x11A59, .end = 0x11A5B },
    .{ .start = 0x11A8A, .end = 0x11A96 },
    .{ .start = 0x11A98, .end = 0x11A99 },
    .{ .start = 0x11B60, .end = 0x11B60 },
    .{ .start = 0x11B62, .end = 0x11B64 },
    .{ .start = 0x11B66, .end = 0x11B66 },
    .{ .start = 0x11C30, .end = 0x11C36 },
    .{ .start = 0x11C38, .end = 0x11C3D },
    .{ .start = 0x11C3F, .end = 0x11C3F },
    .{ .start = 0x11C92, .end = 0x11CA7 },
    .{ .start = 0x11CAA, .end = 0x11CB0 },
    .{ .start = 0x11CB2, .end = 0x11CB3 },
    .{ .start = 0x11CB5, .end = 0x11CB6 },
    .{ .start = 0x11D31, .end = 0x11D36 },
    .{ .start = 0x11D3A, .end = 0x11D3A },
    .{ .start = 0x11D3C, .end = 0x11D3D },
    .{ .start = 0x11D3F, .end = 0x11D45 },
    .{ .start = 0x11D47, .end = 0x11D47 },
    .{ .start = 0x11D90, .end = 0x11D91 },
    .{ .start = 0x11D95, .end = 0x11D95 },
    .{ .start = 0x11D97, .end = 0x11D97 },
    .{ .start = 0x11EF3, .end = 0x11EF4 },
    .{ .start = 0x11F00, .end = 0x11F01 },
    .{ .start = 0x11F36, .end = 0x11F3A },
    .{ .start = 0x11F40, .end = 0x11F40 },
    .{ .start = 0x11F42, .end = 0x11F42 },
    .{ .start = 0x11F5A, .end = 0x11F5A },
    .{ .start = 0x13440, .end = 0x13440 },
    .{ .start = 0x13447, .end = 0x13455 },
    .{ .start = 0x1611E, .end = 0x16129 },
    .{ .start = 0x1612D, .end = 0x1612F },
    .{ .start = 0x16AF0, .end = 0x16AF4 },
    .{ .start = 0x16B30, .end = 0x16B36 },
    .{ .start = 0x16F4F, .end = 0x16F4F },
    .{ .start = 0x16F8F, .end = 0x16F92 },
    .{ .start = 0x16FE4, .end = 0x16FE4 },
    .{ .start = 0x1BC9D, .end = 0x1BC9E },
    .{ .start = 0x1CF00, .end = 0x1CF2D },
    .{ .start = 0x1CF30, .end = 0x1CF46 },
    .{ .start = 0x1D167, .end = 0x1D169 },
    .{ .start = 0x1D17B, .end = 0x1D182 },
    .{ .start = 0x1D185, .end = 0x1D18B },
    .{ .start = 0x1D1AA, .end = 0x1D1AD },
    .{ .start = 0x1D242, .end = 0x1D244 },
    .{ .start = 0x1DA00, .end = 0x1DA36 },
    .{ .start = 0x1DA3B, .end = 0x1DA6C },
    .{ .start = 0x1DA75, .end = 0x1DA75 },
    .{ .start = 0x1DA84, .end = 0x1DA84 },
    .{ .start = 0x1DA9B, .end = 0x1DA9F },
    .{ .start = 0x1DAA1, .end = 0x1DAAF },
    .{ .start = 0x1E000, .end = 0x1E006 },
    .{ .start = 0x1E008, .end = 0x1E018 },
    .{ .start = 0x1E01B, .end = 0x1E021 },
    .{ .start = 0x1E023, .end = 0x1E024 },
    .{ .start = 0x1E026, .end = 0x1E02A },
    .{ .start = 0x1E08F, .end = 0x1E08F },
    .{ .start = 0x1E130, .end = 0x1E136 },
    .{ .start = 0x1E2AE, .end = 0x1E2AE },
    .{ .start = 0x1E2EC, .end = 0x1E2EF },
    .{ .start = 0x1E4EC, .end = 0x1E4EF },
    .{ .start = 0x1E5EE, .end = 0x1E5EF },
    .{ .start = 0x1E6E3, .end = 0x1E6E3 },
    .{ .start = 0x1E6E6, .end = 0x1E6E6 },
    .{ .start = 0x1E6EE, .end = 0x1E6EF },
    .{ .start = 0x1E6F5, .end = 0x1E6F5 },
    .{ .start = 0x1E8D0, .end = 0x1E8D6 },
    .{ .start = 0x1E944, .end = 0x1E94A },
    .{ .start = 0xE0100, .end = 0xE01EF },
};

fn isCombiningMark(cp: u21) bool {
    if (cp < 0x0300) return false;
    var lo: usize = 0;
    var hi: usize = combining_mark_ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = combining_mark_ranges[mid];
        if (cp < r.start) {
            hi = mid;
        } else if (cp > r.end) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

fn isVariationSelector(cp: u21) bool {
    return cp == 0xFE0E or cp == 0xFE0F or (cp >= 0xE0100 and cp <= 0xE01EF);
}

fn isSkinToneModifier(cp: u21) bool {
    return cp >= 0x1F3FB and cp <= 0x1F3FF;
}

fn isRegionalIndicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

pub fn codepointWidth(codepoint: u21) usize {
    if (codepoint == 0) return 0;
    if (codepoint >= 0xE000 and codepoint <= 0xE003) return 0;
    if (codepoint == 0x200D or isVariationSelector(codepoint) or isCombiningMark(codepoint) or isSkinToneModifier(codepoint)) return 0;
    if (codepoint >= 0x1100 and codepoint <= 0x115F) return 2;
    if (codepoint >= 0x2E80 and codepoint <= 0x303E) return 2;
    if (codepoint >= 0x3041 and codepoint <= 0xA4CF) return 2;
    if (codepoint >= 0xAC00 and codepoint <= 0xD7A3) return 2;
    if (codepoint >= 0xF900 and codepoint <= 0xFAFF) return 2;
    if (codepoint >= 0xFE10 and codepoint <= 0xFE6F) return 2;
    if (codepoint >= 0xFF00 and codepoint <= 0xFF60) return 2;
    if (codepoint >= 0xFFE0 and codepoint <= 0xFFE6) return 2;
    if (codepoint >= 0x1F300 and codepoint <= 0x1FAFF) return 2;
    if (codepoint >= 0x20000 and codepoint <= 0x3FFFD) return 2;
    return 1;
}

pub fn escapeSequenceLen(text: []const u8, start: usize) usize {
    if (start + 1 >= text.len or text[start] != 0x1b) return 0;

    if (text[start + 1] == '[') {
        var index = start + 2;
        while (index < text.len) : (index += 1) {
            if (text[index] >= 0x40 and text[index] <= 0x7E) {
                return (index + 1) - start;
            }
        }
        return text.len - start;
    }

    if (text[start + 1] == ']') {
        var index = start + 2;
        while (index < text.len) : (index += 1) {
            if (text[index] == 0x07) {
                return (index + 1) - start;
            }
            if (text[index] == 0x1b and index + 1 < text.len and text[index + 1] == '\\') {
                return (index + 2) - start;
            }
        }
        return text.len - start;
    }

    return 0;
}

pub const Osc8Kind = enum {
    none,
    open,
    close,
};

pub fn extractOsc8Uri(seq: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, seq, "\x1b]8;")) return null;
    const without_prefix = seq[4..];
    const body = if (std.mem.endsWith(u8, without_prefix, "\x1b\\"))
        without_prefix[0 .. without_prefix.len - 2]
    else if (std.mem.endsWith(u8, without_prefix, "\x07"))
        without_prefix[0 .. without_prefix.len - 1]
    else
        without_prefix;
    const sep = std.mem.indexOfScalar(u8, body, ';') orelse return null;
    return body[sep + 1 ..];
}

pub fn classifyOsc8(seq: []const u8) Osc8Kind {
    const uri = extractOsc8Uri(seq) orelse return .none;
    return if (uri.len == 0) .close else .open;
}

pub const RowScan = struct {
    cols: usize,
    unclosed_osc8: bool,
};

fn mayStartGraphemeExtender(text: []const u8, index: usize) bool {
    return text[index] >= 0xCC;
}

pub fn graphemeExtenderTailLen(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and mayStartGraphemeExtender(text, end)) {
        const step = utf8SequenceLen(text[end]);
        if (end + step > text.len) break;
        const cp = std.unicode.utf8Decode(text[end .. end + step]) catch break;
        if (cp == 0x200D) {
            end += step;
            if (end < text.len and text[end] >= 0x80) {
                const jstep = utf8SequenceLen(text[end]);
                if (end + jstep <= text.len) {
                    _ = std.unicode.utf8Decode(text[end .. end + jstep]) catch break;
                    end += jstep;
                }
            }
            continue;
        }
        if (isCombiningMark(cp) or isVariationSelector(cp) or isSkinToneModifier(cp)) {
            end += step;
            continue;
        }
        break;
    }
    return end - start;
}

fn isKeycapBase(b: u8) bool {
    return b == '#' or b == '*' or (b >= '0' and b <= '9');
}

fn hasKeycapEnclosingMark(ext_bytes: []const u8) bool {
    const keycap_mark = "\u{20E3}";
    const vs16 = "\u{FE0F}";
    if (std.mem.startsWith(u8, ext_bytes, keycap_mark)) return true;
    return std.mem.startsWith(u8, ext_bytes, vs16) and
        std.mem.startsWith(u8, ext_bytes[vs16.len..], keycap_mark);
}

pub fn nextGrapheme(text: []const u8, start: usize) Grapheme {
    const b = text[start];
    if (b < 0x80) {
        const base_width: usize = if (b == 0) 0 else 1;
        const next = start + 1;
        if (next < text.len and text[next] >= 0x80) {
            const ext = graphemeExtenderTailLen(text, next);
            const width: usize = if (isKeycapBase(b) and hasKeycapEnclosingMark(text[next .. next + ext]))
                2
            else
                base_width;
            return .{ .len = 1 + ext, .width = width };
        }
        return .{ .len = 1, .width = base_width };
    }

    const step = utf8SequenceLen(b);
    if (start + step > text.len) return .{ .len = 1, .width = 1 };
    const cp0 = std.unicode.utf8Decode(text[start .. start + step]) catch return .{ .len = 1, .width = 1 };

    var end = start + step;
    var width = codepointWidth(cp0);

    if (isRegionalIndicator(cp0) and end < text.len and text[end] >= 0x80) {
        const next_step = utf8SequenceLen(text[end]);
        if (end + next_step <= text.len) {
            if (std.unicode.utf8Decode(text[end .. end + next_step])) |next_cp| {
                if (isRegionalIndicator(next_cp)) {
                    end += next_step;
                    width = 2;
                }
            } else |_| {}
        }
    }

    while (end < text.len and mayStartGraphemeExtender(text, end)) {
        const next_step = utf8SequenceLen(text[end]);
        if (end + next_step > text.len) break;
        const next_cp = std.unicode.utf8Decode(text[end .. end + next_step]) catch break;
        if (next_cp == 0x200D) {
            end += next_step;
            if (end < text.len and text[end] >= 0x80) {
                const jstep = utf8SequenceLen(text[end]);
                if (end + jstep <= text.len) {
                    const jcp = std.unicode.utf8Decode(text[end .. end + jstep]) catch break;
                    if (width == 0) width = codepointWidth(jcp);
                    end += jstep;
                }
            }
            continue;
        }
        if (isCombiningMark(next_cp) or isVariationSelector(next_cp) or isSkinToneModifier(next_cp)) {
            if (next_cp == 0xFE0F and width == 1 and cp0 >= 0x2300) {
                width = 2;
            }
            end += next_step;
            continue;
        }
        break;
    }

    return .{ .len = end - start, .width = width };
}

pub fn displayWidth(text: []const u8) usize {
    return scanDisplay(text, false).cols;
}

pub fn scanDisplayRow(text: []const u8) RowScan {
    return scanDisplay(text, true);
}

fn scanDisplay(text: []const u8, comptime track_hyperlinks: bool) RowScan {
    var result: RowScan = .{ .cols = 0, .unclosed_osc8 = false };
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte == 0x1b) {
            const esc_len = escapeSequenceLen(text, index);
            if (esc_len > 0) {
                if (track_hyperlinks) {
                    switch (classifyOsc8(text[index .. index + esc_len])) {
                        .open => result.unclosed_osc8 = true,
                        .close => result.unclosed_osc8 = false,
                        .none => {},
                    }
                }
                index += esc_len;
                continue;
            }
        }
        if (byte < 0x80 and (index + 1 >= text.len or text[index + 1] < 0x80)) {
            if (byte != 0) result.cols += 1;
            index += 1;
        } else {
            const grapheme = nextGrapheme(text, index);
            result.cols += grapheme.width;
            index += grapheme.len;
        }
    }
    return result;
}

pub fn stripInlineCodeDelimiters(span: []const u8) []const u8 {
    var ticks: usize = 0;
    while (ticks < span.len and span[ticks] == '`') : (ticks += 1) {}
    if (ticks == 0 or span.len < ticks * 2) return span;
    var inner = span[ticks .. span.len - ticks];
    if (inner.len >= 2 and inner[0] == ' ' and inner[inner.len - 1] == ' ') {
        var all_spaces = true;
        for (inner) |ch| {
            if (ch != ' ') {
                all_spaces = false;
                break;
            }
        }
        if (!all_spaces) {
            inner = inner[1 .. inner.len - 1];
        }
    }
    return inner;
}

pub fn renderedProseWidth(text: []const u8) usize {
    var cols: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte == '\\' and index + 1 < text.len and isEscapableMarkdownChar(text[index + 1])) {
            cols += 1;
            index += 2;
            continue;
        }
        if (byte == '`') {
            if (findClosingBacktick(text, index)) |close_end| {
                cols += displayWidth(stripInlineCodeDelimiters(text[index..close_end]));
                index = close_end;
                continue;
            }
            const start = index;
            while (index < text.len and text[index] == '`') : (index += 1) {}
            cols += index - start;
            continue;
        }
        if (matchEmphasisSpan(text, index)) |span| {
            cols += renderedProseWidth(text[span.inner_start..span.inner_end]);
            index = span.next_index;
            continue;
        }
        if (byte == '!' and index + 1 < text.len and text[index + 1] == '[') {
            if (matchMarkdownImage(text, index)) |img| {
                const alt = text[img.label_start..img.label_end];
                cols += if (alt.len > 0) renderedProseWidth(alt) else "image".len;
                index = img.end;
                continue;
            }
        }
        if (byte == '[') {
            if (matchMarkdownLink(text, index)) |link| {
                cols += renderedProseWidth(text[link.label_start..link.label_end]);
                index = link.end;
                continue;
            }
        }
        if (byte == '<') {
            if (matchAutolink(text, index)) |auto| {
                cols += displayWidth(text[auto.url_start..auto.url_end]);
                index = auto.end;
                continue;
            }
        }
        if (byte < 0x80 and byte != 0x1b and (index + 1 >= text.len or text[index + 1] < 0x80)) {
            if (byte != 0) cols += 1;
            index += 1;
            continue;
        }
        const grapheme = nextGrapheme(text, index);
        cols += grapheme.width;
        index += grapheme.len;
    }
    return cols;
}

pub fn nextColumnEnd(text: []const u8, max_cols: usize) usize {
    var index: usize = 0;
    var cols: usize = 0;
    while (index < text.len) {
        const g = nextGrapheme(text, index);
        if (cols > 0 and cols + g.width > max_cols) break;
        if (cols == 0 and g.width > max_cols) return index + g.len;
        cols += g.width;
        index += g.len;
    }
    if (index == 0 and text.len > 0) return 1;
    return index;
}

pub fn stripAnsi(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var index: usize = 0;
    while (index < text.len) {
        const esc_len = escapeSequenceLen(text, index);
        if (esc_len > 0) {
            index += esc_len;
            continue;
        }
        try out.append(allocator, text[index]);
        index += 1;
    }
    return out.toOwnedSlice(allocator);
}

pub fn findClosingBacktick(text: []const u8, open_start: usize) ?usize {
    var ticks: usize = 0;
    while (open_start + ticks < text.len and text[open_start + ticks] == '`') : (ticks += 1) {}
    if (ticks == 0) return null;

    var scan = open_start + ticks;
    while (scan < text.len) {
        if (text[scan] == '`') {
            var close_ticks: usize = 0;
            while (scan + close_ticks < text.len and text[scan + close_ticks] == '`') : (close_ticks += 1) {}
            if (close_ticks == ticks) return scan + close_ticks;
            scan += close_ticks;
        } else {
            scan += 1;
        }
    }
    return null;
}

pub const MarkdownLink = struct {
    label_start: usize,
    label_end: usize,
    url_start: usize,
    url_end: usize,
    end: usize,
};

fn matchBracketedUrl(text: []const u8, open_bracket: usize, require_label: bool) ?MarkdownLink {
    if (open_bracket >= text.len or text[open_bracket] != '[') return null;

    var scan = open_bracket + 1;
    while (scan < text.len and text[scan] != ']' and text[scan] != '\n') : (scan += 1) {}
    if (require_label and scan <= open_bracket + 1) return null;
    if (scan + 2 >= text.len or text[scan] != ']' or text[scan + 1] != '(') return null;

    const label_end = scan;
    const url_start = scan + 2;
    scan = url_start;
    var depth: usize = 1;
    while (scan < text.len and text[scan] != '\n') : (scan += 1) {
        if (text[scan] == '(') {
            depth += 1;
        } else if (text[scan] == ')') {
            depth -= 1;
            if (depth == 0) {
                if (scan == url_start) return null;
                return .{
                    .label_start = open_bracket + 1,
                    .label_end = label_end,
                    .url_start = url_start,
                    .url_end = scan,
                    .end = scan + 1,
                };
            }
        }
    }
    return null;
}

pub fn matchMarkdownLink(text: []const u8, start: usize) ?MarkdownLink {
    return matchBracketedUrl(text, start, true);
}

pub fn matchMarkdownImage(text: []const u8, start: usize) ?MarkdownLink {
    if (start + 3 >= text.len or text[start] != '!' or text[start + 1] != '[') return null;
    return matchBracketedUrl(text, start + 1, false);
}

pub fn normalizeWord(word: []const u8, buf: []u8) ?[]const u8 {
    var raw_len: usize = 0;
    var index: usize = 0;
    while (index < word.len) {
        if (std.mem.startsWith(u8, word[index..], "’")) {
            if (raw_len >= buf.len) return null;
            buf[raw_len] = '\'';
            raw_len += 1;
            index += "’".len;
        } else {
            if (raw_len >= buf.len) return null;
            buf[raw_len] = std.ascii.toLower(word[index]);
            raw_len += 1;
            index += 1;
        }
    }

    var start: usize = 0;
    while (start < raw_len and !std.ascii.isAlphabetic(buf[start])) : (start += 1) {}
    var end = raw_len;
    while (end > start and !std.ascii.isAlphabetic(buf[end - 1]) and buf[end - 1] != '\'') : (end -= 1) {}
    if (end <= start) return null;
    return buf[start..end];
}

pub fn containsWord(list: []const []const u8, candidate: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, candidate)) return true;
    }
    return false;
}

pub fn balanceInlineSpans(allocator: std.mem.Allocator, rows: []ShapedRow) error{OutOfMemory}!void {
    var index: usize = 0;
    while (index < rows.len) {
        if (!isProseSpanRow(rows[index])) {
            index += 1;
            continue;
        }
        const block_start = index;
        const depth = rows[index].quote_depth;
        index += 1;
        while (index < rows.len and isProseContinuationRow(rows[index], depth)) : (index += 1) {}

        if (index - block_start > 1) {
            try balanceBlockSpans(allocator, rows[block_start..index]);
        }
    }
}

fn isProseSpanRow(row: ShapedRow) bool {
    return switch (row.kind) {
        .prose, .parenthetical, .list, .heading => true,
        else => false,
    };
}

fn isProseContinuationRow(row: ShapedRow, quote_depth: usize) bool {
    if (row.quote_depth != quote_depth) return false;
    return switch (row.kind) {
        .prose, .parenthetical => true,
        .list => !row.sentence_start,
        else => false,
    };
}

fn rowBodyStart(row: ShapedRow) usize {
    const text = row.text;
    var pos: usize = 0;
    while (pos < text.len and text[pos] == ' ') : (pos += 1) {}

    if (row.kind == .heading) {
        var hashes: usize = 0;
        while (pos + hashes < text.len and hashes < 6 and text[pos + hashes] == '#') : (hashes += 1) {}
        if (hashes >= 1 and pos + hashes < text.len and text[pos + hashes] == ' ') {
            return pos + hashes + 1;
        }
        return pos;
    }

    if (row.kind == .list and row.sentence_start) {
        const rest = text[pos..];
        const space_idx = std.mem.indexOfScalar(u8, rest, ' ') orelse return pos;
        var after = pos + space_idx + 1;
        if (after + 4 <= text.len and
            (std.mem.startsWith(u8, text[after..], "[ ] ") or
                std.mem.startsWith(u8, text[after..], "[x] ") or
                std.mem.startsWith(u8, text[after..], "[X] ")))
        {
            after += 4;
        }
        return after;
    }

    return pos;
}

const inline_delims = [_][]const u8{ "***", "___", "**", "__", "~~", "*", "_" };

fn isUnderscoreDelim(delim: []const u8) bool {
    return delim.len > 0 and delim[0] == '_';
}

fn isOpeningDelimAt(body: []const u8, idx: usize, delim: []const u8) bool {
    if (!std.mem.startsWith(u8, body[idx..], delim)) return false;
    const after = idx + delim.len;
    if (after >= body.len or std.ascii.isWhitespace(body[after])) return false;
    if (delim.len == 1 and body[after] == delim[0]) return false;
    if (isUnderscoreDelim(delim) and idx > 0 and isCodeIdentChar(body[idx - 1])) return false;
    return true;
}

fn isClosingDelimAt(body: []const u8, idx: usize, delim: []const u8) bool {
    if (idx == 0 or !std.mem.startsWith(u8, body[idx..], delim)) return false;
    if (std.ascii.isWhitespace(body[idx - 1])) return false;
    const after = idx + delim.len;
    if (isUnderscoreDelim(delim) and after < body.len and isCodeIdentChar(body[after])) return false;
    return true;
}

fn skipNonEmphasisToken(body: []const u8, idx: usize) ?usize {
    const byte = body[idx];
    if (byte == '\\' and idx + 1 < body.len) return idx + 2;
    if (byte == '`') {
        if (findClosingBacktick(body, idx)) |close_end| return close_end;
        var end = idx;
        while (end < body.len and body[end] == '`') : (end += 1) {}
        return end;
    }
    if (byte == '!' and idx + 1 < body.len and body[idx + 1] == '[') {
        if (matchMarkdownImage(body, idx)) |img| return img.end;
    }
    if (byte == '[') {
        if (matchMarkdownLink(body, idx)) |link| return link.end;
    }
    if (byte == '<') {
        if (matchAutolink(body, idx)) |auto| return auto.end;
    }
    return null;
}

fn matchSameLineSpan(body: []const u8, idx: usize) ?usize {
    const span = matchEmphasisSpan(body, idx) orelse return null;
    return span.next_index;
}

fn hasClosingDelimInLaterRows(later_rows: []const ShapedRow, delim: []const u8) bool {
    for (later_rows) |row| {
        const body = row.text[rowBodyStart(row)..];
        var idx: usize = 0;
        while (idx < body.len) {
            if (skipNonEmphasisToken(body, idx)) |next| {
                idx = next;
                continue;
            }
            if (matchSameLineSpan(body, idx)) |next| {
                idx = next;
                continue;
            }
            if (isClosingDelimAt(body, idx, delim)) return true;
            idx += 1;
        }
    }
    return false;
}

fn balanceBlockSpans(allocator: std.mem.Allocator, block: []ShapedRow) error{OutOfMemory}!void {
    var open_delim: ?[]const u8 = null;

    for (block, 0..) |*row, r| {
        const body_start = rowBodyStart(row.*);
        const body = row.text[body_start..];
        const had_open = open_delim;

        var idx: usize = 0;
        while (idx < body.len) {
            if (skipNonEmphasisToken(body, idx)) |next| {
                idx = next;
                continue;
            }
            if (open_delim) |delim| {
                if (isClosingDelimAt(body, idx, delim)) {
                    open_delim = null;
                    idx += delim.len;
                    continue;
                }
                idx += 1;
                continue;
            }
            if (matchSameLineSpan(body, idx)) |next| {
                idx = next;
                continue;
            }
            var opened = false;
            for (inline_delims) |delim| {
                if (isOpeningDelimAt(body, idx, delim) and hasClosingDelimInLaterRows(block[r + 1 ..], delim)) {
                    open_delim = delim;
                    idx += delim.len;
                    opened = true;
                    break;
                }
            }
            if (!opened) idx += 1;
        }

        if (had_open != null or open_delim != null) {
            const prefix = row.text[0..body_start];
            const open_insert = had_open orelse "";
            const close_insert = open_delim orelse "";
            const updated = try std.mem.concat(allocator, u8, &.{ prefix, open_insert, body, close_insert });
            allocator.free(row.text);
            row.text = updated;
        }
    }
}

pub const HighlightOptions = struct {
    calm_prose: bool = false,
};

pub fn highlightRow(allocator: std.mem.Allocator, row: ShapedRow) error{OutOfMemory}![]u8 {
    return highlightRowWithOptions(allocator, &row, .{});
}

pub fn highlightRowWithOptions(
    allocator: std.mem.Allocator,
    row: *const ShapedRow,
    opts: HighlightOptions,
) error{OutOfMemory}![]u8 {
    if (row.quote_depth > 0) {
        return highlightQuotedRow(allocator, row, opts);
    }
    return highlightInnerRow(allocator, row, opts);
}

fn highlightQuotedRow(allocator: std.mem.Allocator, row: *const ShapedRow, opts: HighlightOptions) error{OutOfMemory}![]u8 {
    var inner_row = row.*;
    inner_row.quote_depth = 0;
    const inner = try highlightInnerRow(allocator, &inner_row, opts);
    defer allocator.free(inner);

    if (inner.len == 0) return try allocator.dupe(u8, "");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendNTimes(allocator, ' ', row.quote_depth * 2);
    const italicize = row.kind == .prose or row.kind == .parenthetical or row.kind == .list;
    if (italicize) try out.appendSlice(allocator, palette.italic);
    try out.appendSlice(allocator, inner);
    if (italicize) try out.appendSlice(allocator, palette.no_italic);
    return out.toOwnedSlice(allocator);
}

fn highlightInnerRow(allocator: std.mem.Allocator, row: *const ShapedRow, opts: HighlightOptions) error{OutOfMemory}![]u8 {
    return switch (row.kind) {
        .blank, .literal => allocator.dupe(u8, row.text),
        .fence, .rule => wrapColor(allocator, palette.muted, row.text),
        .code => highlightCodeRow(allocator, row.text),
        .diff => highlightDiffRow(allocator, row.text),
        .table_header => highlightTableRow(allocator, row.text, true, opts),
        .table_row => highlightTableRow(allocator, row.text, false, opts),
        .parenthetical => highlightIndentedRow(allocator, row.text, .parenthetical, false, opts),
        .heading => highlightHeading(allocator, row.text, opts),
        .list => highlightListRow(allocator, row.text, row.sentence_start, opts),
        .prose => highlightIndentedRow(allocator, row.text, .prose, row.sentence_start, opts),
    };
}

fn highlightTableRow(
    allocator: std.mem.Allocator,
    text: []const u8,
    is_header: bool,
    opts: HighlightOptions,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const sep = " │ ";
    var parts = std.mem.splitSequence(u8, text, sep);
    var first = true;
    while (parts.next()) |cell| {
        if (!first) {
            try out.appendSlice(allocator, palette.guide);
            try out.appendSlice(allocator, sep);
            try out.appendSlice(allocator, palette.default_fg);
        }
        first = false;

        const colored = try highlightProseWithOptions(allocator, cell, false, opts);
        defer allocator.free(colored);
        if (is_header) try out.appendSlice(allocator, palette.bold);
        try out.appendSlice(allocator, colored);
        if (is_header) try out.appendSlice(allocator, palette.normal_weight);
    }

    return out.toOwnedSlice(allocator);
}

fn highlightDiffRow(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (std.mem.startsWith(u8, text, "+++") or
        std.mem.startsWith(u8, text, "---") or
        std.mem.startsWith(u8, text, "diff --git") or
        std.mem.startsWith(u8, text, "index "))
    {
        try appendColored(allocator, &out, palette.muted, text);
    } else if (std.mem.startsWith(u8, text, "@@")) {
        try appendColored(allocator, &out, palette.inline_code, text);
    } else if (std.mem.startsWith(u8, text, "+")) {
        try appendColored(allocator, &out, palette.string, text);
    } else if (std.mem.startsWith(u8, text, "-")) {
        try appendColored(allocator, &out, palette.negation, text);
    } else {
        try out.appendSlice(allocator, text);
    }

    return out.toOwnedSlice(allocator);
}

const code_keywords = [_][]const u8{
    "async", "await",    "break",    "case",     "catch", "class",
    "const", "continue", "defer",    "do",       "done",  "elif",
    "else",  "enum",     "errdefer", "export",   "false", "fi",
    "fn",    "for",      "from",     "function", "if",    "import",
    "in",    "let",      "local",    "match",    "null",  "orelse",
    "pub",   "return",   "struct",   "switch",   "then",  "true",
    "try",   "type",     "union",    "var",      "while",
};

fn highlightCodeRow(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];

        if ((byte == '/' and index + 1 < text.len and text[index + 1] == '/') or
            (byte == '#' and (index == 0 or std.ascii.isWhitespace(text[index - 1]))))
        {
            try appendColored(allocator, &out, palette.muted, text[index..]);
            break;
        }

        if (byte == '"' or byte == '\'') {
            const start = index;
            index += 1;
            while (index < text.len) : (index += 1) {
                if (text[index] == '\\' and index + 1 < text.len) {
                    index += 1;
                    continue;
                }
                if (text[index] == byte) {
                    index += 1;
                    break;
                }
            }
            try appendColored(allocator, &out, palette.string, text[start..index]);
            continue;
        }

        if (std.ascii.isDigit(byte) and (index == 0 or !isCodeIdentChar(text[index - 1]))) {
            const start = index;
            while (index < text.len and (std.ascii.isAlphanumeric(text[index]) or text[index] == '_' or text[index] == '.')) : (index += 1) {}
            try appendColored(allocator, &out, palette.number, text[start..index]);
            continue;
        }

        if (std.ascii.isAlphabetic(byte) or byte == '_') {
            const start = index;
            while (index < text.len and isCodeIdentChar(text[index])) : (index += 1) {}
            const word = text[start..index];
            if (containsWord(&code_keywords, word)) {
                try appendColored(allocator, &out, palette.keyword, word);
            } else {
                try out.appendSlice(allocator, word);
            }
            continue;
        }

        try out.append(allocator, byte);
        index += 1;
    }

    return out.toOwnedSlice(allocator);
}

fn isCodeIdentChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn highlightIndentedRow(
    allocator: std.mem.Allocator,
    text: []const u8,
    kind: RowKind,
    sentence_start: bool,
    opts: HighlightOptions,
) error{OutOfMemory}![]u8 {
    var prefix_spaces: usize = 0;
    while (prefix_spaces < text.len and text[prefix_spaces] == ' ') : (prefix_spaces += 1) {}
    const body = text[prefix_spaces..];

    const colored_body = if (kind == .parenthetical and !opts.calm_prose)
        try wrapColor(allocator, palette.muted, body)
    else
        try highlightProseWithOptions(allocator, body, sentence_start, opts);
    defer allocator.free(colored_body);

    if (prefix_spaces == 0) return try allocator.dupe(u8, colored_body);
    return try std.mem.concat(allocator, u8, &.{ text[0..prefix_spaces], colored_body });
}

fn wrapColor(allocator: std.mem.Allocator, color: []const u8, text: []const u8) error{OutOfMemory}![]u8 {
    return std.mem.concat(allocator, u8, &.{ color, text, palette.default_fg });
}

fn highlightHeading(allocator: std.mem.Allocator, text: []const u8, opts: HighlightOptions) error{OutOfMemory}![]u8 {
    var hashes: usize = 0;
    while (hashes < text.len and hashes < 6 and text[hashes] == '#') : (hashes += 1) {}
    if (hashes >= 1 and hashes < text.len and text[hashes] == ' ') {
        const inner = try highlightProseWithOptions(allocator, text[hashes + 1 ..], true, opts);
        defer allocator.free(inner);
        return std.mem.concat(allocator, u8, &.{
            palette.muted,
            text[0..hashes],
            palette.default_fg,
            " ",
            palette.bold,
            inner,
            palette.normal_weight,
        });
    }
    const inner = try highlightProseWithOptions(allocator, text, true, opts);
    defer allocator.free(inner);
    return std.mem.concat(allocator, u8, &.{ palette.bold, inner, palette.normal_weight });
}

fn highlightListRow(
    allocator: std.mem.Allocator,
    text: []const u8,
    sentence_start: bool,
    opts: HighlightOptions,
) error{OutOfMemory}![]u8 {
    if (!sentence_start) {
        return highlightIndentedRow(allocator, text, .prose, false, opts);
    }

    var indent_end: usize = 0;
    while (indent_end < text.len and text[indent_end] == ' ') : (indent_end += 1) {}
    const after_indent = text[indent_end..];
    const space_idx = std.mem.indexOfScalar(u8, after_indent, ' ') orelse {
        return highlightProseWithOptions(allocator, text, sentence_start, opts);
    };

    const marker = after_indent[0..space_idx];
    const body = after_indent[space_idx + 1 ..];

    if (std.mem.startsWith(u8, body, "[ ] ")) {
        const colored_body = try highlightProseWithOptions(allocator, body[4..], true, opts);
        defer allocator.free(colored_body);
        return std.mem.concat(allocator, u8, &.{
            text[0..indent_end],
            palette.muted,
            "☐",
            palette.default_fg,
            " ",
            colored_body,
        });
    }
    if (std.mem.startsWith(u8, body, "[x] ") or std.mem.startsWith(u8, body, "[X] ")) {
        const colored_body = try highlightProseWithOptions(allocator, body[4..], true, opts);
        defer allocator.free(colored_body);
        return std.mem.concat(allocator, u8, &.{
            text[0..indent_end],
            palette.string,
            "☑",
            palette.default_fg,
            " ",
            palette.muted,
            palette.strikethrough,
            colored_body,
            palette.no_strikethrough,
            palette.default_fg,
        });
    }

    const colored_body = try highlightProseWithOptions(allocator, body, true, opts);
    defer allocator.free(colored_body);

    const marker_color = if (opts.calm_prose) palette.muted else palette.keyword;
    return std.mem.concat(allocator, u8, &.{
        text[0..indent_end],
        marker_color,
        marker,
        palette.default_fg,
        " ",
        colored_body,
    });
}

pub fn highlightProse(allocator: std.mem.Allocator, text: []const u8, starts_sentence: bool) error{OutOfMemory}![]u8 {
    return highlightProseWithOptions(allocator, text, starts_sentence, .{});
}

pub fn highlightProseWithOptions(
    allocator: std.mem.Allocator,
    text: []const u8,
    starts_sentence: bool,
    opts: HighlightOptions,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var index: usize = 0;
    var first_word = starts_sentence;

    while (index < text.len) {
        const byte = text[index];

        if (std.ascii.isWhitespace(byte)) {
            const start = index;
            while (index < text.len and std.ascii.isWhitespace(text[index])) : (index += 1) {}
            try out.appendSlice(allocator, text[start..index]);
            continue;
        }

        if (byte == '\\' and index + 1 < text.len and isEscapableMarkdownChar(text[index + 1])) {
            try out.append(allocator, text[index + 1]);
            index += 2;
            first_word = false;
            continue;
        }

        if (byte == '`') {
            if (findClosingBacktick(text, index)) |close_end| {
                try appendInlineCode(allocator, &out, text[index..close_end]);
                index = close_end;
                first_word = false;
                continue;
            }
            const start = index;
            while (index < text.len and text[index] == '`') : (index += 1) {}
            try out.appendSlice(allocator, text[start..index]);
            first_word = false;
            continue;
        }

        if (matchEmphasisSpan(text, index)) |span| {
            const inner = try highlightProseWithOptions(allocator, text[span.inner_start..span.inner_end], first_word, opts);
            defer allocator.free(inner);
            try appendStyledEmphasisSpan(allocator, &out, span.kind, inner);
            index = span.next_index;
            first_word = false;
            continue;
        }

        if (byte == '!' and index + 1 < text.len and text[index + 1] == '[') {
            if (matchMarkdownImage(text, index)) |img| {
                const raw_alt = text[img.label_start..img.label_end];
                const alt = if (raw_alt.len > 0) raw_alt else "image";
                try appendHyperlink(allocator, &out, alt, text[img.url_start..img.url_end]);
                index = img.end;
                first_word = false;
                continue;
            }
        }

        if (byte == '[') {
            if (matchMarkdownLink(text, index)) |link| {
                try appendHyperlink(
                    allocator,
                    &out,
                    text[link.label_start..link.label_end],
                    text[link.url_start..link.url_end],
                );
                index = link.end;
                first_word = false;
                continue;
            }
        }

        if (byte == '<') {
            if (matchAutolink(text, index)) |auto| {
                const url = text[auto.url_start..auto.url_end];
                try appendHyperlink(allocator, &out, url, url);
                index = auto.end;
                first_word = false;
                continue;
            }
        }

        if (matchUrl(text, index)) |url_end| {
            const url = text[index..url_end];
            try appendHyperlink(allocator, &out, url, url);
            index = url_end;
            first_word = false;
            continue;
        }

        if (!opts.calm_prose) {
            if (matchQuotedString(text, index)) |quote_end| {
                try appendColored(allocator, &out, palette.string, text[index..quote_end]);
                index = quote_end;
                first_word = false;
                continue;
            }

            if (matchNumber(text, index)) |num_end| {
                try appendColored(allocator, &out, palette.number, text[index..num_end]);
                index = num_end;
                first_word = false;
                continue;
            }
        }

        if (std.ascii.isAlphabetic(byte)) {
            const start = index;
            while (index < text.len) {
                if (isWordChar(text[index])) {
                    index += 1;
                } else if (std.mem.startsWith(u8, text[index..], "’")) {
                    index += "’".len;
                } else {
                    break;
                }
            }
            const word = text[start..index];
            const color = if (opts.calm_prose) null else wordColor(word, first_word);
            if (color) |fg| {
                try appendColored(allocator, &out, fg, word);
            } else {
                try out.appendSlice(allocator, word);
            }
            first_word = false;
            continue;
        }

        const step = utf8SequenceLen(byte);
        const end = @min(index + step, text.len);
        const glyph = text[index..end];
        if (!opts.calm_prose and isPunctuationGlyph(glyph)) {
            try appendColored(allocator, &out, palette.muted, glyph);
        } else {
            try out.appendSlice(allocator, glyph);
        }
        index = end;
    }

    return out.toOwnedSlice(allocator);
}

fn appendStyledEmphasisSpan(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    kind: EmphasisKind,
    inner: []const u8,
) error{OutOfMemory}!void {
    switch (kind) {
        .strikethrough => {
            try out.appendSlice(allocator, palette.muted);
            try out.appendSlice(allocator, palette.strikethrough);
            try out.appendSlice(allocator, inner);
            try out.appendSlice(allocator, palette.no_strikethrough);
            try out.appendSlice(allocator, palette.default_fg);
        },
        .bold_italic => {
            try out.appendSlice(allocator, palette.bold);
            try out.appendSlice(allocator, palette.italic);
            try out.appendSlice(allocator, inner);
            try out.appendSlice(allocator, palette.no_italic);
            try out.appendSlice(allocator, palette.normal_weight);
        },
        .bold => {
            try out.appendSlice(allocator, palette.bold);
            try out.appendSlice(allocator, inner);
            try out.appendSlice(allocator, palette.normal_weight);
        },
        .italic => {
            try out.appendSlice(allocator, palette.italic);
            try out.appendSlice(allocator, inner);
            try out.appendSlice(allocator, palette.no_italic);
        },
    }
}

const EmphasisSpan = struct {
    inner_start: usize,
    inner_end: usize,
    next_index: usize,
};

pub fn isEscapableMarkdownChar(byte: u8) bool {
    return std.mem.indexOfScalar(u8, "\\`*_{}[]()#+-.!~<>|", byte) != null;
}

fn matchUnderscoreSpan(text: []const u8, start: usize, delim: []const u8) ?EmphasisSpan {
    if (start > 0 and isCodeIdentChar(text[start - 1])) return null;
    const span = matchDelimitedSpan(text, start, delim) orelse return null;
    if (span.next_index < text.len and isCodeIdentChar(text[span.next_index])) return null;
    return span;
}

pub const Autolink = struct {
    url_start: usize,
    url_end: usize,
    end: usize,
};

pub fn matchAutolink(text: []const u8, start: usize) ?Autolink {
    if (start >= text.len or text[start] != '<') return null;
    const inner = text[start + 1 ..];
    const min_len: usize = if (std.mem.startsWith(u8, inner, "https://"))
        9
    else if (std.mem.startsWith(u8, inner, "http://") or std.mem.startsWith(u8, inner, "file://"))
        8
    else
        return null;
    const close = std.mem.indexOfAny(u8, inner, "> \t\r\n") orelse return null;
    if (inner[close] != '>' or close < min_len) return null;
    return .{
        .url_start = start + 1,
        .url_end = start + 1 + close,
        .end = start + 1 + close + 1,
    };
}

pub const EmphasisKind = enum {
    strikethrough,
    bold_italic,
    bold,
    italic,
};

pub const MatchedEmphasis = struct {
    kind: EmphasisKind,
    inner_start: usize,
    inner_end: usize,
    next_index: usize,
};

pub fn matchEmphasisSpan(text: []const u8, start: usize) ?MatchedEmphasis {
    const rule_table = [_]struct {
        delim: []const u8,
        kind: EmphasisKind,
        underscore: bool,
    }{
        .{ .delim = "~~", .kind = .strikethrough, .underscore = false },
        .{ .delim = "***", .kind = .bold_italic, .underscore = false },
        .{ .delim = "___", .kind = .bold_italic, .underscore = true },
        .{ .delim = "**", .kind = .bold, .underscore = false },
        .{ .delim = "__", .kind = .bold, .underscore = true },
        .{ .delim = "*", .kind = .italic, .underscore = false },
        .{ .delim = "_", .kind = .italic, .underscore = true },
    };

    for (rule_table) |rule| {
        const matched = if (rule.underscore)
            matchUnderscoreSpan(text, start, rule.delim)
        else
            matchDelimitedSpan(text, start, rule.delim);
        if (matched) |span| {
            return .{
                .kind = rule.kind,
                .inner_start = span.inner_start,
                .inner_end = span.inner_end,
                .next_index = span.next_index,
            };
        }
    }
    return null;
}

fn matchDelimitedSpan(text: []const u8, start: usize, delim: []const u8) ?EmphasisSpan {
    if (!std.mem.startsWith(u8, text[start..], delim)) return null;
    const inner_start = start + delim.len;
    if (inner_start >= text.len or std.ascii.isWhitespace(text[inner_start])) return null;
    if (delim.len == 1 and inner_start < text.len and text[inner_start] == delim[0]) return null;

    var scan = inner_start;
    while (scan + delim.len <= text.len) {
        const byte = text[scan];
        if (byte == '\n') return null;
        if (byte == '\\' and scan + 1 < text.len) {
            scan += 2;
            continue;
        }
        if (byte == '`') {
            if (findClosingBacktick(text, scan)) |close_end| {
                if (std.mem.indexOfScalar(u8, text[scan..close_end], '\n') != null) return null;
                scan = close_end;
                continue;
            }
            while (scan < text.len and text[scan] == '`') : (scan += 1) {}
            continue;
        }
        if (byte == '!' and scan + 1 < text.len and text[scan + 1] == '[') {
            if (matchMarkdownImage(text, scan)) |img| {
                scan = img.end;
                continue;
            }
        }
        if (byte == '[') {
            if (matchMarkdownLink(text, scan)) |link| {
                scan = link.end;
                continue;
            }
        }
        if (byte == '<') {
            if (matchAutolink(text, scan)) |auto| {
                scan = auto.end;
                continue;
            }
        }
        if (std.mem.startsWith(u8, text[scan..], delim)) {
            if (scan > inner_start and !std.ascii.isWhitespace(text[scan - 1])) {
                return .{
                    .inner_start = inner_start,
                    .inner_end = scan,
                    .next_index = scan + delim.len,
                };
            }
        }
        scan += 1;
    }
    return null;
}

fn appendColored(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    color: []const u8,
    text: []const u8,
) error{OutOfMemory}!void {
    try out.appendSlice(allocator, color);
    try out.appendSlice(allocator, text);
    try out.appendSlice(allocator, palette.default_fg);
}

fn appendInlineCode(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    span: []const u8,
) error{OutOfMemory}!void {
    try out.appendSlice(allocator, palette.inline_code_bg);
    try out.appendSlice(allocator, palette.inline_code);
    try out.appendSlice(allocator, stripInlineCodeDelimiters(span));
    try out.appendSlice(allocator, palette.default_fg);
    try out.appendSlice(allocator, palette.default_bg);
}

fn appendHyperlink(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    label: []const u8,
    url: []const u8,
) error{OutOfMemory}!void {
    try out.appendSlice(allocator, "\x1b]8;;");
    try out.appendSlice(allocator, url);
    try out.appendSlice(allocator, "\x1b\\");
    try out.appendSlice(allocator, palette.underline);

    if (label.len >= 2 and label[0] == '`' and findClosingBacktick(label, 0) == label.len) {
        try appendInlineCode(allocator, out, label);
    } else {
        try out.appendSlice(allocator, palette.entity);
        try out.appendSlice(allocator, label);
        try out.appendSlice(allocator, palette.default_fg);
    }

    try out.appendSlice(allocator, palette.no_underline);
    try out.appendSlice(allocator, "\x1b]8;;\x1b\\");
}

pub fn matchUrl(text: []const u8, start: usize) ?usize {
    const rest = text[start..];
    const min_len: usize = if (std.mem.startsWith(u8, rest, "https://"))
        9
    else if (std.mem.startsWith(u8, rest, "http://") or std.mem.startsWith(u8, rest, "file://"))
        8
    else
        return null;
    var end = start;
    while (end < text.len and !std.ascii.isWhitespace(text[end]) and text[end] != ')' and text[end] != '>' and text[end] != ']') : (end += 1) {}
    while (end > start + min_len and (text[end - 1] == '.' or text[end - 1] == ',' or text[end - 1] == ';' or text[end - 1] == ':' or text[end - 1] == '!' or text[end - 1] == '?')) : (end -= 1) {}
    return if (end >= start + min_len) end else null;
}

fn matchQuotedString(text: []const u8, start: usize) ?usize {
    const rest = text[start..];
    const open_close: struct { open: []const u8, close: []const u8 } = if (std.mem.startsWith(u8, rest, "\""))
        .{ .open = "\"", .close = "\"" }
    else if (std.mem.startsWith(u8, rest, "“"))
        .{ .open = "“", .close = "”" }
    else if (std.mem.startsWith(u8, rest, "‘"))
        .{ .open = "‘", .close = "’" }
    else
        return null;

    var scan = start + open_close.open.len;
    const limit = @min(text.len, start + 244);
    while (scan + open_close.close.len <= limit) : (scan += 1) {
        if (text[scan] == '\n') return null;
        if (std.mem.startsWith(u8, text[scan..], open_close.close)) {
            return scan + open_close.close.len;
        }
    }
    return null;
}

fn matchNumber(text: []const u8, start: usize) ?usize {
    var index = start;
    if (text[index] == '$') {
        index += 1;
    } else if (std.mem.startsWith(u8, text[index..], "€")) {
        index += "€".len;
    } else if (std.mem.startsWith(u8, text[index..], "£")) {
        index += "£".len;
    }

    if (index >= text.len or !std.ascii.isDigit(text[index])) return null;
    while (index < text.len and std.ascii.isDigit(text[index])) : (index += 1) {}

    while (index + 1 < text.len and
        (text[index] == '.' or text[index] == ',' or text[index] == ':') and
        std.ascii.isDigit(text[index + 1]))
    {
        index += 1;
        while (index < text.len and std.ascii.isDigit(text[index])) : (index += 1) {}
    }

    const suffixes = [_][]const u8{ "bn", "st", "nd", "rd", "th", "%", "k", "K", "m", "M", "B", "x", "s" };
    for (suffixes) |suffix| {
        if (std.mem.startsWith(u8, text[index..], suffix)) {
            const after = index + suffix.len;
            if (after >= text.len or !std.ascii.isAlphanumeric(text[after])) {
                index = after;
                break;
            }
        }
    }

    return index;
}

fn isWordChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '\'' or byte == '-';
}

fn wordColor(word: []const u8, is_sentence_start: bool) ?[]const u8 {
    var buf: [48]u8 = undefined;
    if (normalizeWord(word, &buf)) |normalized| {
        if (containsWord(&negation_words, normalized)) return palette.negation;
        if (containsWord(&subordinating_words, normalized) or
            containsWord(&coordinating_words, normalized) or
            containsWord(&adverbial_words, normalized))
        {
            return palette.keyword;
        }
    }

    if (isAcronym(word)) return palette.entity;
    if (!is_sentence_start and isProperNoun(word)) return palette.entity;
    return null;
}

fn isAcronym(word: []const u8) bool {
    const stem = if (std.mem.endsWith(u8, word, "'s"))
        word[0 .. word.len - 2]
    else if (std.mem.endsWith(u8, word, "’s"))
        word[0 .. word.len - "’s".len]
    else
        word;
    if (stem.len < 2) return false;
    for (stem) |byte| {
        if (!std.ascii.isUpper(byte)) return false;
    }
    return true;
}

fn isProperNoun(word: []const u8) bool {
    if (word.len < 2) return false;
    if (std.mem.eql(u8, word, "I")) return false;
    return std.ascii.isUpper(word[0]) and std.ascii.isLower(word[1]);
}

fn isPunctuationGlyph(glyph: []const u8) bool {
    if (glyph.len == 1) {
        return std.mem.containsAtLeastScalar(u8, ".,;:!?()[]", 1, glyph[0]);
    }
    return std.mem.eql(u8, glyph, "—") or std.mem.eql(u8, glyph, "–") or std.mem.eql(u8, glyph, "…");
}

test "display scan ignores decoration and keeps links open until a valid OSC 8 close" {
    const open = "\x1b]8;id=sample;https://example.com\x07";
    const malformed = "\x1b]8;no-separator\x07";
    const row = open ++ "A\x00\x1b[1m界" ++ malformed ++ "\x1b?";

    const scan = scanDisplayRow(row);
    try std.testing.expectEqual(@as(usize, 5), scan.cols);
    try std.testing.expectEqual(@as(usize, 5), displayWidth(row));
    try std.testing.expect(scan.unclosed_osc8);

    const closed = scanDisplayRow(row ++ "\x1b]8;;\x1b\\");
    try std.testing.expectEqual(@as(usize, 5), closed.cols);
    try std.testing.expect(!closed.unclosed_osc8);
}

test "measures double-width CJK and emoji glyphs as two terminal cells" {
    try std.testing.expectEqual(@as(usize, 2), displayWidth("🚀"));
    try std.testing.expectEqual(@as(usize, 4), displayWidth("日本"));
    try std.testing.expectEqual(@as(usize, 6), displayWidth("a🚀b日"));
    try std.testing.expectEqual(@as(usize, 1), nextColumnEnd("a🚀", 2));
}

test "highlights typographic negations, smart quotes, inline code pills, clickable links, and markdown emphasis" {
    const allocator = std.testing.allocator;
    const text = "It can’t run `if not 1` or **never** say “hello” or *once* in [Simplex docs](https://example.com/docs).";

    const highlighted = try highlightProse(allocator, text, true);
    defer allocator.free(highlighted);

    try std.testing.expect(std.mem.indexOf(u8, highlighted, palette.negation ++ "can’t" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, palette.inline_code_bg ++ palette.inline_code ++ "if not 1" ++ palette.default_fg ++ palette.default_bg) != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, palette.bold ++ palette.negation ++ "never" ++ palette.default_fg ++ palette.normal_weight) != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, palette.string ++ "“hello”" ++ palette.default_fg) != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, palette.italic ++ palette.keyword ++ "once" ++ palette.default_fg ++ palette.no_italic) != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, "\x1b]8;;https://example.com/docs\x1b\\" ++ palette.underline ++ palette.entity ++ "Simplex docs" ++ palette.default_fg ++ palette.no_underline ++ "\x1b]8;;\x1b\\") != null);

    const plain = try stripAnsi(allocator, highlighted);
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("It can’t run if not 1 or never say “hello” or once in Simplex docs.", plain);
    try std.testing.expectEqual(displayWidth(plain), displayWidth(highlighted));
}

test "highlights strikethrough, bold-italic, underscore emphasis, escapes, code links, images, and autolinks" {
    const allocator = std.testing.allocator;
    const text = "~~old~~ ***both*** __bold__ _em_ keep_snake_case \\*lit\\* [`main.zig`](file:///m) ![pic](https://x/p.png) <https://a.dev>";

    const highlighted = try highlightProse(allocator, text, true);
    defer allocator.free(highlighted);

    try std.testing.expect(std.mem.indexOf(u8, highlighted, palette.strikethrough ++ "old" ++ palette.no_strikethrough) != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, palette.bold ++ palette.italic ++ "both" ++ palette.no_italic ++ palette.normal_weight) != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, palette.bold ++ "bold" ++ palette.normal_weight) != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, palette.italic ++ "em" ++ palette.no_italic) != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, "keep_snake_case") != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, "*lit*") != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, "\x1b]8;;file:///m\x1b\\" ++ palette.underline ++ palette.inline_code_bg ++ palette.inline_code ++ "main.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, "\x1b]8;;https://x/p.png\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted, "\x1b]8;;https://a.dev\x1b\\") != null);

    const plain = try stripAnsi(allocator, highlighted);
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("old both bold em keep_snake_case *lit* main.zig pic https://a.dev", plain);
    try std.testing.expectEqual(displayWidth(plain), displayWidth(highlighted));
    try std.testing.expectEqual(displayWidth(plain), renderedProseWidth(text));
}

test "renders task list checkboxes and diff block colors" {
    const allocator = std.testing.allocator;

    const todo = try highlightRow(allocator, .{ .text = @constCast("- [ ] wire tests"), .kind = .list, .sentence_start = true });
    defer allocator.free(todo);
    const todo_plain = try stripAnsi(allocator, todo);
    defer allocator.free(todo_plain);
    try std.testing.expectEqualStrings("☐ wire tests", todo_plain);

    const done = try highlightRow(allocator, .{ .text = @constCast("- [x] ship build"), .kind = .list, .sentence_start = true });
    defer allocator.free(done);
    try std.testing.expect(std.mem.indexOf(u8, done, palette.string ++ "☑") != null);
    try std.testing.expect(std.mem.indexOf(u8, done, palette.strikethrough) != null);

    const add_row = try highlightRow(allocator, .{ .text = @constCast("+const x = 1;"), .kind = .diff });
    defer allocator.free(add_row);
    try std.testing.expect(std.mem.indexOf(u8, add_row, palette.string ++ "+const x = 1;") != null);

    const del_row = try highlightRow(allocator, .{ .text = @constCast("-const x = 0;"), .kind = .diff });
    defer allocator.free(del_row);
    try std.testing.expect(std.mem.indexOf(u8, del_row, palette.negation ++ "-const x = 0;") != null);

    const hunk_row = try highlightRow(allocator, .{ .text = @constCast("@@ -1,2 +1,2 @@"), .kind = .diff });
    defer allocator.free(hunk_row);
    try std.testing.expect(std.mem.indexOf(u8, hunk_row, palette.inline_code ++ "@@ -1,2 +1,2 @@") != null);
}

test "measures and wraps whole grapheme clusters for ZWJ emoji, skin tones, flags, and combining marks" {
    const family = "👨‍👩‍👧";
    try std.testing.expectEqual(@as(usize, 2), displayWidth(family));
    try std.testing.expectEqual(@as(usize, 2), scanDisplayRow(family).cols);
    try std.testing.expectEqual(family.len, nextGrapheme(family, 0).len);

    const wave_tone = "👋🏽";
    try std.testing.expectEqual(@as(usize, 2), displayWidth(wave_tone));
    try std.testing.expectEqual(wave_tone.len, nextGrapheme(wave_tone, 0).len);

    const flag = "🇺🇸";
    try std.testing.expectEqual(@as(usize, 2), displayWidth(flag));
    try std.testing.expectEqual(flag.len, nextGrapheme(flag, 0).len);

    const accented = "abce\u{0301}Z";
    try std.testing.expectEqual(@as(usize, 5), displayWidth(accented));
    const cut = nextColumnEnd(accented, 4);
    try std.testing.expectEqualStrings("abce\u{0301}", accented[0..cut]);

    const family_wrap = "a" ++ family ++ "b";
    try std.testing.expectEqualStrings("a", family_wrap[0..nextColumnEnd(family_wrap, 2)]);
    try std.testing.expectEqualStrings("a" ++ family, family_wrap[0..nextColumnEnd(family_wrap, 3)]);
}

test "measures keycap emoji sequences as 2 cells without widening plain ASCII or non-keycap combining marks" {
    const keycap_one = "1\u{FE0F}\u{20E3}";
    const g1 = nextGrapheme(keycap_one, 0);
    try std.testing.expectEqual(keycap_one.len, g1.len);
    try std.testing.expectEqual(@as(usize, 2), g1.width);
    try std.testing.expectEqual(@as(usize, 2), displayWidth(keycap_one));
    try std.testing.expectEqual(@as(usize, 2), scanDisplayRow(keycap_one).cols);
    try std.testing.expectEqual(@as(usize, 2), renderedProseWidth(keycap_one));

    const bare_keycap = "#\u{20E3}";
    const g2 = nextGrapheme(bare_keycap, 0);
    try std.testing.expectEqual(bare_keycap.len, g2.len);
    try std.testing.expectEqual(@as(usize, 2), g2.width);
    try std.testing.expectEqual(@as(usize, 2), displayWidth(bare_keycap));

    const star_keycap = "*\u{FE0F}\u{20E3}";
    try std.testing.expectEqual(@as(usize, 2), displayWidth(star_keycap));

    const mixed = "ab" ++ keycap_one ++ "cd";
    try std.testing.expectEqual(@as(usize, 6), displayWidth(mixed));
    try std.testing.expectEqualStrings("ab", mixed[0..nextColumnEnd(mixed, 3)]);
    try std.testing.expectEqualStrings("ab" ++ keycap_one, mixed[0..nextColumnEnd(mixed, 4)]);

    const non_keycap = "a\u{20E3}";
    try std.testing.expectEqual(@as(usize, 1), displayWidth(non_keycap));
    try std.testing.expectEqual(@as(usize, 1), nextGrapheme(non_keycap, 0).width);
}

test "emphasis closer skips complete inline code spans and preserves literal delimiters" {
    const allocator = std.testing.allocator;
    const input = "**A `**` B**";

    const span = matchEmphasisSpan(input, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(EmphasisKind.bold, span.kind);
    try std.testing.expectEqualStrings("A `**` B", input[span.inner_start..span.inner_end]);
    try std.testing.expectEqual(input.len, span.next_index);
    try std.testing.expectEqual(@as(usize, 6), renderedProseWidth(input));

    const highlighted = try highlightProse(allocator, input, false);
    defer allocator.free(highlighted);
    try std.testing.expect(std.mem.startsWith(u8, highlighted, palette.bold));
    try std.testing.expect(std.mem.endsWith(u8, highlighted, palette.normal_weight));
    try std.testing.expect(std.mem.indexOf(u8, highlighted, palette.inline_code_bg ++ palette.inline_code ++ "**") != null);

    const plain = try stripAnsi(allocator, highlighted);
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("A ** B", plain);
    try std.testing.expect(std.mem.indexOfScalar(u8, plain, '`') == null);

    const cases = [_]struct { md: []const u8, expected: []const u8 }{
        .{ .md = "*A `*` B*", .expected = "A * B" },
        .{ .md = "~~A `~~` B~~", .expected = "A ~~ B" },
        .{ .md = "_A `_` B_", .expected = "A _ B" },
        .{ .md = "**`**`**", .expected = "**" },
        .{ .md = "**A ``**`` B**", .expected = "A ** B" },
    };
    for (cases) |tc| {
        const rendered = try highlightProse(allocator, tc.md, false);
        defer allocator.free(rendered);
        const stripped = try stripAnsi(allocator, rendered);
        defer allocator.free(stripped);
        try std.testing.expectEqualStrings(tc.expected, stripped);
        try std.testing.expectEqual(displayWidth(tc.expected), renderedProseWidth(tc.md));
    }
}

test "measures Devanagari nukta and other non-Latin Unicode combining marks as zero-width extenders" {
    const qa = "क\u{093C}";
    try std.testing.expectEqual(@as(usize, 0), codepointWidth(0x093C));
    try std.testing.expectEqual(@as(usize, 1), displayWidth(qa));
    try std.testing.expectEqual(@as(usize, 1), renderedProseWidth(qa));
    try std.testing.expectEqual(@as(usize, 1), scanDisplayRow(qa).cols);
    const g_qa = nextGrapheme(qa, 0);
    try std.testing.expectEqual(qa.len, g_qa.len);
    try std.testing.expectEqual(@as(usize, 1), g_qa.width);

    const dev_vowel = "क\u{0941}";
    try std.testing.expectEqual(@as(usize, 1), displayWidth(dev_vowel));
    try std.testing.expectEqual(dev_vowel.len, nextGrapheme(dev_vowel, 0).len);

    const hebrew = "ש\u{05B8}";
    try std.testing.expectEqual(@as(usize, 1), displayWidth(hebrew));
    try std.testing.expectEqual(hebrew.len, nextGrapheme(hebrew, 0).len);

    const arabic = "ب\u{064E}";
    try std.testing.expectEqual(@as(usize, 1), displayWidth(arabic));
    try std.testing.expectEqual(arabic.len, nextGrapheme(arabic, 0).len);

    const thai = "ก\u{0E34}\u{0E48}";
    try std.testing.expectEqual(@as(usize, 1), displayWidth(thai));
    try std.testing.expectEqual(thai.len, nextGrapheme(thai, 0).len);

    const dakuten = "か\u{3099}";
    try std.testing.expectEqual(@as(usize, 2), displayWidth(dakuten));
    try std.testing.expectEqual(dakuten.len, nextGrapheme(dakuten, 0).len);
}
