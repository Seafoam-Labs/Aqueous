// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! Output color filters as linear-light 3x3 matrices.
//!
//! A daltonization filter recolors hues a dichromat confuses into hues they can
//! distinguish. Both the simulation and the error-redistribution used here are
//! linear operations on linear-light sRGB, so the whole filter composes to a
//! single 3x3 matrix. That lets it ride the DRM plane color pipeline's CTM_3X4
//! colorop (and the renderer's output color transform as a fallback) instead of
//! a per-pixel shader pass. See docs/plans/colorblind-filter-hardware-pipeline.md.
//!
//! The `monochrome` mode uses the same machinery: desaturation to Rec.709
//! linear-light luma is also a single 3x3 matrix (every row is the luma
//! vector), so it rides the same hardware/renderer paths.
//!
//! Method (v1, simple linear approximation):
//!   1. Simulate the deficiency with the Machado et al. 2009 severity-1.0
//!      matrices ("A Physiologically-based Model for Simulation of Color Vision
//!      Deficiency", IEEE TVCG 15(6)). These operate in linear RGB and preserve
//!      the white point (each row sums to 1).
//!   2. Compute the simulation error E = C - simulate(C) = (I - S) C.
//!   3. Redistribute E onto the intact chromatic axis: for the red-green
//!      deficiencies (protanopia/deuteranopia) the R/G error is added to the
//!      blue (S-cone) channel; for tritanopia the blue error is added to the
//!      red/green channels. The result is D = C + K (I - S) C = (I + K(I - S)) C.
//!
//! Because S preserves white, E is zero for neutral grays, so D preserves every
//! neutral (v,v,v) for any redistribution K — black/white/gray UI and cursors
//! are unchanged. This v1 redistribution is NOT luminance-preserving and is not
//! edge-aware; it can push saturated colors out of gamut, which the output
//! transform clamps downstream (plan work item 5). Strength interpolates the
//! matrix toward identity so 0 is a no-op.

const std = @import("std");

/// Output color filter. `off` is the identity (no filter); the daltonization
/// modes compensate for a color-vision deficiency; `monochrome` desaturates
/// the output to linear-light luma.
pub const Mode = enum {
    off,
    protanopia,
    deuteranopia,
    tritanopia,
    monochrome,

    pub fn parse(s: []const u8) ?Mode {
        return std.meta.stringToEnum(Mode, s);
    }
};

/// Row-major 3x3 matrix acting on a linear-light sRGB column vector.
pub const Matrix = [9]f32;

pub const identity: Matrix = .{
    1, 0, 0,
    0, 1, 0,
    0, 0, 1,
};

/// amdgpu clamps CTM_3X4 coefficients to ±3.0 (wlroots patch 0051). The base
/// daltonization matrices stay well inside that bound; the folded scanout
/// matrix (filter × primaries × gain) is range-checked by the DRM backend.
pub const amd_coefficient_bound: f32 = 3.0;

// Machado et al. 2009, severity 1.0, linear RGB. Row sums are 1 (white point).
const simulate_protanopia: Matrix = .{
    0.152286,  1.052583,  -0.204868,
    0.114503,  0.786281,  0.099216,
    -0.003882, -0.048116, 1.051998,
};
const simulate_deuteranopia: Matrix = .{
    0.367322,  0.860646, -0.227968,
    0.280085,  0.672501, 0.047413,
    -0.011820, 0.042940, 0.968881,
};
const simulate_tritanopia: Matrix = .{
    1.255528, 0.076749, -0.332277,
    0.078411, 0.930809, -0.009220,
    0.004733, 0.691367, 0.303900,
};

// Error redistribution K: route the confused-channel error onto the intact axis.
// Red-green error -> blue (protanopia/deuteranopia).
const route_rg_to_blue: Matrix = .{
    0, 0, 0,
    0, 0, 0,
    1, 1, 0,
};
// Blue error -> red and green (tritanopia).
const route_blue_to_rg: Matrix = .{
    0, 0, 1,
    0, 0, 1,
    0, 0, 0,
};

