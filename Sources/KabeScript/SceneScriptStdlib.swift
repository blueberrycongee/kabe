import Foundation
@preconcurrency import JavaScriptCore

internal enum SceneScriptStdlib {
    /// Core Wallpaper Engine SceneScript JavaScript standard library.
    /// Expects `globalThis.__kabeBridge` to be installed before evaluation.
    static let coreJavaScript: String = #"""
(function(global) {
    'use strict';

    function _toNum(v, fallback) {
        if (v === undefined || v === null) return fallback;
        var n = Number(v);
        return Number.isFinite(n) ? n : fallback;
    }

    function _toNumPreservingNaN(v, fallback) {
        if (v === undefined || v === null) return fallback;
        var n = Number(v);
        if (Number.isNaN(n)) return NaN;
        return Number.isFinite(n) ? n : fallback;
    }

    function _parseVectorString(str) {
        var parts = String(str).trim().split(/[\s,]+/);
        var nums = [];
        for (var i = 0; i < parts.length; i++) {
            if (parts[i].length > 0) {
                var n = Number(parts[i]);
                nums.push(Number.isFinite(n) ? n : 0);
            }
        }
        return nums;
    }

    function _smoothStepScalar(edge0, edge1, x) {
        if (edge0 === edge1) {
            return x < edge0 ? 0 : 1;
        }
        var t = (x - edge0) / (edge1 - edge0);
        if (t < 0) t = 0;
        else if (t > 1) t = 1;
        return t * t * (3 - 2 * t);
    }

    // =========================================================================
    // Vec2
    // =========================================================================
    function Vec2(x, y) {
        if (!(this instanceof Vec2)) {
            return new Vec2(x, y);
        }
        if (typeof x === 'string') {
            var p = _parseVectorString(x);
            this.x = p.length > 0 ? p[0] : 0;
            this.y = p.length > 1 ? p[1] : NaN;
        } else if (x !== null && typeof x === 'object') {
            this.x = _toNumPreservingNaN(x.x !== undefined ? x.x : x.r, 0);
            this.y = _toNumPreservingNaN(x.y !== undefined ? x.y : x.g, 0);
        } else if (arguments.length === 1) {
            var s = _toNumPreservingNaN(x, 0);
            this.x = s;
            this.y = s;
        } else {
            this.x = _toNumPreservingNaN(x, 0);
            this.y = _toNumPreservingNaN(y, 0);
        }
    }

    Object.defineProperties(Vec2.prototype, {
        r: {
            get: function() { return this.x; },
            set: function(v) { this.x = _toNum(v, 0); },
            enumerable: false,
            configurable: true
        },
        g: {
            get: function() { return this.y; },
            set: function(v) { this.y = _toNum(v, 0); },
            enumerable: false,
            configurable: true
        }
    });

    Vec2.prototype.add = function(v) {
        if (typeof v === 'number') return new Vec2(this.x + v, this.y + v);
        return new Vec2(this.x + _toNum(v.x, 0), this.y + _toNum(v.y, 0));
    };
    Vec2.prototype.subtract = function(v) {
        if (typeof v === 'number') return new Vec2(this.x - v, this.y - v);
        return new Vec2(this.x - _toNum(v.x, 0), this.y - _toNum(v.y, 0));
    };
    Vec2.prototype.multiply = function(v) {
        if (typeof v === 'number') return new Vec2(this.x * v, this.y * v);
        return new Vec2(this.x * _toNum(v.x, 0), this.y * _toNum(v.y, 0));
    };
    Vec2.prototype.divide = function(v) {
        if (typeof v === 'number') return new Vec2(this.x / v, this.y / v);
        return new Vec2(this.x / _toNum(v.x, 1), this.y / _toNum(v.y, 1));
    };
    Vec2.prototype.dot = function(v) {
        return this.x * _toNum(v.x, 0) + this.y * _toNum(v.y, 0);
    };
    Vec2.prototype.cross = function(v) {
        return this.x * _toNum(v.y, 0) - this.y * _toNum(v.x, 0);
    };
    Vec2.prototype.lengthSqr = function() {
        return this.x * this.x + this.y * this.y;
    };
    Vec2.prototype.length = function() {
        return Math.sqrt(this.lengthSqr());
    };
    Vec2.prototype.normalize = function() {
        var len = this.length();
        return len > 0 ? new Vec2(this.x / len, this.y / len) : new Vec2(NaN, NaN);
    };
    Vec2.prototype.reflect = function(normal) {
        var nx = _toNum(normal.x, 0);
        var ny = _toNum(normal.y, 0);
        var d = 2 * (this.x * nx + this.y * ny);
        return new Vec2(this.x - d * nx, this.y - d * ny);
    };
    Vec2.prototype.clamp = function(min, max) {
        var minX = typeof min === 'number' ? min : _toNum(min.x, 0);
        var minY = typeof min === 'number' ? min : _toNum(min.y, 0);
        var maxX = typeof max === 'number' ? max : _toNum(max.x, 1);
        var maxY = typeof max === 'number' ? max : _toNum(max.y, 1);
        return new Vec2(
            Math.min(Math.max(this.x, minX), maxX),
            Math.min(Math.max(this.y, minY), maxY)
        );
    };
    Vec2.prototype.step = function(edge) {
        var ex = typeof edge === 'number' ? edge : _toNum(edge.x, 0);
        var ey = typeof edge === 'number' ? edge : _toNum(edge.y, 0);
        return new Vec2(this.x < ex ? 0 : 1, this.y < ey ? 0 : 1);
    };
    Vec2.prototype.smoothStep = function(min, max) {
        var minX = typeof min === 'number' ? min : _toNum(min.x, 0);
        var minY = typeof min === 'number' ? min : _toNum(min.y, 0);
        var maxX = typeof max === 'number' ? max : _toNum(max.x, 1);
        var maxY = typeof max === 'number' ? max : _toNum(max.y, 1);
        return new Vec2(
            _smoothStepScalar(minX, maxX, this.x),
            _smoothStepScalar(minY, maxY, this.y)
        );
    };
    Vec2.prototype.mix = function(v, amount) {
        var ax = typeof amount === 'number' ? amount : _toNum(amount.x, 0);
        var ay = typeof amount === 'number' ? amount : _toNum(amount.y, 0);
        return new Vec2(
            this.x + (_toNum(v.x, 0) - this.x) * ax,
            this.y + (_toNum(v.y, 0) - this.y) * ay
        );
    };
    Vec2.prototype.abs = function() {
        return new Vec2(Math.abs(this.x), Math.abs(this.y));
    };
    Vec2.prototype.min = function(v) {
        if (typeof v === 'number') return new Vec2(Math.min(this.x, v), Math.min(this.y, v));
        return new Vec2(Math.min(this.x, _toNum(v.x, 0)), Math.min(this.y, _toNum(v.y, 0)));
    };
    Vec2.prototype.max = function(v) {
        if (typeof v === 'number') return new Vec2(Math.max(this.x, v), Math.max(this.y, v));
        return new Vec2(Math.max(this.x, _toNum(v.x, 0)), Math.max(this.y, _toNum(v.y, 0)));
    };
    Vec2.prototype.copy = function() {
        return new Vec2(this.x, this.y);
    };
    Vec2.prototype.clone = Vec2.prototype.copy;
    Vec2.prototype.floor = function() { return new Vec2(Math.floor(this.x), Math.floor(this.y)); };
    Vec2.prototype.ceil = function() { return new Vec2(Math.ceil(this.x), Math.ceil(this.y)); };
    Vec2.prototype.round = function() { return new Vec2(Math.round(this.x), Math.round(this.y)); };
    Vec2.prototype.toArray = function() { return [this.x, this.y]; };
    Vec2.prototype.equals = function(other, epsilon) {
        if (!(other instanceof Vec2)) return false;
        var eps = epsilon !== undefined ? epsilon : 0.00001;
        return Math.abs(this.x - other.x) < eps && Math.abs(this.y - other.y) < eps;
    };
    Vec2.prototype.toString = function() {
        return this.x + ' ' + this.y;
    };

    // =========================================================================
    // Vec3
    // =========================================================================
    function Vec3(x, y, z) {
        if (!(this instanceof Vec3)) {
            return new Vec3(x, y, z);
        }
        if (typeof x === 'string') {
            var p = _parseVectorString(x);
            this.x = p.length > 0 ? p[0] : 0;
            this.y = p.length > 1 ? p[1] : NaN;
            this.z = p.length > 2 ? p[2] : NaN;
        } else if (x !== null && typeof x === 'object') {
            this.x = _toNumPreservingNaN(x.x !== undefined ? x.x : x.r, 0);
            this.y = _toNumPreservingNaN(x.y !== undefined ? x.y : x.g, 0);
            var fallbackZ = x.z !== undefined ? x.z : x.b;
            this.z = fallbackZ !== undefined ? _toNumPreservingNaN(fallbackZ, 0) : _toNumPreservingNaN(y, 0);
        } else if (arguments.length === 1) {
            var s = _toNumPreservingNaN(x, 0);
            this.x = s;
            this.y = s;
            this.z = s;
        } else {
            this.x = _toNumPreservingNaN(x, 0);
            this.y = _toNumPreservingNaN(y, 0);
            this.z = _toNumPreservingNaN(z, 0);
        }
    }

    Object.defineProperties(Vec3.prototype, {
        r: {
            get: function() { return this.x; },
            set: function(v) { this.x = _toNum(v, 0); },
            enumerable: false,
            configurable: true
        },
        g: {
            get: function() { return this.y; },
            set: function(v) { this.y = _toNum(v, 0); },
            enumerable: false,
            configurable: true
        },
        b: {
            get: function() { return this.z; },
            set: function(v) { this.z = _toNum(v, 0); },
            enumerable: false,
            configurable: true
        }
    });

    Vec3.prototype.add = function(v) {
        if (typeof v === 'number') return new Vec3(this.x + v, this.y + v, this.z + v);
        var hasZ = v && v.z !== undefined;
        return new Vec3(this.x + _toNum(v.x, 0), this.y + _toNum(v.y, 0), hasZ ? this.z + _toNum(v.z, 0) : this.z);
    };
    Vec3.prototype.subtract = function(v) {
        if (typeof v === 'number') return new Vec3(this.x - v, this.y - v, this.z - v);
        var hasZ = v && v.z !== undefined;
        return new Vec3(this.x - _toNum(v.x, 0), this.y - _toNum(v.y, 0), hasZ ? this.z - _toNum(v.z, 0) : this.z);
    };
    Vec3.prototype.multiply = function(v) {
        if (typeof v === 'number') return new Vec3(this.x * v, this.y * v, this.z * v);
        var hasZ = v && v.z !== undefined;
        return new Vec3(this.x * _toNum(v.x, 1), this.y * _toNum(v.y, 1), hasZ ? this.z * _toNum(v.z, 1) : this.z);
    };
    Vec3.prototype.divide = function(v) {
        if (typeof v === 'number') return new Vec3(this.x / v, this.y / v, this.z / v);
        var hasZ = v && v.z !== undefined;
        return new Vec3(this.x / _toNum(v.x, 1), this.y / _toNum(v.y, 1), hasZ ? this.z / _toNum(v.z, 1) : this.z);
    };
    Vec3.prototype.dot = function(v) {
        return this.x * _toNum(v.x, 0) + this.y * _toNum(v.y, 0) + this.z * _toNum(v.z, 0);
    };
    Vec3.prototype.cross = function(v) {
        var vx = _toNum(v.x, 0), vy = _toNum(v.y, 0), vz = _toNum(v.z, 0);
        return new Vec3(
            this.y * vz - this.z * vy,
            this.z * vx - this.x * vz,
            this.x * vy - this.y * vx
        );
    };
    Vec3.prototype.lengthSqr = function() {
        return this.x * this.x + this.y * this.y + this.z * this.z;
    };
    Vec3.prototype.length = function() {
        return Math.sqrt(this.lengthSqr());
    };
    Vec3.prototype.normalize = function() {
        var len = this.length();
        return len > 0 ? new Vec3(this.x / len, this.y / len, this.z / len) : new Vec3(NaN, NaN, NaN);
    };
    Vec3.prototype.reflect = function(normal) {
        var nx = _toNum(normal.x, 0);
        var ny = _toNum(normal.y, 0);
        var nz = _toNum(normal.z, 0);
        var d = 2 * (this.x * nx + this.y * ny + this.z * nz);
        return new Vec3(this.x - d * nx, this.y - d * ny, this.z - d * nz);
    };
    Vec3.prototype.clamp = function(min, max) {
        var minX = typeof min === 'number' ? min : _toNum(min.x, 0);
        var minY = typeof min === 'number' ? min : _toNum(min.y, 0);
        var minZ = typeof min === 'number' ? min : _toNum(min.z, 0);
        var maxX = typeof max === 'number' ? max : _toNum(max.x, 1);
        var maxY = typeof max === 'number' ? max : _toNum(max.y, 1);
        var maxZ = typeof max === 'number' ? max : _toNum(max.z, 1);
        return new Vec3(
            Math.min(Math.max(this.x, minX), maxX),
            Math.min(Math.max(this.y, minY), maxY),
            Math.min(Math.max(this.z, minZ), maxZ)
        );
    };
    Vec3.prototype.step = function(edge) {
        var ex = typeof edge === 'number' ? edge : _toNum(edge.x, 0);
        var ey = typeof edge === 'number' ? edge : _toNum(edge.y, 0);
        var ez = typeof edge === 'number' ? edge : _toNum(edge.z, 0);
        return new Vec3(this.x < ex ? 0 : 1, this.y < ey ? 0 : 1, this.z < ez ? 0 : 1);
    };
    Vec3.prototype.smoothStep = function(min, max) {
        var minX = typeof min === 'number' ? min : _toNum(min.x, 0);
        var minY = typeof min === 'number' ? min : _toNum(min.y, 0);
        var minZ = typeof min === 'number' ? min : _toNum(min.z, 0);
        var maxX = typeof max === 'number' ? max : _toNum(max.x, 1);
        var maxY = typeof max === 'number' ? max : _toNum(max.y, 1);
        var maxZ = typeof max === 'number' ? max : _toNum(max.z, 1);
        return new Vec3(
            _smoothStepScalar(minX, maxX, this.x),
            _smoothStepScalar(minY, maxY, this.y),
            _smoothStepScalar(minZ, maxZ, this.z)
        );
    };
    Vec3.prototype.mix = function(v, amount) {
        var ax = typeof amount === 'number' ? amount : _toNum(amount.x, 0);
        var ay = typeof amount === 'number' ? amount : _toNum(amount.y, 0);
        var az = typeof amount === 'number' ? amount : _toNum(amount.z, 0);
        return new Vec3(
            this.x + (_toNum(v.x, 0) - this.x) * ax,
            this.y + (_toNum(v.y, 0) - this.y) * ay,
            this.z + (_toNum(v.z, 0) - this.z) * az
        );
    };
    Vec3.prototype.abs = function() {
        return new Vec3(Math.abs(this.x), Math.abs(this.y), Math.abs(this.z));
    };
    Vec3.prototype.min = function(v) {
        if (typeof v === 'number') return new Vec3(Math.min(this.x, v), Math.min(this.y, v), Math.min(this.z, v));
        return new Vec3(Math.min(this.x, _toNum(v.x, 0)), Math.min(this.y, _toNum(v.y, 0)), Math.min(this.z, _toNum(v.z, 0)));
    };
    Vec3.prototype.max = function(v) {
        if (typeof v === 'number') return new Vec3(Math.max(this.x, v), Math.max(this.y, v), Math.max(this.z, v));
        return new Vec3(Math.max(this.x, _toNum(v.x, 0)), Math.max(this.y, _toNum(v.y, 0)), Math.max(this.z, _toNum(v.z, 0)));
    };
    Vec3.prototype.copy = function() {
        return new Vec3(this.x, this.y, this.z);
    };
    Vec3.prototype.clone = Vec3.prototype.copy;
    Vec3.prototype.floor = function() { return new Vec3(Math.floor(this.x), Math.floor(this.y), Math.floor(this.z)); };
    Vec3.prototype.ceil = function() { return new Vec3(Math.ceil(this.x), Math.ceil(this.y), Math.ceil(this.z)); };
    Vec3.prototype.round = function() { return new Vec3(Math.round(this.x), Math.round(this.y), Math.round(this.z)); };
    Vec3.prototype.toArray = function() { return [this.x, this.y, this.z]; };
    Vec3.prototype.equals = function(other, epsilon) {
        if (!(other instanceof Vec3)) return false;
        var eps = epsilon !== undefined ? epsilon : 0.00001;
        return Math.abs(this.x - other.x) < eps &&
               Math.abs(this.y - other.y) < eps &&
               Math.abs(this.z - other.z) < eps;
    };
    Vec3.prototype.toString = function() {
        return this.x + ' ' + this.y + ' ' + this.z;
    };

    // =========================================================================
    // Vec4
    // =========================================================================
    function Vec4(x, y, z, w) {
        if (!(this instanceof Vec4)) {
            return new Vec4(x, y, z, w);
        }
        if (typeof x === 'string') {
            var p = _parseVectorString(x);
            this.x = p.length > 0 ? p[0] : 0;
            this.y = p.length > 1 ? p[1] : this.x;
            this.z = p.length > 2 ? p[2] : (p.length === 1 ? this.x : 0);
            this.w = p.length > 3 ? p[3] : (p.length === 1 ? this.x : 0);
        } else if (x !== null && typeof x === 'object') {
            this.x = _toNum(x.x !== undefined ? x.x : x.r, 0);
            this.y = _toNum(x.y !== undefined ? x.y : x.g, 0);
            var objZ = x.z !== undefined ? x.z : x.b;
            var objW = x.w !== undefined ? x.w : x.a;
            if (objZ !== undefined) {
                this.z = _toNum(objZ, 0);
                this.w = objW !== undefined ? _toNum(objW, 0) : _toNum(y, 0);
            } else {
                this.z = _toNum(y, 0);
                this.w = _toNum(z, 0);
            }
        } else if (arguments.length === 1) {
            var s = _toNum(x, 0);
            this.x = s;
            this.y = s;
            this.z = s;
            this.w = s;
        } else {
            this.x = _toNum(x, 0);
            this.y = _toNum(y, 0);
            this.z = _toNum(z, 0);
            this.w = _toNum(w, 0);
        }
    }

    Object.defineProperties(Vec4.prototype, {
        r: {
            get: function() { return this.x; },
            set: function(v) { this.x = _toNum(v, 0); },
            enumerable: false,
            configurable: true
        },
        g: {
            get: function() { return this.y; },
            set: function(v) { this.y = _toNum(v, 0); },
            enumerable: false,
            configurable: true
        },
        b: {
            get: function() { return this.z; },
            set: function(v) { this.z = _toNum(v, 0); },
            enumerable: false,
            configurable: true
        },
        a: {
            get: function() { return this.w; },
            set: function(v) { this.w = _toNum(v, 0); },
            enumerable: false,
            configurable: true
        }
    });

    Vec4.prototype.add = function(v) {
        if (typeof v === 'number') return new Vec4(this.x + v, this.y + v, this.z + v, this.w + v);
        return new Vec4(this.x + _toNum(v.x, 0), this.y + _toNum(v.y, 0), this.z + _toNum(v.z, 0), this.w + _toNum(v.w, 0));
    };
    Vec4.prototype.subtract = function(v) {
        if (typeof v === 'number') return new Vec4(this.x - v, this.y - v, this.z - v, this.w - v);
        return new Vec4(this.x - _toNum(v.x, 0), this.y - _toNum(v.y, 0), this.z - _toNum(v.z, 0), this.w - _toNum(v.w, 0));
    };
    Vec4.prototype.multiply = function(v) {
        if (typeof v === 'number') return new Vec4(this.x * v, this.y * v, this.z * v, this.w * v);
        return new Vec4(this.x * _toNum(v.x, 0), this.y * _toNum(v.y, 0), this.z * _toNum(v.z, 0), this.w * _toNum(v.w, 0));
    };
    Vec4.prototype.divide = function(v) {
        if (typeof v === 'number') return new Vec4(this.x / v, this.y / v, this.z / v, this.w / v);
        return new Vec4(this.x / _toNum(v.x, 1), this.y / _toNum(v.y, 1), this.z / _toNum(v.z, 1), this.w / _toNum(v.w, 1));
    };
    Vec4.prototype.dot = function(v) {
        return this.x * _toNum(v.x, 0) + this.y * _toNum(v.y, 0) + this.z * _toNum(v.z, 0) + this.w * _toNum(v.w, 0);
    };
    Vec4.prototype.cross = function(v) {
        var vx = _toNum(v.x, 0), vy = _toNum(v.y, 0), vz = _toNum(v.z, 0);
        return new Vec4(
            this.y * vz - this.z * vy,
            this.z * vx - this.x * vz,
            this.x * vy - this.y * vx,
            0
        );
    };
    Vec4.prototype.lengthSqr = function() {
        return this.x * this.x + this.y * this.y + this.z * this.z + this.w * this.w;
    };
    Vec4.prototype.length = function() {
        return Math.sqrt(this.lengthSqr());
    };
    Vec4.prototype.normalize = function() {
        var len = this.length();
        return len > 0 ? new Vec4(this.x / len, this.y / len, this.z / len, this.w / len) : new Vec4(0, 0, 0, 0);
    };
    Vec4.prototype.reflect = function(normal) {
        var nx = _toNum(normal.x, 0);
        var ny = _toNum(normal.y, 0);
        var nz = _toNum(normal.z, 0);
        var nw = _toNum(normal.w, 0);
        var d = 2 * (this.x * nx + this.y * ny + this.z * nz + this.w * nw);
        return new Vec4(this.x - d * nx, this.y - d * ny, this.z - d * nz, this.w - d * nw);
    };
    Vec4.prototype.smoothStep = function(min, max) {
        var minX = typeof min === 'number' ? min : _toNum(min.x, 0);
        var minY = typeof min === 'number' ? min : _toNum(min.y, 0);
        var minZ = typeof min === 'number' ? min : _toNum(min.z, 0);
        var minW = typeof min === 'number' ? min : _toNum(min.w, 0);
        var maxX = typeof max === 'number' ? max : _toNum(max.x, 1);
        var maxY = typeof max === 'number' ? max : _toNum(max.y, 1);
        var maxZ = typeof max === 'number' ? max : _toNum(max.z, 1);
        var maxW = typeof max === 'number' ? max : _toNum(max.w, 1);
        return new Vec4(
            _smoothStepScalar(minX, maxX, this.x),
            _smoothStepScalar(minY, maxY, this.y),
            _smoothStepScalar(minZ, maxZ, this.z),
            _smoothStepScalar(minW, maxW, this.w)
        );
    };
    Vec4.prototype.mix = function(v, amount) {
        var ax = typeof amount === 'number' ? amount : _toNum(amount.x, 0);
        var ay = typeof amount === 'number' ? amount : _toNum(amount.y, 0);
        var az = typeof amount === 'number' ? amount : _toNum(amount.z, 0);
        var aw = typeof amount === 'number' ? amount : _toNum(amount.w, 0);
        return new Vec4(
            this.x + (_toNum(v.x, 0) - this.x) * ax,
            this.y + (_toNum(v.y, 0) - this.y) * ay,
            this.z + (_toNum(v.z, 0) - this.z) * az,
            this.w + (_toNum(v.w, 0) - this.w) * aw
        );
    };
    Vec4.prototype.abs = function() {
        return new Vec4(Math.abs(this.x), Math.abs(this.y), Math.abs(this.z), Math.abs(this.w));
    };
    Vec4.prototype.min = function(v) {
        if (typeof v === 'number') return new Vec4(Math.min(this.x, v), Math.min(this.y, v), Math.min(this.z, v), Math.min(this.w, v));
        return new Vec4(Math.min(this.x, _toNum(v.x, 0)), Math.min(this.y, _toNum(v.y, 0)), Math.min(this.z, _toNum(v.z, 0)), Math.min(this.w, _toNum(v.w, 0)));
    };
    Vec4.prototype.max = function(v) {
        if (typeof v === 'number') return new Vec4(Math.max(this.x, v), Math.max(this.y, v), Math.max(this.z, v), Math.max(this.w, v));
        return new Vec4(Math.max(this.x, _toNum(v.x, 0)), Math.max(this.y, _toNum(v.y, 0)), Math.max(this.z, _toNum(v.z, 0)), Math.max(this.w, _toNum(v.w, 0)));
    };
    Vec4.prototype.copy = function() {
        return new Vec4(this.x, this.y, this.z, this.w);
    };
    Vec4.prototype.clone = Vec4.prototype.copy;
    Vec4.prototype.floor = function() { return new Vec4(Math.floor(this.x), Math.floor(this.y), Math.floor(this.z), Math.floor(this.w)); };
    Vec4.prototype.ceil = function() { return new Vec4(Math.ceil(this.x), Math.ceil(this.y), Math.ceil(this.z), Math.ceil(this.w)); };
    Vec4.prototype.round = function() { return new Vec4(Math.round(this.x), Math.round(this.y), Math.round(this.z), Math.round(this.w)); };
    Vec4.prototype.toArray = function() { return [this.x, this.y, this.z, this.w]; };
    Vec4.prototype.equals = function(other, epsilon) {
        if (!other || typeof other !== 'object') return false;
        if (epsilon !== undefined && epsilon > 0) {
            return Math.abs(this.x - _toNum(other.x, NaN)) <= epsilon &&
                   Math.abs(this.y - _toNum(other.y, NaN)) <= epsilon &&
                   Math.abs(this.z - _toNum(other.z, NaN)) <= epsilon &&
                   Math.abs(this.w - _toNum(other.w, NaN)) <= epsilon;
        }
        return this.x === other.x && this.y === other.y && this.z === other.z && this.w === other.w;
    };
    Vec4.prototype.toString = function() {
        return this.x + ' ' + this.y + ' ' + this.z + ' ' + this.w;
    };

    // =========================================================================
    // Mat4 (Column-major 4x4 matrix)
    // =========================================================================
    function Mat4(elements) {
        if (!(this instanceof Mat4)) {
            return new Mat4(elements);
        }
        if (elements instanceof Mat4) {
            this.m = elements.m.slice();
        } else if (Array.isArray(elements) && elements.length === 16) {
            this.m = elements.map(function(v) { return _toNum(v, 0); });
        } else if (arguments.length === 16) {
            this.m = [];
            for (var i = 0; i < 16; i++) this.m.push(_toNum(arguments[i], 0));
        } else {
            this.m = [
                1, 0, 0, 0,
                0, 1, 0, 0,
                0, 0, 1, 0,
                0, 0, 0, 1
            ];
        }
    }

    Mat4.identity = function() {
        return new Mat4();
    };

    Mat4.translation = function(v, y, z) {
        var tx, ty, tz;
        if (v !== null && typeof v === 'object') {
            tx = _toNum(v.x, 0);
            ty = _toNum(v.y, 0);
            tz = _toNum(v.z, 0);
        } else {
            tx = _toNum(v, 0);
            ty = _toNum(y, 0);
            tz = _toNum(z, 0);
        }
        return new Mat4([
            1, 0, 0, 0,
            0, 1, 0, 0,
            0, 0, 1, 0,
            tx, ty, tz, 1
        ]);
    };

    Mat4.scale = function(v, y, z) {
        var sx, sy, sz;
        if (v !== null && typeof v === 'object') {
            sx = _toNum(v.x, 1);
            sy = _toNum(v.y, 1);
            sz = _toNum(v.z, 1);
        } else if (arguments.length === 1) {
            sx = sy = sz = _toNum(v, 1);
        } else {
            sx = _toNum(v, 1);
            sy = _toNum(y, 1);
            sz = _toNum(z, 1);
        }
        return new Mat4([
            sx, 0, 0, 0,
            0, sy, 0, 0,
            0, 0, sz, 0,
            0, 0, 0, 1
        ]);
    };

    Mat4.rotationX = function(angle) {
        var c = Math.cos(_toNum(angle, 0));
        var s = Math.sin(_toNum(angle, 0));
        return new Mat4([
            1, 0, 0, 0,
            0, c, s, 0,
            0, -s, c, 0,
            0, 0, 0, 1
        ]);
    };

    Mat4.rotationY = function(angle) {
        var c = Math.cos(_toNum(angle, 0));
        var s = Math.sin(_toNum(angle, 0));
        return new Mat4([
            c, 0, -s, 0,
            0, 1, 0, 0,
            s, 0, c, 0,
            0, 0, 0, 1
        ]);
    };

    Mat4.rotationZ = function(angle) {
        var c = Math.cos(_toNum(angle, 0));
        var s = Math.sin(_toNum(angle, 0));
        return new Mat4([
            c, s, 0, 0,
            -s, c, 0, 0,
            0, 0, 1, 0,
            0, 0, 0, 1
        ]);
    };

    Mat4.rotation = function(angleOrAngles, axis) {
        if (axis !== undefined && axis !== null) {
            var rad = _toNum(angleOrAngles, 0);
            var ax = _toNum(axis.x, 0);
            var ay = _toNum(axis.y, 0);
            var az = _toNum(axis.z, 0);
            var len = Math.sqrt(ax * ax + ay * ay + az * az);
            if (len === 0) return Mat4.identity();
            ax /= len; ay /= len; az /= len;
            var c = Math.cos(rad);
            var s = Math.sin(rad);
            var t = 1 - c;
            return new Mat4([
                t * ax * ax + c,      t * ax * ay + s * az, t * ax * az - s * ay, 0,
                t * ax * ay - s * az, t * ay * ay + c,      t * ay * az + s * ax, 0,
                t * ax * az + s * ay, t * ay * az - s * ax, t * az * az + c,      0,
                0,                    0,                    0,                    1
            ]);
        }
        if (angleOrAngles !== null && typeof angleOrAngles === 'object') {
            var rx = Mat4.rotationX(_toNum(angleOrAngles.x, 0));
            var ry = Mat4.rotationY(_toNum(angleOrAngles.y, 0));
            var rz = Mat4.rotationZ(_toNum(angleOrAngles.z, 0));
            return rz.multiply(ry).multiply(rx);
        }
        return Mat4.rotationZ(_toNum(angleOrAngles, 0));
    };

    Mat4.multiply = function(a, b) {
        var am = a.m, bm = b.m;
        var out = new Array(16);
        for (var col = 0; col < 4; col++) {
            for (var row = 0; row < 4; row++) {
                out[col * 4 + row] =
                    am[0 * 4 + row] * bm[col * 4 + 0] +
                    am[1 * 4 + row] * bm[col * 4 + 1] +
                    am[2 * 4 + row] * bm[col * 4 + 2] +
                    am[3 * 4 + row] * bm[col * 4 + 3];
            }
        }
        return new Mat4(out);
    };

    Mat4.prototype.identity = function() {
        return Mat4.identity();
    };
    Mat4.prototype.translation = function(v, y, z) {
        var t = arguments.length === 1 ? Mat4.translation(v) : Mat4.translation(v, y, z);
        return this.multiply(t);
    };
    Mat4.prototype.scale = function(v, y, z) {
        var s = arguments.length === 1 ? Mat4.scale(v) : Mat4.scale(v, y, z);
        return this.multiply(s);
    };
    Mat4.prototype.rotation = function(angleOrAngles, axis) {
        var r = arguments.length >= 2 ? Mat4.rotation(angleOrAngles, axis) : Mat4.rotation(angleOrAngles);
        return this.multiply(r);
    };
    Mat4.prototype.multiply = function(other) {
        return Mat4.multiply(this, other);
    };
    Mat4.prototype.multiplyVec4 = function(v) {
        var m = this.m;
        var x = _toNum(v.x, 0), y = _toNum(v.y, 0), z = _toNum(v.z, 0), w = _toNum(v.w, 1);
        return new Vec4(
            m[0] * x + m[4] * y + m[8]  * z + m[12] * w,
            m[1] * x + m[5] * y + m[9]  * z + m[13] * w,
            m[2] * x + m[6] * y + m[10] * z + m[14] * w,
            m[3] * x + m[7] * y + m[11] * z + m[15] * w
        );
    };
    Mat4.prototype.multiplyVec3 = function(v) {
        var res = this.multiplyVec4(new Vec4(_toNum(v.x, 0), _toNum(v.y, 0), _toNum(v.z, 0), 1));
        return new Vec3(res.x, res.y, res.z);
    };
    Mat4.prototype.transpose = function() {
        var m = this.m;
        return new Mat4([
            m[0], m[4], m[8],  m[12],
            m[1], m[5], m[9],  m[13],
            m[2], m[6], m[10], m[14],
            m[3], m[7], m[11], m[15]
        ]);
    };
    Mat4.prototype.copy = function() {
        return new Mat4(this.m);
    };
    Mat4.prototype.equals = function(other, epsilon) {
        if (!(other instanceof Mat4)) return false;
        var eps = epsilon !== undefined ? epsilon : 0;
        for (var i = 0; i < 16; i++) {
            if (eps > 0) {
                if (Math.abs(this.m[i] - other.m[i]) > eps) return false;
            } else if (this.m[i] !== other.m[i]) {
                return false;
            }
        }
        return true;
    };
    Mat4.prototype.toString = function() {
        return this.m.join(' ');
    };

    // =========================================================================
    // WEMath
    // =========================================================================
    var DEG_TO_RAD = Math.PI / 180.0;
    var RAD_TO_DEG = 180.0 / Math.PI;

    var WEMath = {
        deg2rad: DEG_TO_RAD,
        rad2deg: RAD_TO_DEG,
        smoothStep: function(min, max, value) {
            if (value instanceof Vec2) return value.smoothStep(min, max);
            if (value instanceof Vec3) return value.smoothStep(min, max);
            if (value instanceof Vec4) return value.smoothStep(min, max);
            return _smoothStepScalar(_toNum(min, 0), _toNum(max, 1), _toNum(value, 0));
        },
        mix: function(a, b, amount) {
            if (a instanceof Vec2 || a instanceof Vec3 || a instanceof Vec4) {
                return a.mix(b, amount);
            }
            var na = _toNum(a, 0);
            var nb = _toNum(b, 0);
            return na + (nb - na) * _toNum(amount, 0);
        },
        clamp: function(value, min, max) {
            if (value instanceof Vec2 || value instanceof Vec3 || value instanceof Vec4) {
                return typeof value.clamp === 'function' ? value.clamp(min, max) : value.max(min).min(max);
            }
            var v = _toNum(value, 0);
            var lo = _toNum(min, 0);
            var hi = _toNum(max, 1);
            if (v < lo) return lo;
            if (v > hi) return hi;
            return v;
        }
    };

    // =========================================================================
    // WEColor
    // =========================================================================
    var WEColor = {
        rgb2hsv: function(rgb, g, b) {
            var cr, cg, cb;
            if (rgb !== null && typeof rgb === 'object') {
                cr = _toNum(rgb.x !== undefined ? rgb.x : rgb.r, 0);
                cg = _toNum(rgb.y !== undefined ? rgb.y : rgb.g, 0);
                cb = _toNum(rgb.z !== undefined ? rgb.z : rgb.b, 0);
            } else {
                cr = _toNum(rgb, 0);
                cg = _toNum(g, 0);
                cb = _toNum(b, 0);
            }
            var max = Math.max(cr, cg, cb);
            var min = Math.min(cr, cg, cb);
            var d = max - min;
            var h = 0;
            var s = max === 0 ? 0 : d / max;
            var v = max;
            if (d !== 0) {
                if (max === cr) {
                    h = (cg - cb) / d + (cg < cb ? 6 : 0);
                } else if (max === cg) {
                    h = (cb - cr) / d + 2;
                } else {
                    h = (cr - cg) / d + 4;
                }
                h /= 6;
            }
            return new Vec3(h, s, v);
        },
        hsv2rgb: function(hsv, s, v) {
            var ch, cs, cv;
            if (hsv !== null && typeof hsv === 'object') {
                ch = _toNum(hsv.x !== undefined ? hsv.x : hsv.r, 0);
                cs = _toNum(hsv.y !== undefined ? hsv.y : hsv.g, 0);
                cv = _toNum(hsv.z !== undefined ? hsv.z : hsv.b, 0);
            } else {
                ch = _toNum(hsv, 0);
                cs = _toNum(s, 0);
                cv = _toNum(v, 0);
            }
            var hNorm = ((ch % 1) + 1) % 1;
            var h6 = hNorm * 6;
            var i = Math.floor(h6);
            var f = h6 - i;
            var p = cv * (1 - cs);
            var q = cv * (1 - f * cs);
            var t = cv * (1 - (1 - f) * cs);
            switch (i % 6) {
                case 0: return new Vec3(cv, t, p);
                case 1: return new Vec3(q, cv, p);
                case 2: return new Vec3(p, cv, t);
                case 3: return new Vec3(p, q, cv);
                case 4: return new Vec3(t, p, cv);
                default: return new Vec3(cv, p, q);
            }
        },
        normalizeColor: function(color) {
            if (color instanceof Vec4) {
                return color.divide(255.0);
            }
            if (color instanceof Vec3) {
                return color.divide(255.0);
            }
            if (color !== null && typeof color === 'object') {
                return new Vec3(
                    _toNum(color.x !== undefined ? color.x : color.r, 0) / 255.0,
                    _toNum(color.y !== undefined ? color.y : color.g, 0) / 255.0,
                    _toNum(color.z !== undefined ? color.z : color.b, 0) / 255.0
                );
            }
            return _toNum(color, 0) / 255.0;
        },
        expandColor: function(color) {
            if (color instanceof Vec4) {
                return color.multiply(255.0);
            }
            if (color instanceof Vec3) {
                return color.multiply(255.0);
            }
            if (color !== null && typeof color === 'object') {
                return new Vec3(
                    _toNum(color.x !== undefined ? color.x : color.r, 0) * 255.0,
                    _toNum(color.y !== undefined ? color.y : color.g, 0) * 255.0,
                    _toNum(color.z !== undefined ? color.z : color.b, 0) * 255.0
                );
            }
            return _toNum(color, 0) * 255.0;
        }
    };

    // =========================================================================
    // WEVector
    // =========================================================================
    var WEVector = {
        angleVector2: function(angle) {
            var a = _toNum(angle, 0) * DEG_TO_RAD;
            return new Vec2(Math.cos(a), Math.sin(a));
        },
        vectorAngle2: function(v1, v2) {
            if (!v1 || typeof v1 !== 'object') return 0;
            var a1 = Math.atan2(_toNum(v1.y, 0), _toNum(v1.x, 0));
            if (v2 && typeof v2 === 'object') {
                var a2 = Math.atan2(_toNum(v2.y, 0), _toNum(v2.x, 0));
                return (a2 - a1) * RAD_TO_DEG;
            }
            return a1 * RAD_TO_DEG;
        }
    };

    // =========================================================================
    // createScriptProperties builder
    // =========================================================================
    function _makeCreateScriptProperties(overrides) {
        return function createScriptProperties() {
            var props = {};
            function addEntry(def) {
                if (def && def.name) {
                    var val = def.value;
                    if (typeof val === 'string' && def._isColor) {
                        val = new Vec3(val);
                    }
                    props[def.name] = val;
                }
                return builder;
            }
            var builder = {
                addSlider: function(def) { return addEntry(def); },
                addCheckbox: function(def) { return addEntry(def); },
                addColor: function(def) {
                    if (def && typeof def.value === 'string') {
                        var cloned = Object.assign({}, def, { _isColor: true });
                        return addEntry(cloned);
                    }
                    return addEntry(def);
                },
                addCombo: function(def) { return addEntry(def); },
                addText: function(def) { return addEntry(def); },
                addFile: function(def) { return addEntry(def); },
                addDirectory: function(def) { return addEntry(def); },
                addTexture: function(def) { return addEntry(def); },
                addSceneProperty: function(def) { return addEntry(def); },
                addGroup: function(def) { return builder; },
                addSeparator: function() { return builder; },
                finish: function() {
                    if (overrides && typeof overrides === 'object') {
                        var keys = Object.keys(overrides);
                        for (var i = 0; i < keys.length; i++) {
                            var k = keys[i];
                            props[k] = overrides[k];
                        }
                    }
                    return props;
                }
            };
            return builder;
        };
    }

    // =========================================================================
    // Bridge & Proxies
    // =========================================================================
    var bridge = global.__kabeBridge;

    var _layerCache = Object.create(null);
    var _effectCache = Object.create(null);
    var _animationCache = Object.create(null);
    var _videoTextureCache = Object.create(null);

    function _wrapVideoTexture(handle) {
        if (!handle) return null;
        if (_videoTextureCache[handle]) return _videoTextureCache[handle];
        var vid = {
            get duration() { return bridge.videoTexGetDuration(handle); },
            get rate() { return bridge.videoTexGetRate(handle); },
            set rate(v) { bridge.videoTexSetRate(handle, _toNum(v, 1)); },
            get volume() { return bridge.videoTexGetVolume(handle); },
            set volume(v) { bridge.videoTexSetVolume(handle, _toNum(v, 1)); },
            getCurrentTime: function() { return bridge.videoTexGetCurrentTime(handle); },
            setCurrentTime: function(seconds) { bridge.videoTexSetCurrentTime(handle, _toNum(seconds, 0)); },
            isPlaying: function() { return Boolean(bridge.videoTexIsPlaying(handle)); },
            play: function() { bridge.videoTexPlay(handle); },
            pause: function() { bridge.videoTexPause(handle); },
            stop: function() { bridge.videoTexStop(handle); }
        };
        _videoTextureCache[handle] = vid;
        return vid;
    }

    function _wrapAnimation(handle) {
        if (!handle) return null;
        if (_animationCache[handle]) return _animationCache[handle];
        var anim = {
            get name() { return bridge.animGetName(handle); },
            get frame() { return bridge.animGetFrame(handle); },
            set frame(v) { bridge.animSetFrame(handle, _toNum(v, 0)); },
            get frameCount() { return bridge.animGetFrameCount(handle); },
            get rate() { return bridge.animGetRate(handle); },
            set rate(v) { bridge.animSetRate(handle, _toNum(v, 1)); },
            get blend() { return bridge.animGetBlend(handle); },
            set blend(v) { bridge.animSetBlend(handle, _toNum(v, 1)); },
            isPlaying: function() { return Boolean(bridge.animIsPlaying(handle)); },
            play: function() { bridge.animPlay(handle); },
            pause: function() { bridge.animPause(handle); },
            stop: function() { bridge.animStop(handle); },
            getBlend: function() { return bridge.animGetBlend(handle); },
            setBlend: function(v) { bridge.animSetBlend(handle, _toNum(v, 1)); }
        };
        _animationCache[handle] = anim;
        return anim;
    }

    function _wrapEffect(handle) {
        if (!handle) return null;
        if (_effectCache[handle]) return _effectCache[handle];
        var base = {
            get name() { return bridge.effectGetName(handle); },
            get visible() { return Boolean(bridge.effectGetVisible(handle)); },
            set visible(v) { bridge.effectSetVisible(handle, Boolean(v)); },
            get alpha() { return bridge.effectGetAlpha(handle); },
            set alpha(v) { bridge.effectSetAlpha(handle, _toNum(v, 1)); },
            getProperty: function(key) { return bridge.effectGetProperty(handle, String(key)); },
            setProperty: function(key, value) { bridge.effectSetProperty(handle, String(key), value); }
        };
        var proxy = new Proxy(base, {
            get: function(target, prop, receiver) {
                if (prop in target) return Reflect.get(target, prop, receiver);
                if (typeof prop === 'string') return bridge.effectGetProperty(handle, prop);
                return undefined;
            },
            set: function(target, prop, value, receiver) {
                if (prop in target) return Reflect.set(target, prop, value, receiver);
                if (typeof prop === 'string') {
                    bridge.effectSetProperty(handle, prop, value);
                    return true;
                }
                return false;
            }
        });
        _effectCache[handle] = proxy;
        return proxy;
    }

    function _wrapLayer(handle) {
        if (!handle) return null;
        if (_layerCache[handle]) return _layerCache[handle];
        var base = {
            get __handle() { return handle; },
            get id() { return bridge.layerGetId(handle); },
            get name() { return bridge.layerGetName(handle); },
            get origin() { return bridge.layerGetOrigin(handle); },
            set origin(v) { bridge.layerSetOrigin(handle, v); },
            get scale() { return bridge.layerGetScale(handle); },
            set scale(v) { bridge.layerSetScale(handle, v); },
            get angles() { return bridge.layerGetAngles(handle); },
            set angles(v) { bridge.layerSetAngles(handle, v); },
            get size() { return bridge.layerGetSize(handle); },
            set size(v) { bridge.layerSetSize(handle, v); },
            get visible() { return Boolean(bridge.layerGetVisible(handle)); },
            set visible(v) { bridge.layerSetVisible(handle, Boolean(v)); },
            get alpha() { return bridge.layerGetAlpha(handle); },
            set alpha(v) { bridge.layerSetAlpha(handle, _toNum(v, 1)); },
            get color() { return bridge.layerGetColor(handle); },
            set color(v) { bridge.layerSetColor(handle, v); },
            get parallaxDepth() { return bridge.layerGetParallaxDepth(handle); },
            set parallaxDepth(v) { bridge.layerSetParallaxDepth(handle, v); },
            get text() { return bridge.layerGetText(handle); },
            set text(v) { bridge.layerSetText(handle, v === null || v === undefined ? null : String(v)); },
            get volume() { return bridge.layerGetVolume(handle); },
            set volume(v) { bridge.layerSetVolume(handle, _toNum(v, 1)); },
            isPlaying: function() { return Boolean(bridge.layerIsPlaying(handle)); },
            play: function() { bridge.layerPlay(handle); },
            pause: function() { bridge.layerPause(handle); },
            stop: function() { bridge.layerStop(handle); },
            getParent: function() { return _wrapLayer(bridge.layerGetParent(handle)); },
            setParent: function(parentLayer) { bridge.layerSetParent(handle, parentLayer ? (parentLayer.__handle || 0) : 0); },
            getChildren: function() {
                var handles = bridge.layerGetChildren(handle);
                if (!handles || !handles.length) return [];
                var out = [];
                for (var c = 0; c < handles.length; c++) {
                    var child = _wrapLayer(handles[c]);
                    if (child) out.push(child);
                }
                return out;
            },
            getContentSize: function() { return bridge.layerGetSize(handle); },
            getEffect: function(nameOrIndex) {
                if (typeof nameOrIndex === 'number') {
                    return _wrapEffect(bridge.layerGetEffectByIndex(handle, nameOrIndex | 0));
                }
                return _wrapEffect(bridge.layerGetEffectByName(handle, String(nameOrIndex)));
            },
            getEffectCount: function() { return bridge.layerGetEffectCount(handle); },
            getAnimation: function(nameOrIndex) {
                if (typeof nameOrIndex === 'number') {
                    return _wrapAnimation(bridge.layerGetAnimationByIndex(handle, nameOrIndex | 0));
                }
                return _wrapAnimation(bridge.layerGetAnimationByName(handle, String(nameOrIndex)));
            },
            getAnimationCount: function() { return bridge.layerGetAnimationCount(handle); },
            getTextureAnimation: function() { return _wrapAnimation(bridge.layerGetTextureAnimation(handle)); },
            getVideoTexture: function() { return _wrapVideoTexture(bridge.layerGetVideoTexture(handle)); },
            getProperty: function(key) { return bridge.layerGetProperty(handle, String(key)); },
            setProperty: function(key, value) { bridge.layerSetProperty(handle, String(key), value); }
        };
        var proxy = new Proxy(base, {
            get: function(target, prop, receiver) {
                if (prop in target) return Reflect.get(target, prop, receiver);
                if (typeof prop === 'string') return bridge.layerGetProperty(handle, prop);
                return undefined;
            },
            set: function(target, prop, value, receiver) {
                if (prop in target) return Reflect.set(target, prop, value, receiver);
                if (typeof prop === 'string') {
                    bridge.layerSetProperty(handle, prop, value);
                    return true;
                }
                return false;
            }
        });
        _layerCache[handle] = proxy;
        return proxy;
    }

    // =========================================================================
    // thisScene
    // =========================================================================
    var thisScene = {
        get fov() { return bridge.sceneGetNumber('fov'); },
        set fov(v) { bridge.sceneSetNumber('fov', _toNum(v, 50)); },
        get nearz() { return bridge.sceneGetNumber('nearz'); },
        set nearz(v) { bridge.sceneSetNumber('nearz', _toNum(v, 0.01)); },
        get farz() { return bridge.sceneGetNumber('farz'); },
        set farz(v) { bridge.sceneSetNumber('farz', _toNum(v, 10000)); },
        get clearenabled() { return Boolean(bridge.sceneGetBool('clearenabled')); },
        set clearenabled(v) { bridge.sceneSetBool('clearenabled', Boolean(v)); },
        get clearcolor() { return bridge.sceneGetVec3('clearcolor'); },
        set clearcolor(v) { bridge.sceneSetVec3('clearcolor', v); },
        get ambientcolor() { return bridge.sceneGetVec3('ambientcolor'); },
        set ambientcolor(v) { bridge.sceneSetVec3('ambientcolor', v); },
        get skylightcolor() { return bridge.sceneGetVec3('skylightcolor'); },
        set skylightcolor(v) { bridge.sceneSetVec3('skylightcolor', v); },
        get bloom() { return Boolean(bridge.sceneGetBool('bloom')); },
        set bloom(v) { bridge.sceneSetBool('bloom', Boolean(v)); },
        get bloomstrength() { return bridge.sceneGetNumber('bloomstrength'); },
        set bloomstrength(v) { bridge.sceneSetNumber('bloomstrength', _toNum(v, 2)); },
        get bloomthreshold() { return bridge.sceneGetNumber('bloomthreshold'); },
        set bloomthreshold(v) { bridge.sceneSetNumber('bloomthreshold', _toNum(v, 0.65)); },
        get camerashake() { return Boolean(bridge.sceneGetBool('camerashake')); },
        set camerashake(v) { bridge.sceneSetBool('camerashake', Boolean(v)); },
        get camerashakeamplitude() { return bridge.sceneGetNumber('camerashakeamplitude'); },
        set camerashakeamplitude(v) { bridge.sceneSetNumber('camerashakeamplitude', _toNum(v, 0.5)); },
        get camerashakespeed() { return bridge.sceneGetNumber('camerashakespeed'); },
        set camerashakespeed(v) { bridge.sceneSetNumber('camerashakespeed', _toNum(v, 1)); },
        get camerashakeroughness() { return bridge.sceneGetNumber('camerashakeroughness'); },
        set camerashakeroughness(v) { bridge.sceneSetNumber('camerashakeroughness', _toNum(v, 1)); },
        get cameraparallax() { return Boolean(bridge.sceneGetBool('cameraparallax')); },
        set cameraparallax(v) { bridge.sceneSetBool('cameraparallax', Boolean(v)); },
        get cameraparallaxamount() { return bridge.sceneGetNumber('cameraparallaxamount'); },
        set cameraparallaxamount(v) { bridge.sceneSetNumber('cameraparallaxamount', _toNum(v, 0.5)); },
        get cameraparallaxdelay() { return bridge.sceneGetNumber('cameraparallaxdelay'); },
        set cameraparallaxdelay(v) { bridge.sceneSetNumber('cameraparallaxdelay', _toNum(v, 0.1)); },
        get cameraparallaxmouseinfluence() { return bridge.sceneGetNumber('cameraparallaxmouseinfluence'); },
        set cameraparallaxmouseinfluence(v) { bridge.sceneSetNumber('cameraparallaxmouseinfluence', _toNum(v, 0.5)); },
        get ortho() { return Boolean(bridge.sceneGetBool('ortho')); },
        set ortho(v) { bridge.sceneSetBool('ortho', Boolean(v)); },
        getLayer: function(nameOrIndex) {
            if (typeof nameOrIndex === 'number') {
                return _wrapLayer(bridge.sceneGetLayerByIndex(nameOrIndex | 0));
            }
            return _wrapLayer(bridge.sceneGetLayerByName(String(nameOrIndex)));
        },
        getLayerCount: function() {
            return bridge.sceneGetLayerCount();
        },
        getLayerIndex: function(layerOrName) {
            var count = bridge.sceneGetLayerCount();
            if (typeof layerOrName === 'string') {
                for (var i = 0; i < count; i++) {
                    var candidate = _wrapLayer(bridge.sceneGetLayerByIndex(i));
                    if (candidate && candidate.name === layerOrName) return i;
                }
                return -1;
            }
            for (var j = 0; j < count; j++) {
                if (_wrapLayer(bridge.sceneGetLayerByIndex(j)) === layerOrName) return j;
            }
            return -1;
        },
        getInitialLayerConfig: function(nameOrIndex) {
            if (typeof nameOrIndex === 'number') {
                return bridge.sceneGetInitialLayerConfigByIndex(nameOrIndex | 0);
            }
            return bridge.sceneGetInitialLayerConfigByName(String(nameOrIndex));
        },
        createLayer: function(pathOrConfig) {
            if (pathOrConfig && typeof pathOrConfig === 'object') {
                return _wrapLayer(bridge.sceneCreateLayerFromConfig(pathOrConfig));
            }
            return _wrapLayer(bridge.sceneCreateLayer(String(pathOrConfig)));
        },
        sortLayer: function(layer, index) {
            if (layer && typeof layer.id === 'number') bridge.sceneSortLayer(layer.__handle || 0, index | 0);
        },
        destroyLayer: function(layer) {
            if (layer && typeof layer.id === 'number') bridge.sceneDestroyLayer(layer.__handle || 0);
        },
        enumerateLayers: function() {
            var count = bridge.sceneGetLayerCount();
            var result = [];
            for (var i = 0; i < count; i++) {
                var layer = _wrapLayer(bridge.sceneGetLayerByIndex(i));
                if (layer) result.push(layer);
            }
            return result;
        },
        getCameraTransforms: function() {
            return bridge.sceneGetCameraTransforms();
        },
        getCameraPosition: function() {
            var t = bridge.sceneGetCameraTransforms();
            return t ? t.eye : new Vec3(0, 0, 0);
        },
        getCameraCenter: function() {
            var t = bridge.sceneGetCameraTransforms();
            return t ? t.center : new Vec3(0, 0, -1);
        },
        getCameraUp: function() {
            var t = bridge.sceneGetCameraTransforms();
            return t ? t.up : new Vec3(0, 1, 0);
        },
        getAsset: function(path) {
            return bridge.engineRegisterAsset(String(path));
        },
        setCameraTransforms: function(transforms) {
            if (transforms && typeof transforms === 'object') {
                bridge.sceneSetCameraTransforms(transforms.eye, transforms.center, transforms.up);
            }
        }
    };

    // =========================================================================
    // shared & localStorage
    // =========================================================================
    var shared = {};

    var localStorage = {
        LOCATION_GLOBAL: 0,
        LOCATION_SCREEN: 1,
        get: function(key, location) {
            var loc = location === undefined ? 0 : (location | 0);
            return bridge.storageGet(String(key), loc);
        },
        set: function(key, value, location) {
            var loc = location === undefined ? 0 : (location | 0);
            bridge.storageSet(String(key), value, loc);
        },
        delete: function(key, location) {
            var loc = location === undefined ? 0 : (location | 0);
            bridge.storageDelete(String(key), loc);
        },
        clear: function(location) {
            if (location === undefined || location === null) {
                bridge.storageClear(-1);
            } else {
                bridge.storageClear(location | 0);
            }
        }
    };

    // =========================================================================
    // AudioBuffers registry
    // =========================================================================
    var _audioBuffers = [];

    function _normalizeAudioResolution(res) {
        var r = _toNum(res, 16) | 0;
        if (r <= 16) return 16;
        if (r <= 32) return 32;
        return 64;
    }

    function _createAudioBuffer(resolution) {
        var res = _normalizeAudioResolution(resolution);
        var buf = {
            resolution: res,
            left: new Float32Array(res),
            right: new Float32Array(res),
            average: new Float32Array(res)
        };
        _audioBuffers.push(buf);
        bridge.syncAudioBuffer(buf);
        return buf;
    }

    function _updateAudioBuffers() {
        for (var b = 0; b < _audioBuffers.length; b++) {
            bridge.syncAudioBuffer(_audioBuffers[b]);
        }
    }

    // =========================================================================
    // engine & input
    // =========================================================================
    var engine = {
        AUDIO_RESOLUTION_16: 16,
        AUDIO_RESOLUTION_32: 32,
        AUDIO_RESOLUTION_64: 64,
        get screenResolution() { return bridge.engineGetScreenResolution(); },
        get canvasSize() { return bridge.engineGetCanvasSize(); },
        get userProperties() { return bridge.engineGetUserProperties(); },
        get timeOfDay() { return bridge.engineGetTimeOfDay(); },
        registerAsset: function(path) { return bridge.engineRegisterAsset(String(path)); },
        isWallpaper: function() { return Boolean(bridge.engineIsWallpaper()); },
        isScreensaver: function() { return false; },
        isDesktopDevice: function() { return Boolean(bridge.engineIsDesktopDevice()); },
        isRunningInEditor: function() { return Boolean(bridge.engineIsRunningInEditor()); },
        isPortrait: function() {
            var r = bridge.engineGetScreenResolution();
            return r ? r.y > r.x : false;
        },
        isLandscape: function() {
            var r = bridge.engineGetScreenResolution();
            return r ? r.x >= r.y : true;
        },
        get vram() { return 4096; },
        openUserShortcut: function() {},
        registerAudioBuffers: function(resolution) {
            return _createAudioBuffer(resolution);
        },
        setTimeout: function(callback, delayMs) {
            if (arguments.length > 2) {
                var extraArgs = Array.prototype.slice.call(arguments, 2);
                var orig = callback;
                callback = function() { orig.apply(null, extraArgs); };
            }
            return bridge.setTimeout(callback, _toNum(delayMs, 0));
        },
        clearTimeout: function(timerId) {
            bridge.clearTimer(timerId | 0);
        },
        setInterval: function(callback, intervalMs) {
            if (arguments.length > 2) {
                var extraArgs = Array.prototype.slice.call(arguments, 2);
                var orig = callback;
                callback = function() { orig.apply(null, extraArgs); };
            }
            return bridge.setInterval(callback, _toNum(intervalMs, 0));
        },
        clearInterval: function(timerId) {
            bridge.clearTimer(timerId | 0);
        }
    };

    Object.defineProperty(engine, '_frametime', {
        value: 0,
        writable: true,
        enumerable: false,
        configurable: false
    });
    Object.defineProperty(engine, '_runtime', {
        value: 0,
        writable: true,
        enumerable: false,
        configurable: false
    });
    Object.defineProperty(engine, 'frametime', {
        get: function() { return this._frametime; },
        enumerable: true,
        configurable: false
    });
    Object.defineProperty(engine, 'runtime', {
        get: function() { return this._runtime; },
        enumerable: true,
        configurable: false
    });

    var input = {
        get cursorWorldPosition() { return bridge.inputGetWorldPosition(); },
        get cursorScreenPosition() { return bridge.inputGetScreenPosition(); },
        get cursorLeftDown() { return Boolean(bridge.inputGetLeftDown()); },
        get cursorRightDown() { return Boolean(bridge.inputGetRightDown()); },
        get cursorMiddleDown() { return Boolean(bridge.inputGetMiddleDown()); }
    };

    // =========================================================================
    // console
    // =========================================================================
    function _formatArgs(args) {
        var parts = [];
        for (var i = 0; i < args.length; i++) {
            var a = args[i];
            if (a === null) parts.push('null');
            else if (a === undefined) parts.push('undefined');
            else if (typeof a === 'object' && typeof a.toString === 'function' && a.toString !== Object.prototype.toString) {
                parts.push(a.toString());
            } else if (typeof a === 'object') {
                try { parts.push(JSON.stringify(a)); } catch (_) { parts.push(String(a)); }
            } else {
                parts.push(String(a));
            }
        }
        return parts.join(' ');
    }

    var consoleObj = {
        log: function() { bridge.consoleLog('info', _formatArgs(arguments)); },
        info: function() { bridge.consoleLog('info', _formatArgs(arguments)); },
        warn: function() { bridge.consoleLog('warning', _formatArgs(arguments)); },
        error: function() { bridge.consoleLog('error', _formatArgs(arguments)); }
    };

    // =========================================================================
    // Global exports
    // =========================================================================
    global.Vec2 = Vec2;
    global.Vec3 = Vec3;
    global.Vec4 = Vec4;
    global.Mat4 = Mat4;
    global.WEMath = WEMath;
    global.WEColor = WEColor;
    global.WEVector = WEVector;
    global.createScriptProperties = _makeCreateScriptProperties(null);
    global.__kabeMakeCreateScriptProperties = _makeCreateScriptProperties;
    global.__kabeWrapLayer = _wrapLayer;
    global.__kabeWrapEffect = _wrapEffect;
    global.__kabeWrapAnimation = _wrapAnimation;
    global.__kabeUpdateAudioBuffers = _updateAudioBuffers;
    global.shared = shared;
    global.localStorage = localStorage;
    global.engine = engine;
    global.input = input;
    global.thisScene = thisScene;
    global.thisLayer = null;
    global.thisObject = null;
    global.thisEffect = null;
    global.MediaPlaybackEvent = {
        PLAYBACK_STOPPED: 0,
        PLAYBACK_PLAYING: 1,
        PLAYBACK_PAUSED: 2
    };
    global.console = consoleObj;
    global.setTimeout = engine.setTimeout;
    global.clearTimeout = engine.clearTimeout;
    global.setInterval = engine.setInterval;
    global.clearInterval = engine.clearInterval;
})(globalThis);
"""#
}

// MARK: - JSValue <-> ScriptValue Conversion

internal enum ScriptValueBridge {
    static func jsValue(from value: ScriptValue, in context: JSContext) -> JSValue {
        switch value {
        case .number(let n):
            return JSValue(double: n, in: context)
        case .bool(let b):
            return JSValue(bool: b, in: context)
        case .string(let s):
            return JSValue(object: s, in: context)
        case .vec2(let x, let y):
            if let ctor = context.objectForKeyedSubscript("Vec2"),
               !ctor.isUndefined,
               let val = ctor.construct(withArguments: [x, y]),
               !val.isUndefined {
                return val
            }
            return JSValue(object: ["x": x, "y": y], in: context)
        case .vec3(let x, let y, let z):
            if let ctor = context.objectForKeyedSubscript("Vec3"),
               !ctor.isUndefined,
               let val = ctor.construct(withArguments: [x, y, z]),
               !val.isUndefined {
                return val
            }
            return JSValue(object: ["x": x, "y": y, "z": z], in: context)
        case .vec4(let x, let y, let z, let w):
            if let ctor = context.objectForKeyedSubscript("Vec4"),
               !ctor.isUndefined,
               let val = ctor.construct(withArguments: [x, y, z, w]),
               !val.isUndefined {
                return val
            }
            return JSValue(object: ["x": x, "y": y, "z": z, "w": w], in: context)
        case .null:
            return JSValue(nullIn: context)
        case .array(let items):
            let jsArray = items.map { jsValue(from: $0, in: context) }
            return JSValue(object: jsArray, in: context)
        case .object(let dict):
            let jsObj = JSValue(newObjectIn: context)!
            for (k, v) in dict {
                jsObj.setObject(jsValue(from: v, in: context), forKeyedSubscript: k as NSString)
            }
            return jsObj
        }
    }

    static func jsVec2(_ vector: SIMD2<Double>, in context: JSContext) -> JSValue {
        jsValue(from: .vec2(vector.x, vector.y), in: context)
    }

    static func jsVec3(_ vector: SIMD3<Double>, in context: JSContext) -> JSValue {
        jsValue(from: .vec3(vector.x, vector.y, vector.z), in: context)
    }

    static func jsVec4(_ vector: SIMD4<Double>, in context: JSContext) -> JSValue {
        jsValue(from: .vec4(vector.x, vector.y, vector.z, vector.w), in: context)
    }

    static func scriptValue(from jsValue: JSValue?, in context: JSContext, depth: Int = 0) -> ScriptValue {
        guard depth < 32, let jsValue, !jsValue.isNull, !jsValue.isUndefined else {
            return .null
        }
        if jsValue.isBoolean {
            return .bool(jsValue.toBool())
        }
        if jsValue.isNumber {
            return .number(jsValue.toDouble())
        }
        if jsValue.isString {
            return .string(jsValue.toString())
        }
        if let vec4Ctor = context.objectForKeyedSubscript("Vec4"),
           !vec4Ctor.isUndefined,
           jsValue.isInstance(of: vec4Ctor) {
            let x = jsValue.forProperty("x")?.toDouble() ?? 0
            let y = jsValue.forProperty("y")?.toDouble() ?? 0
            let z = jsValue.forProperty("z")?.toDouble() ?? 0
            let w = jsValue.forProperty("w")?.toDouble() ?? 0
            return .vec4(x, y, z, w)
        }
        if let vec3Ctor = context.objectForKeyedSubscript("Vec3"),
           !vec3Ctor.isUndefined,
           jsValue.isInstance(of: vec3Ctor) {
            let x = jsValue.forProperty("x")?.toDouble() ?? 0
            let y = jsValue.forProperty("y")?.toDouble() ?? 0
            let z = jsValue.forProperty("z")?.toDouble() ?? 0
            return .vec3(x, y, z)
        }
        if let vec2Ctor = context.objectForKeyedSubscript("Vec2"),
           !vec2Ctor.isUndefined,
           jsValue.isInstance(of: vec2Ctor) {
            let x = jsValue.forProperty("x")?.toDouble() ?? 0
            let y = jsValue.forProperty("y")?.toDouble() ?? 0
            return .vec2(x, y)
        }
        if jsValue.isArray {
            let length = Int(jsValue.forProperty("length")?.toInt32() ?? 0)
            var items: [ScriptValue] = []
            items.reserveCapacity(max(0, length))
            for i in 0..<max(0, length) {
                items.append(scriptValue(from: jsValue.atIndex(i), in: context, depth: depth + 1))
            }
            return .array(items)
        }
        if jsValue.isObject {
            let keysValue = context.objectForKeyedSubscript("Object")?.forProperty("keys")?.call(withArguments: [jsValue])
            let keyCount = Int(keysValue?.forProperty("length")?.toInt32() ?? 0)
            var dict: [String: ScriptValue] = [:]
            for i in 0..<max(0, keyCount) {
                if let key = keysValue?.atIndex(i)?.toString() {
                    dict[key] = scriptValue(from: jsValue.forProperty(key), in: context, depth: depth + 1)
                }
            }
            return .object(dict)
        }
        return .null
    }

    static func simd2(from jsValue: JSValue?, fallback: SIMD2<Double> = .zero) -> SIMD2<Double> {
        guard let jsValue, !jsValue.isNull, !jsValue.isUndefined else { return fallback }
        if jsValue.isNumber {
            let s = jsValue.toDouble()
            return SIMD2<Double>(s, s)
        }
        let x = jsValue.forProperty("x")?.toDouble() ?? jsValue.forProperty("r")?.toDouble() ?? fallback.x
        let y = jsValue.forProperty("y")?.toDouble() ?? jsValue.forProperty("g")?.toDouble() ?? fallback.y
        return SIMD2<Double>(x, y)
    }

    static func simd3(from jsValue: JSValue?, fallback: SIMD3<Double> = .zero) -> SIMD3<Double> {
        guard let jsValue, !jsValue.isNull, !jsValue.isUndefined else { return fallback }
        if jsValue.isNumber {
            let s = jsValue.toDouble()
            return SIMD3<Double>(s, s, s)
        }
        let x = jsValue.forProperty("x")?.toDouble() ?? jsValue.forProperty("r")?.toDouble() ?? fallback.x
        let y = jsValue.forProperty("y")?.toDouble() ?? jsValue.forProperty("g")?.toDouble() ?? fallback.y
        let z = jsValue.forProperty("z")?.toDouble() ?? jsValue.forProperty("b")?.toDouble() ?? fallback.z
        return SIMD3<Double>(x, y, z)
    }
}
