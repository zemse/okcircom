pragma circom 2.2.3;

// The same bus field stored on every iteration through a run-time index: the last store wins.
bus P() {
    signal x;
    signal y[2];
}

template Loop() {
    signal input i;
    signal input v;
    output P() o[2];
    for (var k = 0; k < 3; k++) {
        o[i].y[0] <-- v + k;
    }
    log(o[i].y[0]);
}

component main = Loop();
