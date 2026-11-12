pragma circom 2.2.3;

// Inline arrays stored into signal arrays, rows and component inputs, and compared element-wise.
template Pair() {
    signal input x[2];
    signal output y[2];
    y[0] <== x[0] * x[1];
    y[1] <== x[1] + 1;
}

template ArrayLiteralSignals() {
    signal input a;
    signal input b;
    signal output o[2][2];
    signal output p[2];
    signal t[2];
    component c = Pair();
    o[1] <== [a, b];
    o[0] <== [b * a, a + b];
    t <-- [a * 3, b];
    [t[0], t[1]] === [3 * a, b];
    c.x <== [a, b];
    p <== c.y;
}

component main = ArrayLiteralSignals();
