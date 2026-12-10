pragma circom 2.1.0;

// Component outputs read in an unknown inline switch arm before the component's inputs are set: an array
// element, a component array element, a bus field and a whole array.
bus P() {
    signal x;
    signal y;
}

template S() {
    signal input i;
    signal output q[2];
    q[0] <== i * i;
    q[1] <== q[0] * i;
}

template T() {
    signal input i;
    signal output q;
    q <== i * i;
}

template B() {
    signal input i;
    P() output q;
    q.x <== i * i;
    q.y <== q.x * i;
}

template Main() {
    signal input a;
    signal output o[4];
    component s = S();
    o[0] <-- a > 1 ? s.q[1] : 0;
    component t[2];
    t[0] = T();
    t[1] = T();
    o[1] <-- a > 1 ? t[1].q : 0;
    component b = B();
    o[2] <-- a > 1 ? b.q.y : 0;
    component w = S();
    var u[2] = a > 1 ? w.q : [1, 2];
    o[3] <-- u[1];
    s.i <== a;
    t[0].i <== a;
    t[1].i <== a;
    b.i <== a;
    w.i <== a;
}

component main = Main();