fn mul(a: Matrix, b: Matrix) Matrix {
    var out: Matrix = undefined;
    for (0..3) |i| {
        for (0..3) |j| {
            var sum: f32 = 0;
            for (0..3) |k| sum += a[i * 3 + k] * b[k * 3 + j];
            out[i * 3 + j] = sum;
        }
    }
    return out;
}

fn sub(a: Matrix, b: Matrix) Matrix {
    var out: Matrix = undefined;
    for (0..9) |i| out[i] = a[i] - b[i];
    return out;
}

fn add(a: Matrix, b: Matrix) Matrix {
    var out: Matrix = undefined;
    for (0..9) |i| out[i] = a[i] + b[i];
    return out;
}

fn lerp(a: Matrix, b: Matrix, t: f32) Matrix {
    var out: Matrix = undefined;
    for (0..9) |i| out[i] = a[i] + (b[i] - a[i]) * t;
    return out;
}

/// Full-strength daltonization matrix: I + K (I - S).
fn daltonize(simulate: Matrix, route: Matrix) Matrix {
    return add(identity, mul(route, sub(identity, simulate)));
}

const daltonize_protanopia: Matrix = daltonize(simulate_protanopia, route_rg_to_blue);
const daltonize_deuteranopia: Matrix = daltonize(simulate_deuteranopia, route_rg_to_blue);
const daltonize_tritanopia: Matrix = daltonize(simulate_tritanopia, route_blue_to_rg);

/// Monochrome desaturation: every channel becomes the Rec.709 linear-light
/// luma (0.2126 R + 0.7152 G + 0.0722 B). Row sums are 1, so neutrals are
/// preserved, and the coefficients stay well inside the amdgpu CTM bound.
const monochrome_luma: Matrix = .{
    0.2126, 0.7152, 0.0722,
    0.2126, 0.7152, 0.0722,
    0.2126, 0.7152, 0.0722,
};

/// The filter matrix for a mode at a given strength (0 = identity, 1 = full).
/// Strength is clamped to [0, 1]; `off` always returns identity.
pub fn matrix(mode: Mode, strength: f32) Matrix {
    if (mode == .off) return identity;
    const t = std.math.clamp(strength, 0.0, 1.0);
    const base: Matrix = switch (mode) {
        .off => unreachable,
        .protanopia => daltonize_protanopia,
        .deuteranopia => daltonize_deuteranopia,
        .tritanopia => daltonize_tritanopia,
        .monochrome => monochrome_luma,
    };
    return lerp(identity, base, t);
}

/// The deficiency simulation matrix (severity 1.0), for preview/testing use.
/// `off` returns identity; `monochrome` returns the luma matrix (luminance-only
/// vision). Not used by the v1 correction config.
pub fn simulationMatrix(mode: Mode) Matrix {
    return switch (mode) {
        .off => identity,
        .protanopia => simulate_protanopia,
        .deuteranopia => simulate_deuteranopia,
        .tritanopia => simulate_tritanopia,
        .monochrome => monochrome_luma,
    };
}

/// Apply a matrix to a linear-light sRGB color (test/helper).
pub fn transform(m: Matrix, rgb: [3]f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (0..3) |i| {
        out[i] = m[i * 3 + 0] * rgb[0] + m[i * 3 + 1] * rgb[1] + m[i * 3 + 2] * rgb[2];
    }
    return out;
}

/// Largest absolute coefficient, for the hardware range preflight.
pub fn maxCoefficient(m: Matrix) f32 {
    var max: f32 = 0;
    for (m) |c| max = @max(max, @abs(c));
    return max;
}

fn expectVecNear(expected: [3]f32, actual: [3]f32, tol: f32) !void {
    for (expected, actual) |e, a| try std.testing.expectApproxEqAbs(e, a, tol);
}

