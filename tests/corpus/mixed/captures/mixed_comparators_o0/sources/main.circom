pragma circom 2.2.3;

// circomlib-style bit decomposition and comparators: loops, `<--` with shifts, component arrays,
// function-computed sizes and anonymous components.

function nbits(a) {
    var n = 1;
    var r = 0;
    while (n - 1 < a) {
        r++;
        n *= 2;
    }
    return r;
}

template Num2Bits(n) {
    signal input in;
    signal output out[n];
    var lc1 = 0;
    var e2 = 1;
    for (var i = 0; i < n; i++) {
        out[i] <-- (in >> i) & 1;
        out[i] * (out[i] - 1) === 0;
        lc1 += out[i] * e2;
        e2 = e2 + e2;
    }
    lc1 === in;
}

template Bits2Num(n) {
    signal input in[n];
    signal output out;
    var lc1 = 0;
    var e2 = 1;
    for (var i = 0; i < n; i++) {
        lc1 += in[i] * e2;
        e2 = e2 + e2;
    }
    lc1 ==> out;
}

template IsZero() {
    signal input in;
    signal output out;
    signal inv;
    inv <-- in != 0 ? 1 / in : 0;
    out <== -in * inv + 1;
    in * out === 0;
}

template IsEqual() {
    signal input in[2];
    signal output out;
    component isz = IsZero();
    in[1] - in[0] ==> isz.in;
    isz.out ==> out;
}

template LessThan(n) {
    assert(n <= 252);
    signal input in[2];
    signal output out;
    component n2b = Num2Bits(n + 1);
    n2b.in <== in[0] + (1 << n) - in[1];
    out <== 1 - n2b.out[n];
}

template GreaterEqThan(n) {
    signal input in[2];
    signal output out;
    signal lt <== LessThan(n)([in[0], in[1]]);
    out <== 1 - lt;
}

template T(max) {
    var n = nbits(max);
    signal input a;
    signal input b;
    signal output lt;
    signal output ge;
    signal output eq;
    signal output back;
    signal output zeros[3];
    lt <== LessThan(n)([a, b]);
    ge <== GreaterEqThan(n)([a, b]);
    component eqc = IsEqual();
    eqc.in <== [a, b];
    eq <== eqc.out;
    component bits = Num2Bits(n);
    bits.in <== a;
    back <== Bits2Num(n)(bits.out);
    for (var i = 0; i < 3; i++) {
        zeros[i] <== IsZero()(a - i);
    }
}

component main {public [a]} = T(100);
