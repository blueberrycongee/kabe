'use strict';

var baseOrigin = null;

export function init(value) {
    baseOrigin = value ? value.copy() : new Vec3(960, 620, 0);
    return baseOrigin;
}

export function update(value) {
    if (!baseOrigin) {
        baseOrigin = value ? value.copy() : new Vec3(960, 620, 0);
    }
    var t = engine.runtime;
    var dx = Math.sin(t * 0.42) * 28.0;
    var dy = Math.cos(t * 0.65) * 14.0;
    return new Vec3(baseOrigin.x + dx, baseOrigin.y + dy, baseOrigin.z);
}
