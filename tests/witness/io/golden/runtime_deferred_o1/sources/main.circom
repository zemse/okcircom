pragma circom 2.2.3;

// Subcomponents created before or after their inputs' sources are computed, inputs set out of
// order across loops, chains whose runs are triggered by the last input, and anonymous components.
template Add() {
    signal input a;
    signal input b;
    signal output c;
    log("add", a, b);
    c <== a + b;
}

template MulAdd(n) {
    signal input x[n];
    signal input k;
    signal output y;
    var acc = 0;
    for (var i = 0; i < n; i++) {
        acc += x[i] * (i + 1);
    }
    y <== acc * k;
}

template Main() {
    signal input x[3];
    signal input s;
    signal output o[3];
    signal output p;
    signal output q;
    signal output r;
    component adds[3];
    for (var i = 0; i < 3; i++) {
        adds[i] = Add();
    }
    for (var i = 2; i >= 0; i--) {
        adds[i].b <== x[i];
    }
    for (var i = 0; i < 3; i++) {
        adds[i].a <== i == 0 ? s : adds[i - 1].c;
        o[i] <== adds[i].c;
    }
    component late;
    signal t;
    t <== x[0] * s;
    late = Add();
    late.b <== s;
    late.a <== t;
    p <== late.c;
    component m = MulAdd(3);
    m.k <== s;
    m.x[2] <== x[0];
    m.x[0] <== x[2];
    m.x[1] <== x[1];
    q <== m.y;
    r <== Add()(p, q);
}

component main = Main();
