pragma circom 2.2.3;

// Bus signals stored and read through indexes unknown at constraint generation: constraint generation
// leaves the stores out and reads one unconstrained value; the witness uses the selected signals.
bus Point() {
    signal x;
    signal y[2];
}

bus Pair() {
    Point() p[2];
}

template Scale(k) {
    signal input a;
    output Point() out;
    out.x <== a * k;
    out.y[0] <== a + k;
    out.y[1] <== a - k;
}

template BusAccess() {
    signal input i;
    signal input a;
    input Point() in[2];
    output Point() o[2];
    output Pair() w;
    signal output r[5];
    o[i].x <-- a;
    o[i].y[1 - i] <-- a + 2;
    o[i].y[i] <-- a + 3;
    o[1 - i] <-- in[i];
    w.p[i].x <-- 7;
    w.p[i].y[i] <-- 8;
    w.p[i].y[1 - i] <-- 9;
    w.p[1 - i] <-- in[0];
    component s[2];
    s[0] = Scale(3);
    s[1] = Scale(5);
    s[0].a <== a;
    s[1].a <== a;
    r[0] <-- in[i].x;
    r[1] <-- in[1 - i].y[i];
    r[2] <-- in[1].y[i];
    r[3] <-- s[i].out.x;
    r[4] <-- s[1 - i].out.y[i];
}

component main = BusAccess();
