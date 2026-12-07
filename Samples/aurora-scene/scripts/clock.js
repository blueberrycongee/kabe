'use strict';

function pad2(n) {
    return n < 10 ? '0' + n : '' + n;
}

function formatCurrentTime() {
    var now = new Date();
    return pad2(now.getHours()) + ':' + pad2(now.getMinutes()) + ':' + pad2(now.getSeconds());
}

export function init(value) {
    return formatCurrentTime();
}

export function update(value) {
    return formatCurrentTime();
}
