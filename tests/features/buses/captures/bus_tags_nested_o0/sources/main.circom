pragma circom 2.2.3;

// Tags at every depth of nested buses and bus arrays, written under a known condition and checked by a
// subcomponent's input.
bus In() {
    signal {lo} a;
}

bus Out() {
    In() {mid} i[2];
    signal z;
}

template Sink() {
    Out() input {top} w;
    signal output o;
    o <== w.i[0].a * w.i[1].a + w.top + w.i.mid + w.i.a.lo;
}

template BusTagsNested(c) {
    signal input x;
    signal output o;
    Out() {top} w;
    if (c == 1) {
        w.top = 1;
    } else {
        w.top = 5;
    }
    w.i.mid = 2;
    w.i.a.lo = 3;
    w.i[0].a <== x;
    w.i[1].a <== x;
    w.z <== x;
    component s = Sink();
    s.w <== w;
    o <== s.o;
}

component main = BusTagsNested(1);
