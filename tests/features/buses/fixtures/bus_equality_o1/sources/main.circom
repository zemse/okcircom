pragma circom 2.2.3;

// `===` between buses and bus arrays, a weak field assignment and an intermediate bus array.
bus Pair() {
    signal a;
    signal b;
}

template BusEquality() {
    Pair input x[2];
    Pair input y[2];
    Pair m;
    Pair n[2];
    signal output o;
    x === y;
    x[1] === y[0];
    m.b <-- x[0].a;
    m.a <== x[0].b;
    m.b === x[0].a;
    n[0] <== x[1];
    n[1].a <== m.a;
    n[1].b <== m.b + n[0].a;
    o <== n[1].b * n[0].b;
}

component main = BusEquality();
