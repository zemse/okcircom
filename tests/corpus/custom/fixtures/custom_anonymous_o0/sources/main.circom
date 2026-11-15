pragma circom 2.2.3;
pragma custom_templates;

// Anonymous custom components in an ordinary template, also inside a loop.
template custom Mul(k) {
    signal input a;
    signal input b;
    signal output c;
    c <-- a * b * k;
}

template Main() {
    signal input x;
    signal input y;
    signal output o;
    signal acc[3];
    acc[0] <== Mul(2)(x, y);
    for (var i = 1; i < 3; i++) {
        acc[i] <== Mul(i)(acc[i - 1], x);
    }
    signal last <== Mul(2)(y, y);
    o <== acc[2] + last;
}

component main = Main();
