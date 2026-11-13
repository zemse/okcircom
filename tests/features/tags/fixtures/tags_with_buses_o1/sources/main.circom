pragma circom 2.2.3;

template IsZero() {
    signal input in;
    signal output {binary} out;
    signal inv;
    inv <-- in != 0 ? 1 / in : 0;
    out <== -in * inv + 1;
    in * out === 0;
}

template Src(n) {
    signal input a;
    signal output {maxbit} o;
    o.maxbit = n;
    o <== a + n;
}

template Bound() {
    signal input {maxbit} in;
    signal output {maxbit} out;
    out.maxbit = in.maxbit + 1;
    out <== in * in.maxbit;
}

// Tagged signals next to buses, which the buses lane keeps.
bus Pair() {
    signal x;
    signal y;
}

template Split() {
    signal input {maxbit} in;
    Pair() p;
    p.x <== in;
    p.y <== in * in;
    signal output {maxbit} o;
    o.maxbit = in.maxbit * 2;
    o <== p.x + p.y;
}

template Main() {
    signal input a;
    signal output o;
    component s = Src(2);
    s.a <== a;
    component t = Split();
    t.in <== s.o;
    component b = Bound();
    b.in <== t.o;
    o <== b.out * b.out.maxbit;
}

component main = Main();
