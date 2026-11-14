pragma circom 2.2.3;

// Reads of bus fields never assigned, through run-time indexes, in an expression, a log and an assert.
bus P() {
    signal x;
    signal y[2];
}

template ReadBus() {
    signal input i;
    signal input v;
    P() t[2];
    signal output o;
    t[i].y[0] <-- v;
    t[1 - i].x <-- v + 1;
    o <-- t[i].y[1] + t[1 - i].y[0] * 2 + 3;
    log(o, t[i].y[1], t[i].x);
    assert(t[i].x == 0);
}

component main = ReadBus();
