pragma circom 2.1.0;

// Outputs and bus fields of components waiting for their tagged inputs, read in arms of inline switches with
// an unknown condition: the reference never evaluates the arm, and the witness reads the current values.
bus B() {
    signal x;
    signal y[2];
}

template S() {
    signal input i;
    signal input {binary} t;
    signal output q[2];
    q[0] <== i * t;
    q[1] <== q[0] * i + 1;
}

template U() {
    signal input i;
    signal input {binary} t;
    output B q[2];
    q[0].x <== i * t;
    q[0].y[0] <== i;
    q[0].y[1] <== i + 1;
    q[1].x <== i + 2;
    q[1].y[0] <== 3;
    q[1].y[1] <== i * i;
}

template M() {
    signal input a;
    signal {binary} b;
    b <== 1;
    signal output o[4];
    component c = S();
    component u = U();
    o[0] <-- a > 1 ? c.q[1] : 0;
    o[1] <-- a > 1 ? u.q[1].y[1] + u.q[0].x : 5;
    c.i <== a;
    c.t <== b;
    o[2] <-- a > 1 ? c.q[1] + u.q[1].y[0] : 6;
    u.i <== a;
    u.t <== b;
    o[3] <-- a > 1 ? u.q[1].y[1] : 4;
}

component main = M();
