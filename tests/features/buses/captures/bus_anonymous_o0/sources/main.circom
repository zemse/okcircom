pragma circom 2.2.3;

// An anonymous component with a bus input, a bus output read whole and a bus declared under a known
// condition.
bus Pair() {
    signal lo;
    signal hi;
}

template Mul() {
    Pair input p;
    signal output o;
    o <== p.lo * p.hi;
}

template Split() {
    signal input x;
    Pair output p;
    p.lo <-- x % 16;
    p.hi <-- x \ 16;
    x === p.hi * 16 + p.lo;
}

template BusAnonymous() {
    signal input x;
    signal output y;
    Pair q;
    component s = Split();
    s.x <== x;
    q <== s.p;
    y <== Mul()(q);
    if (1 == 1) {
        Pair r;
        r.lo <== q.hi;
        r.hi <== q.lo;
        r === s.p;
    }
}

component main = BusAnonymous();
