pragma circom 2.2.0;

// Tags through inline arrays of buses: the elements' tags and field tags joined, into own buses and into
// tagged component inputs.
bus P() { signal {maxbit} x; signal y; }

template T() {
    input P() {binary} p[2];
    output P() o;
    signal output m;
    o <== p[1];
    m <-- p.binary * 10;
}

template Main() {
    signal input s[4];
    output P() {binary} both[2];
    output P() o;
    signal output m;
    signal output n;
    P() {binary} a;
    P() {binary} b;
    P() c;
    P() u[2];
    a.binary = 1;
    b.binary = 1;
    a.x.maxbit = 4;
    b.x.maxbit = 4;
    a.x <== s[0];
    a.y <== s[1];
    b.x <== s[2];
    b.y <== s[3];
    c.x <== s[0] * s[1];
    c.y <== s[2];
    both <== [a, b];
    u <== [a, c];
    component t = T();
    t.p <== [b, a];
    o <== t.o;
    m <== t.m;
    n <-- both.binary + u[1].x;
}

component main = Main();
