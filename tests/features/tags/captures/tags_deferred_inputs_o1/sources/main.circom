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

// Components with tagged inputs run once every tagged input is assigned; earlier assignments wait.
template Mix() {
    signal input plain;
    signal input {maxbit} tagged;
    signal input other;
    signal output o;
    o <== plain * tagged + other * tagged.maxbit;
}

template Two() {
    signal input {maxbit} a;
    signal input {binary} b;
    signal output o;
    o <== a * b + a.maxbit;
}

template Main() {
    signal input x;
    signal output o;
    component s = Src(9);
    s.a <== x;
    component m = Mix();
    m.plain <== x * x;
    m.other <-- x;
    m.tagged <== s.o;
    component z = IsZero();
    z.in <== x;
    component t = Two();
    t.b <== z.out;
    component u = Two();
    u.a <== s.o;
    t.a <== s.o;
    u.b <== z.out;
    o <== m.o + t.o + u.o;
}

component main = Main();
