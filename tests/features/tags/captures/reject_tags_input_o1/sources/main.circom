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

template T() {
    signal input {maxbit} in;
    signal output o;
    in.maxbit = 2;
    o <== in;
}

template Main() {
    signal input x;
    signal output o;
    component s = Src(1);
    s.a <== x;
    component t = T();
    t.in <== s.o;
    o <== t.o;
}

component main = Main();
