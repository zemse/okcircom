pragma circom 2.2.3;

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

// A '<==' store of a read in a loop body without braces, inside a template with tags.
template Copy() {
    signal input {maxbit} in[2];
    signal output {maxbit} out[2];
    for (var i = 0; i < 2; i++) out[i] <== in[i];
}

template Main() {
    signal input x;
    signal output o;
    component s = Src(3);
    s.a <== x;
    component c = Copy();
    c.in[0] <== s.o;
    c.in[1] <== s.o;
    o <== c.out[0] * c.out.maxbit;
}

component main = Main();
