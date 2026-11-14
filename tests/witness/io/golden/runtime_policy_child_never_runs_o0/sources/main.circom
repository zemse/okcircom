pragma circom 2.2.3;

// `c.b` is assigned only under a run-time `if` that is not taken, so `c`'s input counter never reaches
// zero: the reference never runs `c` (no log line from it), never creates `d`, and reads `c.o` as zero.
template D() {
    signal input a;
    signal output o;
    o <-- a + 1;
}

template C() {
    signal input a;
    signal input b;
    signal output o;
    component d = D();
    d.a <-- a;
    o <-- d.o + b;
    log("ran", o);
}

template Parent() {
    signal input x;
    signal output o;
    signal output p;
    component c = C();
    c.a <-- x;
    if (x == 0) {
        c.b <-- 2;
    }
    o <-- c.o + 100;
    p <-- c.a * 3;
    log(c.o, c.a);
}

component main = Parent();
