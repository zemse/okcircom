pragma circom 2.1.0;

// In a program using tags, arms of inline switches with an unknown condition reading whole bus field arrays
// of components created later, a bus field named like a tag and a component output named like a tag.
bus B() {
    signal x;
    signal y[2];
}

bus C() {
    signal binary;
}

template S() {
    signal input {binary} i;
    output B q;
    q.x <== i * i;
    q.y[0] <== i;
    q.y[1] <== i + 1;
}

template T() {
    signal input i;
    signal output maxbit;
    maxbit <== i * i;
}

template M() {
    signal input a;
    signal output o[4];
    signal {binary} t;
    t <-- a;
    component c;
    var v[2] = a > 1 ? c.q.y : [1, 2];
    o[0] <-- v[0] + v[1];
    component d[2];
    var w[2] = a > 1 ? d[1].q.y : [3, 4];
    o[1] <-- w[0] * w[1];
    C e;
    e.binary <== a;
    o[2] <-- a > 1 ? e.binary : 5;
    signal {maxbit} m;
    m.maxbit = 2;
    m <-- a;
    component f = T();
    f.i <== m;
    o[3] <-- a > 1 ? f.maxbit + m : 6;
    c = S();
    c.i <== t;
    d[0] = S();
    d[1] = S();
    d[0].i <== t;
    d[1].i <== t;
}

component main = M();