test "off mode and zero strength are identity" {
    for (std.enums.values(Mode)) |mode| {
        try std.testing.expectEqual(identity, matrix(mode, 0));
    }
    try std.testing.expectEqual(identity, matrix(.off, 1));
    try std.testing.expectEqual(identity, matrix(.off, 0.5));
}

test "strength clamps and interpolates toward identity" {
    const full = matrix(.deuteranopia, 1);
    try std.testing.expectEqual(full, matrix(.deuteranopia, 2));
    try std.testing.expectEqual(identity, matrix(.deuteranopia, -1));
    const half = matrix(.deuteranopia, 0.5);
    for (identity, full, half) |i, f, h| {
        try std.testing.expectApproxEqAbs(i + (f - i) * 0.5, h, 1e-6);
    }
}

test "white point and neutral grays are preserved" {
    for (std.enums.values(Mode)) |mode| {
        for ([_]f32{ 0, 0.25, 0.5, 1 }) |strength| {
            const m = matrix(mode, strength);
            try expectVecNear(.{ 1, 1, 1 }, transform(m, .{ 1, 1, 1 }), 1e-4);
            for ([_]f32{ 0, 0.2, 0.5, 0.8, 1 }) |v| {
                try expectVecNear(.{ v, v, v }, transform(m, .{ v, v, v }), 1e-4);
            }
        }
    }
}

test "row sums are one (white-preserving) for filter and simulation" {
    for (std.enums.values(Mode)) |mode| {
        for ([_]Matrix{ matrix(mode, 1), simulationMatrix(mode) }) |m| {
            for (0..3) |i| {
                const sum = m[i * 3 + 0] + m[i * 3 + 1] + m[i * 3 + 2];
                try std.testing.expectApproxEqAbs(@as(f32, 1), sum, 1e-4);
            }
        }
    }
}

test "base coefficients stay within the amdgpu CTM bound" {
    for (std.enums.values(Mode)) |mode| {
        try std.testing.expect(maxCoefficient(matrix(mode, 1)) <= amd_coefficient_bound);
    }
}

test "daltonization moves red-green error into blue for protanopia" {
    const m = matrix(.protanopia, 1);
    const red = transform(m, .{ 1, 0, 0 });
    const green = transform(m, .{ 0, 1, 0 });
    // Red gains a blue component the dichromat can see; the R/G channels of a
    // pure primary are left untouched by the redistribution (K only adds to B).
    try std.testing.expect(red[2] > 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 1), red[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), red[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), green[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1), green[1], 1e-4);
    // The two primaries remain distinguishable via the blue channel.
    try std.testing.expect(@abs(red[2] - green[2]) > 0.1);
}

test "monochrome desaturates primaries to Rec.709 luma" {
    const m = matrix(.monochrome, 1);
    try expectVecNear(.{ 0.2126, 0.2126, 0.2126 }, transform(m, .{ 1, 0, 0 }), 1e-4);
    try expectVecNear(.{ 0.7152, 0.7152, 0.7152 }, transform(m, .{ 0, 1, 0 }), 1e-4);
    try expectVecNear(.{ 0.0722, 0.0722, 0.0722 }, transform(m, .{ 0, 0, 1 }), 1e-4);
    // Half strength keeps half the chroma: 0.5 * red + 0.5 * luma(red).
    const half = transform(matrix(.monochrome, 0.5), .{ 1, 0, 0 });
    try expectVecNear(.{ 0.6063, 0.1063, 0.1063 }, half, 1e-4);
}

test "mode parse round-trips and rejects unknown values" {
    for (std.enums.values(Mode)) |mode| {
        try std.testing.expectEqual(mode, Mode.parse(@tagName(mode)).?);
    }
    try std.testing.expectEqual(@as(?Mode, null), Mode.parse("achromatopsia"));
    try std.testing.expectEqual(@as(?Mode, null), Mode.parse(""));
}
