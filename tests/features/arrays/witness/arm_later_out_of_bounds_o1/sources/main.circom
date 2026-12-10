pragma circom 2.1.0;

// Constant indexes past a signal of a component created later, read in arms of inline switches with an
// unknown condition: the reference accepts them, and okcircom's witness fails when it reaches one.
template S() {
    signal input i;
    signal output q[2];
    q[0] <== i * i;
    q[1] <== q[0] + 1;
}

template M() {
    signal input a;
    signal output o[3];
    component c;
    o[0] <-- a > 1 ? c.q[5] : 7;
    var v[2];
    v = a > 1 ? [c.q[0], c.q[7]] : [1, 2];
    o[1] <-- v[0] + v[1];
    o[2] <-- a > 3 ? c.q[1] : a;
    c = S();
    c.i <== a;
}

component main = M();
