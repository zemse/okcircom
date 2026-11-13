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

// A '<--' write in a loop body without braces keeps the tag state exact.
template Copy() {
    signal input {maxbit} in[2];
    signal output out[2];
    for (var i = 0; i < 2; i++) out[i] <-- in[i];
    out[0] === in[0];
    out[1] === in[1];
}

template Main() {
    signal input x;
    signal output o;
    component s = Src(3);
    s.a <== x;
    component c = Copy();
    c.in[0] <== s.o;
    c.in[1] <== s.o;
    o <== c.out[0] + c.out[1];
}

component main = Main();
