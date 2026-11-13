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

template Pair() {
    signal input {maxbit} in[2];
    signal output o;
    o <== in[0] + in[1];
}

template Main() {
    signal input x;
    signal output o;
    component s1 = Src(1);
    component s2 = Src(2);
    s1.a <== x;
    s2.a <== x;
    component p = Pair();
    p.in[0] <== s1.o;
    p.in[1] <== s2.o;
    o <== p.o;
}

component main = Main();
