pragma circom 2.2.3;

// Tags of own buses and bus fields: written, read into constraints, propagated by whole-bus and field
// assignments, and carried out of a bus field into tagged signal inputs.
bus Sample() {
    signal {binary} bit;
    signal {maxbit} limbs[2];
}

bus Frame() {
    Sample() s;
    signal {maxbit} tail;
}

template Use() {
    signal input {binary} a;
    signal input {maxbit} m[2];
    signal output o;
    o <== a * m[0] + m.maxbit;
}

template BusTagsOwn() {
    signal input i[3];
    signal output o[3];
    Sample() {kind} b;
    b.kind = 7;
    b.limbs.maxbit = 3;
    b.bit.binary = 1;
    b.bit <== i[0];
    b.limbs[0] <== i[1];
    b.limbs[1] <== i[2];
    Sample() c;
    c <== b;
    signal s;
    s <== c.bit * b.kind + b.limbs.maxbit;
    signal {binary} single;
    single <== c.bit;
    o[0] <== Use()(single, c.limbs);
    Frame() {kind} f;
    f.tail.maxbit = 9;
    f.s <== b;
    f.kind = 2;
    f.tail <== i[0];
    o[1] <== f.s.limbs[0] * f.tail.maxbit + f.kind + f.s.bit.binary;
    o[2] <== s;
}

component main = BusTagsOwn();
