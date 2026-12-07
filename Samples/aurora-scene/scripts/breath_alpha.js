'use strict';

export var scriptProperties = createScriptProperties()
    .addSlider({ name: 'minAlpha', value: 0.45 })
    .addSlider({ name: 'maxAlpha', value: 0.90 })
    .addSlider({ name: 'speed', value: 0.85 })
    .addSlider({ name: 'phase', value: 0.0 })
    .finish();

function computeAlpha() {
    var t = engine.runtime * scriptProperties.speed + scriptProperties.phase;
    var wave = 0.5 + 0.5 * Math.sin(t);
    return scriptProperties.minAlpha + (scriptProperties.maxAlpha - scriptProperties.minAlpha) * wave;
}

export function init(value) {
    return computeAlpha();
}

export function update(value) {
    return computeAlpha();
}
