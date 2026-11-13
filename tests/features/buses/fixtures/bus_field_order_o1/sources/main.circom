pragma circom 2.2.3;

// Fields declared out of name order, stored as whole indexed bus elements.
bus Inner() {
    signal z;
    signal a;
}

bus Pair() {
    signal y;
    Inner w;
    signal x;
}

template Swap() {
    Pair input b[2];
    Pair output o[2];
    Pair output s;
    Pair m;
    o[0] <== b[1];
    o[1] <== b[0];
    m <== b[0];
    s <-- b[1];
    s.y === b[1].y;
}

template Main() {
    Pair input p[2];
    Pair output q;
    signal output t;
    component c = Swap();
    c.b[0] <== p[0];
    c.b[1] <== p[1];
    q <== c.o[1];
    t <== c.s.w.a * c.o[0].x;
}

component main = Main();
